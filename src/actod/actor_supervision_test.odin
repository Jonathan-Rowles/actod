package actod

import "../../test_harness/ti"
import "base:runtime"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Reap_On_Stop :: struct {
	backing:     runtime.Allocator,
	sibling_pid: PID,
	reaped:      bool,
}

@(private = "file")
reap_on_stop_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	reaper := cast(^Reap_On_Stop)allocator_data
	if !reaper.reaped && mode != .Free && mode != .Free_All {
		remove(&NODE.actor_registry, reaper.sibling_pid)
		reaper.reaped = true
	}
	return reaper.backing.procedure(
		reaper.backing.data,
		mode,
		size,
		alignment,
		old_memory,
		old_size,
		loc,
	)
}

@(private = "file")
Supervisor_Data :: struct {
	pruned_pid:      PID,
	pruned_name_len: int,
	pruned_name_buf: [STOP_SIGNAL_NAME_CAP]u8,
}

@(private = "file")
record_pruned_sibling :: proc(
	data: ^Supervisor_Data,
	child_pid: PID,
	child_name: string,
	reason: Termination_Reason,
	will_restart: bool,
) {
	data.pruned_pid = child_pid
	data.pruned_name_len = copy(data.pruned_name_buf[:], child_name)
}

@(private = "file")
ignore_message :: proc(data: ^Supervisor_Data, from: PID, content: any) {
}

@(private = "file")
g_sibling_spawn_calls: int

@(private = "file")
count_sibling_spawn :: proc(name: string, parent_pid: PID) -> (PID, bool) {
	g_sibling_spawn_calls += 1
	return 0, false
}

@(private = "file")
refuse_dying_respawn :: proc(name: string, parent_pid: PID) -> (PID, bool) {
	return 0, false
}

@(private = "file")
removed_sibling_reaped_as_it_is_stopped :: proc(
	t: ^testing.T,
	sibling_policy: Restart_Policy,
	sibling_spawn: SPAWN,
) {
	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"sibling supervisor",
		Supervisor_Data{},
		Actor_Behaviour(Supervisor_Data) {
			handle_message = ignore_message,
			on_child_terminated = record_pruned_sibling,
		},
	)
	if !opened do return
	h.actor.opts.supervision_strategy = .ONE_FOR_ALL
	h.actor.opts.max_restarts = 3
	h.actor.opts.restart_window = time.Hour

	sibling := new(Actor)
	defer free(sibling)
	sibling.name = "direct-sibling"
	sibling.published_name = &sibling.name
	sibling.opts.restart_policy = sibling_policy
	sibling_pid, added := add(
		&NODE.actor_registry,
		rawptr(sibling),
		sibling.name,
	)
	if !testing.expect(t, added, "the sibling should register") do return
	sibling.pid = sibling_pid

	dying_pid := pack_pid(Handle{idx = 41, gen = 1})
	append(
		&h.actor.children,
		Supervised_Child {
			pid = dying_pid,
			restart = {spawn_func = refuse_dying_respawn},
		},
		Supervised_Child {
			pid = sibling_pid,
			restart = {spawn_func = sibling_spawn},
		},
	)
	g_sibling_spawn_calls = 0

	reaper := Reap_On_Stop {
		backing     = context.allocator,
		sibling_pid = sibling_pid,
	}
	h.terminates = make(
		[dynamic]ti.Captured_Terminate,
		runtime.Allocator {
			procedure = reap_on_stop_allocator_proc,
			data = &reaper,
		},
	)

	testing.expect_value(
		t,
		runtime_actor_queue(
			&h,
			Actor_Stopped {
				child_pid = dying_pid,
				reason = .ABNORMAL,
				restart_policy = .PERMANENT,
				child_name = "dying-child",
				child_index = -1,
			},
			from = dying_pid,
		),
		Send_Error.OK,
	)
	runtime_actor_run(&h)

	data := runtime_actor_data(&h, Supervisor_Data)
	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect(
		t,
		reaper.reaped,
		"stopping the sibling must reap it from the registry",
	)
	if testing.expect_value(t, h.snapshot.terminates, 1) {
		testing.expect_value(t, PID(h.terminates[0].pid), sibling_pid)
	}
	testing.expect_value(t, data.pruned_pid, sibling_pid)
	testing.expect_value(
		t,
		string(data.pruned_name_buf[:data.pruned_name_len]),
		"direct-sibling",
	)
	testing.expect_value(t, g_sibling_spawn_calls, 0)
	if testing.expect_value(t, len(h.snapshot.children), 1) do testing.expect_value(t, h.snapshot.children[0], dying_pid)
}

