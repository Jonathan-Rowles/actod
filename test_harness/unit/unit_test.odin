package unit

import "../../src/actod"
import "../ti"
import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

Test_Ping :: struct {
	value: int,
}
Test_Pong :: struct {
	value: int,
}
Test_Publish_Cmd :: struct {
	value: int,
}
Test_Spawn_Cmd :: struct {}
Test_Terminate_Cmd :: struct {}
Test_Broadcast_Cmd :: struct {
	value: int,
}
Test_Rename_Cmd :: struct {
	new_name: string,
}
Test_Subscribe_Type_Cmd :: struct {}
Test_Subscribe_Topic_Cmd :: struct {}
Test_Send_Parent_Cmd :: struct {
	value: int,
}
Test_Send_Children_Cmd :: struct {
	value: int,
}
Test_Ask_Cmd :: struct {
	to: actod.PID,
}
Test_Reply_Cmd :: struct {}
Test_List_Topic_Subscribers_Cmd :: struct {}
Test_Send_Temp_Text_Cmd :: struct {}
Test_Text :: struct {
	text:  string,
	bytes: []u8,
}
Test_Set_Timer_Cmd :: struct {}
Test_Spawn_Named_Cmd :: struct {
	name:          string,
	as_child:      bool,
	sized_mailbox: bool,
}

@(init)
init_harness_test_types :: proc "contextless" () {
	context = runtime.default_context()
	actod.register_message_type(Test_Ping)
	actod.register_message_type(Test_Pong)
	actod.register_message_type(Test_Publish_Cmd)
	actod.register_message_type(Test_Spawn_Cmd)
	actod.register_message_type(Test_Terminate_Cmd)
	actod.register_message_type(Test_Ask_Cmd)
	actod.register_message_type(Test_Reply_Cmd)
	actod.register_message_type(Test_Broadcast_Cmd)
	actod.register_message_type(Test_Rename_Cmd)
	actod.register_message_type(Test_Subscribe_Type_Cmd)
	actod.register_message_type(Test_Subscribe_Topic_Cmd)
	actod.register_message_type(Test_Send_Parent_Cmd)
	actod.register_message_type(Test_Send_Children_Cmd)
	actod.register_message_type(Test_List_Topic_Subscribers_Cmd)
	actod.register_message_type(Test_Send_Temp_Text_Cmd)
	actod.register_message_type(Test_Text)
	actod.register_message_type(Test_Set_Timer_Cmd)
	actod.register_message_type(Test_Spawn_Named_Cmd)
}

test_topic: actod.Topic
other_topic: actod.Topic

test_state :: struct {
	init_called:              bool,
	terminate_called:         bool,
	pings:                    int,
	last_value:               int,
	topic_subscribers:        [actod.MAX_TOPIC_SUBSCRIBERS]actod.PID,
	topic_subscribers_listed: int,
	timer_id:                 u32,
	timer_err:                actod.Send_Error,
	pong_err:                 actod.Send_Error,
	parent_err:               actod.Send_Error,
	children_err:             actod.Send_Error,
	ask_err:                  actod.Send_Error,
	ask_token:                actod.Ask_Token,
	reply_err:                actod.Send_Error,
	spawned_pid:              actod.PID,
	spawned:                  bool,
}

test_behaviour := actod.Actor_Behaviour(test_state) {
	handle_message = handle_test_msg,
	init           = init_test,
	terminate      = terminate_test,
}

init_test :: proc(s: ^test_state) {
	s.init_called = true
}

terminate_test :: proc(s: ^test_state) {
	s.terminate_called = true
}

