package integration

import "../actod"
import "base:intrinsics"
import "core:fmt"
import "core:sync"
import "core:testing"
import "core:time"

Crash_Test_Data :: struct {
	id:            int,
	crash_on_msg:  string,
	crash_reason:  actod.Termination_Reason,
	message_count: int,
	init_count:    int,
	should_panic:  bool,
}

Crash_Test_Behaviour :: actod.Actor_Behaviour(Crash_Test_Data) {
	init           = crash_test_init,
	handle_message = crash_test_handle_message,
	terminate      = crash_test_terminate,
}

crash_test_init :: proc(data: ^Crash_Test_Data) {
	data.init_count += 1
	sync.atomic_add(&global_test_state.actors_spawned, 1)

	if data.should_panic && data.init_count == 1 {
		actod.self_terminate(data.crash_reason)
	}
}

crash_test_handle_message :: proc(
	data: ^Crash_Test_Data,
	from: actod.PID,
	msg: any,
) {
	data.message_count += 1

	switch m in msg {
	case string:
		if m == data.crash_on_msg {
			actod.self_terminate(data.crash_reason)
		} else if m == "ping" {
			_ = actod.send_message(from, "pong")
		}

	case Integration_Test_Message:
		sync.atomic_add(&global_test_state.messages_received, 1)
		_ = actod.send_message(from, m)
		sync.atomic_add(&global_test_state.messages_sent, 1)
	}
}

crash_test_terminate :: proc(data: ^Crash_Test_Data) {
	sync.atomic_add(&global_test_state.actors_terminated, 1)
}

Supervisor_Test_Data :: struct {
	id:                 int,
	children_spawned:   int,
	restarts_seen:      int,
	child_pids:         [dynamic]actod.PID,
	last_stopped_child: actod.PID,
	last_stop_reason:   actod.Termination_Reason,
}

Supervisor_Test_Behaviour :: actod.Actor_Behaviour(Supervisor_Test_Data) {
	init                = supervisor_test_init,
	handle_message      = supervisor_test_handle_message,
	terminate           = supervisor_test_terminate,
	on_child_terminated = supervisor_test_on_child_terminated,
}

supervisor_test_on_child_terminated :: proc(
	data: ^Supervisor_Test_Data,
	child_pid: actod.PID,
	reason: actod.Termination_Reason,
	will_restart: bool,
) {
	sync.atomic_store(&g_last_stop_reason, i32(reason))
	sync.atomic_add(&g_stops_observed, 1)
}

supervisor_test_init :: proc(data: ^Supervisor_Test_Data) {
	sync.atomic_add(&global_test_state.actors_spawned, 1)
}

@(private = "file")
g_stops_observed: u64
@(private = "file")
g_last_stop_reason: i32

supervisor_test_handle_message :: proc(
	data: ^Supervisor_Test_Data,
	from: actod.PID,
	msg: any,
) {
	switch m in msg {
	case actod.Actor_Stopped:
		data.restarts_seen += 1
		data.last_stopped_child = m.child_pid
		data.last_stop_reason = m.reason

	case string:
		if m == "get_stats" {
			stats := fmt.tprintf("restarts=%d", data.restarts_seen)
			_ = actod.send_message(from, stats)
		}
	}
}

supervisor_test_terminate :: proc(data: ^Supervisor_Test_Data) {
	sync.atomic_add(&global_test_state.actors_terminated, 1)
}

Registry_Probe :: struct {
	pid: actod.PID,
}

Child_Count_Probe :: struct {
	parent:   actod.PID,
	expected: int,
}

Child_Change_Probe :: struct {
	parent:  actod.PID,
	old_pid: actod.PID,
	index:   int,
	new_pid: actod.PID,
}

plain_condition_holds :: proc(state: rawptr) -> bool {
	condition := (cast(^proc() -> bool)state)^
	return condition()
}

actor_state_present :: proc(state: rawptr) -> bool {
	probe := cast(^Registry_Probe)state
	_, ok := actod.get(&actod.NODE.actor_registry, probe.pid)
	return ok
}

actor_gone :: proc(state: rawptr) -> bool {
	probe := cast(^Registry_Probe)state
	return !actod.valid(&actod.NODE.actor_registry, probe.pid)
}

child_count_matches :: proc(state: rawptr) -> bool {
	probe := cast(^Child_Count_Probe)state
	children := actod.get_children(probe.parent)
	defer delete(children)
	return len(children) == probe.expected
}

child_pid_changed :: proc(state: rawptr) -> bool {
	probe := cast(^Child_Change_Probe)state
	children := actod.get_children(probe.parent)
	defer delete(children)
	if len(children) > probe.index && children[probe.index] != probe.old_pid {
		probe.new_pid = children[probe.index]
		return true
	}
	return false
}

wait_for_condition :: proc(
	condition: proc() -> bool,
	timeout_ms: int,
) -> bool {
	held := condition
	return poll_until(
		plain_condition_holds,
		&held,
		time.Duration(timeout_ms) * time.Millisecond,
		time.Millisecond,
	)
}

wait_for_actor_state :: proc(pid: actod.PID, timeout_ms: int) -> bool {
	probe := Registry_Probe {
		pid = pid,
	}
	return poll_until(
		actor_state_present,
		&probe,
		time.Duration(timeout_ms) * time.Millisecond,
	)
}

