package footprint

import "../../src/actod"
import "core:testing"

ARENA_USAGE_TEST_ACTORS :: 8

@(test)
test_arena_usage_counts_every_live_actor :: proc(t: ^testing.T) {
	actod.node_init(
		name = "footprint-arena-usage",
		opts = actod.make_node_config(enable_observer = false),
	)
	defer actod.shutdown_node()

	if !actod.NODE.actor_slab.enabled do return

	pids := make([dynamic]actod.PID, 0, ARENA_USAGE_TEST_ACTORS)
	defer delete(pids)
	spawn_cohort(ARENA_USAGE_TEST_ACTORS, &pids)
	testing.expect_value(t, len(pids), ARENA_USAGE_TEST_ACTORS)

	total, sampled := arena_usage(pids[:])
	testing.expect_value(t, sampled, ARENA_USAGE_TEST_ACTORS)
	testing.expectf(
		t,
		total > 0,
		"%d live actors read as using no arena bytes",
		sampled,
	)
}