@(test)
unrestartable_sibling_reaped_as_it_is_stopped_keeps_its_name_test :: proc(
	t: ^testing.T,
) {
	removed_sibling_reaped_as_it_is_stopped(t, .PERMANENT, nil)
}

@(test)
temporary_sibling_reaped_as_it_is_stopped_is_not_restarted_test :: proc(
	t: ^testing.T,
) {
	removed_sibling_reaped_as_it_is_stopped(t, .TEMPORARY, count_sibling_spawn)
}

@(private = "file")
Supervision_Event_Kind :: enum {
	Reaped,
	Terminated,
	Spawned,
	Restarted,
	Started,
}

@(private = "file")
Supervision_Event :: struct {
	kind:         Supervision_Event_Kind,
	pid:          PID,
	new_pid:      PID,
	count:        int,
	reason:       Termination_Reason,
	will_restart: bool,
}

@(private = "file")
MAX_SUPERVISION_EVENTS :: 32

@(private = "file")
g_events: [MAX_SUPERVISION_EVENTS]Supervision_Event

@(private = "file")
g_event_count: int

@(private = "file")
record_event :: proc "contextless" (event: Supervision_Event) {
	if g_event_count < MAX_SUPERVISION_EVENTS do g_events[g_event_count] = event
	g_event_count += 1
}

@(private = "file")
reap_at_fake_node :: proc "contextless" (data: rawptr) {
	context = runtime.default_context()
	f := cast(^Group_Fixture)data
	for child := take_stop_signals(f.node);
	    child != nil;
	    child = cast(^Actor)child.stop_signal.next {
		reaped := child.stop_signal.pid
		if reaped == f.h.pid {
			if f.record_own_reap do record_event({kind = .Reaped, pid = reaped})
			continue
		}
		record_event({kind = .Reaped, pid = reaped})
		remove(&NODE.actor_registry, reaped)
		if f.after_reap != nil do f.after_reap(f, child.stop_signal.pid)
	}
}

@(private = "file")
record_terminated :: proc(
	data: ^Supervisor_Data,
	child_pid: PID,
	child_name: string,
	reason: Termination_Reason,
	will_restart: bool,
) {
	record_event(
		{
			kind = .Terminated,
			pid = child_pid,
			reason = reason,
			will_restart = will_restart,
		},
	)
}

@(private = "file")
record_restarted :: proc(
	data: ^Supervisor_Data,
	old_pid: PID,
	new_pid: PID,
	restart_count: int,
) {
	record_event(
		{
			kind = .Restarted,
			pid = old_pid,
			new_pid = new_pid,
			count = restart_count,
		},
	)
}

@(private = "file")
record_started :: proc(data: ^Supervisor_Data, child_pid: PID) {
	record_event({kind = .Started, pid = child_pid})
}

@(private = "file")
MAX_GROUP_CHILDREN :: 6

@(private = "file")
g_spawn_calls: [MAX_GROUP_CHILDREN]int

@(private = "file")
spawned_pid :: proc(child: int) -> PID {
	g_spawn_calls[child] += 1
	pid := pack_pid(
		Handle{idx = u32(100 + 10 * child + g_spawn_calls[child]), gen = 1},
	)
	record_event({kind = .Spawned, pid = pid})
	return pid
}

@(private = "file")
respawn_first :: proc(name: string, parent_pid: PID) -> (PID, bool) {
	return spawned_pid(0), true
}

@(private = "file")
respawn_second :: proc(name: string, parent_pid: PID) -> (PID, bool) {
	return spawned_pid(1), true
}

@(private = "file")
respawn_third :: proc(name: string, parent_pid: PID) -> (PID, bool) {
	return spawned_pid(2), true
}

@(private = "file")
refuse_respawn :: proc(name: string, parent_pid: PID) -> (PID, bool) {
	return 0, false
}

@(private = "file")
respawned :: proc(child: int, nth: int) -> PID {
	return pack_pid(Handle{idx = u32(100 + 10 * child + nth), gen = 1})
}