handle_test_msg :: proc(s: ^test_state, from: actod.PID, msg: any) {
	switch v in msg {
	case Test_Ping:
		s.pings += 1
		s.last_value = v.value
		s.pong_err = actod.send_message(from, Test_Pong{value = v.value * 2})
	case Test_Publish_Cmd:
		actod.publish(&test_topic, Test_Pong{value = v.value})
	case Test_Spawn_Cmd:
		_, _ = actod.spawn_child("spawned-child", test_state{}, test_behaviour)
	case Test_Terminate_Cmd:
		actod.self_terminate(.NORMAL)
	case Test_Broadcast_Cmd:
		actod.broadcast(Test_Pong{value = v.value})
	case Test_Rename_Cmd:
		actod.self_rename(v.new_name)
	case Test_Subscribe_Type_Cmd:
		_, _ = actod.subscribe_type(actod.Actor_Type(1))
	case Test_Subscribe_Topic_Cmd:
		_, _ = actod.subscribe_topic(&test_topic)
	case Test_Send_Parent_Cmd:
		s.parent_err = actod.send_message_to_parent(Test_Pong{value = v.value})
	case Test_Send_Children_Cmd:
		s.children_err = actod.send_message_to_children(
			Test_Pong{value = v.value},
		)
	case Test_Ask_Cmd:
		s.ask_token, s.ask_err = actod.ask(v.to, Test_Ping{value = 1})
	case Test_Reply_Cmd:
		s.reply_err = actod.reply(Test_Pong{value = 1})
	case Test_List_Topic_Subscribers_Cmd:
		s.topic_subscribers_listed = actod.get_topic_subscribers(
			&test_topic,
			s.topic_subscribers[:],
		)
	case Test_Send_Temp_Text_Cmd:
		send_temp_text(from)
	case Test_Set_Timer_Cmd:
		s.timer_id, s.timer_err = actod.set_timer(time.Second, false)
	case Test_Spawn_Named_Cmd:
		spawn_named(s, v)
	}
}

spawn_named :: proc(s: ^test_state, cmd: Test_Spawn_Named_Cmd) {
	if cmd.as_child && cmd.sized_mailbox {
		s.spawned_pid, s.spawned = actod.spawn_child(
			cmd.name,
			test_state{},
			test_behaviour,
			64,
		)
		return
	}
	if cmd.as_child {
		s.spawned_pid, s.spawned = actod.spawn_child(
			cmd.name,
			test_state{},
			test_behaviour,
		)
		return
	}
	s.spawned_pid, s.spawned = actod.spawn(
		cmd.name,
		test_state{},
		test_behaviour,
	)
}

send_temp_text :: proc(to: actod.PID) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	text := Test_Text {
		text  = strings.clone("text from temp memory", context.temp_allocator),
		bytes = transmute([]u8)strings.clone(
			"bytes from temp memory",
			context.temp_allocator,
		),
	}
	_ = actod.send_message(to, text)
	_, _ = actod.ask(to, text)
	_ = actod.reply(text)
	actod.broadcast(text)
	actod.publish(&test_topic, text)
}

supervisor_state :: struct {
	child_started_pid:     actod.PID,
	child_terminated_pid:  actod.PID,
	child_terminated_name: string,
	term_reason:           actod.Termination_Reason,
	will_restart:          bool,
	restarted_old:         actod.PID,
	restarted_new:         actod.PID,
	restart_count:         int,
	max_restarts_pid:      actod.PID,
	max_restarts_name:     string,
}

supervisor_behaviour := actod.Actor_Behaviour(supervisor_state) {
	handle_message = proc(_: ^supervisor_state, _: actod.PID, _: any) {},
	on_child_started = proc(s: ^supervisor_state, pid: actod.PID) {
		s.child_started_pid = pid
	},
	on_child_terminated = proc(
		s: ^supervisor_state,
		pid: actod.PID,
		name: string,
		reason: actod.Termination_Reason,
		will_restart: bool,
	) {
		s.child_terminated_pid = pid
		s.child_terminated_name = name
		s.term_reason = reason
		s.will_restart = will_restart
	},
	on_child_restarted = proc(
		s: ^supervisor_state,
		old_pid: actod.PID,
		new_pid: actod.PID,
		restart_count: int,
	) {
		s.restarted_old = old_pid
		s.restarted_new = new_pid
		s.restart_count = restart_count
	},
	on_max_restarts_exceeded = proc(
		s: ^supervisor_state,
		pid: actod.PID,
		name: string,
	) {
		s.max_restarts_pid = pid
		s.max_restarts_name = name
	},
}

@(test)
test_create_destroy :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)
	testing.expect(t, s != nil, "state should not be nil")
}

@(test)
test_init_invoked :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	init(&h)
	s := get_state(&h)
	testing.expect(t, s.init_called, "init should have been called")
}

@(test)
test_get_state_returns_live_pointer :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)
	s.last_value = 42
	s2 := get_state(&h)
	testing.expect_value(t, s2.last_value, 42)
}

