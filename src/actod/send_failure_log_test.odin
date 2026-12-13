package actod

import "../../test_harness/ti"
import "../pkgs/coro"
import "core:log"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
Fill_Report :: struct {
	size: int,
}

@(private = "file")
Fill_Report_Page :: struct {
	levels: [8]int,
}

@(test)
test_a_failed_local_send_names_the_message_type :: proc(t: ^testing.T) {
	actor := new(Actor)
	defer free(actor)
	msg: Message
	msg.inline_type = Fill_Report

	line: Captured_Line
	defer delete(line.text)
	previous := context.logger
	context.logger = capture_line(&line)
	err := retry_local_send(actor, msg, PID(0))
	context.logger = previous

	testing.expect_value(t, err, Send_Error.RECEIVER_BACKLOGGED)
	testing.expect(
		t,
		strings.contains(line.text, "Fill_Report"),
		"the failed-send line names the message type",
	)
}

@(test)
test_every_failed_allocation_names_the_message_type :: proc(t: ^testing.T) {
	pool: Pool
	pool_init(&pool, context.allocator, 128, 4)

	for kind in Alloc_Error {
		if kind == .OK do continue
		line: Captured_Line
		previous := context.logger
		context.logger = capture_line(&line)
		err := report_alloc_error(kind, 256, &pool, PID(0), Fill_Report)
		context.logger = previous

		testing.expect(
			t,
			err != Send_Error.OK,
			"a failed allocation is an error",
		)
		testing.expectf(
			t,
			strings.contains(line.text, "send of ") &&
			strings.contains(line.text, "Fill_Report"),
			"%v: the failed-send line names the message type: %q",
			kind,
			line.text,
		)
		delete(line.text)
	}
}

@(private = "file")
Stuck_Receiver :: struct {
	registry: ^PID_Map(rawptr, PID),
	saved:    PID_Map(rawptr, PID),
	receiver: ^Actor,
	entries:  []Entry(Message),
}

@(private = "file")
open_stuck_receiver :: proc(
	t: ^testing.T,
	s: ^Stuck_Receiver,
	slots: int,
	page_size: int = NODE.config.actor_config.page_size,
	max_pages: int = DEFAULT_MAIL_BOX_SIZE +
	SYSTEM_MAILBOX_SIZE +
	LOCAL_MAILBOX_SIZE,
) -> PID {
	sync.lock(&global_registry_swap_mutex)
	s.registry = make_test_registry()
	clear(s.registry)
	s.saved = NODE.actor_registry
	NODE.actor_registry = s.registry^

	s.receiver = new(Actor)
	s.entries = make([]Entry(Message), slots)
	mpsc_init_external(&s.receiver.mailbox, s.entries, entries_zeroed = true)
	pool_init(&s.receiver.pool, context.allocator, page_size, max_pages)
	s.receiver.state = .RUNNING
	s.receiver.name = "stuck"
	s.receiver.published_name = &s.receiver.name
	pid, added := add(&NODE.actor_registry, rawptr(s.receiver), "stuck")
	testing.expect(t, added, "the receiver registers")
	return pid
}

@(private = "file")
close_stuck_receiver :: proc(s: ^Stuck_Receiver) {
	cleanup_pool(&s.receiver.pool)
	if s.receiver.local_buf != nil do free(s.receiver.local_buf)
	free(s.receiver)
	delete(s.entries)
	NODE.actor_registry = s.saved
	free(s.registry)
	sync.unlock(&global_registry_swap_mutex)
}

@(private = "file")
Blocked_Send :: struct {
	handle:    Pooled_Actor_Handle,
	allocator: mem.Allocator,
	to:        PID,
	send:      proc(to: PID) -> Send_Error,
	err:       Send_Error,
	line:      Captured_Line,
}

@(private = "file")
start_blocked_send :: proc(
	t: ^testing.T,
	b: ^Blocked_Send,
	send: proc(to: PID) -> Send_Error,
	to: PID,
) -> ^coro.Coro {
	b.allocator = context.allocator
	b.send = send
	b.to = to
	desc := coro.desc_init(proc(co: ^coro.Coro) {
			b := cast(^Blocked_Send)coro.get_user_data(co)
			context.allocator = b.allocator
			context.logger = capture_line(&b.line)
			b.err = b.send(b.to)
		}, 256 * 1024)
	desc.user_data = b
	co, created := coro.create(&desc)
	testing.expect_value(t, created, coro.Result.Success)
	return co
}

@(private = "file")
resume_blocked_send :: proc(t: ^testing.T, co: ^coro.Coro, want: coro.State) {
	testing.expect_value(t, coro.resume(co), coro.Result.Success)
	testing.expect_value(t, coro.status(co), want)
}

@(private = "file")
BLOCKED_CLOCK_START :: 1_000_000_000

@(private = "file")
expect_line_names :: proc(t: ^testing.T, b: ^Blocked_Send, parts: ..string) {
	for part in parts {
		testing.expectf(
			t,
			strings.contains(b.line.text, part),
			"the line should contain %q: %q",
			part,
			b.line.text,
		)
	}
}

