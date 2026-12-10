// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "stackmerge.h"
#include "inventory.h"
#include "itemdef.h"
#include <algorithm>

bool StackMerge::isWellFormed(const ItemStack &stack)
{
	// A stack must either be completely empty or hold at least one named
	// item. Anything in between is tampered or corrupted data.
	if (stack.name.empty())
		return stack.count == 0;
	return stack.count != 0;
}

StackMergeResult StackMerge::mergeStacks(ItemStack &dst, ItemStack &src,
		const IItemDefManager *itemdef)
{
	// Reject tampered or corrupted stacks deterministically.
	if (!isWellFormed(dst) || !isWellFormed(src))
		return {};

	// Nothing to move. A duplicated merge request lands here too, because
	// a completed merge empties the source; rejecting it consistently
	// prevents double-counting.
	if (src.empty())
		return {};

	// A self-merge would duplicate items out of thin air.
	if (&dst == &src)
		return {};

	// If the destination is empty the whole stack moves over, even if it
	// is oversized (oversized stacks exist legitimately in the game).
	if (dst.empty()) {
		const u16 moved = src.count;
		dst = src;
		src.clear();
		return {StackMergeStatus::Merged, moved};
	}

	// Different items never merge.
	if (!dst.stacksWith(src))
		return {};

	// u32 arithmetic: no overflow even for tampered u16 counts (e.g. a
	// negative count deserialized as a huge unsigned value).
	const u32 space = dst.freeSpace(itemdef);
	if (space == 0)
		return {}; // destination full or already over the stack limit

	const u16 moved = static_cast<u16>(std::min<u32>(space, src.count));
	dst.add(moved);
	src.remove(moved); // clears name/wear/metadata when it reaches 0

	return {src.empty() ? StackMergeStatus::Merged : StackMergeStatus::Partial,
			moved};
}

StackMergeResult StackMerge::mergeSlots(InventoryList *dst_list, u32 dst_i,
		InventoryList *src_list, u32 src_i, const IItemDefManager *itemdef)
{
	if (!dst_list || !src_list || !itemdef)
		return {};
	if (dst_i >= dst_list->getSize() || src_i >= src_list->getSize())
		return {};
	// A same-slot merge would duplicate items out of thin air.
	if (dst_list == src_list && dst_i == src_i)
		return {};

	StackMergeResult res = mergeStacks(dst_list->getItem(dst_i),
			src_list->getItem(src_i), itemdef);
	if (res.accepted()) {
		dst_list->setModified();
		if (src_list != dst_list)
			src_list->setModified();
	}
	return res;
}

StackMergeResult StackMergeService::merge(InventoryList *dst_list, u32 dst_i,
		InventoryList *src_list, u32 src_i, u64 request_id)
{
	std::lock_guard<std::mutex> lock(m_mutex);

	// Reject duplicated or replayed requests consistently.
	if (request_id != 0 && request_id <= m_last_request_id)
		return {};

	StackMergeResult res = StackMerge::mergeSlots(dst_list, dst_i,
			src_list, src_i, m_itemdef);

	if (request_id != 0)
		m_last_request_id = request_id;
	return res;
}
