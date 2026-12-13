package ti

import "base:runtime"
import "core:strings"
import "core:time"

Send_Error :: enum {
	OK = 0,
	ACTOR_NOT_FOUND,
	RECEIVER_BACKLOGGED,
	MESSAGE_TOO_LARGE,
	SYSTEM_SHUTTING_DOWN,
	NETWORK_ERROR,
	NETWORK_RING_FULL, // Ring buffer backpressure
	NODE_NOT_FOUND,
	NODE_DISCONNECTED,
	NOT_ASKED,
	INVALID_INTERVAL,
}

Termination_Reason :: enum {
	NORMAL,
	ABNORMAL,
	SHUTDOWN,
}

@(thread_local)
test_intercept: ^Test_Intercept

@(thread_local)
det: ^Det_State

Det_State :: struct {
	virtual_now:     time.Time,
	virtual_tick_ns: i64,
	rng_state:       u64,
}

Test_Intercept :: struct {
	send_capture:            ^[dynamic]Captured_Send,
	publish_capture:         ^[dynamic]Captured_Publish,
	pid_registry:            ^map[string]u64,
	self_pid:                u64,
	self_name:               string,
	timer_capture:           ^[dynamic]Captured_Timer,
	timer_cancel_capture:    ^[dynamic]u32,
	next_timer_id:           u32,
	fail_set_timer:          bool,
	fail_spawn_prefix:       string,
	fail_send_to:            u64,
	fail_send_error:         Send_Error,
	fail_make:               string,
	spawn_capture:           ^[dynamic]Captured_Spawn,
	terminate_capture:       ^[dynamic]Captured_Terminate,
	broadcast_capture:       ^[dynamic]Captured_Broadcast,
	rename_capture:          ^[dynamic]Captured_Rename,
	subscribe_capture:       ^[dynamic]Captured_Subscribe,
	topic_subscribe_capture: ^[dynamic]Captured_Topic_Subscribe,
	topic_subscribers:       []Topic_Subscribers,
	fail_undeclared_topic:   bool,
	parent_pid:              u64,
	children_pids:           ^[dynamic]u64,
	next_spawn_pid:          u64,
	dead_pids:               ^map[u64]bool,
	next_ask_token:          u64,
	current_ask_token:       u64,
	current_ask_from:        u64,
	current_reply_token:     u64,
	missed_send_names:       ^[dynamic]string,
	kept_names:              ^[dynamic]string,
}

Captured_Send :: struct {
	to:          u64,
	data:        rawptr,
	type_id:     typeid,
	ask_token:   u64,
	ask_timeout: time.Duration,
	is_reply:    bool,
}

Captured_Publish :: struct {
	topic:   rawptr,
	data:    rawptr,
	type_id: typeid,
}

Captured_Timer :: struct {
	id:       u32,
	interval: time.Duration,
	repeat:   bool,
	active:   bool,
}

Captured_Spawn :: struct {
	name:    string,
	type_id: typeid,
}

Captured_Terminate :: struct {
	pid:    u64,
	reason: Termination_Reason,
}

Captured_Broadcast :: struct {
	data:    rawptr,
	type_id: typeid,
}

Captured_Rename :: struct {
	pid:      u64,
	new_name: string,
}

Captured_Subscribe :: struct {
	actor_type: u8,
}

Captured_Topic_Subscribe :: struct {
	topic: rawptr,
}

Message_Copier :: #type proc(
	content: rawptr,
	size: int,
	type_id: typeid,
) -> rawptr

copy_message: Message_Copier

capture :: proc(content: $T) -> rawptr {
	val := content
	return copy_message(&val, size_of(T), T)
}

MAX_TOPIC_SUBSCRIBERS :: 16

UNDECLARED_TOPIC_MESSAGE :: "act.get_topic_subscribers was called under the unit harness for a topic with no declared subscribers; declare them with add_topic_sub before the call"

Topic_Subscribers :: struct {
	topic: rawptr,
	pids:  [MAX_TOPIC_SUBSCRIBERS]u64,
	count: int,
}

send_error_for :: proc(to: u64) -> Send_Error {
	if test_intercept.dead_pids != nil && to in test_intercept.dead_pids^ {
		return .ACTOR_NOT_FOUND
	}
	if test_intercept.fail_send_error != .OK &&
	   to == test_intercept.fail_send_to {
		return test_intercept.fail_send_error
	}
	return .OK
}

intercept_send_message :: proc(to: u64, content: $T) -> (Send_Error, bool) {
	if test_intercept == nil do return {}, false
	if err := send_error_for(to); err != .OK do return err, true
	append(
		test_intercept.send_capture,
		Captured_Send{to = to, data = capture(content), type_id = T},
	)
	return .OK, true
}

