package actod

import "core:mem"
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

@(private = "file")
Batch_Counter :: struct {
	messages: int,
}

@(private = "file")
count_batch_message :: proc(data: ^Batch_Counter, from: PID, content: any) {
	data.messages += 1
}

@(private = "file")
open_actor_that_cannot_hold_a_batch :: proc(
	t: ^testing.T,
	h: ^Runtime_Actor,
) -> bool {
	opened := runtime_actor_open(
		t,
		h,
		"batchless",
		Batch_Counter{},
		Actor_Behaviour(Batch_Counter){handle_message = count_batch_message},
		"batchless stops: its arena is full",
	)
	h.intercept.fail_make = "message batch"
	return opened
}

@(private = "file")
expect_stopped_without_a_batch :: proc(
	t: ^testing.T,
	h: ^Runtime_Actor,
	reason: Termination_Reason,
) {
	testing.expect_value(t, h.ending, Runtime_Ending.Without_Idle)
	testing.expect_value(t, h.snapshot.state, Actor_State.THREAD_STOPPED)
	testing.expect_value(t, h.snapshot.reason, reason)
	testing.expect_value(t, h.owned_seen, 1)
	testing.expect_value(t, runtime_actor_data(h, Batch_Counter).messages, 0)
	testing.expect(t, h.actor.msg_ctx.message_batch == nil)
}

@(test)
test_a_mailbox_message_to_an_actor_whose_arena_is_full_stops_it_instead_of_trapping :: proc(
	t: ^testing.T,
) {
	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	if !open_actor_that_cannot_hold_a_batch(t, &h) do return
	testing.expect_value(t, runtime_actor_queue(&h, 1), Send_Error.OK)
	runtime_actor_run(&h)

	expect_stopped_without_a_batch(t, &h, .INTERNAL_ERROR)
	testing.expect_value(t, mpsc_size(&h.actor.mailbox), 1)
}

@(test)
test_a_system_message_to_an_actor_whose_arena_is_full_stops_it_instead_of_trapping :: proc(
	t: ^testing.T,
) {
	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	if !open_actor_that_cannot_hold_a_batch(t, &h) do return
	testing.expect_value(
		t,
		runtime_actor_queue(&h, Rename_Actor{new_name = "other"}),
		Send_Error.OK,
	)
	runtime_actor_run(&h)

	expect_stopped_without_a_batch(t, &h, .INTERNAL_ERROR)
}

@(test)
test_a_same_worker_message_to_an_actor_whose_arena_is_full_stops_it_instead_of_trapping :: proc(
	t: ^testing.T,
) {
	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	if !open_actor_that_cannot_hold_a_batch(t, &h) do return
	push_to_local_ring(h.actor, inline_message(1))
	runtime_actor_run(&h)

	expect_stopped_without_a_batch(t, &h, .INTERNAL_ERROR)
	testing.expect_value(t, h.actor.local_read, 0)
	testing.expect_value(t, h.actor.local_write, 1)
}

@(test)
test_an_actor_told_to_terminate_with_a_full_arena_stops_with_the_reason_it_was_given :: proc(
	t: ^testing.T,
) {
	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	if !open_actor_that_cannot_hold_a_batch(t, &h) do return
	testing.expect_value(
		t,
		runtime_actor_queue(&h, Rename_Actor{new_name = "other"}),
		Send_Error.OK,
	)
	testing.expect_value(
		t,
		runtime_actor_queue(&h, Terminate{reason = .SHUTDOWN}),
		Send_Error.OK,
	)
	runtime_actor_run(&h)

	expect_stopped_without_a_batch(t, &h, .SHUTDOWN)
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