@(test)
test_expect_sent :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Ping{value = 5})
	pong := expect_sent(&h, t, Test_Pong)
	testing.expect_value(t, pong.value, 10)
}

@(test)
test_expect_sent_to :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Ping{value = 3}, from = actod.PID(50))
	pong := expect_sent_to(&h, t, actod.PID(50), Test_Pong)
	testing.expect_value(t, pong.value, 6)
}

@(test)
test_expect_sent_where :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Ping{value = 7})
	pong := expect_sent_where(&h, t, Test_Pong, proc(p: Test_Pong) -> bool {
		return p.value == 14
	})
	testing.expect_value(t, pong.value, 14)
}

@(test)
test_expect_no_sends :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	expect_no_sends(&h, t)
}

@(test)
test_sent_count :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	testing.expect_value(t, sent_count(&h), 0)
	send(&h, Test_Ping{value = 1})
	testing.expect_value(t, sent_count(&h), 1)
	send(&h, Test_Ping{value = 2})
	testing.expect_value(t, sent_count(&h), 2)
}

@(test)
test_clear_sent :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Ping{value = 1})
	send(&h, Test_Ping{value = 2})
	testing.expect_value(t, sent_count(&h), 2)
	clear_sent(&h)
	testing.expect_value(t, sent_count(&h), 0)
}

@(test)
test_find_sent_unordered :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Ping{value = 1})
	send(&h, Test_Ping{value = 2})
	testing.expect_value(t, sent_count(&h), 2)
	pong, idx, ok := find_sent(&h, Test_Pong)
	testing.expect(t, ok, "should find a Test_Pong")
	testing.expect_value(t, idx, 0)
	testing.expect_value(t, pong.value, 2)
	testing.expect_value(t, sent_count(&h), 1)
}

@(test)
test_expect_published :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Publish_Cmd{value = 99})
	pong := expect_published(&h, t, Test_Pong)
	testing.expect_value(t, pong.value, 99)
}

@(test)
test_expect_published_to :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Publish_Cmd{value = 42})
	pong := expect_published_to(&h, t, &test_topic, Test_Pong)
	testing.expect_value(t, pong.value, 42)
}

@(test)
test_expect_no_publishes :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	expect_no_publishes(&h, t)
}

@(test)
test_expect_spawned :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Spawn_Cmd{})
	cap := expect_spawned(&h, t, test_state)
	testing.expect_value(t, cap.name, "spawned-child")
}

@(test)
test_expect_terminated :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Terminate_Cmd{})
	cap := expect_terminated(&h, t)
	testing.expect_value(t, cap.pid, u64(1))
}

@(test)
test_expect_terminated_pid :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Terminate_Cmd{})
	cap := expect_terminated_pid(&h, t, actod.PID(1))
	testing.expect_value(t, cap.reason, ti.Termination_Reason.NORMAL)
}

@(test)
test_expect_broadcast :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Broadcast_Cmd{value = 77})
	pong := expect_broadcast(&h, t, Test_Pong)
	testing.expect_value(t, pong.value, 77)
}

@(test)
test_expect_renamed :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Rename_Cmd{new_name = "new-actor-name"})
	cap := expect_renamed(&h, t)
	testing.expect_value(t, cap.new_name, "new-actor-name")
}

@(test)
test_expect_subscribed_type :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Subscribe_Type_Cmd{})
	cap := expect_subscribed_type(&h, t)
	testing.expect_value(t, cap.actor_type, u8(1))
}

@(test)
test_expect_subscribed_topic :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	send(&h, Test_Subscribe_Topic_Cmd{})
	cap := expect_subscribed_topic(&h, t, &test_topic)
	testing.expect(t, cap.topic == &test_topic, "topic should match")
}

@(test)
test_topic_subscribers_are_the_declared_ones :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	add_topic_sub(&h, &test_topic, actod.PID(50))
	add_topic_sub(&h, &other_topic, actod.PID(70))
	add_topic_sub(&h, &test_topic, actod.PID(60))
	send(&h, Test_List_Topic_Subscribers_Cmd{})
	s := get_state(&h)
	testing.expectf(
		t,
		s.topic_subscribers_listed == 2 &&
		s.topic_subscribers[0] == actod.PID(50) &&
		s.topic_subscribers[1] == actod.PID(60),
		"want 50 and 60 listed, got %v",
		s.topic_subscribers[:s.topic_subscribers_listed],
	)
}