wait_for_child_count :: proc(
	parent: actod.PID,
	expected: int,
	timeout_ms: int,
) -> bool {
	probe := Child_Count_Probe {
		parent   = parent,
		expected = expected,
	}
	return poll_until(
		child_count_matches,
		&probe,
		time.Duration(timeout_ms) * time.Millisecond,
	)
}

wait_for_actor_invalid :: proc(pid: actod.PID, timeout_ms: int) -> bool {
	probe := Registry_Probe {
		pid = pid,
	}
	return poll_until(
		actor_gone,
		&probe,
		time.Duration(timeout_ms) * time.Millisecond,
	)
}

wait_for_child_pid_change :: proc(
	parent: actod.PID,
	old_pid: actod.PID,
	index: int,
	timeout_ms: int,
) -> (
	new_pid: actod.PID,
	success: bool,
) {
	probe := Child_Change_Probe {
		parent  = parent,
		old_pid = old_pid,
		index   = index,
	}
	changed := poll_until(
		child_pid_changed,
		&probe,
		time.Duration(timeout_ms) * time.Millisecond,
	)
	if changed do return probe.new_pid, true
	return 0, false
}

verify_child_count :: proc(t: ^testing.T, parent: actod.PID, expected: int) {
	children := actod.get_children(parent)
	defer delete(children)
	expect_value(t, len(children), expected)
}

create_crash_child :: proc(parent: actod.PID) -> actod.SPAWN {
	return proc(_name: string, _parent_pid: actod.PID) -> (actod.PID, bool) {
			data := Crash_Test_Data {
				id           = int(
					sync.atomic_add(&global_test_state.actors_spawned, 1),
				),
				crash_on_msg = "crash",
				crash_reason = .INTERNAL_ERROR,
			}
			return actod.spawn_child(
				fmt.tprintf("crash-child-%d", data.id),
				data,
				Crash_Test_Behaviour,
				actod.make_actor_config(),
			)
		}
}

create_temporary_crash_child :: proc(parent: actod.PID) -> actod.SPAWN {
	return proc(_name: string, _parent_pid: actod.PID) -> (actod.PID, bool) {
			data := Crash_Test_Data {
				id           = int(
					sync.atomic_add(&global_test_state.actors_spawned, 1),
				),
				crash_on_msg = "crash",
				crash_reason = .INTERNAL_ERROR,
			}
			return actod.spawn_child(
				fmt.tprintf("crash-child-%d", data.id),
				data,
				Crash_Test_Behaviour,
				actod.make_actor_config(restart_policy = .TEMPORARY),
			)
		}
}

Spawn_Config :: struct {
	crash_reason: actod.Termination_Reason,
}

make_terminating_child_spawner :: proc(
	reason: actod.Termination_Reason,
) -> actod.SPAWN {
	#partial switch reason {
	case .NORMAL:
		return(
			proc(_name: string, _parent_pid: actod.PID) -> (actod.PID, bool) {
				data := Crash_Test_Data {
					id           = int(
						sync.atomic_add(&global_test_state.actors_spawned, 1),
					),
					crash_on_msg = "terminate_self",
					crash_reason = .NORMAL,
				}
				return actod.spawn_child(
					fmt.tprintf("self-term-child-%d", data.id),
					data,
					Crash_Test_Behaviour,
					actod.make_actor_config(restart_policy = .TEMPORARY),
				)
			} \
		)
	case .INTERNAL_ERROR:
		return(
			proc(_name: string, _parent_pid: actod.PID) -> (actod.PID, bool) {
				data := Crash_Test_Data {
					id           = int(
						sync.atomic_add(&global_test_state.actors_spawned, 1),
					),
					crash_on_msg = "terminate_self",
					crash_reason = .INTERNAL_ERROR,
				}
				return actod.spawn_child(
					fmt.tprintf("self-term-child-%d", data.id),
					data,
					Crash_Test_Behaviour,
					actod.make_actor_config(restart_policy = .TEMPORARY),
				)
			} \
		)
	case .ABNORMAL:
		return(
			proc(_name: string, _parent_pid: actod.PID) -> (actod.PID, bool) {
				data := Crash_Test_Data {
					id           = int(
						sync.atomic_add(&global_test_state.actors_spawned, 1),
					),
					crash_on_msg = "terminate_self",
					crash_reason = .ABNORMAL,
				}
				return actod.spawn_child(
					fmt.tprintf("self-term-child-%d", data.id),
					data,
					Crash_Test_Behaviour,
					actod.make_actor_config(restart_policy = .TEMPORARY),
				)
			} \
		)
	case:
		panic("Unhandled termination reason")
	}
}

test_supervisor_child_lifecycle :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	for _ in 0 ..< 3 {
		append(&child_spawns, create_crash_child(0))
	}

	supervisor_data := Supervisor_Test_Data {
		id = 1,
	}
	supervisor_pid, ok := actod.spawn(
		"test-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 5,
			restart_window = 1 * time.Second,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 3, 500),
		"Children should be spawned",
	)

	verify_child_count(t, supervisor_pid, 3)

	children := actod.get_children(supervisor_pid)
	defer delete(children)

	for child_pid in children {
		err := actod.send_message(child_pid, "ping")
		expect(t, err == .OK, "Failed to send ping")
	}

	if len(children) > 0 {
		old_child := children[0]
		err := actod.send_message(old_child, "crash")
		expect(t, err == .OK, "Failed to send crash message")

		new_pid, success := wait_for_child_pid_change(
			supervisor_pid,
			old_child,
			0,
			500,
		)
		expect(t, success, "Child should have restarted with new PID")

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)

		expect_value(t, len(new_children), 3)

		found_old := false
		for pid in new_children {
			if pid == old_child {
				found_old = true
				break
			}
		}
		expect(t, !found_old, "Old child PID should not exist")
		expect(
			t,
			new_pid != old_child,
			"Child should have new PID after restart",
		)
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