@(private = "file")
Group_Fixture :: struct {
	h:               Runtime_Actor,
	node:            ^Actor,
	supervisor:      ^Actor,
	children:        [MAX_GROUP_CHILDREN]^Actor,
	pids:            [MAX_GROUP_CHILDREN]PID,
	after_reap:      proc(f: ^Group_Fixture, reaped: PID),
	record_own_reap: bool,
}

@(private = "file")
new_group_fixture :: proc(
	t: ^testing.T,
	strategy: Supervision_Strategy,
	child_count: int,
	on_restarted := record_restarted,
) -> ^Group_Fixture {
	f := new(Group_Fixture)
	opened := runtime_actor_open(
		t,
		&f.h,
		"group supervisor",
		Supervisor_Data{},
		Actor_Behaviour(Supervisor_Data) {
			handle_message = ignore_message,
			on_child_terminated = record_terminated,
			on_child_restarted = on_restarted,
			on_child_started = record_started,
		},
	)
	if !opened {
		free(f)
		return nil
	}

	f.node = new(Actor)
	f.node.data = f
	f.node.behaviour.on_wake = reap_at_fake_node
	node_pid, _ := add(&NODE.actor_registry, rawptr(f.node), "fake-node")
	f.node.pid = node_pid
	NODE.pid = node_pid

	f.supervisor = f.h.actor
	f.supervisor.opts.supervision_strategy = strategy
	f.supervisor.opts.max_restarts = 3
	f.supervisor.opts.restart_window = time.Hour

	respawns := [MAX_GROUP_CHILDREN]SPAWN {
		respawn_first,
		respawn_second,
		respawn_third,
		refuse_respawn,
		refuse_respawn,
		refuse_respawn,
	}
	names := [MAX_GROUP_CHILDREN]string {
		"first-child",
		"second-child",
		"third-child",
		"fourth-child",
		"fifth-child",
		"sixth-child",
	}
	for i in 0 ..< child_count {
		child := new(Actor)
		child.name = names[i]
		child.published_name = &child.name
		child.state = .RUNNING
		child.opts.restart_policy = .PERMANENT
		child.parent = f.supervisor.pid
		pid, _ := add(&NODE.actor_registry, rawptr(child), child.name)
		child.pid = pid
		child.stop_signal.pid = pid
		child.stop_signal.reason = .ABNORMAL
		f.children[i] = child
		f.pids[i] = pid
		append(
			&f.supervisor.children,
			Supervised_Child{pid = pid, restart = {spawn_func = respawns[i]}},
		)
	}

	g_event_count = 0
	g_spawn_calls = {}
	return f
}

@(private = "file")
destroy_group_fixture :: proc(t: ^testing.T, f: ^Group_Fixture) {
	NODE.pid = 0
	runtime_actor_close(t, &f.h)
	for child in f.children do if child != nil do free(child)
	free(f.node)
	free(f)
}

@(private = "file")
die :: proc(f: ^Group_Fixture, child: int) {
	sync.atomic_store(&f.children[child].state, .THREAD_STOPPED)
	push_stop_signal(f.supervisor, f.children[child])
}

@(private = "file")
expect_events :: proc(t: ^testing.T, expected: []Supervision_Event) {
	got := g_events[:min(g_event_count, MAX_SUPERVISION_EVENTS)]
	same := g_event_count == len(expected)
	if same do for event, i in expected do if got[i] != event do same = false
	testing.expectf(
		t,
		same,
		"supervision events\n got %v\nwant %v",
		got,
		expected,
	)
}

@(private = "file")
expect_table :: proc(t: ^testing.T, f: ^Group_Fixture, expected: []PID) {
	got := make([]PID, len(f.h.snapshot.children))
	defer delete(got)
	for child, i in f.h.snapshot.children do got[i] = child
	testing.expectf(
		t,
		slice.equal(got, expected),
		"children table %v, want %v",
		got,
		expected,
	)
}

@(private = "file")
expect_killed :: proc(t: ^testing.T, f: ^Group_Fixture, expected: []PID) {
	captured := f.h.terminates[:f.h.snapshot.terminates]
	got := make([]PID, len(captured))
	defer delete(got)
	for capture, i in captured {
		got[i] = PID(capture.pid)
		testing.expect_value(
			t,
			Termination_Reason(capture.reason),
			Termination_Reason.KILLED,
		)
	}
	testing.expectf(
		t,
		slice.equal(got, expected),
		"killed %v, want %v",
		got,
		expected,
	)
}