@(test)
test_topic_subscribers_of_an_undeclared_topic_fail_the_test :: proc(
	t: ^testing.T,
) {
	context.allocator = context.temp_allocator
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	add_topic_sub(&h, &other_topic, actod.PID(70))
	testing.expect_assert_message(t, ti.UNDECLARED_TOPIC_MESSAGE)
	send(&h, Test_List_Topic_Subscribers_Cmd{})
	testing.expect(
		t,
		false,
		"listing an undeclared topic returned instead of failing the test",
	)
}

@(test)
test_a_failed_set_timer_returns_an_error_and_arms_nothing_until_cleared :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)

	fail_set_timer(&h)
	send(&h, Test_Set_Timer_Cmd{})
	testing.expect_value(t, s.timer_err, actod.Send_Error.ACTOR_NOT_FOUND)
	testing.expect_value(t, s.timer_id, u32(0))
	testing.expect_value(t, len(h.timer_capture), 0)

	fail_set_timer(&h, false)
	send(&h, Test_Set_Timer_Cmd{})
	testing.expect_value(t, s.timer_err, actod.Send_Error.OK)
	timer := expect_timer(&h, t)
	testing.expect_value(t, timer.id, s.timer_id)
	testing.expect_value(t, timer.interval, time.Second)
}

@(test)
test_a_send_to_a_failed_pid_returns_its_error_and_captures_nothing_while_other_pids_still_send :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)

	fail_send(&h, actod.PID(50), .RECEIVER_BACKLOGGED)
	send(&h, Test_Ping{value = 1}, from = actod.PID(50))
	testing.expect_value(t, s.pong_err, actod.Send_Error.RECEIVER_BACKLOGGED)
	testing.expect_value(t, len(h.send_capture), 0)

	send(&h, Test_Ping{value = 2}, from = actod.PID(51))
	testing.expect_value(t, s.pong_err, actod.Send_Error.OK)
	testing.expect_value(t, len(h.send_capture), 1)

	fail_send(&h, actod.PID(50), .OK)
	send(&h, Test_Ping{value = 3}, from = actod.PID(50))
	testing.expect_value(t, s.pong_err, actod.Send_Error.OK)
	testing.expect_value(t, len(h.send_capture), 2)
}

@(test)
test_a_send_to_a_failed_parent_returns_its_error_and_captures_nothing :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)
	set_parent(&h, actod.PID(200))

	fail_send(&h, actod.PID(200), .RECEIVER_BACKLOGGED)
	send(&h, Test_Send_Parent_Cmd{value = 1})
	testing.expect_value(t, s.parent_err, actod.Send_Error.RECEIVER_BACKLOGGED)
	testing.expect_value(t, len(h.send_capture), 0)
}

@(test)
test_a_send_to_a_killed_parent_returns_actor_not_found_and_captures_nothing :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)
	set_parent(&h, actod.PID(200))

	kill_pid(&h, actod.PID(200))
	send(&h, Test_Send_Parent_Cmd{value = 1})
	testing.expect_value(t, s.parent_err, actod.Send_Error.ACTOR_NOT_FOUND)
	testing.expect_value(t, len(h.send_capture), 0)
}

@(test)
test_a_send_to_children_stops_at_the_first_failed_child_and_returns_its_error :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)
	add_child(&h, actod.PID(300))
	add_child(&h, actod.PID(301))
	add_child(&h, actod.PID(302))

	fail_send(&h, actod.PID(301), .RECEIVER_BACKLOGGED)
	send(&h, Test_Send_Children_Cmd{value = 5})
	testing.expect_value(
		t,
		s.children_err,
		actod.Send_Error.RECEIVER_BACKLOGGED,
	)
	testing.expect_value(t, sent_count(&h), 1)
	expect_sent_to(&h, t, actod.PID(300), Test_Pong)
}

@(test)
test_a_send_to_killed_children_returns_actor_not_found :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)
	add_child(&h, actod.PID(300))
	kill_pid(&h, actod.PID(300))

	send(&h, Test_Send_Children_Cmd{value = 5})
	testing.expect_value(t, s.children_err, actod.Send_Error.ACTOR_NOT_FOUND)
	testing.expect_value(t, len(h.send_capture), 0)
}

