package integration

import "../actod"
import "core:sync"
import "core:testing"
import "core:time"

BLOCKED_SENDER_SENDER_WORKER :: 1
BLOCKED_SENDER_SENDS :: 2000
BLOCKED_SENDER_REPINS :: 3
BLOCKED_SENDER_BUDGET :: 10 * time.Second

Blocked_Sender_Start :: struct {
	to: actod.PID,
}

Blocked_Sender_Probe :: struct {
	gate:          sync.One_Shot_Event,
	slot:          int,
	wanted_epoch:  u64,
	sending:       bool,
	finished:      bool,
	send_index:    int,
	repinned_send: int,
	repins:        int,
	accepted:      int,
	received:      int,
}

blocked_sender_probe: Blocked_Sender_Probe

blocked_sender_repinned_within_one_send :: proc(state: rawptr) -> bool {
	probe := cast(^Blocked_Sender_Probe)state
	slot := sync.atomic_load(&probe.slot)
	if sync.atomic_load(&actod.NODE.reclaim.slots[slot].active_epoch) <
	   probe.wanted_epoch {
		return false
	}

	send := sync.atomic_load(&probe.send_index)
	probe.repins = probe.repins + 1 if send == probe.repinned_send else 0
	probe.repinned_send = send
	probe.wanted_epoch = sync.atomic_add(&actod.NODE.reclaim.epoch, 1) + 1
	return probe.repins == BLOCKED_SENDER_REPINS
}

blocked_sender_all_received :: proc(state: rawptr) -> bool {
	probe := cast(^Blocked_Sender_Probe)state
	return(
		sync.atomic_load(&probe.received) ==
		sync.atomic_load(&probe.accepted) \
	)
}

Blocked_Sender_Receiver :: struct {}

Blocked_Sender :: struct {}

blocked_sender_receiver_behaviour := actod.Actor_Behaviour(
	Blocked_Sender_Receiver,
) {
	handle_message = proc(
		d: ^Blocked_Sender_Receiver,
		from: actod.PID,
		msg: any,
	) {
		if _, ok := msg.(u64); ok {
			sync.one_shot_event_wait(&blocked_sender_probe.gate)
			sync.atomic_add(&blocked_sender_probe.received, 1)
		}
	},
}

blocked_sender_behaviour := actod.Actor_Behaviour(Blocked_Sender) {
	handle_message = proc(d: ^Blocked_Sender, from: actod.PID, msg: any) {
		start, ok := msg.(Blocked_Sender_Start)
		if !ok do return
		sync.atomic_store(
			&blocked_sender_probe.slot,
			actod.reclaim_slot_of_this_thread(),
		)
		sync.atomic_store(&blocked_sender_probe.sending, true)
		for i in 0 ..< BLOCKED_SENDER_SENDS {
			sync.atomic_store(&blocked_sender_probe.send_index, i)
			if actod.send_message(start.to, u64(i)) == .OK {
				sync.atomic_add(&blocked_sender_probe.accepted, 1)
			}
		}
		sync.atomic_store(&blocked_sender_probe.finished, true)
	},
}

test_blocked_cross_worker_sender_releases_reclaim_slot :: proc(t: ^testing.T) {
	blocked_sender_probe = Blocked_Sender_Probe {
		slot = -1,
	}

	receiver, receiver_ok := actod.spawn(
		"blocked_sender_receiver",
		Blocked_Sender_Receiver{},
		blocked_sender_receiver_behaviour,
		actod.make_actor_config(
			use_dedicated_os_thread = true,
			logging = actod.make_log_config(level = test_log_level()),
		),
	)
	if !expect(t, receiver_ok, "spawn the receiver") do return
	defer _ = actod.terminate_actor(receiver, .SHUTDOWN)

	sender, sender_ok := actod.spawn(
		"blocked_sender",
		Blocked_Sender{},
		blocked_sender_behaviour,
		actod.make_actor_config(
			home_worker = BLOCKED_SENDER_SENDER_WORKER,
			logging = actod.make_log_config(level = test_log_level()),
		),
	)
	if !expect(t, sender_ok, "spawn the sender") do return
	defer _ = actod.terminate_actor(sender, .SHUTDOWN)

	defer sync.one_shot_event_signal(&blocked_sender_probe.gate)

	if !expect(t, actod.send_message(sender, Blocked_Sender_Start{to = receiver}) == .OK, "start the sender") do return

	sending_started := poll_until(
		atomic_flag_raised,
		&blocked_sender_probe.sending,
		BLOCKED_SENDER_BUDGET,
		10 * time.Microsecond,
	)
	if !expect(t, sending_started, "the sender started its sends") do return

	slot := sync.atomic_load(&blocked_sender_probe.slot)
	if !expectf(t, slot >= 0, "the sender's worker holds a reclaim slot, got index %d", slot) do return

	blocked_sender_probe.repinned_send = sync.atomic_load(
		&blocked_sender_probe.send_index,
	)
	blocked_sender_probe.wanted_epoch =
		sync.atomic_add(&actod.NODE.reclaim.epoch, 1) + 1
	repinned := poll_until(
		blocked_sender_repinned_within_one_send,
		&blocked_sender_probe,
		BLOCKED_SENDER_BUDGET,
		10 * time.Microsecond,
	)
	if !expectf(
		t,
		repinned,
		"the blocked sender's worker did not release its reclaim slot and pin it again %d times within one send",
		BLOCKED_SENDER_REPINS,
	) {
		return
	}

	expect(
		t,
		!sync.atomic_load(&blocked_sender_probe.finished),
		"the sender finished its sends into a receiver that takes none, so it never blocked",
	)
	accepted_while_gated := sync.atomic_load(&blocked_sender_probe.accepted)
	sync.one_shot_event_signal(&blocked_sender_probe.gate)

	finished := poll_until(
		atomic_flag_raised,
		&blocked_sender_probe.finished,
		BLOCKED_SENDER_BUDGET,
	)
	if !expect(t, finished, "the sender finished its sends") do return
	expect(
		t,
		sync.atomic_load(&blocked_sender_probe.accepted) >
		accepted_while_gated,
		"no send got through once the receiver drained",
	)

	all_received := poll_until(
		blocked_sender_all_received,
		&blocked_sender_probe,
		BLOCKED_SENDER_BUDGET,
	)
	expectf(
		t,
		all_received,
		"the receiver handled %d of the %d accepted sends",
		sync.atomic_load(&blocked_sender_probe.received),
		sync.atomic_load(&blocked_sender_probe.accepted),
	)
}
