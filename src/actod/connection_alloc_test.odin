package actod

import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
listen_on_loopback :: proc(
	t: ^testing.T,
) -> (
	net.TCP_Socket,
	net.Endpoint,
	bool,
) {
	listener, listen_err := net.listen_tcp(
		net.Endpoint{address = net.IP4_Loopback, port = 0},
	)
	if !testing.expect(t, listen_err == nil, "the loopback listener opened") do return 0, {}, false
	endpoint, bound_err := net.bound_endpoint(listener)
	if !testing.expect(t, bound_err == nil, "the listener has a port") {
		net.close(listener)
		return 0, {}, false
	}
	return listener, endpoint, true
}

@(private = "file")
dial_with_a_failed_make :: proc(
	t: ^testing.T,
	make_name: string,
	owned_line: string,
) {
	listener, endpoint, listening := listen_on_loopback(t)
	if !listening do return
	defer net.close(listener)

	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"dialling connection",
		Connection_Actor_Data{reconnect_retry_delay = 2 * time.Second},
		Connection_Actor_Behaviour,
		owned_line,
	)
	if !opened do return
	h.intercept.fail_make = make_name
	runtime_actor_queue(&h, Connect_Request{node_id = 9, address = endpoint})
	runtime_actor_run(&h)

	data := runtime_actor_data(&h, Connection_Actor_Data)
	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect_value(t, h.owned_seen, 1)
	testing.expect_value(t, data.state, Connection_State.Failed)
	testing.expect_value(t, data.tcp_socket, net.TCP_Socket(0))
	if testing.expect_value(t, h.snapshot.timers, 1) {
		testing.expect_value(t, h.timers[0].interval, 2 * time.Second)
	}
}

@(test)
a_dial_whose_hello_cannot_be_allocated_is_refused_and_retried :: proc(
	t: ^testing.T,
) {
	dial_with_a_failed_make(t, "hello", "Cannot build the HELLO for node 9")
}

@(test)
a_dial_whose_handshake_frame_cannot_be_allocated_is_refused_and_retried :: proc(
	t: ^testing.T,
) {
	dial_with_a_failed_make(
		t,
		"handshake frame",
		"Cannot send a handshake frame",
	)
}

@(private = "file")
HELLO_PEER_NAME :: "hello peer"

@(private = "file")
answer_one_hello :: proc(listener_ptr: rawptr) {
	listener := (cast(^net.TCP_Socket)listener_ptr)^
	peer, _, accept_err := net.accept_tcp(listener)
	if accept_err != nil do return
	defer net.close(peer)

	deadline := time.time_add(time.now(), HANDSHAKE_TIMEOUT)
	raw, _ := handshake_recv_ctrl(peer, CTRL_MSG_HELLO, deadline)
	if raw == nil do return
	delete(raw, actor_system_allocator)

	body: [64]byte
	w := Ctrl_Writer {
		buf = body[:],
	}
	ctrl_put_u8(&w, CTRL_MSG_HELLO)
	ctrl_put_u32(&w, WIRE_PROTOCOL_VERSION)
	ctrl_put_u8(&w, 0)
	ctrl_put_u16(&w, 0)
	ctrl_put_str(&w, HELLO_PEER_NAME)
	ctrl_put_u64(&w, 1)
	ctrl_put_u64(&w, 1)
	ctrl_put_u64(&w, 1)
	ctrl_put_u64(&w, 0)
	handshake_send_ctrl(peer, body[:w.pos])

	hold: [64]byte
	for {
		n, recv_err := net.recv_tcp(peer, hold[:])
		if n == 0 || recv_err != nil do return
	}
}

@(test)
a_dial_whose_auth_proof_cannot_be_allocated_is_refused_and_retried :: proc(
	t: ^testing.T,
) {
	listener, endpoint, listening := listen_on_loopback(t)
	if !listening do return
	defer net.close(listener)

	peer := thread.create_and_start_with_data(&listener, answer_one_hello)
	defer thread.destroy(peer)

	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"authenticating connection",
		Connection_Actor_Data {
			reconnect_retry_delay = 2 * time.Second,
			auth_password = "auth password",
		},
		Connection_Actor_Behaviour,
		"Cannot send the auth proof to node " + HELLO_PEER_NAME,
	)
	if !opened {
		net.close(listener)
		thread.join(peer)
		return
	}
	h.intercept.fail_make = "auth proof"
	runtime_actor_queue(&h, Connect_Request{node_id = 9, address = endpoint})
	runtime_actor_run(&h)
	thread.join(peer)

	data := runtime_actor_data(&h, Connection_Actor_Data)
	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect_value(t, h.owned_seen, 1)
	testing.expect_value(t, data.state, Connection_State.Failed)
	testing.expect_value(t, data.tcp_socket, net.TCP_Socket(0))
	if testing.expect_value(t, h.snapshot.timers, 1) {
		testing.expect_value(t, h.timers[0].interval, 2 * time.Second)
	}
}