@(test)
one_for_all_hands_a_dead_sibling_in_the_same_batch_to_the_node_before_waiting_test :: proc(
	t: ^testing.T,
) {
	f := new_group_fixture(t, .ONE_FOR_ALL, 2)
	if f == nil do return
	defer destroy_group_fixture(t, f)
	a, b := f.pids[0], f.pids[1]

	die(f, 0)
	die(f, 1)
	runtime_actor_run(&f.h)

	testing.expect_value(t, f.h.ending, Runtime_Ending.Idle)

	expect_events(
		t,
		{
			{kind = .Reaped, pid = a},
			{
				kind = .Terminated,
				pid = a,
				reason = .ABNORMAL,
				will_restart = true,
			},
			{kind = .Reaped, pid = b},
			{kind = .Spawned, pid = respawned(0, 1)},
			{kind = .Restarted, pid = a, new_pid = respawned(0, 1), count = 1},
			{kind = .Started, pid = respawned(0, 1)},
			{kind = .Spawned, pid = respawned(1, 1)},
			{kind = .Restarted, pid = b, new_pid = respawned(1, 1), count = 0},
			{kind = .Started, pid = respawned(1, 1)},
		},
	)
	expect_table(t, f, {respawned(0, 1), respawned(1, 1)})
	expect_killed(t, f, {b})
}

@(private = "file")
Die_On_Kill :: struct {
	backing: runtime.Allocator,
	fixture: ^Group_Fixture,
	deaths:  []int,
	fired:   bool,
}

@(private = "file")
die_on_kill_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	hook := cast(^Die_On_Kill)allocator_data
	if !hook.fired && mode != .Free && mode != .Free_All {
		hook.fired = true
		for child in hook.deaths do die(hook.fixture, child)
	}
	return hook.backing.procedure(
		hook.backing.data,
		mode,
		size,
		alignment,
		old_memory,
		old_size,
		loc,
	)
}

@(test)
sibling_dying_during_the_group_wait_is_handed_to_the_node_and_the_rest_handled_in_order_test :: proc(
	t: ^testing.T,
) {
	f := new_group_fixture(t, .REST_FOR_ONE, 3)
	if f == nil do return
	defer destroy_group_fixture(t, f)
	x, a, b := f.pids[0], f.pids[1], f.pids[2]

	hook := Die_On_Kill {
		backing = context.allocator,
		fixture = f,
		deaths  = {0, 2},
	}
	f.h.terminates = make(
		[dynamic]ti.Captured_Terminate,
		runtime.Allocator {
			procedure = die_on_kill_allocator_proc,
			data = &hook,
		},
	)

	die(f, 1)
	runtime_actor_run(&f.h)

	testing.expect_value(t, f.h.ending, Runtime_Ending.Idle)

	testing.expect(
		t,
		hook.fired,
		"the sibling must be stopped by the group restart",
	)
	expect_events(
		t,
		{
			{kind = .Reaped, pid = a},
			{
				kind = .Terminated,
				pid = a,
				reason = .ABNORMAL,
				will_restart = true,
			},
			{kind = .Reaped, pid = b},
			{kind = .Spawned, pid = respawned(1, 1)},
			{kind = .Restarted, pid = a, new_pid = respawned(1, 1), count = 1},
			{kind = .Started, pid = respawned(1, 1)},
			{kind = .Spawned, pid = respawned(2, 1)},
			{kind = .Restarted, pid = b, new_pid = respawned(2, 1), count = 0},
			{kind = .Started, pid = respawned(2, 1)},
			{kind = .Reaped, pid = x},
			{
				kind = .Terminated,
				pid = x,
				reason = .ABNORMAL,
				will_restart = true,
			},
			{kind = .Spawned, pid = respawned(0, 1)},
			{kind = .Restarted, pid = x, new_pid = respawned(0, 1), count = 1},
			{kind = .Started, pid = respawned(0, 1)},
			{kind = .Spawned, pid = respawned(1, 2)},
			{
				kind = .Restarted,
				pid = respawned(1, 1),
				new_pid = respawned(1, 2),
				count = 1,
			},
			{kind = .Started, pid = respawned(1, 2)},
			{kind = .Spawned, pid = respawned(2, 2)},
			{
				kind = .Restarted,
				pid = respawned(2, 1),
				new_pid = respawned(2, 2),
				count = 0,
			},
			{kind = .Started, pid = respawned(2, 2)},
		},
	)
	expect_table(t, f, {respawned(0, 1), respawned(1, 2), respawned(2, 2)})
	expect_killed(t, f, {b, respawned(1, 1), respawned(2, 1)})
}