@(test)
test_an_ask_to_a_failed_pid_returns_its_error_and_the_next_ask_keeps_the_first_token :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)

	fail_send(&h, actod.PID(50), .RECEIVER_BACKLOGGED)
	send(&h, Test_Ask_Cmd{to = actod.PID(50)})
	testing.expect_value(t, s.ask_err, actod.Send_Error.RECEIVER_BACKLOGGED)
	testing.expect_value(t, s.ask_token, actod.Ask_Token(0))
	testing.expect_value(t, len(h.send_capture), 0)

	send(&h, Test_Ask_Cmd{to = actod.PID(51)})
	testing.expect_value(t, s.ask_err, actod.Send_Error.OK)
	testing.expect_value(t, s.ask_token, actod.Ask_Token(1))
	testing.expect_value(t, len(h.send_capture), 1)
}

@(test)
test_a_reply_to_a_failed_asker_returns_its_error_and_captures_nothing :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)
	h.intercept.current_ask_token = 7
	h.intercept.current_ask_from = 400

	fail_send(&h, actod.PID(400), .RECEIVER_BACKLOGGED)
	send(&h, Test_Reply_Cmd{})
	testing.expect_value(t, s.reply_err, actod.Send_Error.RECEIVER_BACKLOGGED)
	testing.expect_value(t, len(h.send_capture), 0)
}

@(test)
test_a_reply_to_a_killed_asker_returns_actor_not_found :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)
	h.intercept.current_ask_token = 7
	h.intercept.current_ask_from = 400

	kill_pid(&h, actod.PID(400))
	send(&h, Test_Reply_Cmd{})
	testing.expect_value(t, s.reply_err, actod.Send_Error.ACTOR_NOT_FOUND)
	testing.expect_value(t, len(h.send_capture), 0)
}

@(test)
test_a_failed_spawn_returns_false_and_spawns_nothing_for_names_with_the_prefix_until_cleared :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	s := get_state(&h)

	fail_spawn(&h, "order-")
	send(&h, Test_Spawn_Named_Cmd{name = "order-1", as_child = true})
	testing.expect(t, !s.spawned, "spawn_child of a failing name succeeded")
	testing.expect_value(t, s.spawned_pid, actod.PID(0))
	send(&h, Test_Spawn_Named_Cmd{name = "order-2"})
	testing.expect(t, !s.spawned, "spawn of a failing name succeeded")
	send(
		&h,
		Test_Spawn_Named_Cmd {
			name = "order-4",
			as_child = true,
			sized_mailbox = true,
		},
	)
	testing.expect(
		t,
		!s.spawned,
		"spawn_child with a sized mailbox of a failing name succeeded",
	)
	testing.expect_value(t, len(h.spawn_capture), 0)
	testing.expect_value(t, len(h.children_pids), 0)

	send(&h, Test_Spawn_Named_Cmd{name = "worker", as_child = true})
	testing.expect(t, s.spawned, "a name without the prefix failed to spawn")
	testing.expect_value(t, expect_spawned(&h, t, test_state).name, "worker")

	fail_spawn(&h, "")
	send(&h, Test_Spawn_Named_Cmd{name = "order-3", as_child = true})
	testing.expect(t, s.spawned, "a spawn failed after the switch was cleared")
	testing.expect_value(t, expect_spawned(&h, t, test_state).name, "order-3")
	send(
		&h,
		Test_Spawn_Named_Cmd {
			name = "order-5",
			as_child = true,
			sized_mailbox = true,
		},
	)
	testing.expect(
		t,
		s.spawned,
		"a spawn_child with a sized mailbox failed after the switch was cleared",
	)
	testing.expect_value(t, expect_spawned(&h, t, test_state).name, "order-5")
}

@(test)
test_register_pid_enables_name_send :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	register_pid(&h, "peer", actod.PID(50))
	pid, ok := h.pid_registry["peer"]
	testing.expect(t, ok, "peer should be registered")
	testing.expect_value(t, pid, u64(50))
}

@(test)
test_set_virtual_now :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	now := time.Time {
		_nsec = 5_000_000_000,
	}
	set_virtual_now(&h, now)
	testing.expect_value(t, h.det.virtual_now, now)
}

