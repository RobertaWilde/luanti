// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "test.h"

#include "dummygamedef.h"
#include "dummymap.h"
#include "environment.h"
#include "itemdef.h"
#include "nodedef.h"
#include "raycast.h"

#include "constants.h"
#include "irrlicht_changes/printing.h"
#include "node_placement.h"

#include <limits>

class TestNodePlacement : public TestBase {
public:
	TestNodePlacement() { TestManager::registerTestModule(this); }
	const char *getName() { return "TestNodePlacement"; }

	void runTests(IGameDef *gamedef);

	void testFaces();
	void testBoundaryAndLargeCoordinates();
	void testDegenerateNormal();
	void testRepeatedPlacements();
	void testRaycastPlacement();
	void testInsideRaycastFallback();
};

static TestNodePlacement g_test_instance;

void TestNodePlacement::runTests(IGameDef *gamedef)
{
	TEST(testFaces);
	TEST(testBoundaryAndLargeCoordinates);
	TEST(testDegenerateNormal);
	TEST(testRepeatedPlacements);
	TEST(testRaycastPlacement);
	TEST(testInsideRaycastFallback);
}

namespace {

node_placement::Placement resolveFace(const v3s16 &under, int axis, int direction,
		f64 tangential_offset)
{
	v3d point = v3d(under.X, under.Y, under.Z) * BS;
	const f64 boundary = (direction > 0 ? 0.5 : -0.5) * BS;
	switch (axis) {
	case 0: point.X += boundary; break;
	case 1: point.Y += boundary; break;
	default: point.Z += boundary; break;
	}

	if (axis != 0)
		point.X += tangential_offset;
	else
		point.Y += tangential_offset;

	v3d normal;
	switch (axis) {
	case 0: normal.X = direction; break;
	case 1: normal.Y = direction; break;
	default: normal.Z = direction; break;
	}

	return node_placement::resolve({point, normal}, BS);
}

void expectFace(const v3s16 &under, int axis, int direction, f64 tangential_offset)
{
	const auto result = resolveFace(under, axis, direction, tangential_offset);
	UASSERT(result.valid);

	v3s16 expected = under;
	switch (axis) {
	case 0: expected.X += direction; break;
	case 1: expected.Y += direction; break;
	default: expected.Z += direction; break;
	}
	UASSERTEQ(v3s16, result.above, expected);
	UTEST(result.gap <= node_placement::MAX_SURFACE_GAP,
		"gap %.6f exceeds tolerance for axis %d direction %d",
		result.gap, axis, direction);
}

} // namespace

void TestNodePlacement::testFaces()
{
	const v3s16 centers[] = {
		v3s16(0, 0, 0),
		v3s16(17, -11, 29),
		v3s16(-13, -7, 5),
	};

	for (const auto &center : centers) {
		for (int axis = 0; axis < 3; axis++) {
			for (int direction = -1; direction <= 1; direction += 2) {
				for (f64 offset : {-0.49 * BS, 0.0, 0.49 * BS})
					expectFace(center, axis, direction, offset);
			}
		}
	}
}

void TestNodePlacement::testBoundaryAndLargeCoordinates()
{
	const v3s16 centers[] = {
		v3s16(-30000, -20000, -30000),
		v3s16(30000, -20000, 20000),
		v3s16(-13, 13, -7),
	};

	for (const auto &center : centers) {
		for (int axis = 0; axis < 3; axis++) {
			for (int direction = -1; direction <= 1; direction += 2)
				expectFace(center, axis, direction, 0.49 * BS);
		}
	}
}

void TestNodePlacement::testDegenerateNormal()
{
	auto result = node_placement::resolve({v3d(0, 0, 0), v3d()}, BS);
	UASSERT(!result.valid);

	result = node_placement::resolve({v3d(0, 0, 0), v3d(0, 0, 0)}, 0);
	UASSERT(!result.valid);

	result = node_placement::resolve(
		{v3d(std::numeric_limits<f64>::quiet_NaN(), 0, 0), v3d(0, 1, 0)}, BS);
	UASSERT(!result.valid);
}

void TestNodePlacement::testRepeatedPlacements()
{
	const v3d point(12.5 * BS, 7.5 * BS, -3.5 * BS);
	const v3d normal(0, 1, 0);
	const auto first = node_placement::resolve({point, normal}, BS);
	UASSERT(first.valid);

	for (u32 i = 0; i < 10000; i++) {
		const auto current = node_placement::resolve({point, normal}, BS);
		UASSERT(current.valid);
		UASSERTEQ(v3s16, current.under, first.under);
		UASSERTEQ(v3s16, current.above, first.above);
		UTEST(std::abs(current.gap - first.gap) <= 1e-12,
			"placement drift at iteration %u: %.12f != %.12f",
			i, current.gap, first.gap);
	}
}

namespace {

class PlacementTestEnvironment : public Environment {
public:
	PlacementTestEnvironment(IGameDef *gamedef)
		: Environment(gamedef), map(gamedef, {-1, -1, -1}, {1, 1, 1})
	{
		map.fill({-1, -1, -1}, {1, 1, 1}, MapNode(CONTENT_AIR));
	}