@(private = "file")
send_fill_report :: proc(to: PID) -> Send_Error {
	return send_message(to, Fill_Report{})
}

@(private = "file")
send_fill_report_page :: proc(to: PID) -> Send_Error {
	return send_message(to, Fill_Report_Page{})
}

@(private = "file")
retry_fill_report_locally :: proc(to: PID) -> Send_Error {
	actor := cast(^Actor)get(&NODE.actor_registry, to)
	msg: Message
	msg.inline_type = Fill_Report
	return retry_local_send(actor, msg, to)
}

@(test)
test_a_local_send_that_stalls_names_the_message_type :: proc(t: ^testing.T) {
	stuck: Stuck_Receiver
	pid := open_stuck_receiver(t, &stuck, 2)
	defer close_stuck_receiver(&stuck)
	stuck.receiver.local_buf = new([LOCAL_MAILBOX_SIZE]Message)
	stuck.receiver.local_write = LOCAL_MAILBOX_SIZE

	clock := ti.Det_State {
		virtual_tick_ns = BLOCKED_CLOCK_START,
	}
	ti.det = &clock
	defer ti.det = nil

	b: Blocked_Send
	defer delete(b.line.text)
	co := start_blocked_send(t, &b, retry_fill_report_locally, pid)
	defer coro.destroy(co)

	resume_blocked_send(t, co, .Suspended)
	resume_blocked_send(t, co, .Suspended)
	clock.virtual_tick_ns += i64(SEND_STALL_TIMEOUT) + 1
	resume_blocked_send(t, co, .Dead)

	testing.expect_value(t, b.err, Send_Error.RECEIVER_BACKLOGGED)
	expect_line_names(t, &b, "send of Fill_Report to", "making no progress")
}

@(test)
test_a_send_to_a_mailbox_that_does_not_drain_names_the_message_type :: proc(
	t: ^testing.T,
) {
	stuck: Stuck_Receiver
	pid := open_stuck_receiver(t, &stuck, 2)
	defer close_stuck_receiver(&stuck)
	for _ in 0 ..< len(stuck.entries) {
		testing.expect_value(t, send_fill_report(pid), Send_Error.OK)
	}

	clock := ti.Det_State {
		virtual_tick_ns = BLOCKED_CLOCK_START,
	}
	ti.det = &clock
	defer ti.det = nil

	b: Blocked_Send
	defer delete(b.line.text)
	co := start_blocked_send(t, &b, send_fill_report, pid)
	defer coro.destroy(co)

	resume_blocked_send(t, co, .Suspended)
	resume_blocked_send(t, co, .Suspended)
	clock.virtual_tick_ns += i64(SEND_STALL_TIMEOUT) + 1
	resume_blocked_send(t, co, .Dead)

	testing.expect_value(t, b.err, Send_Error.RECEIVER_BACKLOGGED)
	expect_line_names(t, &b, "send of Fill_Report to", "made no progress")
}

@(test)
test_a_send_to_an_exhausted_pool_names_the_message_type :: proc(
	t: ^testing.T,
) {
	stuck: Stuck_Receiver
	pid := open_stuck_receiver(
		t,
		&stuck,
		2,
		NODE.config.actor_config.page_size,
		1,
	)
	defer close_stuck_receiver(&stuck)
	testing.expect_value(t, send_fill_report_page(pid), Send_Error.OK)

	clock := ti.Det_State {
		virtual_tick_ns = BLOCKED_CLOCK_START,
	}
	ti.det = &clock
	defer ti.det = nil

	b: Blocked_Send
	defer delete(b.line.text)
	co := start_blocked_send(t, &b, send_fill_report_page, pid)
	defer coro.destroy(co)

	resume_blocked_send(t, co, .Suspended)
	resume_blocked_send(t, co, .Suspended)
	clock.virtual_tick_ns += i64(SEND_STALL_TIMEOUT) + 1
	resume_blocked_send(t, co, .Dead)

	testing.expect_value(t, b.err, Send_Error.RECEIVER_BACKLOGGED)
	expect_line_names(t, &b, "send of Fill_Report_Page to", "made no progress")
}

@(test)
test_a_send_that_hits_the_blocking_cap_with_nothing_drained_says_the_receiver_made_no_progress :: proc(
	t: ^testing.T,
) {
	stuck: Stuck_Receiver
	pid := open_stuck_receiver(t, &stuck, 2)
	defer close_stuck_receiver(&stuck)
	for _ in 0 ..< len(stuck.entries) {
		testing.expect_value(t, send_fill_report(pid), Send_Error.OK)
	}

	clock := ti.Det_State {
		virtual_tick_ns = BLOCKED_CLOCK_START,
	}
	ti.det = &clock
	defer ti.det = nil

	b: Blocked_Send
	defer delete(b.line.text)
	co := start_blocked_send(t, &b, send_fill_report, pid)
	defer coro.destroy(co)

	resume_blocked_send(t, co, .Suspended)
	clock.virtual_tick_ns += 1
	resume_blocked_send(t, co, .Suspended)
	clock.virtual_tick_ns += i64(SEND_MAX_BLOCK_TIMEOUT)
	resume_blocked_send(t, co, .Dead)

	testing.expect_value(t, b.err, Send_Error.RECEIVER_BACKLOGGED)
	expect_line_names(t, &b, "send of Fill_Report to", "made no progress")
	testing.expect_value(t, b.line.level, log.Level.Error)
}

