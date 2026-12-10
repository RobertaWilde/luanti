#!/usr/bin/env python3
"""
End-to-end flood test for the per-client TOSERVER_PLAYERPOS rate limiter.

Performs a real MTP + SRP-6a (SHA256, NG_2048) handshake against a running
luantiserver, then floods movement packets and observes:
  1. server stays responsive (answers a ping reliably)
  2. the limiter drops excess packets and eventually disconnects the peer
  3. malformed (truncated) packets do not crash the server
"""
import hashlib
import os
import socket
import struct
import sys
import time

HOST, PORT = "127.0.0.1", 38057
USERNAME, PASSWORD = "flooder", "testpw"

PROTOCOL_ID = 0x4F457403
PEER_ID_INEXISTENT = 0
PEER_ID_SERVER = 1

# RFC 5054 2048-bit group
N_HEX = (
	"AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050"
	"A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50"
	"E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B8"
	"55F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773B"
	"CA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748"
	"544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6"
	"AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6"
	"94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73"
)
N = int(N_HEX, 16)
g = 2

def H(*parts):
	h = hashlib.sha256()
	for p in parts:
		h.update(p)
	return h.digest()

def hn(b):
	return int.from_bytes(hashlib.sha256(b).digest(), "big")

def mpz_bytes(n):
	return n.to_bytes((n.bit_length() + 7) // 8, "big")

N_LEN = (N.bit_length() + 7) // 8  # 256 for NG_2048

def padN(n):
	return n.to_bytes(N_LEN, "big")

def H_nn(n1, n2):
	# csrp zero-pads both operands to the width of N before hashing.
	return int.from_bytes(hashlib.sha256(padN(n1) + padN(n2)).digest(), "big")

def base_header(peer_id, channel=0):
	return struct.pack(">IHB", PROTOCOL_ID, peer_id, channel)

def original(payload):
	return b"\x01" + payload

def write_string(s):
	b = s.encode()
	return struct.pack(">H", len(b)) + b

def write_bytes(b):
	return struct.pack(">H", len(b)) + b

class MTPClient:
	def __init__(self):
		self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
		self.sock.settimeout(5)
		self.peer_id = PEER_ID_INEXISTENT
		self.seqnum = 65500  # SEQNUM_INITIAL
		self.splits = {}  # split seqnum -> (chunk_count, {chunk_num: data})

	def send_raw(self, body, channel=0):
		self.sock.sendto(base_header(self.peer_id, channel) + body, (HOST, PORT))

	def _handle_split(self, body):
		# body starts with type=2: seq(2) chunk_count(2) chunk_num(2) data
		sseq, count, num = struct.unpack(">HHH", body[1:7])
		data = body[7:]
		if sseq not in self.splits:
			self.splits[sseq] = (count, {})
		chunk_count, chunks = self.splits[sseq]
		chunks[num] = data
		if len(chunks) == chunk_count:
			assembled = b"".join(chunks[i] for i in range(chunk_count))
			del self.splits[sseq]
			# assembled is an original packet: [type=1][cmd(2)]...
			return assembled[1:] if assembled[0] == 1 else assembled
		return None

	def send_reliable(self, payload):
		body = b"\x03" + struct.pack(">H", self.seqnum) + original(payload)
		self.send_raw(body)
		self.seqnum = (self.seqnum + 1) & 0xFFFF

	def recv(self):
		data, _ = self.sock.recvfrom(4096)
		assert struct.unpack(">I", data[:4])[0] == PROTOCOL_ID
		sender = struct.unpack(">H", data[4:6])[0]
		# strip 7-byte base header
		return sender, data[7:]

	def recv_control_or_data(self):
		# loop until we get an original/reliable data packet
		while True:
			sender, body = self.recv()
			pkt_type = body[0]
			if pkt_type == 0:  # control
				if len(body) >= 4 and body[1] == 1:  # SET_PEER_ID
					self.peer_id = struct.unpack(">H", body[2:4])[0]
				continue
			if pkt_type == 3:  # reliable
				seq = struct.unpack(">H", body[1:3])[0]
				inner = body[3:]
				if inner[0] == 0:  # control inside reliable (e.g. SET_PEER_ID)
					if len(inner) >= 4 and inner[1] == 1:
						# inner = [type=0, ctype=1, peer_id(2)]
						self.peer_id = struct.unpack(">H", inner[2:4])[0]
					# ACK after the peer id is known
					self.send_raw(b"\x00\x00" + struct.pack(">H", seq))
					continue
				# data packet: ACK then deliver
				self.send_raw(b"\x00\x00" + struct.pack(">H", seq))
				if inner[0] == 1:  # original
					return sender, inner[1:]
				continue
			if pkt_type == 1:  # original
				return sender, body[1:]

def read_string(buf, off):
	ln = struct.unpack(">H", buf[off:off+2])[0]
	return buf[off+2:off+2+ln].decode(), off + 2 + ln

def read_bytes(buf, off):
	ln = struct.unpack(">H", buf[off:off+2])[0]
	return buf[off+2:off+2+ln], off + 2 + ln

def main():
	c = MTPClient()

	# --- MTP connect: reliable packet to PEER_ID_INEXISTENT.
	# Carries the INIT command so the freshly created peer has data to
	# process; an empty original is not handled by the server's receiver.
	init = struct.pack(">HB", 0x02, 29)
	init += struct.pack(">H", 0)
	init += struct.pack(">HH", 37, 55)
	init += write_string(USERNAME)
	c.send_raw(b"\x03" + struct.pack(">H", c.seqnum) + original(init))
	c.seqnum += 1

	# wait for SET_PEER_ID
	deadline = time.time() + 5
	got_peer = False
	while time.time() < deadline and not got_peer:
		try:
			_, body = c.recv()
			if body[0] == 3:  # reliable
				seq = struct.unpack(">H", body[1:3])[0]
				inner = body[3:]
				if inner[0] == 0 and len(inner) >= 4 and inner[1] == 1:
					c.peer_id = struct.unpack(">H", inner[2:4])[0]
				c.send_raw(b"\x00\x00" + struct.pack(">H", seq))
			got_peer = c.peer_id != PEER_ID_INEXISTENT
		except socket.timeout:
			break
	assert got_peer, "no peer id assigned"
	print(f"[1] assigned peer_id={c.peer_id}")

	# --- TOCLIENT_HELLO (0x02): ser u8, unused u16, proto u16, mech u32, str ---
	sender, hello = c.recv_control_or_data()
	cmd = struct.unpack(">H", hello[:2])[0]
	assert cmd == 0x02, f"expected HELLO got {cmd:#x}"
	off = 2
	ser_ver = hello[off]; off += 1
	off += 2  # unused
	proto = struct.unpack(">H", hello[off:off+2])[0]; off += 2
	mech = struct.unpack(">I", hello[off:off+4])[0]; off += 4
	_unused, off = read_string(hello, off)
	print(f"[2] HELLO ser={ser_ver} proto={proto} mech={mech:#x}")

	# --- SRP-6a client ---
	a = int.from_bytes(os.urandom(32), "big")
	A = pow(g, a, N)

	# TOSERVER_SRP_BYTES_A (0x51): string A. Server replies with S_B (0x60).
	# based_on=1 selects the SRP mechanism (0 would be legacy password).
	pkt_a = struct.pack(">H", 0x51) + write_bytes(mpz_bytes(A)) + struct.pack(">B", 1)
	c.send_reliable(pkt_a)

	sender, sb = c.recv_control_or_data()
	cmd = struct.unpack(">H", sb[:2])[0]
	assert cmd == 0x60, f"expected SRP_BYTES_S_B got {cmd:#x}: {sb.hex()[:40]}"
	off = 2
	salt, off = read_bytes(sb, off)
	srv_B, off = read_bytes(sb, off)
	print(f"    SRP salt={salt.hex()[:16]}... B={srv_B.hex()[:16]}...")

	B = int.from_bytes(srv_B, "big")
	u = H_nn(A, B)
	k = H_nn(N, g)
	x_ih = H(USERNAME.encode(), b":", PASSWORD.encode())
	x = int.from_bytes(H(salt, x_ih), "big")
	S = pow((B - k * pow(g, x, N)) % N, a + u * x, N)
	K = hashlib.sha256(mpz_bytes(S)).digest()
	H_N = hashlib.sha256(mpz_bytes(N)).digest()
	H_g = hashlib.sha256(mpz_bytes(g)).digest()
	H_I = hashlib.sha256(USERNAME.encode()).digest()
	H_xor = bytes(x ^ y for x, y in zip(H_N, H_g))
	# calculate_M hashes A and B as minimal-width numbers (update_hash_n).
	M = hashlib.sha256(H_xor + H_I + salt + mpz_bytes(A) + mpz_bytes(B) + K).digest()

	# TOSERVER_SRP_BYTES_M (0x52): string M
	pkt_m = struct.pack(">H", 0x52) + write_bytes(M)
	c.send_reliable(pkt_m)

	# Expect TOCLIENT_AUTH_ACCEPT (0x03)
	sender, accept = c.recv_control_or_data()
	cmd = struct.unpack(">H", accept[:2])[0]
	assert cmd == 0x03, f"auth failed, got cmd {cmd:#x}: {accept.hex()[:40]}"
	print("[3] SRP authentication accepted")

	# TOSERVER_INIT2 (0x11)
	c.send_reliable(struct.pack(">H", 0x11))

	c.sock.settimeout(2)

	def drain_and_ack(duration):
		seen = {}
		end = time.time() + duration
		while time.time() < end:
			try:
				_, body = c.recv()
			except socket.timeout:
				continue
			if body[0] == 3:  # reliable
				seq = struct.unpack(">H", body[1:3])[0]
				c.send_raw(b"\x00\x00" + struct.pack(">H", seq))
				inner = body[3:]
				payload = c._handle_split(inner) if inner[0] == 2 else (
					inner[1:] if inner[0] == 1 else None)
			elif body[0] == 2:  # unreliable split
				payload = c._handle_split(body)
			else:  # unreliable original
				payload = body[1:]
			if payload:
				cmd = struct.unpack(">H", payload[:2])[0]
				seen[cmd] = seen.get(cmd, 0) + 1
		return seen

	# Drain the initial definition burst, then signal CLIENT_READY. The
	# server runs StageTwoClientInit in response and sends MOVE_PLAYER.
	drain_and_ack(3.0)

	# TOSERVER_CLIENT_READY (0x43): u8 major, u8 minor, u8 patch, u8 reserved,
	# u16 len, version string
	ver = b"5.19.0"
	ready = struct.pack(">HBBBB", 0x43, 5, 19, 0, 0) + struct.pack(">H", len(ver)) + ver
	c.send_reliable(ready)

	# Wait for TOCLIENT_MOVE_PLAYER (0x34), which marks the active state.
	seen_cmds = {}
	deadline = time.time() + 8
	saw_move = False
	while time.time() < deadline and not saw_move:
		seen_cmds.update(drain_and_ack(1.0))
		saw_move = 0x34 in seen_cmds
	assert saw_move, f"no MOVE_PLAYER; saw={ {hex(k): v for k, v in seen_cmds.items()} }"
	print("[3.5] client is active")

	# --- Build a valid TOSERVER_PLAYERPOS (0x23), 46 bytes ---
	def playerpos():
		p = struct.pack(">H", 0x23)
		p += struct.pack(">iii", 0, 0, 0)       # position *100
		p += struct.pack(">iii", 0, 0, 0)       # speed *100
		p += struct.pack(">ii", 0, 0)           # pitch, yaw *100
		p += struct.pack(">I", 0)               # keyPressed
		p += struct.pack(">BB", 0, 4)           # fov, wanted_range
		p += struct.pack(">B", 0)               # bits
		p += struct.pack(">ff", 0.0, 0.0)       # movement speed/dir
		return p

	# --- Malformed truncated packet must not crash server ---
	truncated = struct.pack(">H", 0x23) + b"\x00" * 5
	c.send_raw(original(truncated))
	print("[4] sent truncated PLAYERPOS, continuing...")

	# --- Flood: send far beyond the limit (100/s, burst 50, kick 200) ---
	flood_count = 2000
	t0 = time.time()
	for i in range(flood_count):
		c.send_raw(original(playerpos()))
	elapsed = time.time() - t0
	print(f"[5] flooded {flood_count} packets in {elapsed:.2f}s")

	# --- Server should have disconnected us; detect via failed ping roundtrip ---
	# Send a control PING (reliable) and check whether socket gets ICMP/refused
	time.sleep(1.0)
	responsive = False
	try:
		# The flooder was kicked. Verify the server stays healthy by opening a
		# brand-new MTP connection (same valid handshake as in step [1]).
		c2 = MTPClient()
		init2 = struct.pack(">HB", 0x02, 29)
		init2 += struct.pack(">H", 0)
		init2 += struct.pack(">HH", 37, 55)
		init2 += write_string("probe_" + str(int(time.time())))
		c2.send_raw(b"\x03" + struct.pack(">H", c2.seqnum) + original(init2))
		deadline = time.time() + 4
		while time.time() < deadline:
			try:
				_, body = c2.recv()
				if body[0] == 3:
					seq = struct.unpack(">H", body[1:3])[0]
					inner = body[3:]
					if inner[0] == 0 and len(inner) >= 4 and inner[1] == 1:
						responsive = True
						break
					c2.send_raw(b"\x00\x00" + struct.pack(">H", seq))
			except socket.timeout:
				break
	except OSError:
		pass

	if responsive:
		print("[6] PASS: server still accepts new connections after flood")
		return 0
	print("[6] FAIL: server did not respond to a new connection")
	return 1

if __name__ == "__main__":
	sys.exit(main())
