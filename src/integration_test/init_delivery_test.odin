package integration

import "../actod"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

HELD_INIT_PAYLOAD :: u64(0xC0FFEE)

Held_Init :: struct {
	entered:  sync.Sema,
	release:  sync.Sema,
	pid:      actod.PID,
	received: u64,
}

Held_Init_Data :: struct {
	held: ^Held_Init,
}

Held_Init_Behaviour :: actod.Actor_Behaviour(Held_Init_Data) {
	init = proc(data: ^Held_Init_Data) {
		data.held.pid = actod.get_self_pid()
		sync.sema_post(&data.held.entered)
		_ = sync.sema_wait_with_timeout(
			&data.held.release,
			scaled_timeout(10 * time.Second),
		)
	},
	handle_message = proc(data: ^Held_Init_Data, from: actod.PID, msg: any) {
		if value, ok := msg.(u64); ok do sync.atomic_store(&data.held.received, value)
	},
}

spawn_held_init :: proc(state: rawptr) {
	held := cast(^Held_Init)state
	_, _ = actod.spawn(
		"held-in-init",
		Held_Init_Data{held},
		Held_Init_Behaviour,
		actod.make_actor_config(use_dedicated_os_thread = true),
	)
}

held_init_received :: proc(state: rawptr) -> bool {
	held := cast(^Held_Init)state
	return sync.atomic_load(&held.received) == HELD_INIT_PAYLOAD
}

test_network_payload_reaches_an_actor_still_in_init :: proc(t: ^testing.T) {
	held: Held_Init
	spawner := thread.create_and_start_with_data(&held, spawn_held_init)
	defer thread.destroy(spawner)
	defer thread.join(spawner)
	defer sync.sema_post(&held.release)

	if !expect(
		t,
		sync.sema_wait_with_timeout(
			&held.entered,
			scaled_timeout(2 * time.Second),
		),
		"the actor entered its init",
	) {
		return
	}

	payload := HELD_INIT_PAYLOAD
	info, _ := actod.get_type_info_ptr(u64)
	result := actod.send_from_payload(
		held.pid,
		0,
		([^]byte)(&payload)[:size_of(u64)],
		info,
	)
	expect_value(t, result, actod.Send_Error.OK)

	sync.sema_post(&held.release)
	expect(
		t,
		poll_until(held_init_received, &held, 2 * time.Second),
		"the actor handled the payload once its init returned",
	)
}