	void step(f32 dtime) override {}

	Map &getMap() override { return map; }

	void getSelectedActiveObjects(const core::line3d<f32> &shootline_on_map,
			std::vector<PointedThing> &objects,
			const std::optional<Pointabilities> &pointabilities) override {}

	DummyMap map;
};

content_t registerSlopeNode(DummyGameDef &gamedef)
{
	ItemDefinition itemdef;
	itemdef.type = ITEM_NODE;
	itemdef.name = "test:slope_step";
	gamedef.getWritableItemDefManager()->registerItem(itemdef);

	ContentFeatures features;
	features.name = itemdef.name;
	features.drawtype = NDT_NORMAL;
	features.pointable = PointabilityType::POINTABLE;
	features.selection_box.type = NODEBOX_FIXED;
	features.selection_box.fixed = {
		// Upper half of the node: a stepped slope whose top face is
		// coincident with the node boundary.
		aabb3f(-0.5f * BS, 0.0f, -0.5f * BS,
			0.5f * BS, 0.5f * BS, 0.5f * BS),
	};

	NodeDefManager *nodedef = gamedef.getWritableNodeDefManager();
	const content_t id = nodedef->set(itemdef.name, std::move(features));
	nodedef->resolveCrossrefs();
	return id;
}

void expectRaycastPlacement(const core::line3d<f32> &shootline,
		const v3s16 &expected_above)
{
	DummyGameDef gamedef;
	const content_t node_id = registerSlopeNode(gamedef);
	PlacementTestEnvironment env(&gamedef);
	env.map.setNode(v3s16(0, 0, 0), MapNode(node_id));
	UASSERTEQ(content_t, env.map.getNode(v3s16(0, 0, 0)).getContent(), node_id);

	std::vector<aabb3f> boxes;
	MapNode(node_id).getSelectionBoxes(gamedef.getNodeDefManager(), &boxes, 0);
	UASSERTEQ(size_t, boxes.size(), 1);
	v3f intersection_point;
	v3f intersection_normal;
	const bool collides = boxLineCollision(boxes[0],
		shootline.start - intToFloat(v3s16(0, 0, 0), BS),
		shootline.getVector(), &intersection_point, &intersection_normal);
	UTEST(collides, "no box hit: start=(%.3f,%.3f,%.3f) end=(%.3f,%.3f,%.3f) "
		"box=(%.3f,%.3f,%.3f)-(%.3f,%.3f,%.3f)",
		shootline.start.X, shootline.start.Y, shootline.start.Z,
		shootline.end.X, shootline.end.Y, shootline.end.Z,
		boxes[0].MinEdge.X, boxes[0].MinEdge.Y, boxes[0].MinEdge.Z,
		boxes[0].MaxEdge.X, boxes[0].MaxEdge.Y, boxes[0].MaxEdge.Z);

	RaycastState state(shootline, false, false, std::nullopt);
	PointedThing pointed;
	env.continueRaycast(&state, &pointed);

	UASSERTEQ(int, pointed.type, POINTEDTHING_NODE);
	UASSERTEQ(v3s16, pointed.node_abovesurface, expected_above);
	UASSERTEQ(v3s16, pointed.node_real_undersurface, v3s16(0, 0, 0));

	const auto placement = node_placement::resolve({
		v3d(pointed.intersection_point.X, pointed.intersection_point.Y,
			pointed.intersection_point.Z),
		v3d(pointed.intersection_normal.X, pointed.intersection_normal.Y,
			pointed.intersection_normal.Z),
	}, BS);
	UASSERT(placement.valid);
	UTEST(placement.gap <= node_placement::MAX_SURFACE_GAP,
		"raycast placement gap %.6f exceeds tolerance", placement.gap);
}

} // namespace

void TestNodePlacement::testRaycastPlacement()
{
	const v3f target(0.2f * BS, 0.45f * BS, 0.1f * BS);
	const v3f starts[] = {
		v3f(0.2f * BS, 4.5f * BS, 0.1f * BS),
		v3f(1.5f * BS, 3.5f * BS, 1.2f * BS),
		v3f(-1.2f * BS, 3.0f * BS, 0.8f * BS),
	};

	for (const auto &start : starts)
		expectRaycastPlacement(core::line3d<f32>(start, target),
			v3s16(0, 1, 0));
}

void TestNodePlacement::testInsideRaycastFallback()
{
	DummyGameDef gamedef;
	const content_t node_id = registerSlopeNode(gamedef);
	PlacementTestEnvironment env(&gamedef);
	env.map.setNode(v3s16(0, 0, 0), MapNode(node_id));

	RaycastState state(core::line3d<f32>(
		v3f(0.1f * BS, 0.25f * BS, 0.0f),
		v3f(1.0f * BS, 0.25f * BS, 0.0f)), false, false, std::nullopt);
	PointedThing pointed;
	env.continueRaycast(&state, &pointed);

	UASSERTEQ(int, pointed.type, POINTEDTHING_NODE);
	UASSERTEQ(v3s16, pointed.node_real_undersurface, v3s16(0, 0, 0));
	UASSERTEQ(v3s16, pointed.node_abovesurface, v3s16(0, 0, 0));
}