test_one_for_one_strategy :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	for _ in 0 ..< 3 {
		append(&child_spawns, create_crash_child(0))
	}

	supervisor_data := Supervisor_Test_Data {
		id = 2,
	}
	supervisor_pid, ok := actod.spawn(
		"one-for-one-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 5,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 3, 500),
		"Children should be spawned",
	)

	initial_children := actod.get_children(supervisor_pid)
	defer delete(initial_children)
	expect_value(t, len(initial_children), 3)

	if len(initial_children) >= 2 {
		old_middle := initial_children[1]
		err := actod.send_message(old_middle, "crash")
		expect(t, err == .OK, "Failed to crash child")

		new_middle, success := wait_for_child_pid_change(
			supervisor_pid,
			old_middle,
			1,
			500,
		)
		expect(t, success, "Middle child should restart")

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)

		expect_value(t, len(new_children), 3)
		expect_value(t, new_children[0], initial_children[0])
		expect(t, new_middle != old_middle, "Middle child should have new PID")
		expect_value(t, new_children[2], initial_children[2])
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

test_one_for_all_strategy :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	for _ in 0 ..< 3 {
		append(&child_spawns, create_crash_child(0))
	}

	supervisor_data := Supervisor_Test_Data {
		id = 3,
	}
	supervisor_pid, ok := actod.spawn(
		"one-for-all-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ALL,
			restart_policy = .PERMANENT,
			max_restarts = 5,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 3, 500),
		"Children should be spawned",
	)

	initial_children := actod.get_children(supervisor_pid)
	defer delete(initial_children)
	expect_value(t, len(initial_children), 3)

	if len(initial_children) > 0 {
		err := actod.send_message(initial_children[0], "crash")
		expect(t, err == .OK, "Failed to crash child")

		time.sleep(300 * time.Millisecond)

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)

		expect_value(t, len(new_children), 3)
		for new_pid, i in new_children {
			expect(
				t,
				new_pid != initial_children[i],
				fmt.tprintf("Child %d should have new PID", i),
			)
		}
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

test_rest_for_one_strategy :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	for _ in 0 ..< 5 {
		append(&child_spawns, create_crash_child(0))
	}

	supervisor_data := Supervisor_Test_Data {
		id = 4,
	}
	supervisor_pid, ok := actod.spawn(
		"rest-for-one-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .REST_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 5,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 5, 500),
		"Children should be spawned",
	)

	initial_children := actod.get_children(supervisor_pid)
	defer delete(initial_children)
	expect_value(t, len(initial_children), 5)

	if len(initial_children) >= 3 {
		err := actod.send_message(initial_children[1], "crash")
		expect(t, err == .OK, "Failed to crash child")

		time.sleep(300 * time.Millisecond)

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)

		expect_value(t, len(new_children), 5)
		expect_value(t, new_children[0], initial_children[0])

		for i in 1 ..< 5 {
			expect(
				t,
				new_children[i] != initial_children[i],
				fmt.tprintf("Child %d should have new PID", i),
			)
		}
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

test_restart_limit_within_window :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	append(&child_spawns, create_crash_child(0))

	supervisor_data := Supervisor_Test_Data {
		id = 5,
	}
	supervisor_pid, ok := actod.spawn(
		"restart-limit-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 3,
			restart_window = 1 * time.Second,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	time.sleep(100 * time.Millisecond)

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 500),
		"Child should be spawned",
	)

	for i in 0 ..< 4 {
		children := actod.get_children(supervisor_pid)
		defer delete(children)

		child_expected := i < 3
		if child_expected &&
		   !expectf(
				   t,
				   len(children) > 0,
				   "child missing before crash %d",
				   i + 1,
			   ) {
			break
		}
		if len(children) > 0 {
			err := actod.send_message(children[0], "crash")
			if i < 3 {
				expect(
					t,
					err == .OK,
					fmt.tprintf("Failed to crash child attempt %d", i + 1),
				)
				time.sleep(100 * time.Millisecond)

				new_children := actod.get_children(supervisor_pid)
				defer delete(new_children)
				expect_value(t, len(new_children), 1)
			} else {
				time.sleep(100 * time.Millisecond)

				final_children := actod.get_children(supervisor_pid)
				defer delete(final_children)
				expect_value(t, len(final_children), 0)
			}
		}
	}

	expect(
		t,
		actod.valid(&actod.NODE.actor_registry, supervisor_pid),
		"Supervisor should still be running",
	)

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})

	for i := 0; i < 20; i += 1 {
		if !actod.valid(&actod.NODE.actor_registry, supervisor_pid) {
			break
		}
		time.sleep(50 * time.Millisecond)
	}
}

