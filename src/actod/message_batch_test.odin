package actod

import "../../test_harness/ti"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
Batchless_Actor :: struct {
	actor:          Actor,
	user_entries:   []Entry(Message),
	system_entries: []Entry(Message),
}

@(private = "file")
make_batchless_actor :: proc() -> ^Batchless_Actor {
	f := new(Batchless_Actor)
	f.user_entries = make([]Entry(Message), 2)
	f.system_entries = make([]Entry(Message), 2)
	mpsc_init_external(&f.actor.mailbox, f.user_entries, entries_zeroed = true)
	mpsc_init_external(
		&f.actor.system_mailbox,
		f.system_entries,
		entries_zeroed = true,
	)
	f.actor.name = "batchless"
	f.actor.state = .RUNNING
	return f
}

@(private = "file")
destroy_batchless_actor :: proc(f: ^Batchless_Actor) {
	delete(f.user_entries)
	delete(f.system_entries)
	free(f)
}

@(test)
test_an_actor_whose_arena_is_full_before_its_first_message_stops_instead_of_trapping :: proc(
	t: ^testing.T,
) {
	f := make_batchless_actor()
	defer destroy_batchless_actor(f)
	ctx := message_processing_context_init(&f.actor, context.allocator)

	msg: Message
	msg.inline_type = int
	testing.expect(t, mpsc_push(&f.actor.mailbox, msg))

	intercept := ti.Test_Intercept {
		fail_make = "message batch",
	}
	line: Captured_Line
	defer delete(line.text)
	previous := context.logger
	context.logger = capture_line(&line)
	defer context.logger = previous
	ti.test_intercept = &intercept
	user_continues := process_user_mailboxes(&f.actor, &ctx)
	ti.test_intercept = nil

	testing.expect(t, !user_continues, "the actor must stop, not trap")
	testing.expect_value(
		t,
		sync.atomic_load(&f.actor.state),
		Actor_State.STOPPING,
	)
	testing.expect_value(
		t,
		f.actor.termination_reason,
		Termination_Reason.INTERNAL_ERROR,
	)
	testing.expect_value(t, mpsc_size(&f.actor.mailbox), 1)
	testing.expect_value(t, ctx.message_batch == nil, true)

	f.actor.state = .RUNNING
	testing.expect(t, mpsc_push(&f.actor.system_mailbox, msg))
	ti.test_intercept = &intercept
	system_continues := process_system_mailbox(&f.actor, &ctx)
	ti.test_intercept = nil

	testing.expect(t, !system_continues, "the actor must stop, not trap")
	testing.expect_value(
		t,
		sync.atomic_load(&f.actor.state),
		Actor_State.STOPPING,
	)
	testing.expect_value(
		t,
		f.actor.termination_reason,
		Termination_Reason.INTERNAL_ERROR,
	)

	f.actor.state = .RUNNING
	f.actor.local_write = 1
	ti.test_intercept = &intercept
	local_continues := process_user_mailboxes(&f.actor, &ctx)
	ti.test_intercept = nil

	testing.expect(t, !local_continues, "the actor must stop, not trap")
	testing.expect_value(t, f.actor.local_read, 0)
	testing.expect_value(t, f.actor.local_write, 1)
	testing.expect(
		t,
		strings.contains(line.text, "batchless stops: its arena is full"),
		line.text,
	)
}

@(test)
test_an_actor_told_to_terminate_with_a_full_arena_stops_with_the_reason_it_was_given :: proc(
	t: ^testing.T,
) {
	f := make_batchless_actor()
	defer destroy_batchless_actor(f)
	ctx := message_processing_context_init(&f.actor, context.allocator)

	other: Message
	other.inline_type = int
	testing.expect(t, mpsc_push(&f.actor.system_mailbox, other))
	terminate: Message
	terminate.inline_type = Terminate
	(^Terminate)(&terminate.inline_data).reason = .SHUTDOWN
	testing.expect(t, mpsc_push(&f.actor.system_mailbox, terminate))

	intercept := ti.Test_Intercept {
		fail_make = "message batch",
	}
	line: Captured_Line
	defer delete(line.text)
	previous := context.logger
	context.logger = capture_line(&line)
	defer context.logger = previous
	ti.test_intercept = &intercept
	continues := process_system_mailbox(&f.actor, &ctx)
	ti.test_intercept = nil

	testing.expect(t, !continues, "the actor must stop")
	testing.expect_value(
		t,
		f.actor.termination_reason,
		Termination_Reason.SHUTDOWN,
	)
}

@(test)
test_a_same_worker_send_to_an_actor_whose_arena_is_full_goes_to_its_shared_mailbox :: proc(
	t: ^testing.T,
) {
	f := make_batchless_actor()
	defer destroy_batchless_actor(f)
	too_small: [16]byte
	full: mem.Arena
	mem.arena_init(&full, too_small[:])
	f.actor.allocator = mem.arena_allocator(&full)

	worker: Worker
	handle := Pooled_Actor_Handle {
		home_worker = &worker,
	}
	f.actor.pool_handle = &handle
	previous_worker := current_worker
	current_worker = &worker
	defer current_worker = previous_worker

	msg: Message
	msg.inline_type = int
	testing.expect_value(
		t,
		push_to_mailbox(&f.actor, msg, PID(0)),
		Send_Error.OK,
	)
	testing.expect_value(t, mpsc_size(&f.actor.mailbox), 1)
	testing.expect_value(t, f.actor.local_write, 0)
	testing.expect(t, worker.runnext == &handle, "the receiver is woken")
}
