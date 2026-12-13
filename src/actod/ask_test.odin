package actod

import "core:testing"

@(private = "file")
Reply_Recorder :: struct {
	replies:       int,
	last_from:     PID,
	last_value:    int,
	pending_after: [3]bool,
	timer_after:   [3]bool,
}

@(private = "file")
Reply_Probe :: struct {
	n: int,
}

@(private = "file")
ASKED_PID :: PID(7 | (1 << 24) | (2 << 48))

@(private = "file")
ASK_TOKEN :: u64(1)

@(private = "file")
ASK_TIMER :: u32(11)

@(private = "file")
add_the_pending_ask :: proc(data: ^Reply_Recorder) {
	ctx := current_actor_context
	ctx.pending_asks[ASK_TOKEN] = Pending_Ask {
		timer_id = ASK_TIMER,
		asked    = ASKED_PID,
	}
	ctx.timer_asks[ASK_TIMER] = ASK_TOKEN
}

@(private = "file")
record_reply :: proc(data: ^Reply_Recorder, from: PID, content: any) {
	switch value in content {
	case int:
		data.replies += 1
		data.last_from = from
		data.last_value = value
	case Reply_Probe:
		ctx := current_actor_context
		data.pending_after[value.n] = ASK_TOKEN in ctx.pending_asks
		data.timer_after[value.n] = ASK_TIMER in ctx.timer_asks
	}
}

@(test)
test_reply_is_delivered_only_from_the_asked_pid :: proc(t: ^testing.T) {
	impostor_on_same_node := pack_pid(Handle{idx = 8, gen = 1}, 2)
	same_handle_on_other_node := pack_pid(Handle{idx = 7, gen = 1}, 3)

	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"asker",
		Reply_Recorder{},
		Actor_Behaviour(Reply_Recorder) {
			init = add_the_pending_ask,
			handle_message = record_reply,
		},
		"dropping reply",
	)
	if !opened do return

	reply_bit := ASK_TOKEN | ASK_REPLY_BIT
	_ = runtime_actor_queue(&h, 999, impostor_on_same_node, reply_bit)
	_ = runtime_actor_queue(&h, Reply_Probe{n = 0})
	_ = runtime_actor_queue(&h, 998, same_handle_on_other_node, reply_bit)
	_ = runtime_actor_queue(&h, Reply_Probe{n = 1})
	_ = runtime_actor_queue(&h, 42, ASKED_PID, reply_bit)
	_ = runtime_actor_queue(&h, Reply_Probe{n = 2})
	runtime_actor_run(&h)

	recorder := runtime_actor_data(&h, Reply_Recorder)
	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect_value(t, h.owned_seen, 2)
	testing.expect_value(t, recorder.replies, 1)
	testing.expect_value(t, recorder.last_from, ASKED_PID)
	testing.expect_value(t, recorder.last_value, 42)
	testing.expect(
		t,
		recorder.pending_after[0] && recorder.pending_after[1],
		"a forged reply must leave the ask pending",
	)
	testing.expect(
		t,
		!recorder.pending_after[2],
		"the real reply must settle the ask",
	)
	testing.expect(
		t,
		recorder.timer_after[1] && !recorder.timer_after[2],
		"the real reply must release the ask timer",
	)
}