test_restart_limit_window_reset :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	append(&child_spawns, create_crash_child(0))

	supervisor_data := Supervisor_Test_Data {
		id = 6,
	}
	supervisor_pid, ok := actod.spawn(
		"window-reset-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 2,
			restart_window = 200 * time.Millisecond,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 500),
		"Child should be spawned",
	)

	for i in 0 ..< 2 {
		children := actod.get_children(supervisor_pid)
		defer delete(children)

		if !expectf(
			t,
			len(children) > 0,
			"child missing before crash %d",
			i + 1,
		) {
			break
		}
		if len(children) > 0 {
			_ = actod.send_message(children[0], "crash")
			expect(
				t,
				wait_for_child_count(supervisor_pid, 1, 200),
				fmt.tprintf("Child should restart on attempt %d", i + 1),
			)
		}
	}

	time.sleep(250 * time.Millisecond)

	children := actod.get_children(supervisor_pid)
	defer delete(children)

	expect(t, len(children) > 0, "child missing after window reset")
	if len(children) > 0 {
		err := actod.send_message(children[0], "crash")
		expect(t, err == .OK, "Failed to crash after window")

		restarted := wait_for_child_count(supervisor_pid, 1, 500)
		expect(t, restarted, "Child should restart after window reset")

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)
		expect_value(t, len(new_children), 1)
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})

	for i := 0; i < 20; i += 1 {
		if !actod.valid(&actod.NODE.actor_registry, supervisor_pid) {
			break
		}
		time.sleep(50 * time.Millisecond)
	}
}

test_permanent_restart_policy :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	append(&child_spawns, create_crash_child(0))

	supervisor_data := Supervisor_Test_Data {
		id = 7,
	}
	supervisor_pid, ok := actod.spawn(
		"permanent-policy-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 10,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 500),
		"Child should be spawned",
	)

	test_reasons := []actod.Termination_Reason {
		.NORMAL,
		.ABNORMAL,
		.INTERNAL_ERROR,
	}

	for reason in test_reasons {
		children := actod.get_children(supervisor_pid)
		defer delete(children)

		if len(children) > 0 {
			old_child := children[0]
			err := actod.send_message(
				old_child,
				actod.Terminate{reason = reason},
			)
			expect(t, err == .OK, "Failed to terminate child")

			_, success := wait_for_child_pid_change(
				supervisor_pid,
				old_child,
				0,
				500,
			)
			expect(
				t,
				success,
				fmt.tprintf("Child should restart for reason %v", reason),
			)

			new_children := actod.get_children(supervisor_pid)
			defer delete(new_children)
			expect_value(t, len(new_children), 1)
		}
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

test_transient_restart_policy :: proc(t: ^testing.T) {
	reset_test_state()

	create_transient_child := proc(parent: actod.PID) -> actod.SPAWN {
		return(
			proc(_name: string, _parent_pid: actod.PID) -> (actod.PID, bool) {
				data := Crash_Test_Data {
					id = int(
						sync.atomic_add(&global_test_state.actors_spawned, 1),
					),
				}
				return actod.spawn_child(
					fmt.tprintf("transient-child-%d", data.id),
					data,
					Crash_Test_Behaviour,
					actod.make_actor_config(restart_policy = .TRANSIENT),
				)
			} \
		)
	}

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)
	append(&child_spawns, create_transient_child(0))

	supervisor_data := Supervisor_Test_Data {
		id = 8,
	}
	supervisor_pid, ok := actod.spawn(
		"transient-policy-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .TRANSIENT,
			max_restarts = 10,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 500),
		"Child should be spawned",
	)

	children := actod.get_children(supervisor_pid)
	defer delete(children)

	if len(children) > 0 {
		old_child := children[0]
		err := actod.send_message(old_child, actod.Terminate{reason = .NORMAL})
		expect(t, err == .OK, "Failed to terminate normally")

		no_child := wait_for_child_count(supervisor_pid, 0, 300)
		expect(
			t,
			no_child,
			"TRANSIENT child should NOT restart on NORMAL termination",
		)
	}

	_ = actod.add_child(supervisor_pid, create_transient_child(0))
	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 500),
		"New child should be added",
	)

	children2 := actod.get_children(supervisor_pid)
	defer delete(children2)

	if len(children2) > 0 {
		old_child := children2[0]
		msg := Integration_Test_Message {
			id      = 999,
			payload = "cause_abnormal",
		}
		_ = actod.send_message(old_child, msg)
		_ = actod.send_message(old_child, actod.Terminate{reason = .ABNORMAL})

		_, success := wait_for_child_pid_change(
			supervisor_pid,
			old_child,
			0,
			500,
		)
		expect(
			t,
			success,
			"TRANSIENT child should restart on ABNORMAL termination",
		)

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)
		expect_value(t, len(new_children), 1)
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})

	for i := 0; i < 20; i += 1 {
		if !actod.valid(&actod.NODE.actor_registry, supervisor_pid) {
			break
		}
		time.sleep(50 * time.Millisecond)
	}
}