@(test)
test_advance_time :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	start := time.Time {
		_nsec = 1_000_000_000,
	}
	set_virtual_now(&h, start)
	advance_time(&h, 2 * time.Second)
	expected := time.Time {
		_nsec = 3_000_000_000,
	}
	testing.expect_value(t, h.det.virtual_now, expected)
}

timer_state :: struct {
	ticks:    int,
	timer_id: u32,
}

timer_behaviour := actod.Actor_Behaviour(timer_state) {
	handle_message = proc(s: ^timer_state, from: actod.PID, msg: any) {
		switch v in msg {
		case actod.Timer_Tick:
			if v.id == s.timer_id do s.ticks += 1
		}
	},
	init = proc(s: ^timer_state) {
		id, _ := actod.set_timer(1 * time.Second, repeat = true)
		s.timer_id = id
	},
}

@(test)
test_fire_timer_delivers_tick :: proc(t: ^testing.T) {
	h := create(timer_state{}, timer_behaviour)
	defer destroy(&h)
	init(&h)
	timer := expect_timer(&h, t)
	fire_timer(&h, timer.id)
	s := get_state(&h)
	testing.expect_value(t, s.ticks, 1)
}

zero_interval_timer_state :: struct {
	refused_id:   u32,
	refused_err:  actod.Send_Error,
	accepted_id:  u32,
	accepted_err: actod.Send_Error,
	ticks:        int,
}

zero_interval_timer_behaviour := actod.Actor_Behaviour(
	zero_interval_timer_state,
) {
	handle_message = proc(
		s: ^zero_interval_timer_state,
		from: actod.PID,
		msg: any,
	) {
		switch v in msg {
		case actod.Timer_Tick:
			if v.id == s.accepted_id do s.ticks += 1
		}
	},
	init = proc(s: ^zero_interval_timer_state) {
		s.refused_id, s.refused_err = actod.set_timer(0, repeat = true)
		s.accepted_id, s.accepted_err = actod.set_timer(
			1 * time.Second,
			repeat = true,
		)
	},
}

@(test)
test_repeating_timer_with_zero_interval_is_refused :: proc(t: ^testing.T) {
	h := create(zero_interval_timer_state{}, zero_interval_timer_behaviour)
	defer destroy(&h)
	init(&h)

	s := get_state(&h)
	testing.expect_value(t, s.refused_err, actod.Send_Error.INVALID_INTERVAL)
	testing.expect_value(t, s.refused_id, u32(0))
	testing.expect_value(t, s.accepted_err, actod.Send_Error.OK)

	timer := expect_timer(&h, t)
	testing.expect_value(t, timer.id, s.accepted_id)
	testing.expect_value(t, len(h.timer_capture), 0)

	fire_timer(&h, timer.id)
	testing.expect_value(t, get_state(&h).ticks, 1)
}

@(test)
test_simulate_child_terminated :: proc(t: ^testing.T) {
	h := create(supervisor_state{}, supervisor_behaviour)
	defer destroy(&h)
	simulate_child_terminated(&h, actod.PID(10), "worker-10", .ABNORMAL, true)
	s := get_state(&h)
	testing.expect_value(t, s.child_terminated_pid, actod.PID(10))
	testing.expect_value(t, s.child_terminated_name, "worker-10")
	testing.expect_value(t, s.term_reason, actod.Termination_Reason.ABNORMAL)
	testing.expect(t, s.will_restart, "will_restart should be true")
}

@(test)
test_simulate_child_started :: proc(t: ^testing.T) {
	h := create(supervisor_state{}, supervisor_behaviour)
	defer destroy(&h)
	simulate_child_started(&h, actod.PID(20))
	s := get_state(&h)
	testing.expect_value(t, s.child_started_pid, actod.PID(20))
}

@(test)
test_simulate_child_restarted :: proc(t: ^testing.T) {
	h := create(supervisor_state{}, supervisor_behaviour)
	defer destroy(&h)
	simulate_child_restarted(&h, actod.PID(30), actod.PID(31), 3)
	s := get_state(&h)
	testing.expect_value(t, s.restarted_old, actod.PID(30))
	testing.expect_value(t, s.restarted_new, actod.PID(31))
	testing.expect_value(t, s.restart_count, 3)
}

