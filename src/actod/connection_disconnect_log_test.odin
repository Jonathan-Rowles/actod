package actod

import "core:testing"
import "core:time"

@(private = "file")
DISCONNECT_PEER_ID :: Node_ID(4)

@(test)
test_a_graceful_disconnect_line_names_the_id_this_node_gave_the_peer :: proc(
	t: ^testing.T,
) {
	frame_buf: [128]byte
	body: [64]byte
	w := Ctrl_Writer {
		buf = body[:],
	}
	ctrl_put_u8(&w, CTRL_MSG_DISCONNECT)
	ctrl_put_u16(&w, 1)
	ctrl_put_str(&w, "shutting down")
	n := frame_control_message(body[:w.pos], frame_buf[:])

	ring := runtime_actor_open_node_ring(
		t,
		DISCONNECT_PEER_ID,
		Connection_Ring_Config {
			send_slot_count = 4,
			send_slot_size = 1024,
			recv_buffer_size = 4096,
			max_pool_rings = 4,
		},
	)
	if ring == nil do return
	defer runtime_actor_close_node_ring(DISCONNECT_PEER_ID)

	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"disconnecting connection",
		Connection_Actor_Data {
			node_id = DISCONNECT_PEER_ID,
			node_name = "arbod-query",
			reconnect_retry_delay = time.Second,
		},
		Connection_Actor_Behaviour,
		"arbod-query (id=4) graceful disconnect",
	)
	if !opened do return
	runtime_actor_queue(&h, Remote_Message{data = frame_buf[4:n]})
	runtime_actor_run(&h)

	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect_value(t, h.owned_seen, 1)
}