test_add_child_dynamically :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	for _ in 0 ..< 2 {
		append(&child_spawns, create_crash_child(0))
	}

	supervisor_data := Supervisor_Test_Data {
		id = 9,
	}
	supervisor_pid, ok := actod.spawn(
		"dynamic-add-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	time.sleep(100 * time.Millisecond)
	verify_child_count(t, supervisor_pid, 2)

	add_ok := actod.add_child(supervisor_pid, create_crash_child(0))
	expect(t, add_ok, "Failed to add child dynamically")

	count_ok := wait_for_child_count(supervisor_pid, 3, 500)
	expect(t, count_ok, "Child count did not increase to 3 within timeout")
	verify_child_count(t, supervisor_pid, 3)

	new_children := actod.get_children(supervisor_pid)
	defer delete(new_children)
	expect_value(t, len(new_children), 3)

	new_child_pid := new_children[2]

	err := actod.send_message(new_child_pid, "ping")
	expect(t, err == .OK, "Failed to send to new child")

	err = actod.send_message(new_child_pid, "crash")
	expect(t, err == .OK, "Failed to crash new child")

	time.sleep(150 * time.Millisecond)
	verify_child_count(t, supervisor_pid, 3)

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

test_remove_child_dynamically :: proc(t: ^testing.T) {
	reset_test_state()

	child_spawns: [dynamic]actod.SPAWN
	defer delete(child_spawns)

	for _ in 0 ..< 3 {
		append(&child_spawns, create_crash_child(0))
	}

	supervisor_data := Supervisor_Test_Data {
		id = 10,
	}
	supervisor_pid, ok := actod.spawn(
		"dynamic-remove-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			children = child_spawns,
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	time.sleep(100 * time.Millisecond)
	verify_child_count(t, supervisor_pid, 3)

	children := actod.get_children(supervisor_pid)
	defer delete(children)

	if len(children) >= 2 {
		middle_child := children[1]

		remove_ok := actod.remove_child(supervisor_pid, middle_child)
		expect(t, remove_ok, "Failed to remove child")

		count_ok := wait_for_child_count(supervisor_pid, 2, 500)
		expect(t, count_ok, "Child count did not reduce to 2 within timeout")

		verify_child_count(t, supervisor_pid, 2)

		for i := 0; i < 50; i += 1 {
			if !actod.valid(&actod.NODE.actor_registry, middle_child) {
				break
			}
			time.sleep(10 * time.Millisecond)
		}

		expect(
			t,
			!actod.valid(&actod.NODE.actor_registry, middle_child),
			"Removed child should be invalid",
		)

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)

		for child_pid in new_children {
			err := actod.send_message(child_pid, "ping")
			expect(t, err == .OK, "Remaining children should still work")
		}
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

test_adopt_existing_actor :: proc(t: ^testing.T) {
	reset_test_state()

	supervisor_data := Supervisor_Test_Data {
		id = 11,
	}
	supervisor_pid, ok := actod.spawn(
		"adopt-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	orphan_data := Crash_Test_Data {
		id           = 100,
		crash_on_msg = "crash",
		crash_reason = .INTERNAL_ERROR,
	}
	orphan_pid, orphan_ok := actod.spawn(
		"orphan-actor",
		orphan_data,
		Crash_Test_Behaviour,
		actod.make_actor_config(),
		0,
	)
	expect(t, orphan_ok, "Failed to spawn orphan actor")

	time.sleep(50 * time.Millisecond)

	orphan_spawn := proc(
		_name: string,
		_parent_pid: actod.PID,
	) -> (
		actod.PID,
		bool,
	) {
		data := Crash_Test_Data {
			id           = 100,
			crash_on_msg = "crash",
			crash_reason = .INTERNAL_ERROR,
		}
		return actod.spawn_child(
			"orphan-actor-restarted",
			data,
			Crash_Test_Behaviour,
			actod.make_actor_config(),
		)
	}

	adopt_ok := actod.add_child_existing(
		supervisor_pid,
		orphan_pid,
		orphan_spawn,
	)
	expect(t, adopt_ok, "Failed to adopt orphan actor")

	count_ok := wait_for_child_count(supervisor_pid, 1, 500)
	expect(t, count_ok, "Supervisor did not adopt child within timeout")

	children := actod.get_children(supervisor_pid)
	defer delete(children)
	expect_value(t, len(children), 1)
	expect_value(t, children[0], orphan_pid)

	err := actod.send_message(orphan_pid, "crash")
	expect(t, err == .OK, "Failed to crash adopted child")

	time.sleep(200 * time.Millisecond)

	new_children := actod.get_children(supervisor_pid)
	defer delete(new_children)
	expect_value(t, len(new_children), 1)
	expect(
		t,
		new_children[0] != orphan_pid,
		"Adopted child should have new PID after restart",
	)

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

test_self_termination_reasons :: proc(t: ^testing.T) {
	reset_test_state()

	reasons_to_test := []actod.Termination_Reason {
		.NORMAL,
		.INTERNAL_ERROR,
		.ABNORMAL,
	}

	for test_reason in reasons_to_test {
		create_terminating_child := make_terminating_child_spawner(test_reason)

		supervisor_data := Supervisor_Test_Data {
			id = 100 + int(test_reason),
		}
		supervisor_pid, ok := actod.spawn(
			fmt.tprintf("reason-test-supervisor-%d", test_reason),
			supervisor_data,
			Supervisor_Test_Behaviour,
			actod.make_actor_config(
				supervision_strategy = .ONE_FOR_ONE,
				restart_policy = .TEMPORARY,
			),
		)
		expect(t, ok, "Failed to spawn supervisor")
		if !ok do continue

		add_ok := actod.add_child(supervisor_pid, create_terminating_child)
		expect(t, add_ok, "Failed to add child")
		expect(
			t,
			wait_for_child_count(supervisor_pid, 1, 1000),
			"Child should be registered",
		)

		children := actod.get_children(supervisor_pid)
		if !expectf(
			t,
			len(children) == 1,
			"expected 1 child, got %d",
			len(children),
		) {
			delete(children)
			continue
		}
		child_pid := children[0]
		delete(children)

		stops_before := sync.atomic_load(&g_stops_observed)
		send_err := actod.send_message(child_pid, "terminate_self")
		expect_value(t, send_err, actod.Send_Error.OK)

		observed := false
		for wait_start := time.tick_now();
		    time.tick_since(wait_start) < 2 * time.Second; {
			if sync.atomic_load(&g_stops_observed) > stops_before {
				observed = true
				break
			}
			time.sleep(time.Millisecond)
		}
		expectf(
			t,
			observed,
			"supervisor never observed the %v termination",
			test_reason,
		)
		if observed {
			got := actod.Termination_Reason(
				sync.atomic_load(&g_last_stop_reason),
			)
			expect_value(t, got, test_reason)
		}

		expect(
			t,
			wait_for_child_count(supervisor_pid, 0, 1000),
			"TEMPORARY child should be removed after terminating",
		)

		_ = actod.send_message(
			supervisor_pid,
			actod.Terminate{reason = .NORMAL},
		)
		time.sleep(50 * time.Millisecond)
	}
}

node_shutting_down :: proc(_state: rawptr) -> bool {
	return sync.atomic_load(&actod.NODE.shutting_down)
}

add_node_child :: proc(t: ^testing.T) -> (child_index: int, ok: bool) {
	node_pid := actod.get_local_node_pid()

	existing := actod.get_children(node_pid)
	child_index = len(existing)
	delete(existing)

	if !expect(t, actod.add_child(node_pid, create_crash_child(node_pid)), "Failed to add a node child") do return child_index, false
	if !expect(t, wait_for_child_count(node_pid, child_index + 1, 1000), "Node child should be spawned") do return child_index, false
	return child_index, true
}

node_child_at :: proc(index: int) -> (actod.PID, bool) {
	children := actod.get_children(actod.get_local_node_pid())
	defer delete(children)
	if index >= len(children) do return 0, false
	return children[index], true
}

test_node_child_restarts :: proc(t: ^testing.T) {
	reset_test_state()

	node_pid := actod.get_local_node_pid()
	child_index, added := add_node_child(t)
	if !added do return

	old_child, found := node_child_at(child_index)
	expect(t, found, "Node child should be in the node's child list")

	err := actod.send_message(
		old_child,
		actod.Terminate{reason = .INTERNAL_ERROR},
	)
	expect(t, err == .OK, "Failed to terminate the node child")

	new_child, restarted := wait_for_child_pid_change(
		node_pid,
		old_child,
		child_index,
		1000,
	)
	expect(t, restarted, "The node should restart its own child")

	if restarted do expect(t, actod.remove_child(node_pid, new_child), "Failed to remove the node child")
}

test_node_child_max_restarts_shuts_down_node :: proc(t: ^testing.T) {
	reset_test_state()

	node_pid := actod.get_local_node_pid()
	child_index, added := add_node_child(t)
	if !added do return

	for _ in 0 ..= actod.NODE.config.actor_config.max_restarts {
		if sync.atomic_load(&actod.NODE.shutting_down) do break

		victim, found := node_child_at(child_index)
		if !found do break

		_ = actod.send_message(
			victim,
			actod.Terminate{reason = .INTERNAL_ERROR},
		)
		_, _ = wait_for_child_pid_change(node_pid, victim, child_index, 1000)
	}

	expect(
		t,
		poll_until(node_shutting_down, nil, time.Second),
		"Exceeding max restarts on a node child should shut the node down",
	)
}

test_node_child_killed_is_not_restarted :: proc(t: ^testing.T) {
	reset_test_state()

	node_pid := actod.get_local_node_pid()
	child_index, added := add_node_child(t)
	if !added do return

	victim, found := node_child_at(child_index)
	expect(t, found, "Node child should be in the node's child list")

	expect(
		t,
		actod.terminate_actor(victim, .KILLED),
		"Failed to kill the node child",
	)
	expect(
		t,
		wait_for_actor_invalid(victim, 1000),
		"The killed node child should be reaped",
	)

	_, restarted := wait_for_child_pid_change(
		node_pid,
		victim,
		child_index,
		300,
	)
	expect(t, !restarted, "A KILLED node child should not be restarted")
}

spawn_node_alpha :: proc(
	name: string,
	parent_pid: actod.PID,
) -> (
	actod.PID,
	bool,
) {
	actor_name := name if name != "" else "node-alpha"
	return actod.spawn_child(
		actor_name,
		Crash_Test_Data {
			crash_on_msg = "crash",
			crash_reason = .INTERNAL_ERROR,
		},
		Crash_Test_Behaviour,
		actod.make_actor_config(),
	)
}

spawn_node_beta :: proc(
	name: string,
	parent_pid: actod.PID,
) -> (
	actod.PID,
	bool,
) {
	actor_name := name if name != "" else "node-beta"
	return actod.spawn_child(
		actor_name,
		Crash_Test_Data {
			crash_on_msg = "crash",
			crash_reason = .INTERNAL_ERROR,
		},
		Crash_Test_Behaviour,
		actod.make_actor_config(),
	)
}

index_of_node_child :: proc(pid: actod.PID) -> (int, bool) {
	children := actod.get_children(actod.get_local_node_pid())
	defer delete(children)
	for child, idx in children {
		if child == pid do return idx, true
	}
	return 0, false
}

test_node_child_restart_uses_its_own_spawn_func :: proc(t: ^testing.T) {
	reset_test_state()

	node_pid := actod.get_local_node_pid()

	ad_hoc, spawned := actod.spawn(
		"ad-hoc-node-child",
		Crash_Test_Data{},
		Crash_Test_Behaviour,
		actod.make_actor_config(),
		parent_pid = node_pid,
	)
	expect(t, spawned, "Failed to spawn an ad-hoc child of the node")

	existing := actod.get_children(node_pid)
	base := len(existing)
	delete(existing)

	expect(
		t,
		actod.add_child(node_pid, spawn_node_alpha),
		"Failed to add node-alpha",
	)
	expect(
		t,
		actod.add_child(node_pid, spawn_node_beta),
		"Failed to add node-beta",
	)
	expect(
		t,
		wait_for_child_count(node_pid, base + 2, 1000),
		"Both node children should be spawned",
	)

	alpha, found := actod.get_actor_pid("node-alpha")
	expect(t, found, "node-alpha should be registered")
	alpha_index, indexed := index_of_node_child(alpha)
	expect(t, indexed, "node-alpha should be a child of the node")
	if !indexed do return

	err := actod.send_message(alpha, actod.Terminate{reason = .INTERNAL_ERROR})
	expect(t, err == .OK, "Failed to terminate node-alpha")

	new_alpha, restarted := wait_for_child_pid_change(
		node_pid,
		alpha,
		alpha_index,
		1000,
	)
	expect(t, restarted, "node-alpha should be restarted")
	if restarted do expect_value(t, actod.get_actor_name(new_alpha), "node-alpha")

	_ = actod.terminate_actor(ad_hoc, .SHUTDOWN)
}

spawn_dies_in_init :: proc(
	name: string,
	parent_pid: actod.PID,
) -> (
	actod.PID,
	bool,
) {
	actor_name := name if name != "" else "dies-in-init"
	return actod.spawn_child(
		actor_name,
		Crash_Test_Data{should_panic = true, crash_reason = .SHUTDOWN},
		Crash_Test_Behaviour,
		actod.make_actor_config(),
	)
}

system_actor_count :: proc() -> int {
	count := 1
	if actod.NODE.timer_pid != 0 do count += 1
	if actod.NODE.observer_pid != {} do count += 1
	if actod.NODE.hot_reload_pid != 0 do count += 1
	return count
}

only_system_actors_registered :: proc(_state: rawptr) -> bool {
	return actod.num_used(&actod.NODE.actor_registry) == system_actor_count()
}

test_node_child_dying_during_node_spawn_is_reaped :: proc(t: ^testing.T) {
	expect(
		t,
		poll_until(only_system_actors_registered, nil, time.Second),
		"a child that terminated during node_init should be reaped, not left in the registry until shutdown times out",
	)
}

Tick_Counter :: struct {
	timer_id: u32,
}

g_tick_count: u64

tick_counter_init :: proc(d: ^Tick_Counter) {
	id, _ := actod.set_timer(20 * time.Millisecond, true)
	d.timer_id = id
}

tick_counter_handle :: proc(d: ^Tick_Counter, from: actod.PID, msg: any) {
	if _, is_tick := msg.(actod.Timer_Tick); is_tick do sync.atomic_add(&g_tick_count, 1)
}

Tick_Counter_Behaviour := actod.Actor_Behaviour(Tick_Counter) {
	init           = tick_counter_init,
	handle_message = tick_counter_handle,
}

Tick_Floor :: struct {
	floor: u64,
}

ticks_above :: proc(state: rawptr) -> bool {
	probe := cast(^Tick_Floor)state
	return sync.atomic_load(&g_tick_count) > probe.floor
}

Pid_Change_Probe :: struct {
	slot: ^actod.PID,
	old:  actod.PID,
}

system_pid_replaced :: proc(state: rawptr) -> bool {
	probe := cast(^Pid_Change_Probe)state
	current := probe.slot^
	return(
		current != probe.old &&
		current != 0 &&
		actod.valid(&actod.NODE.actor_registry, current) \
	)
}

test_timer_actor_restarts_and_pending_timers_survive :: proc(t: ^testing.T) {
	sync.atomic_store(&g_tick_count, 0)

	_, spawned := actod.spawn(
		"tick-counter",
		Tick_Counter{},
		Tick_Counter_Behaviour,
	)
	expect(t, spawned, "Failed to spawn the tick counter")

	first := Tick_Floor {
		floor = 0,
	}
	expect(
		t,
		poll_until(ticks_above, &first, time.Second),
		"The repeating timer should tick before the restart",
	)

	old_timer := actod.NODE.timer_pid
	err := actod.send_message(
		old_timer,
		actod.Terminate{reason = .INTERNAL_ERROR},
	)
	expect(t, err == .OK, "Failed to terminate the timer actor")

	replaced := Pid_Change_Probe {
		slot = &actod.NODE.timer_pid,
		old  = old_timer,
	}
	expect(
		t,
		poll_until(system_pid_replaced, &replaced, 2 * time.Second),
		"The node should restart the timer actor",
	)

	after_restart := Tick_Floor {
		floor = sync.atomic_load(&g_tick_count) + 2,
	}
	expect(
		t,
		poll_until(ticks_above, &after_restart, 2 * time.Second),
		"A timer registered before the restart should keep firing on the restarted timer actor",
	)
}

test_observer_actor_restarts :: proc(t: ^testing.T) {
	old_observer := actod.NODE.observer_pid
	expect(
		t,
		old_observer != {},
		"The observer should be running for this test",
	)

	err := actod.send_message(
		old_observer,
		actod.Terminate{reason = .INTERNAL_ERROR},
	)
	expect(t, err == .OK, "Failed to terminate the observer actor")

	replaced := Pid_Change_Probe {
		slot = &actod.NODE.observer_pid,
		old  = old_observer,
	}
	expect(
		t,
		poll_until(system_pid_replaced, &replaced, 2 * time.Second),
		"The node should restart the observer with a fresh pid",
	)
}

test_direct_child_registers_from_foreign_thread_and_is_pruned :: proc(
	t: ^testing.T,
) {
	reset_test_state()

	supervisor_pid, ok := actod.spawn(
		"foreign-registration-supervisor",
		Supervisor_Test_Data{id = 300},
		Supervisor_Test_Behaviour,
		actod.make_actor_config(),
	)
	expect(t, ok, "Failed to spawn supervisor")

	child, spawned := actod.spawn(
		"foreign-registered-child",
		Crash_Test_Data{},
		Crash_Test_Behaviour,
		actod.make_actor_config(),
		parent_pid = supervisor_pid,
	)
	expect(t, spawned, "Failed to spawn the child from the test thread")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 1000),
		"A child spawned from another thread should appear in the parent's child list once the parent drains its spawn signals",
	)

	err := actod.send_message(child, actod.Terminate{reason = .INTERNAL_ERROR})
	expect(t, err == .OK, "Failed to terminate the child")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 0, 1000),
		"A directly spawned child should be pruned when it dies, not restarted",
	)

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

spawn_temporary_crash_child :: proc(
	name: string,
	parent_pid: actod.PID,
) -> (
	actod.PID,
	bool,
) {
	actor_name := name if name != "" else "temporary-crash-child"
	return actod.spawn_child(
		actor_name,
		Crash_Test_Data {
			crash_on_msg = "crash",
			crash_reason = .INTERNAL_ERROR,
		},
		Crash_Test_Behaviour,
		actod.make_actor_config(restart_policy = .TEMPORARY),
	)
}

test_restart_policy_is_read_from_the_child :: proc(t: ^testing.T) {
	reset_test_state()

	supervisor_pid, ok := actod.spawn(
		"per-child-policy-supervisor",
		Supervisor_Test_Data{id = 301},
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			restart_policy = .PERMANENT,
			max_restarts = 10,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		actod.add_child(supervisor_pid, spawn_temporary_crash_child),
		"Failed to add the TEMPORARY child",
	)
	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 1000),
		"Child should be spawned",
	)

	children := actod.get_children(supervisor_pid)
	child := children[0]
	delete(children)

	err := actod.send_message(child, actod.Terminate{reason = .INTERNAL_ERROR})
	expect(t, err == .OK, "Failed to terminate the child")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 0, 1000),
		"A TEMPORARY child must not be restarted by a PERMANENT supervisor: the policy belongs to the child",
	)

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}