@(test)
test_simulate_max_restarts :: proc(t: ^testing.T) {
	h := create(supervisor_state{}, supervisor_behaviour)
	defer destroy(&h)
	simulate_max_restarts(&h, actod.PID(40), "worker-40")
	s := get_state(&h)
	testing.expect_value(t, s.max_restarts_pid, actod.PID(40))
	testing.expect_value(t, s.max_restarts_name, "worker-40")
}

@(test)
test_send_to_parent :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	set_parent(&h, actod.PID(200))
	send(&h, Test_Send_Parent_Cmd{value = 11})
	pong := expect_sent_to(&h, t, actod.PID(200), Test_Pong)
	testing.expect_value(t, pong.value, 11)
}

@(test)
test_send_to_children :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	add_child(&h, actod.PID(300))
	add_child(&h, actod.PID(301))
	send(&h, Test_Send_Children_Cmd{value = 22})
	testing.expect_value(t, sent_count(&h), 2)
	pong1 := expect_sent_to(&h, t, actod.PID(300), Test_Pong)
	testing.expect_value(t, pong1.value, 22)
	pong2 := expect_sent_to(&h, t, actod.PID(301), Test_Pong)
	testing.expect_value(t, pong2.value, 22)
}

@(test)
test_terminate_callback :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	terminate(&h)
	s := get_state(&h)
	testing.expect(t, s.terminate_called, "terminate should have been called")
}

@(test)
test_captures_own_their_strings :: proc(t: ^testing.T) {
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	h.intercept.current_ask_token = 7
	h.intercept.current_ask_from = 400
	_ = strings.clone("gives the temp arena a block", context.temp_allocator)
	send(&h, Test_Send_Temp_Text_Cmd{})
	_ = strings.repeat("x", 256, context.temp_allocator)

	captured := [?]Test_Text {
		expect_sent(&h, t, Test_Text),
		expect_sent(&h, t, Test_Text),
		expect_sent_to(&h, t, actod.PID(400), Test_Text),
		expect_broadcast(&h, t, Test_Text),
		expect_published_to(&h, t, &test_topic, Test_Text),
	}
	for text in captured {
		testing.expect_value(t, text.text, "text from temp memory")
		testing.expect_value(t, string(text.bytes), "bytes from temp memory")
	}
}

Poisoning_Allocator :: struct {
	backing: runtime.Allocator,
	sizes:   map[rawptr]int,
	freed:   [dynamic]rawptr,
}

poisoning_allocator_proc :: proc(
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
	poisoner := cast(^Poisoning_Allocator)allocator_data
	if mode == .Free {
		if block_size, known := poisoner.sizes[old_memory]; known {
			mem.set(old_memory, 'x', block_size)
			delete_key(&poisoner.sizes, old_memory)
			append(&poisoner.freed, old_memory)
			return nil, nil
		}
	}
	result, err := poisoner.backing.procedure(
		poisoner.backing.data,
		mode,
		size,
		alignment,
		old_memory,
		old_size,
		loc,
	)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		poisoner.sizes[raw_data(result)] = len(result)
	case .Resize, .Resize_Non_Zeroed:
		delete_key(&poisoner.sizes, old_memory)
		poisoner.sizes[raw_data(result)] = len(result)
	}
	return result, err
}

release_poisoned :: proc(poisoner: ^Poisoning_Allocator) {
	for block in poisoner.freed do free(block, poisoner.backing)
	delete(poisoner.freed)
	delete(poisoner.sizes)
}

@(test)
test_taken_captures_stay_valid_until_destroy :: proc(t: ^testing.T) {
	poisoner := Poisoning_Allocator {
		backing = context.allocator,
		sizes   = make(map[rawptr]int, allocator = context.allocator),
		freed   = make([dynamic]rawptr, allocator = context.allocator),
	}
	defer release_poisoned(&poisoner)
	context.allocator = runtime.Allocator {
		procedure = poisoning_allocator_proc,
		data      = &poisoner,
	}
	h := create(test_state{}, test_behaviour)
	defer destroy(&h)
	h.intercept.current_ask_token = 7
	h.intercept.current_ask_from = 400
	send(&h, Test_Send_Temp_Text_Cmd{})
	send(&h, Test_Send_Temp_Text_Cmd{})

	found, _, _ := find_sent(&h, Test_Text)
	taken := [?]Test_Text {
		expect_sent(&h, t, Test_Text),
		found,
		expect_sent_to(&h, t, actod.PID(400), Test_Text),
		expect_sent_where(
			&h,
			t,
			Test_Text,
			proc(_: Test_Text) -> bool {return true},
		),
		expect_published(&h, t, Test_Text),
		expect_published_to(&h, t, &test_topic, Test_Text),
		expect_broadcast(&h, t, Test_Text),
	}
	for text in taken {
		testing.expect_value(t, text.text, "text from temp memory")
		testing.expect_value(t, string(text.bytes), "bytes from temp memory")
	}
}