intercept_ask :: proc(
	to: u64,
	content: $T,
	timeout: time.Duration,
) -> (
	u64,
	Send_Error,
	bool,
) {
	if test_intercept == nil do return 0, {}, false
	if err := send_error_for(to); err != .OK do return 0, err, true
	test_intercept.next_ask_token += 1
	token := test_intercept.next_ask_token
	append(
		test_intercept.send_capture,
		Captured_Send {
			to = to,
			data = capture(content),
			type_id = T,
			ask_token = token,
			ask_timeout = timeout,
		},
	)
	return token, .OK, true
}

intercept_reply :: proc(content: $T) -> (Send_Error, bool) {
	if test_intercept == nil do return {}, false
	if test_intercept.current_ask_token == 0 do return .NOT_ASKED, true
	if err := send_error_for(test_intercept.current_ask_from); err != .OK {
		return err, true
	}
	append(
		test_intercept.send_capture,
		Captured_Send {
			to = test_intercept.current_ask_from,
			data = capture(content),
			type_id = T,
			ask_token = test_intercept.current_ask_token,
			is_reply = true,
		},
	)
	return .OK, true
}

intercept_replying_to :: proc() -> (u64, bool, bool) {
	if test_intercept == nil do return 0, false, false
	if test_intercept.current_reply_token == 0 do return 0, false, true
	return test_intercept.current_reply_token, true, true
}

intercept_send_self :: proc(content: $T) -> (Send_Error, bool) {
	if test_intercept == nil do return {}, false
	return intercept_send_message(test_intercept.self_pid, content)
}

intercept_send_message_name :: proc(
	to: string,
	content: $T,
) -> (
	Send_Error,
	bool,
) {
	if test_intercept == nil do return {}, false
	for c in to {
		if c == '@' {
			record_missed_send(to)
			return .NODE_NOT_FOUND, true
		}
	}
	if pid, ok := test_intercept.pid_registry[to]; ok {
		return intercept_send_message(pid, content)
	}
	record_missed_send(to)
	return .ACTOR_NOT_FOUND, true
}

record_missed_send :: proc(to: string) {
	names := test_intercept.missed_send_names
	if names == nil do return
	append(names, strings.clone(to, names.allocator))
}

keep_name :: proc(name: string) -> string {
	names := test_intercept.kept_names
	if names == nil do return name
	kept := strings.clone(name, names.allocator)
	append(names, kept)
	return kept
}

intercept_send_message_to_children :: proc(content: $T) -> (Send_Error, bool) {
	if test_intercept == nil do return {}, false
	if test_intercept.children_pids == nil do return .OK, true
	for child_pid in test_intercept.children_pids {
		err, _ := intercept_send_message(child_pid, content)
		if err != .OK do return err, true
	}
	return .OK, true
}

intercept_send_message_to_parent :: proc(content: $T) -> (Send_Error, bool) {
	if test_intercept == nil do return {}, false
	if test_intercept.parent_pid == 0 do return .ACTOR_NOT_FOUND, true
	return intercept_send_message(test_intercept.parent_pid, content)
}

intercept_send_to :: proc(
	actor_name: string,
	node_name: string,
	content: $T,
) -> (
	Send_Error,
	bool,
) {
	if test_intercept == nil do return {}, false
	return .NODE_NOT_FOUND, true
}

intercept_spawn :: proc(
	name: string,
	$T: typeid,
) -> (
	pid: u64,
	spawned: bool,
	intercepted: bool,
) {
	if test_intercept == nil do return 0, false, false
	if spawn_set_to_fail(name) do return 0, false, true
	test_intercept.next_spawn_pid += 1
	pid = test_intercept.next_spawn_pid
	append(
		test_intercept.spawn_capture,
		Captured_Spawn{name = keep_name(name), type_id = T},
	)
	return pid, true, true
}

spawn_set_to_fail :: proc(name: string) -> bool {
	prefix := test_intercept.fail_spawn_prefix
	return prefix != "" && strings.has_prefix(name, prefix)
}

make_set_to_fail :: proc(name: string) -> bool {
	if test_intercept == nil do return false
	return test_intercept.fail_make != "" && test_intercept.fail_make == name
}

intercept_spawn_child :: proc(
	name: string,
	$T: typeid,
) -> (
	pid: u64,
	spawned: bool,
	intercepted: bool,
) {
	if test_intercept == nil do return 0, false, false
	if spawn_set_to_fail(name) do return 0, false, true
	test_intercept.next_spawn_pid += 1
	pid = test_intercept.next_spawn_pid
	append(
		test_intercept.spawn_capture,
		Captured_Spawn{name = keep_name(name), type_id = T},
	)
	if test_intercept.children_pids != nil {
		append(test_intercept.children_pids, pid)
	}
	return pid, true, true
}

intercept_self_terminate :: proc(reason: Termination_Reason) -> bool {
	if test_intercept == nil do return false
	append(
		test_intercept.terminate_capture,
		Captured_Terminate{pid = test_intercept.self_pid, reason = reason},
	)
	return true
}

