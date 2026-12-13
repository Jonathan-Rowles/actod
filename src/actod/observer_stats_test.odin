package actod

import "base:runtime"
import "core:sync"
import "core:testing"
_ :: runtime
_ :: sync
_ :: testing

when ODIN_TEST {
	@(private)
	One_Thread_Counted_Allocator :: struct {
		backing:          runtime.Allocator,
		thread_id:        int,
		live_allocations: int,
	}

	@(private)
	stats_test_counter: One_Thread_Counted_Allocator

	@(private)
	one_thread_counted_allocator :: proc(
		counter: ^One_Thread_Counted_Allocator,
	) -> runtime.Allocator {
		return runtime.Allocator {
			procedure = one_thread_counted_allocator_proc,
			data = counter,
		}
	}

	@(private)
	one_thread_counted_allocator_proc :: proc(
		allocator_data: rawptr,
		mode: runtime.Allocator_Mode,
		size, alignment: int,
		old_memory: rawptr,
		old_size: int,
		location := #caller_location,
	) -> (
		[]byte,
		runtime.Allocator_Error,
	) {
		counter := (^One_Thread_Counted_Allocator)(allocator_data)
		result, err := counter.backing.procedure(
			counter.backing.data,
			mode,
			size,
			alignment,
			old_memory,
			old_size,
			location,
		)
		if err != .None || sync.current_thread_id() != counter.thread_id do return result, err
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			if result != nil do counter.live_allocations += 1
		case .Free:
			if old_memory != nil do counter.live_allocations -= 1
		case .Resize, .Resize_Non_Zeroed:
			if old_memory == nil && result != nil do counter.live_allocations += 1
			if old_memory != nil && size == 0 do counter.live_allocations -= 1
		}
		return result, err
	}

	@(private)
	Stats_Reporter :: struct {}

	@(private)
	ignore_stats_reporter_message :: proc(
		data: ^Stats_Reporter,
		from: PID,
		content: any,
	) {
	}

	@(private)
	record_some_traffic :: proc(data: ^Stats_Reporter) {
		stats := &current_actor_context.stats
		record_traffic(&stats.received, PID(11))
		record_traffic(&stats.received, PID(12))
		record_traffic(&stats.received, PID(11))
		record_traffic(&stats.sent, PID(13))
		record_traffic(&stats.sent, PID(14))
	}

	@(test)
	stats_maps_are_freed_when_the_observer_cannot_take_the_response_test :: proc(
		t: ^testing.T,
	) {
		h: Runtime_Actor
		defer runtime_actor_close(t, &h)
		opened := runtime_actor_open(
			t,
			&h,
			"stats reporter",
			Stats_Reporter{},
			Actor_Behaviour(Stats_Reporter) {
				handle_message = ignore_stats_reporter_message,
				init = record_some_traffic,
			},
		)
		if !opened do return

		observer := new(Actor)
		defer free(observer)
		observer.state = .STOPPING
		observer_pid, added := add(
			&NODE.actor_registry,
			rawptr(observer),
			"stopping_observer",
		)
		if !testing.expect(t, added, "the observer should register") do return
		defer remove(&NODE.actor_registry, observer_pid)
		testing.expect_value(
			t,
			runtime_actor_queue(&h, Get_Stats{requester = observer_pid}),
			Send_Error.OK,
		)

		saved_system_allocator := actor_system_allocator
		stats_test_counter = One_Thread_Counted_Allocator {
			backing   = runtime.heap_allocator(),
			thread_id = sync.current_thread_id(),
		}
		actor_system_allocator = one_thread_counted_allocator(
			&stats_test_counter,
		)
		runtime_actor_run(&h)
		actor_system_allocator = saved_system_allocator

		testing.expect_value(t, h.ending, Runtime_Ending.Idle)
		testing.expect_value(
			t,
			len(h.actor.actor_ctx.stats.received.tally.counts),
			0,
		)
		testing.expectf(
			t,
			stats_test_counter.live_allocations == 0,
			"a stats response the observer refused left %d system heap allocations live",
			stats_test_counter.live_allocations,
		)
	}
}