@(test)
test_a_send_that_hits_the_blocking_cap_names_the_message_type :: proc(
	t: ^testing.T,
) {
	stuck: Stuck_Receiver
	pid := open_stuck_receiver(t, &stuck, 2)
	defer close_stuck_receiver(&stuck)
	for _ in 0 ..< len(stuck.entries) {
		testing.expect_value(t, send_fill_report(pid), Send_Error.OK)
	}

	clock := ti.Det_State {
		virtual_tick_ns = BLOCKED_CLOCK_START,
	}
	ti.det = &clock
	defer ti.det = nil

	b: Blocked_Send
	defer delete(b.line.text)
	co := start_blocked_send(t, &b, send_fill_report, pid)
	defer coro.destroy(co)

	resume_blocked_send(t, co, .Suspended)
	resume_blocked_send(t, co, .Suspended)
	popped: [1]Message
	testing.expect_value(
		t,
		mpsc_pop_batch(&stuck.receiver.mailbox, popped[:]),
		1,
	)
	testing.expect(
		t,
		mpsc_push(&stuck.receiver.mailbox, popped[0]),
		"refilled",
	)
	clock.virtual_tick_ns += i64(SEND_MAX_BLOCK_TIMEOUT) + 1
	resume_blocked_send(t, co, .Dead)

	testing.expect_value(t, b.err, Send_Error.RECEIVER_BACKLOGGED)
	expect_line_names(
		t,
		&b,
		"send of Fill_Report to",
		"could not claim a mailbox slot",
	)
	testing.expect_value(t, b.line.level, log.Level.Debug)
}

@(test)
test_a_typed_send_larger_than_the_page_names_the_message_type :: proc(
	t: ^testing.T,
) {
	stuck: Stuck_Receiver
	pid := open_stuck_receiver(t, &stuck, 2, 64)
	defer close_stuck_receiver(&stuck)

	expect_backlogged_send_names_error(
		t,
		pid,
		Fill_Report_Page{},
		"send of Fill_Report_Page to",
		.MESSAGE_TOO_LARGE,
	)
}

@(test)
test_a_short_network_payload_names_the_message_type :: proc(t: ^testing.T) {
	stuck: Stuck_Receiver
	pid := open_stuck_receiver(t, &stuck, 2)
	defer close_stuck_receiver(&stuck)
	info := Message_Type_Info {
		type_id = Fill_Report,
		name    = "Fill_Report",
		size    = size_of(Fill_Report),
	}

	line: Captured_Line
	defer delete(line.text)
	previous := context.logger
	context.logger = capture_line(&line)
	user_err := send_from_payload(pid, PID(0), nil, &info)
	system_err := send_system_from_payload(pid, PID(0), nil, &info)
	context.logger = previous

	testing.expect_value(t, user_err, Send_Error.NETWORK_ERROR)
	testing.expect_value(t, system_err, Send_Error.NETWORK_ERROR)
	testing.expect_value(
		t,
		strings.count(line.text, "send of Fill_Report to"),
		2,
	)
}

@(private = "file")
expect_backlogged_send_names :: proc(
	t: ^testing.T,
	to: PID,
	content: $T,
	name: string,
) {
	line: Captured_Line
	defer delete(line.text)
	previous := context.logger
	context.logger = capture_line(&line)
	err := send_message(to, content)
	context.logger = previous

	testing.expect_value(t, err, Send_Error.RECEIVER_BACKLOGGED)
	testing.expect(t, strings.contains(line.text, name), line.text)
}

@(test)
test_a_send_to_a_full_mailbox_names_the_message_type :: proc(t: ^testing.T) {
	stuck: Stuck_Receiver
	pid := open_stuck_receiver(t, &stuck, 2)
	defer close_stuck_receiver(&stuck)

	for _ in 0 ..< len(stuck.entries) {
		testing.expect_value(
			t,
			send_message(pid, Fill_Report{}),
			Send_Error.OK,
		)
	}

	expect_backlogged_send_names(
		t,
		pid,
		Fill_Report{},
		"send of Fill_Report to",
	)
	expect_backlogged_send_names(
		t,
		pid,
		Fill_Report_Page{},
		"send of Fill_Report_Page to",
	)
}

@(private = "file")
expect_backlogged_send_names_error :: proc(
	t: ^testing.T,
	to: PID,
	content: $T,
	name: string,
	want: Send_Error,
) {
	line: Captured_Line
	defer delete(line.text)
	previous := context.logger
	context.logger = capture_line(&line)
	err := send_message(to, content)
	context.logger = previous

	testing.expect_value(t, err, want)
	testing.expect(t, strings.contains(line.text, name), line.text)
}