@(test)
rest_for_one_hands_over_only_the_dead_siblings_in_its_range_test :: proc(
	t: ^testing.T,
) {
	f := new_group_fixture(t, .REST_FOR_ONE, 3)
	if f == nil do return
	defer destroy_group_fixture(t, f)
	x, a, b := f.pids[0], f.pids[1], f.pids[2]

	die(f, 1)
	die(f, 0)
	die(f, 2)
	runtime_actor_run(&f.h)

	testing.expect_value(t, f.h.ending, Runtime_Ending.Idle)

	expect_events(
		t,
		{
			{kind = .Reaped, pid = a},
			{
				kind = .Terminated,
				pid = a,
				reason = .ABNORMAL,
				will_restart = true,
			},
			{kind = .Reaped, pid = b},
			{kind = .Spawned, pid = respawned(1, 1)},
			{kind = .Restarted, pid = a, new_pid = respawned(1, 1), count = 1},
			{kind = .Started, pid = respawned(1, 1)},
			{kind = .Spawned, pid = respawned(2, 1)},
			{kind = .Restarted, pid = b, new_pid = respawned(2, 1), count = 0},
			{kind = .Started, pid = respawned(2, 1)},
			{kind = .Reaped, pid = x},
			{
				kind = .Terminated,
				pid = x,
				reason = .ABNORMAL,
				will_restart = true,
			},
			{kind = .Spawned, pid = respawned(0, 1)},
			{kind = .Restarted, pid = x, new_pid = respawned(0, 1), count = 1},
			{kind = .Started, pid = respawned(0, 1)},
			{kind = .Spawned, pid = respawned(1, 2)},
			{
				kind = .Restarted,
				pid = respawned(1, 1),
				new_pid = respawned(1, 2),
				count = 1,
			},
			{kind = .Started, pid = respawned(1, 2)},
			{kind = .Spawned, pid = respawned(2, 2)},
			{
				kind = .Restarted,
				pid = respawned(2, 1),
				new_pid = respawned(2, 2),
				count = 0,
			},
			{kind = .Started, pid = respawned(2, 2)},
		},
	)
	expect_table(t, f, {respawned(0, 1), respawned(1, 2), respawned(2, 2)})
	expect_killed(t, f, {b, respawned(1, 1), respawned(2, 1)})
}

@(test)
stopping_parent_hands_a_dead_child_on_its_chain_to_the_node_before_waiting_test :: proc(
	t: ^testing.T,
) {
	f := new_group_fixture(t, .ONE_FOR_ONE, 1)
	if f == nil do return
	defer destroy_group_fixture(t, f)
	child := f.pids[0]

	clock_before := f.h.clock.virtual_tick_ns

	die(f, 0)
	testing.expect_value(
		t,
		runtime_actor_queue(&f.h, Terminate{reason = .NORMAL}),
		Send_Error.OK,
	)
	runtime_actor_run(&f.h)

	testing.expect_value(t, f.h.ending, Runtime_Ending.Without_Idle)
	testing.expect_value(t, f.h.clock.virtual_tick_ns, clock_before)
	expect_events(t, {{kind = .Reaped, pid = child}})
	if testing.expect_value(t, len(f.h.terminates), 1) {
		testing.expect_value(t, PID(f.h.terminates[0].pid), child)
		testing.expect_value(
			t,
			Termination_Reason(f.h.terminates[0].reason),
			Termination_Reason.SHUTDOWN,
		)
	}
	testing.expect(
		t,
		f.h.snapshot.stopped_head_empty,
		"every stop signal must be taken",
	)
}

@(private = "file")
panic_on_restart :: proc(
	data: ^Supervisor_Data,
	old_pid: PID,
	new_pid: PID,
	restart_count: int,
) {
	panic("the restart callback panics after the group wait")
}

