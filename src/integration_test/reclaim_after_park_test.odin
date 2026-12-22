package integration

import "../actod"
import "core:sync"
import "core:testing"
import "core:time"

RECLAIM_AFTER_PARK_BUDGET :: 5 * time.Second

every_worker_parked :: proc(_: rawptr) -> bool {
	for &worker in actod.NODE.worker_pool.workers {
		if !sync.atomic_load(&worker.parked) do return false
		if sync.atomic_load(&worker.wake_sema.count) != 0 do return false
	}
	return true
}

expect_retired_actor_freed_after_unpin :: proc(t: ^testing.T) {
	expect(
		t,
		poll_until(retire_list_nonempty, nil, RECLAIM_AFTER_PARK_BUDGET),
		"the actor was never retired behind the pin",
	)
	expect(
		t,
		poll_until(every_worker_parked, nil, RECLAIM_AFTER_PARK_BUDGET),
		"the workers never parked behind the pin",
	)
	expect_value(t, retired_actor_count(), 1)

	actod.reclaim_unpin()

	expect(
		t,
		poll_until(retire_list_empty, nil, RECLAIM_AFTER_PARK_BUDGET),
		"an idle node never freed the actor a pin had held past its last scan",
	)
}

test_an_idle_node_frees_a_terminated_actor_once_its_last_pin_drops :: proc(
	t: ^testing.T,
) {
	pid, spawned := actod.spawn(
		"pinned-past-park",
		Shutdown_Probe{},
		shutdown_probe_behaviour,
	)
	if !expect(t, spawned, "spawn pinned-past-park") do return

	actod.reclaim_pin()
	expect(t, actod.terminate_actor(pid), "terminate pinned-past-park")
	expect_retired_actor_freed_after_unpin(t)
}

test_an_idle_node_frees_a_failed_spawn_once_its_last_pin_drops :: proc(
	t: ^testing.T,
) {
	expect(
		t,
		poll_until(every_worker_parked, nil, RECLAIM_AFTER_PARK_BUDGET),
		"the workers never parked before the spawn",
	)

	actod.reclaim_pin()
	_, spawned := actod.spawn(
		"unmappable-past-park",
		Shutdown_Probe{},
		shutdown_probe_behaviour,
		actod.make_actor_config(coro_stack_size = UNMAPPABLE_CORO_STACK),
	)
	expect(t, !spawned, "a coroutine stack that cannot be mapped was spawned")
	expect_retired_actor_freed_after_unpin(t)
}