spawn_one_for_all_declared_child :: proc(
	name: string,
	parent_pid: actod.PID,
) -> (
	actod.PID,
	bool,
) {
	actor_name := name if name != "" else "one-for-all-declared"
	return actod.spawn_child(
		actor_name,
		Crash_Test_Data {
			crash_on_msg = "crash",
			crash_reason = .INTERNAL_ERROR,
		},
		Crash_Test_Behaviour,
		actod.make_actor_config(),
	)
}

test_one_for_all_prunes_direct_children :: proc(t: ^testing.T) {
	reset_test_state()

	supervisor_pid, ok := actod.spawn(
		"one-for-all-prune-supervisor",
		Supervisor_Test_Data{id = 302},
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ALL,
			max_restarts = 10,
		),
	)
	expect(t, ok, "Failed to spawn supervisor")

	expect(
		t,
		actod.add_child(supervisor_pid, spawn_one_for_all_declared_child),
		"Failed to add the declared child",
	)
	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 1000),
		"Declared child should be spawned",
	)

	direct, spawned := actod.spawn(
		"one-for-all-direct",
		Crash_Test_Data{},
		Crash_Test_Behaviour,
		actod.make_actor_config(),
		parent_pid = supervisor_pid,
	)
	expect(t, spawned, "Failed to spawn the direct child")
	expect(
		t,
		wait_for_child_count(supervisor_pid, 2, 1000),
		"Direct child should be registered",
	)

	declared, found := actod.get_actor_pid("one-for-all-declared")
	expect(t, found, "Declared child should be registered by name")

	err := actod.send_message(
		declared,
		actod.Terminate{reason = .INTERNAL_ERROR},
	)
	expect(t, err == .OK, "Failed to crash the declared child")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 2000),
		"ONE_FOR_ALL should kill and prune the direct child and restart only the declared one",
	)
	expect(
		t,
		wait_for_actor_invalid(direct, 1000),
		"The killed direct child should be reaped",
	)

	restarted, found_again := actod.get_actor_pid("one-for-all-declared")
	expect(
		t,
		found_again && restarted != declared,
		"The declared child should come back under a new pid",
	)

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
}