@(test)
supervisor_panicking_after_a_group_wait_hands_every_put_aside_signal_to_the_node_test :: proc(
	t: ^testing.T,
) {
	f := new_group_fixture(t, .REST_FOR_ONE, 4, panic_on_restart)
	if f == nil do return
	defer destroy_group_fixture(t, f)
	f.record_own_reap = true
	x, a, b, outside_table := f.pids[0], f.pids[1], f.pids[2], f.pids[3]
	pop(&f.supervisor.children)

	hook := Die_On_Kill {
		backing = context.allocator,
		fixture = f,
		deaths  = {0, 3, 2},
	}
	f.h.terminates = make(
		[dynamic]ti.Captured_Terminate,
		runtime.Allocator {
			procedure = die_on_kill_allocator_proc,
			data = &hook,
		},
	)
	clock_before := f.h.clock.virtual_tick_ns

	die(f, 1)
	runtime_actor_run(&f.h)
	testing.expect_value(t, f.supervisor.actor_ctx.handlers_running, 0)
	testing.expect_value(t, handlers_running_on_this_thread, 0)

	testing.expect_value(t, f.h.ending, Runtime_Ending.Without_Idle)
	testing.expect_value(t, f.h.snapshot.reason, Termination_Reason.ABNORMAL)
	expect_events(
		t,
		{
			{kind = .Reaped, pid = a},
			{
				kind = .Terminated,
				pid = a,
				reason = .ABNORMAL,
				will_restart = true,
			},
			{kind = .Reaped, pid = b},
			{kind = .Spawned, pid = respawned(1, 1)},
			{kind = .Reaped, pid = x},
			{kind = .Reaped, pid = outside_table},
			{kind = .Reaped, pid = f.supervisor.pid},
		},
	)
	testing.expect_value(t, f.h.clock.virtual_tick_ns, clock_before)
	testing.expect(
		t,
		f.h.snapshot.pending_stop_signals_empty,
		"no stop signal may stay put aside",
	)
	testing.expect(
		t,
		f.h.snapshot.stopped_head_empty,
		"every stop signal must be taken",
	)
}

@(private = "file")
kill_the_rest_after_the_first_round :: proc(f: ^Group_Fixture, reaped: PID) {
	if reaped != f.pids[3] do return
	die(f, 1)
	signal := new(Spawn_Signal, actor_system_allocator)
	signal.pid = f.pids[5]
	push_spawn_signal(f.supervisor, signal)
	die(f, 5)
	die(f, 4)
}

@(test)
signals_put_aside_across_poll_rounds_are_handled_in_arrival_order_test :: proc(
	t: ^testing.T,
) {
	f := new_group_fixture(t, .REST_FOR_ONE, 6)
	if f == nil do return
	defer destroy_group_fixture(t, f)
	early, late, a, first_waited, second_waited, spawned_in_wait :=
		f.pids[0], f.pids[1], f.pids[2], f.pids[3], f.pids[4], f.pids[5]
	pop(&f.supervisor.children)
	for i in 2 ..< 5 do f.supervisor.children[i].restart.spawn_func = refuse_respawn
	for i in ([]int{0, 1, 5}) do f.children[i].opts.restart_policy = .TEMPORARY
	f.after_reap = kill_the_rest_after_the_first_round

	hook := Die_On_Kill {
		backing = context.allocator,
		fixture = f,
		deaths  = {3},
	}
	f.h.terminates = make(
		[dynamic]ti.Captured_Terminate,
		runtime.Allocator {
			procedure = die_on_kill_allocator_proc,
			data = &hook,
		},
	)

	die(f, 2)
	die(f, 0)
	runtime_actor_run(&f.h)

	testing.expect_value(t, f.h.ending, Runtime_Ending.Idle)

	expect_events(
		t,
		{
			{kind = .Reaped, pid = a},
			{
				kind = .Terminated,
				pid = a,
				reason = .ABNORMAL,
				will_restart = true,
			},
			{kind = .Reaped, pid = first_waited},
			{kind = .Reaped, pid = second_waited},
			{kind = .Reaped, pid = early},
			{
				kind = .Terminated,
				pid = early,
				reason = .ABNORMAL,
				will_restart = false,
			},
			{kind = .Reaped, pid = late},
			{
				kind = .Terminated,
				pid = late,
				reason = .ABNORMAL,
				will_restart = false,
			},
			{kind = .Reaped, pid = spawned_in_wait},
			{
				kind = .Terminated,
				pid = spawned_in_wait,
				reason = .ABNORMAL,
				will_restart = false,
			},
		},
	)
	expect_table(t, f, {a, first_waited, second_waited})
	testing.expect(
		t,
		f.h.snapshot.pending_stop_signals_empty,
		"no stop signal may stay put aside",
	)
}

