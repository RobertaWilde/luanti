// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#pragma once

#include "irr_v3d.h"

#include <algorithm>
#include <cmath>

namespace node_placement {

//! Maximum distance between a placed node face and the hit surface.
constexpr f64 MAX_SURFACE_GAP = 0.01;

struct SurfaceHit {
	//! Point where the ray hit the surface, in world coordinates.
	v3d point;
	//! Outward normal of the surface, in world coordinates.
	v3d normal;
};

struct GridPosition {
	bool valid = false;
	v3s16 under;
	v3s16 above;
};

struct Placement {
	//! Whether the hit could be resolved.
	bool valid = false;
	//! Node containing the point just inside the hit surface.
	v3s16 under;
	//! Node immediately outside the hit surface.
	v3s16 above;
	//! Nearest point on the face of `above` that faces the surface.
	v3d anchor;
	//! Distance from the hit point to `anchor`, in node units.
	f64 gap = 0.0;
};

namespace detail {

inline s16 nodeIndex(f64 coordinate, f64 inverse_node_size)
{
	const f64 scaled = coordinate * inverse_node_size;
	const f64 bounded = std::clamp<f64>(scaled, S16_MIN, S16_MAX + 1.0);
	s32 rounded = static_cast<s32>(bounded);
	const f64 fraction = bounded - rounded;
	if (fraction >= 0.5)
		++rounded;
	else if (fraction <= -0.5)
		--rounded;
	return static_cast<s16>(std::clamp<s32>(rounded, S16_MIN, S16_MAX));
}

inline v3s16 nodeIndex(const v3d &position, f64 inverse_node_size)
{
	return v3s16(
		nodeIndex(position.X, inverse_node_size),
		nodeIndex(position.Y, inverse_node_size),
		nodeIndex(position.Z, inverse_node_size));
}

inline f64 component(const v3d &value, int axis)
{
	switch (axis) {
	case 0: return value.X;
	case 1: return value.Y;
	default: return value.Z;
	}
}

inline f64 component(const v3s16 &value, int axis)
{
	switch (axis) {
	case 0: return value.X;
	case 1: return value.Y;
	default: return value.Z;
	}
}

inline void setComponent(v3d &value, int axis, f64 component_value)
{
	switch (axis) {
	case 0: value.X = component_value; break;
	case 1: value.Y = component_value; break;
	default: value.Z = component_value; break;
	}
}

inline void addComponent(v3s16 &value, int axis, s32 delta)
{
	const auto clamp = [](s32 coordinate) {
		return static_cast<s16>(std::clamp<s32>(
			coordinate, S16_MIN, S16_MAX));
	};
	switch (axis) {
	case 0: value.X = clamp(value.X + delta); break;
	case 1: value.Y = clamp(value.Y + delta); break;
	default: value.Z = clamp(value.Z + delta); break;
	}
}

inline int dominantAxis(const v3d &normal)
{
	int axis = 0;
	f64 absolute = std::abs(normal.X);
	if (std::abs(normal.Y) > absolute) {
		axis = 1;
		absolute = std::abs(normal.Y);
	}
	if (std::abs(normal.Z) > absolute)
		axis = 2;
	return axis;
}

} // namespace detail

/*!
 * Resolves only the placement cells.  This is the hot path used while
 * pointing at nodes.
 */
inline GridPosition resolvePosition(const SurfaceHit &hit, f32 node_size)
{
	GridPosition result;
	if (!std::isfinite(node_size) || node_size <= 0.0f)
		return result;
	if (!std::isfinite(hit.point.X) || !std::isfinite(hit.point.Y) ||
			!std::isfinite(hit.point.Z))
		return result;

	const f64 size = node_size;
	const f64 inverse_size = 1.0 / size;
	const f64 normal_length_sq =
		hit.normal.X * hit.normal.X +
		hit.normal.Y * hit.normal.Y +
		hit.normal.Z * hit.normal.Z;
	if (!std::isfinite(normal_length_sq) || normal_length_sq <= 1e-18)
		return result;

	const int axis = detail::dominantAxis(hit.normal);
	const f64 normal_component = detail::component(hit.normal, axis);
	const s16 direction = normal_component > 0.0 ? 1 : -1;

	v3d inside_point = hit.point;
	detail::setComponent(inside_point, axis,
		detail::component(inside_point, axis) -
			direction * 0.0005 * size);
	result.under = detail::nodeIndex(inside_point, inverse_size);
	result.above = result.under;
	detail::addComponent(result.above, axis, direction);
	result.valid = true;
	return result;
}

/*!
 * Resolves a ray/surface hit to a deterministic grid placement.
 *
 * The node containing the surface is found from a point infinitesimally
 * inside the surface.  The placement node is then selected along the
 * dominant normal axis.  This avoids the cumulative rounding drift of
 * nudging all three coordinates separately.
 */
Placement resolve(const SurfaceHit &hit, f32 node_size);

} // namespace node_placement