@(private = "file")
scale_up_ring_config :: Connection_Ring_Config {
	send_slot_count  = 4,
	send_slot_size   = 1024,
	recv_buffer_size = 4096,
	max_pool_rings   = 4,
}

SCALE_UP_NODE_ID :: Node_ID(12)

@(test)
a_pool_scale_up_whose_hello_cannot_be_allocated_adds_no_ring :: proc(
	t: ^testing.T,
) {
	listener, endpoint, listening := listen_on_loopback(t)
	if !listening do return
	defer net.close(listener)

	ring := runtime_actor_open_node_ring(
		t,
		SCALE_UP_NODE_ID,
		scale_up_ring_config,
	)
	if ring == nil do return
	pool := ring.pool
	defer runtime_actor_close_node_ring(SCALE_UP_NODE_ID)

	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"scaling connection",
		Connection_Actor_Data {
			node_id = SCALE_UP_NODE_ID,
			state = .Connected,
			address = endpoint,
			peer_join_token = 12345,
			peer_listen_port = u16(endpoint.port),
			ring_config = scale_up_ring_config,
		},
		Connection_Actor_Behaviour,
		"Pool scale-up: cannot build the HELLO for node 12",
	)
	if !opened do return
	h.intercept.fail_make = "hello"
	runtime_actor_queue(&h, Scale_Up_Request{})
	runtime_actor_run(&h)

	data := runtime_actor_data(&h, Connection_Actor_Data)
	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect_value(t, h.owned_seen, 1)
	testing.expect_value(t, pool_active_count(pool), 1)
	testing.expect_value(t, data.state, Connection_State.Connected)
}

@(private = "file")
DIRECTORY_ENTRY_SLOT :: MAX_NODES - 1

@(private = "file")
DIRECTORY_PEER_ID :: Node_ID(13)

@(test)
a_node_directory_that_cannot_be_allocated_is_not_sent :: proc(t: ^testing.T) {
	sync.rw_mutex_lock(&NODE.node_registry_lock)
	saved_entry := NODE.node_registry[DIRECTORY_ENTRY_SLOT]
	saved_peer := NODE.node_registry[DIRECTORY_PEER_ID]
	NODE.node_registry[DIRECTORY_ENTRY_SLOT] = Node_Info {
		node_name = "directory entry",
		address = net.Endpoint{address = net.IP4_Loopback, port = 1},
	}
	NODE.node_registry[DIRECTORY_PEER_ID] = Node_Info {
		node_name = HELLO_PEER_NAME,
	}
	sync.rw_mutex_unlock(&NODE.node_registry_lock)
	defer {
		sync.rw_mutex_lock(&NODE.node_registry_lock)
		NODE.node_registry[DIRECTORY_ENTRY_SLOT] = saved_entry
		NODE.node_registry[DIRECTORY_PEER_ID] = saved_peer
		sync.rw_mutex_unlock(&NODE.node_registry_lock)
	}

	listener, endpoint, listening := listen_on_loopback(t)
	if !listening do return
	defer net.close(listener)

	peer := thread.create_and_start_with_data(&listener, answer_one_hello)
	defer thread.destroy(peer)

	defer runtime_actor_close_node_ring(DIRECTORY_PEER_ID)

	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"directory connection",
		Connection_Actor_Data {
			reconnect_retry_delay = 2 * time.Second,
			ring_config = scale_up_ring_config,
		},
		Connection_Actor_Behaviour,
		"Cannot send the node directory to node " + HELLO_PEER_NAME,
	)
	if !opened {
		net.close(listener)
		thread.join(peer)
		return
	}
	h.intercept.fail_make = "node directory"
	sync.atomic_store_explicit(
		cast(^u64)&NODE.connection_actors[DIRECTORY_PEER_ID],
		u64(h.pid),
		.Release,
	)
	testing.expect_value(
		t,
		runtime_actor_queue(
			&h,
			Connect_Request{node_id = DIRECTORY_PEER_ID, address = endpoint},
		),
		Send_Error.OK,
	)
	runtime_actor_run(&h)
	thread.join(peer)

	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect_value(t, h.owned_seen, 1)
}