@(test)
remote_child_group_restart_handles_the_local_signals_it_put_aside_test :: proc(
	t: ^testing.T,
) {
	f := new_group_fixture(t, .REST_FOR_ONE, 3)
	if f == nil do return
	defer destroy_group_fixture(t, f)
	x, b := f.pids[0], f.pids[2]
	remote := pack_pid(Handle{idx = 95, gen = 1}, NODE.node_id + 1)
	f.supervisor.children[1].pid = remote
	f.children[0].opts.restart_policy = .TEMPORARY

	hook := Die_On_Kill {
		backing = context.allocator,
		fixture = f,
		deaths  = {0, 2},
	}
	f.h.terminates = make(
		[dynamic]ti.Captured_Terminate,
		runtime.Allocator {
			procedure = die_on_kill_allocator_proc,
			data = &hook,
		},
	)

	testing.expect_value(
		t,
		runtime_actor_queue(
			&f.h,
			Actor_Stopped {
				reason = .ABNORMAL,
				restart_policy = .PERMANENT,
				child_name = "remote-child",
				child_index = -1,
			},
			from = remote,
		),
		Send_Error.OK,
	)
	runtime_actor_run(&f.h)

	testing.expect_value(t, f.h.ending, Runtime_Ending.Idle)
	expect_events(
		t,
		{
			{
				kind = .Terminated,
				pid = remote,
				reason = .ABNORMAL,
				will_restart = true,
			},
			{kind = .Reaped, pid = b},
			{kind = .Spawned, pid = respawned(1, 1)},
			{
				kind = .Restarted,
				pid = remote,
				new_pid = respawned(1, 1),
				count = 1,
			},
			{kind = .Started, pid = respawned(1, 1)},
			{kind = .Spawned, pid = respawned(2, 1)},
			{kind = .Restarted, pid = b, new_pid = respawned(2, 1), count = 0},
			{kind = .Started, pid = respawned(2, 1)},
			{kind = .Reaped, pid = x},
			{
				kind = .Terminated,
				pid = x,
				reason = .ABNORMAL,
				will_restart = false,
			},
		},
	)
	expect_table(t, f, {respawned(1, 1), respawned(2, 1)})
	expect_killed(t, f, {b})
	testing.expect(
		t,
		f.h.snapshot.pending_stop_signals_empty,
		"no stop signal may stay put aside",
	)
}

@(private = "file")
panic_in_terminate :: proc(data: ^Supervisor_Data) {
	panic("the terminate handler panics")
}

@(test)
supervisor_whose_terminate_handler_panics_releases_its_child_names_test :: proc(
	t: ^testing.T,
) {
	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"named-child-supervisor",
		Supervisor_Data{},
		Actor_Behaviour(Supervisor_Data) {
			handle_message = ignore_message,
			terminate = panic_in_terminate,
		},
	)
	if !opened do return

	add_child := Add_Child {
		existing_pid         = pack_pid(
			Handle{idx = 95, gen = 1},
			NODE.node_id + 1,
		),
		spawn_func_name_hash = 1,
		name                 = "remote-child",
	}
	testing.expect_value(t, runtime_actor_queue(&h, add_child), Send_Error.OK)
	runtime_actor_run(&h)

	testing.expect_value(
		t,
		h.actor.termination_reason,
		Termination_Reason.ABNORMAL,
	)
	if !testing.expect_value(t, len(h.actor.children), 1) do return
	testing.expect_value(t, h.actor.children[0].restart.name, "")
}

@(test)
adoption_into_a_parent_that_stopped_first_keeps_the_old_parent_test :: proc(
	t: ^testing.T,
) {
	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"orphan",
		Supervisor_Data{},
		Actor_Behaviour(Supervisor_Data){handle_message = ignore_message},
	)
	if !opened do return

	adopter := new(Actor)
	defer free(adopter)
	adopter.name = "stopped-adopter"
	adopter.published_name = &adopter.name
	adopter.state = .RUNNING
	adopter_pid, adopter_added := add(
		&NODE.actor_registry,
		rawptr(adopter),
		adopter.name,
	)
	if !testing.expect(t, adopter_added, "the adopter should register") do return

	testing.expect_value(
		t,
		runtime_actor_queue(&h, Set_Parent{new_parent = adopter_pid}),
		Send_Error.OK,
	)
	remove(&NODE.actor_registry, adopter_pid)
	runtime_actor_run(&h)

	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect_value(t, h.actor.parent, PID(0))
}