temp_namer_behaviour := actod.Actor_Behaviour(test_state) {
	handle_message = proc(s: ^test_state, from: actod.PID, msg: any) {
		_, _ = actod.spawn_child(
			strings.concatenate({"worker-", "7"}, context.temp_allocator),
			test_state{},
			test_behaviour,
		)
		actod.self_rename(
			strings.concatenate({"renamed-", "7"}, context.temp_allocator),
		)
	},
}

@(test)
test_captured_names_outlive_the_temp_memory_they_were_made_in :: proc(
	t: ^testing.T,
) {
	h := create(test_state{}, temp_namer_behaviour)
	defer destroy(&h)

	send(&h, Test_Ping{value = 1})
	free_all(context.temp_allocator)

	testing.expect_value(t, expect_spawned(&h, t, test_state).name, "worker-7")
	testing.expect_value(t, expect_renamed(&h, t).new_name, "renamed-7")
}

Temp_Keeper :: struct {
	kept: string,
}

temp_keeper_behaviour := actod.Actor_Behaviour(Temp_Keeper) {
	init = proc(s: ^Temp_Keeper) {
		s.kept = strings.clone("kept in init", context.temp_allocator)
	},
	handle_message = proc(s: ^Temp_Keeper, from: actod.PID, msg: any) {
		s.kept = strings.clone("kept in a message", context.temp_allocator)
	},
	terminate = proc(s: ^Temp_Keeper) {
		s.kept = strings.clone("kept in terminate", context.temp_allocator)
	},
	on_child_started = proc(s: ^Temp_Keeper, child: actod.PID) {
		s.kept = strings.clone(
			"kept in on_child_started",
			context.temp_allocator,
		)
	},
	on_child_terminated = proc(
		s: ^Temp_Keeper,
		child: actod.PID,
		child_name: string,
		reason: actod.Termination_Reason,
		will_restart: bool,
	) {
		s.kept = strings.clone(
			"kept in on_child_terminated",
			context.temp_allocator,
		)
	},
	on_child_restarted = proc(
		s: ^Temp_Keeper,
		old_pid: actod.PID,
		new_pid: actod.PID,
		restart_count: int,
	) {
		s.kept = strings.clone(
			"kept in on_child_restarted",
			context.temp_allocator,
		)
	},
	on_max_restarts_exceeded = proc(
		s: ^Temp_Keeper,
		child: actod.PID,
		child_name: string,
	) {
		s.kept = strings.clone(
			"kept in on_max_restarts_exceeded",
			context.temp_allocator,
		)
	},
}

@(test)
test_harness_frees_a_handlers_temp_memory_when_it_returns :: proc(
	t: ^testing.T,
) {
	h := create(Temp_Keeper{}, temp_keeper_behaviour)
	defer destroy(&h)
	temp := &runtime.global_default_temp_allocator_data.arena
	_ = strings.clone("gives the temp arena a block", context.temp_allocator)
	before := temp.total_used

	init(&h)
	testing.expect_value(t, temp.total_used, before)
	send(&h, Test_Ping{value = 1})
	testing.expect_value(t, temp.total_used, before)
	fire_timer(&h, 1)
	testing.expect_value(t, temp.total_used, before)
	simulate_child_started(&h, 7)
	testing.expect_value(t, temp.total_used, before)
	simulate_child_terminated(&h, 7, "child", .ABNORMAL, true)
	testing.expect_value(t, temp.total_used, before)
	simulate_child_restarted(&h, 7, 8, 1)
	testing.expect_value(t, temp.total_used, before)
	simulate_max_restarts(&h, 8, "child")
	testing.expect_value(t, temp.total_used, before)
	terminate(&h)
	testing.expect_value(t, temp.total_used, before)
	testing.expect(
		t,
		get_state(&h).kept != "kept in terminate",
		"temp memory a handler kept past its return was still readable",
	)
}