intercept_terminate_actor :: proc(
	to: u64,
	reason: Termination_Reason,
) -> bool {
	if test_intercept == nil do return false
	append(
		test_intercept.terminate_capture,
		Captured_Terminate{pid = to, reason = reason},
	)
	return true
}

intercept_broadcast :: proc(content: $T) -> bool {
	if test_intercept == nil do return false
	append(
		test_intercept.broadcast_capture,
		Captured_Broadcast{data = capture(content), type_id = T},
	)
	return true
}

intercept_subscribe_type :: proc(actor_type: u8) -> bool {
	if test_intercept == nil do return false
	append(
		test_intercept.subscribe_capture,
		Captured_Subscribe{actor_type = actor_type},
	)
	return true
}

intercept_subscribe_topic :: proc(topic: rawptr) -> bool {
	if test_intercept == nil do return false
	append(
		test_intercept.topic_subscribe_capture,
		Captured_Topic_Subscribe{topic = topic},
	)
	return true
}

intercept_get_topic_subscribers :: proc(
	topic: rawptr,
	out: []u64,
	loc: runtime.Source_Code_Location,
) -> (
	int,
	bool,
) {
	if test_intercept == nil do return 0, false
	for &subscribers in test_intercept.topic_subscribers {
		if subscribers.topic != topic do continue
		return copy(out, subscribers.pids[:subscribers.count]), true
	}
	if test_intercept.fail_undeclared_topic do panic(UNDECLARED_TOPIC_MESSAGE, loc)
	return 0, true
}

intercept_rename_actor :: proc(pid: u64, new_name: string) -> bool {
	if test_intercept == nil do return false
	append(
		test_intercept.rename_capture,
		Captured_Rename{pid = pid, new_name = keep_name(new_name)},
	)
	return true
}

intercept_self_rename :: proc(new_name: string) -> bool {
	if test_intercept == nil do return false
	return intercept_rename_actor(test_intercept.self_pid, new_name)
}

intercept_get_actor_pid :: proc(name: string) -> (u64, bool, bool) {
	if test_intercept == nil do return 0, false, false
	if pid, ok := test_intercept.pid_registry[name]; ok {
		return pid, true, true
	}
	return 0, false, true
}

intercept_get_self_pid :: proc() -> (u64, bool) {
	if test_intercept == nil do return 0, false
	return test_intercept.self_pid, true
}

intercept_get_self_name :: proc() -> (string, bool) {
	if test_intercept == nil do return "", false
	return test_intercept.self_name, true
}

intercept_set_timer :: proc(
	interval: time.Duration,
	repeat: bool,
) -> (
	u32,
	Send_Error,
	bool,
) {
	if test_intercept == nil do return 0, {}, false
	if test_intercept.fail_set_timer do return 0, .ACTOR_NOT_FOUND, true
	if repeat && interval <= 0 do return 0, .INVALID_INTERVAL, true
	test_intercept.next_timer_id += 1
	id := test_intercept.next_timer_id
	append(
		test_intercept.timer_capture,
		Captured_Timer {
			id = id,
			interval = interval,
			repeat = repeat,
			active = true,
		},
	)
	return id, .OK, true
}

intercept_publish :: proc(topic: rawptr, content: $T) -> bool {
	if test_intercept == nil do return false
	append(
		test_intercept.publish_capture,
		Captured_Publish{topic = topic, data = capture(content), type_id = T},
	)
	return true
}

intercept_cancel_timer :: proc(id: u32) -> (Send_Error, bool) {
	if test_intercept == nil do return {}, false
	for &t in test_intercept.timer_capture {
		if t.id == id {
			t.active = false
			break
		}
	}
	if test_intercept.timer_cancel_capture != nil do append(test_intercept.timer_cancel_capture, id)
	return .OK, true
}

intercept_now :: proc() -> (time.Time, bool) {
	if det == nil do return {}, false
	if det.virtual_now == {} do return {}, false
	return det.virtual_now, true
}

intercept_rand_bytes :: proc(buf: []byte) -> bool {
	d := det
	if d == nil || d.rng_state == 0 do return false
	for i in 0 ..< len(buf) {
		d.rng_state = d.rng_state * 6364136223846793005 + 1442695040888963407
		buf[i] = u8(d.rng_state >> 33)
	}
	return true
}

intercept_tick_now :: proc() -> (time.Tick, bool) {
	d := det
	if d == nil || d.virtual_tick_ns == 0 do return {}, false
	return time.Tick{_nsec = d.virtual_tick_ns}, true
}

intercept_sleep :: proc(dur: time.Duration) -> bool {
	d := det
	if d == nil || d.virtual_tick_ns == 0 do return false
	d.virtual_tick_ns += i64(dur)
	if d.virtual_now != {} {
		d.virtual_now = time.time_add(d.virtual_now, dur)
	}
	return true
}
