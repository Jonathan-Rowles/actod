package integration

import "../actod"
import "base:runtime"
import "core:log"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

ORIGIN_PIN_TARGET_NAME :: "actor_origin_pin_target"
ORIGIN_PIN_SEND_ATTEMPTS :: 1000

Held_Origin_Sender :: struct {
	using parked: Parked_Sender,
	result:       actod.Send_Error,
	give_up_line: string,
	allocator:    runtime.Allocator,
}

origin_target_gate: sync.Sema

Stalled_Target :: struct {
	released: bool,
}

stalled_target_behaviour := actod.Actor_Behaviour(Stalled_Target) {
	handle_message = proc(d: ^Stalled_Target, from: actod.PID, msg: any) {
		if d.released do return
		d.released = true
		_ = sync.sema_wait_with_timeout(
			&origin_target_gate,
			scaled_timeout(PAYLOAD_PIN_PARK_BUDGET),
		)
	},
}

capture_give_up_line :: proc(
	data: rawptr,
	level: log.Level,
	text: string,
	options: log.Options,
	location := #caller_location,
) {
	sender := cast(^Held_Origin_Sender)data
	if level != .Error do return
	sender.give_up_line = strings.clone(text, sender.allocator)
}

held_origin_sender_proc :: proc(data: rawptr) {
	sender := cast(^Held_Origin_Sender)data
	context.logger = log.Logger {
		procedure    = capture_give_up_line,
		data         = sender,
		lowest_level = .Error,
	}
	for _ in 0 ..< ORIGIN_PIN_SEND_ATTEMPTS {
		sender.result = actod.send_message(sender.to, u64(0xC0FFEE))
		if sender.result != .OK do return
	}
}

test_actor_origin_holds_reclaim_pin_across_target_reuse :: proc(
	t: ^testing.T,
) {
	origin_target_gate = {}
	pid, ok := actod.spawn(
		ORIGIN_PIN_TARGET_NAME,
		Stalled_Target{},
		stalled_target_behaviour,
		actod.make_actor_config(use_dedicated_os_thread = true),
	)
	if !expect(t, ok, "spawn the stalled target") do return
	defer sync.sema_post(&origin_target_gate)
	actor_ptr, _ := actod.get(&actod.NODE.actor_registry, pid)
	if !expect(t, actor_ptr != nil, "the stalled target is registered") do return

	sender := new(Held_Origin_Sender)
	defer free(sender)
	sender.to = pid
	sender.allocator = context.allocator
	defer delete(sender.give_up_line)
	parked_sender = sender
	actod.actor_origin_looked_up_hook = park_sender_after_lookup
	defer {
		actod.actor_origin_looked_up_hook = nil
		parked_sender = nil
	}

	sender_thread := thread.create_and_start_with_data(
		sender,
		held_origin_sender_proc,
	)
	defer if sender_thread != nil do release_parked_sender(t, sender, &sender_thread)
	if !expect(
		t,
		sync.sema_wait_with_timeout(
			&sender.looked_up,
			scaled_timeout(5 * time.Second),
		),
		"the sender gave up and reached actor_origin",
	) {
		return
	}

	sync.sema_post(&origin_target_gate)
	expect(
		t,
		actod.terminate_actor(pid, .SHUTDOWN),
		"terminate the stalled target",
	)
	retired := proc(state: rawptr) -> bool {return actor_is_retired_and_kept(
			state,
		)}
	if !expect(
		t,
		poll_until(retired, actor_ptr, 2 * time.Second),
		"the target was retired and kept while the sender was inside actor_origin",
	) {
		return
	}

	for round in 0 ..< PAYLOAD_PIN_RECLAIM_ROUNDS {
		churn_replacement_actors(t, round)
		actod.reclaim_scan()
	}

	if !expect(
		t,
		actor_is_retired_and_kept(actor_ptr),
		"the target was freed while a dedicated-thread sender was inside actor_origin",
	) {
		return
	}

	release_parked_sender(t, sender, &sender_thread)

	expect_value(t, sender.result, actod.Send_Error.RECEIVER_BACKLOGGED)
	expectf(
		t,
		strings.contains(
			sender.give_up_line,
			"'" + ORIGIN_PIN_TARGET_NAME + "' (PID ",
		) &&
		strings.contains(sender.give_up_line, "actor_origin_pin_test.odin:"),
		"the give-up log did not name the target and its spawn site: %q",
		sender.give_up_line,
	)

	freed := proc(state: rawptr) -> bool {
		actod.reclaim_scan()
		return !actor_is_retired_and_kept(state)
	}
	expect(
		t,
		poll_until(freed, actor_ptr, 2 * time.Second),
		"the target was freed once the sender released its pin",
	)
}
