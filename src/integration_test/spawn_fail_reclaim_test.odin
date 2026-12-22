package integration

import "../actod"
import "core:testing"
import "core:time"

UNMAPPABLE_CORO_STACK :: 1 << 50

test_a_registered_actor_whose_spawn_fails_is_retired_not_freed_while_a_reader_is_pinned :: proc(
	t: ^testing.T,
) {
	expect(
		t,
		poll_until(retire_list_empty, nil, 2 * time.Second),
		"the retire list never emptied before the test",
	)

	actod.reclaim_pin()
	_, spawned := actod.spawn(
		"unmappable_stack",
		Shutdown_Probe{},
		shutdown_probe_behaviour,
		actod.make_actor_config(coro_stack_size = UNMAPPABLE_CORO_STACK),
	)
	expect(t, !spawned, "a coroutine stack that cannot be mapped was spawned")
	expect_value(t, retired_actor_count(), 1)
	actod.reclaim_unpin()

	actod.reclaim_scan()
	expect(
		t,
		poll_until(retire_list_empty, nil, 2 * time.Second),
		"the failed actor was never freed after the reader unpinned",
	)
}
