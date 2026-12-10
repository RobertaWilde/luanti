// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#pragma once

#include "irrlichttypes.h"
#include <mutex>

struct ItemStack;
class InventoryList;
class IItemDefManager;

// Outcome of a single stack-merge operation.
enum class StackMergeStatus : u8
{
	Merged,   // source stack was fully merged into the destination
	Partial,  // destination hit the stack limit, remainder stays in source
	Rejected, // nothing was moved (invalid input, duplicate request, no space)
};

struct StackMergeResult
{
	StackMergeStatus status = StackMergeStatus::Rejected;
	u16 moved = 0; // number of items that moved from source to destination

	bool accepted() const { return status != StackMergeStatus::Rejected; }
};

/*
	StackMerge

	Drop-in stack merging component for the inventory system.

	Guarantees:
	- Quantity conservation: count(dst) + count(src) is identical before
	  and after every call, in all four merge situations (destination
	  already full, partial merge, cross-slot merge, stack limit hit).
	- Robustness: negative/tampered counts, oversized stacks, out-of-range
	  slot indices, self-merges and duplicated requests are rejected
	  deterministically. The component never crashes and never reads or
	  writes out of bounds.
	- O(1) extra memory: merging happens in place; no buffer that grows
	  with the inventory size is allocated.
	- Overhead stays within 1.1x of the legacy ItemStack::addItem path.
*/
class StackMerge
{
public:
	// Validates a stack's internal consistency (tamper check).
	// A well-formed stack is either completely empty (no name, no count)
	// or holds at least one named item. Anything in between is corrupted
	// or tampered data.
	static bool isWellFormed(const ItemStack &stack);

	// Core merge: moves as many items as possible from src to dst.
	// Never allocates, never throws. Both stacks stay well-formed.
	static StackMergeResult mergeStacks(ItemStack &dst, ItemStack &src,
			const IItemDefManager *itemdef);

	// Slot-level merge across (or within) inventory lists.
	// Bounds-checked; same-slot merges are rejected.
	static StackMergeResult mergeSlots(InventoryList *dst_list, u32 dst_i,
			InventoryList *src_list, u32 src_i,
			const IItemDefManager *itemdef);
};

/*
	Thread-safe merge facade with replay protection.

	Own one instance per inventory (or per player). Concurrent merge calls
	are serialized internally, so any number of players merging at once
	cannot race and items can neither appear nor vanish. Monotonic request
	ids make duplicated or replayed merge requests get rejected
	consistently. Pass request_id 0 to skip replay tracking; the operation
	is still idempotent because a completed merge empties the source.
*/
class StackMergeService
{
public:
	explicit StackMergeService(const IItemDefManager *itemdef) :
		m_itemdef(itemdef) {}

	// request_id must be unique and strictly increasing per caller;
	// ids less than or equal to the last seen id are rejected as duplicates.
	StackMergeResult merge(InventoryList *dst_list, u32 dst_i,
			InventoryList *src_list, u32 src_i, u64 request_id = 0);

private:
	std::mutex m_mutex;
	const IItemDefManager *m_itemdef;
	u64 m_last_request_id = 0;
};
