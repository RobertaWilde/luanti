// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "node_placement.h"

#include <cmath>

namespace node_placement {

Placement resolve(const SurfaceHit &hit, f32 node_size)
{
	Placement result;
	const GridPosition grid = resolvePosition(hit, node_size);
	result.valid = grid.valid;
	result.under = grid.under;
	result.above = grid.above;
	if (!result.valid)
		return result;

	const f64 size = node_size;
	const f64 inverse_size = 1.0 / size;
	const int axis = detail::dominantAxis(hit.normal);
	const s16 direction =
		detail::component(hit.normal, axis) > 0.0 ? 1 : -1;

	// The face of the placed node that faces the hit surface.
	const f64 face_coordinate =
		(detail::component(result.above, axis) -
			direction * 0.5) * size;

	result.anchor = hit.point;
	detail::setComponent(result.anchor, axis, face_coordinate);
	result.gap = std::abs(
		detail::component(hit.point, axis) - face_coordinate) * inverse_size;
	return result;
}

} // namespace node_placement
