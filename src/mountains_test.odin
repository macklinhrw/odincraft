package main

import "core:testing"

@(test)
mountain_history :: proc(t: ^testing.T) {
	@(static) island: Formed
	island.island.seed = 3
	previous := bind(&island)
	defer bind(previous)
	testing.expect(t, region_init("cone"))
	defer delete(region.history)
	defer delete(region.vents)
	testing.expect_value(t, len(region.vents), 2)
	if len(region.vents) != 2 do return
	early, late := region.vents[0], region.vents[1]
	testing.expect(t, early.swells && !late.swells && late.phase > early.phase)
	// Moving the late eruption's budget must leave the earlier uplift unchanged.
	lift := uplift_at(late.at.x, late.at.y, -1)
	testing.expect(t, lift > 0)
	region.vents[1].build *= 2
	testing.expect_value(t, uplift_at(late.at.x, late.at.y, -1), lift)

	// A range follows its strike, with the back slope on its positive side.
	region.strike = {0.6, 0.8}
	u, v := along_range(3, 4)
	testing.expect(t, abs(u - 5) < 1e-9 && abs(v) < 1e-9)
	u, v = along_range(-4, 3)
	testing.expect(t, abs(u) < 1e-9 && abs(v - 5) < 1e-9)
}

@(test)
mountain_weathering :: proc(t: ^testing.T) {
	fresh := weathered_share(0, 0, 5000, 1)
	testing.expect_value(t, fresh, f32(0.5))
	testing.expect(t, weathered_share(0, 0, 5000, 2) > fresh)
	testing.expect(t, weathered_share(fresh, 0, 5000, 1) > fresh)
	testing.expect(t, weathered_share(fresh, 4, 5000, 1) < fresh)
	testing.expect_value(t, weathered_share(1, 0, 20000, 5), f32(1))
}
