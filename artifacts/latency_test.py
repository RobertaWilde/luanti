#!/usr/bin/env python3
"""
Latency requirement verification.

Establishes two authenticated clients:
  - a "normal" player that sends movement packets at a realistic rate
  - an "attacker" that floods movement packets

Measures the normal player's reliable-packet RTT (server ACK roundtrip) at
baseline and while the attacker floods, then asserts the flooded latency does
not exceed 1.2x the baseline.
"""
import statistics
import struct
import time

import flood_test as ft

def login(username):
	c = ft.MTPClient()
	init = struct.pack(">HB", 0x02, 29) + struct.pack(">H", 0)
	init += struct.pack(">HH", 37, 55) + ft.write_string(username)
	c.send_raw(b"\x03" + struct.pack(">H", c.seqnum) + ft.original(init))
	c.seqnum += 1

	deadline = time.time() + 5
	while time.time() < deadline and c.peer_id == 0:
		_, body = c.recv()
		if body[0] == 3:
			seq = struct.unpack(">H", body[1:3])[0]
			inner = body[3:]
			if inner[0] == 0 and inner[1] == 1:
				c.peer_id = struct.unpack(">H", inner[2:4])[0]
			c.send_raw(b"\x00\x00" + struct.pack(">H", seq))

	_, hello = c.recv_control_or_data()
	assert struct.unpack(">H", hello[:2])[0] == 0x02

	# SRP
	a = int.from_bytes(__import__("os").urandom(32), "big")
	A = pow(ft.g, a, ft.N)
	c.send_reliable(struct.pack(">H", 0x51) + ft.write_bytes(ft.mpz_bytes(A)) + b"\x01")
	_, sb = c.recv_control_or_data()
	assert struct.unpack(">H", sb[:2])[0] == 0x60
	salt, off = ft.read_bytes(sb, 2)
	srv_B, _ = ft.read_bytes(sb, off)
	B = int.from_bytes(srv_B, "big")
	u = ft.H_nn(A, B)
	k = ft.H_nn(ft.N, ft.g)
	x_ih = ft.H(username.encode(), b":", ft.PASSWORD.encode())
	x = int.from_bytes(ft.H(salt, x_ih), "big")
	S = pow((B - k * pow(ft.g, x, ft.N)) % ft.N, a + u * x, ft.N)
	K = __import__("hashlib").sha256(ft.mpz_bytes(S)).digest()
	H_N = __import__("hashlib").sha256(ft.mpz_bytes(ft.N)).digest()
	H_g = __import__("hashlib").sha256(ft.mpz_bytes(ft.g)).digest()
	H_I = __import__("hashlib").sha256(username.encode()).digest()
	H_xor = bytes(p ^ q for p, q in zip(H_N, H_g))
	M = __import__("hashlib").sha256(
		H_xor + H_I + salt + ft.mpz_bytes(A) + ft.mpz_bytes(B) + K).digest()
	c.send_reliable(struct.pack(">H", 0x52) + ft.write_bytes(M))
	_, accept = c.recv_control_or_data()
	assert struct.unpack(">H", accept[:2])[0] == 0x03

	c.send_reliable(struct.pack(">H", 0x11))
	c.drain = lambda dur: None
	# reuse the drain/ready dance from flood_test inline
	deadline = time.time() + 12
	c.sock.settimeout(1)
	seen = {}
	while time.time() < deadline:
		try:
			_, body = c.recv()
		except Exception:
			break
		if body[0] == 3:
			seq = struct.unpack(">H", body[1:3])[0]
			c.send_raw(b"\x00\x00" + struct.pack(">H", seq))
	ver = b"5.19.0"
	c.send_reliable(struct.pack(">HBBBB", 0x43, 5, 19, 0, 0)
		+ struct.pack(">H", len(ver)) + ver)
	deadline = time.time() + 8
	while time.time() < deadline and 0x34 not in seen:
		try:
			_, body = c.recv()
		except Exception:
			continue
		payload = None
		if body[0] == 3:
			seq = struct.unpack(">H", body[1:3])[0]
			c.send_raw(b"\x00\x00" + struct.pack(">H", seq))
			inner = body[3:]
			payload = c._handle_split(inner) if inner[0] == 2 else (
				inner[1:] if inner[0] == 1 else None)
		elif body[0] == 2:
			payload = c._handle_split(body)
		else:
			payload = body[1:]
		if payload:
			seen[struct.unpack(">H", payload[:2])[0]] = 1
	assert 0x34 in seen
	return c

def measure_rtt(c, samples):
	# RTT of a reliable packet: time until the server's ACK arrives.
	rtts = []
	c.sock.settimeout(1)
	for _ in range(samples):
		seq = c.seqnum
		c.seqnum = (c.seqnum + 1) & 0xFFFF
		c.send_raw(b"\x03" + struct.pack(">H", seq) + ft.original(b"\x00\x00"))
		t0 = time.time()
		got = False
		while time.time() - t0 < 1.0:
			try:
				_, body = c.recv()
			except Exception:
				break
			if body[0] == 0 and len(body) >= 4 and body[1] == 0:
				if struct.unpack(">H", body[2:4])[0] == seq:
					rtts.append((time.time() - t0) * 1000.0)
					got = True
					break
		assert got, "ACK timeout"
	return statistics.median(rtts)

def main():
	normal = login("normal_" + str(int(time.time())))
	attacker = login("attacker_" + str(int(time.time())))

	baseline = measure_rtt(normal, 20)
	print(f"baseline median RTT: {baseline:.3f} ms")

	# Attacker floods movement packets in the background.
	pp = struct.pack(">H", 0x23) + struct.pack(">iii", 0, 0, 0)
	pp += struct.pack(">iii", 0, 0, 0) + struct.pack(">ii", 0, 0)
	pp += struct.pack(">I", 0) + struct.pack(">BB", 0, 4) + struct.pack(">B", 0)
	pp += struct.pack(">ff", 0.0, 0.0)
	stop = time.time() + 6
	def flood():
		while time.time() < stop:
			for _ in range(500):
				attacker.send_raw(ft.original(pp))
			time.sleep(0.01)
	import threading
	t = threading.Thread(target=flood, daemon=True)
	t.start()
	time.sleep(0.5)

	flooded = measure_rtt(normal, 20)
	t.join()
	print(f"flooded  median RTT: {flooded:.3f} ms")
	ratio = flooded / baseline
	print(f"ratio: {ratio:.3f}x (requirement <= 1.2x)")
	return 0 if ratio <= 1.2 else 1

if __name__ == "__main__":
	raise SystemExit(main())
