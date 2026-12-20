package actod

import "../pkgs/coro"
import "base:builtin"
import "core:log"
import "core:nbio"
import "core:net"
import "core:sync"
import "core:time"

SIM_SOCKET_BASE :: 1 << 30
SIM_EPHEMERAL_PORT_BASE :: 40000

Sim_Endpoint :: struct {
	sock:         net.TCP_Socket,
	peer:         ^Sim_Endpoint,
	node:         ^Node_State,
	inbound:      [dynamic]byte,
	read_pos:     int,
	closed:       bool,
	write_closed: bool,
	ring:         ^Connection_Ring,
	recv_buf:     []byte,
	recv_op:      nbio.Operation,
	recv_waiter:  ^Pooled_Actor_Handle,
}

Sim_Pending_Accept :: struct {
	node: ^Node_State,
	sock: net.TCP_Socket,
	addr: net.Endpoint,
}

@(private = "file")
g_sim_initialized: bool
@(private = "file")
g_sim_endpoints: [dynamic]^Sim_Endpoint
@(private = "file")
g_sim_listeners: map[int]^Node_State
@(private = "file")
g_sim_pending_accepts: [dynamic]Sim_Pending_Accept
@(private = "file")
g_sim_next_socket := net.TCP_Socket(SIM_SOCKET_BASE)
@(private = "file")
g_sim_next_ephemeral_port := SIM_EPHEMERAL_PORT_BASE
@(private = "file")
g_sim_recv_chunk: int
@(private = "file")
g_sim_servicing: bool
@(private = "file")
g_sim_blocked_links: [dynamic][2]^Node_State
@(private = "file")
g_sim_thread_id: int

sim_is_socket :: #force_inline proc(sock: net.TCP_Socket) -> bool {
	return int(sock) >= SIM_SOCKET_BASE
}

sim_set_recv_chunk :: proc(max_bytes_per_delivery: int) {
	g_sim_recv_chunk = max_bytes_per_delivery
}

@(private = "file")
sim_transport_ensure :: proc() {
	if g_sim_initialized do return
	g_sim_initialized = true
	g_sim_thread_id = sync.current_thread_id()
	g_sim_endpoints = make([dynamic]^Sim_Endpoint, get_system_allocator())
	g_sim_pending_accepts = make(
		[dynamic]Sim_Pending_Accept,
		get_system_allocator(),
	)
	g_sim_listeners = make(map[int]^Node_State, get_system_allocator())
	g_sim_blocked_links = make([dynamic][2]^Node_State, get_system_allocator())
}

sim_transport_reset_counters_if_idle :: proc() {
	if g_sim_initialized && (len(g_sim_endpoints) > 0 || len(g_sim_pending_accepts) > 0) do return
	g_sim_next_socket = net.TCP_Socket(SIM_SOCKET_BASE)
	g_sim_next_ephemeral_port = SIM_EPHEMERAL_PORT_BASE
}

sim_wake_transport_waiters :: proc() {
	if !g_sim_initialized do return
	for ep in g_sim_endpoints {
		if ep.recv_waiter != nil do sim_wake_waiter(ep)
	}
}

sim_transport_assert_quiescent :: proc() {
	if !g_sim_initialized do return
	assert(
		len(g_sim_endpoints) == 0 &&
		len(g_sim_pending_accepts) == 0 &&
		len(g_sim_blocked_links) == 0,
		"sim transport leaked endpoints across mesh destroy; socket/port counters cannot reset and later same-process seed replays will silently diverge",
	)
}

@(private = "file")
sim_pair_matches :: proc(x, y, a, b: ^Node_State) -> bool {
	return (x == a && y == b) || (x == b && y == a)
}

sim_link_blocked :: proc(a, b: ^Node_State) -> bool {
	for pair in g_sim_blocked_links {
		if sim_pair_matches(pair[0], pair[1], a, b) do return true
	}
	return false
}

sim_block_link :: proc(a, b: ^Node_State) {
	sim_transport_ensure()
	if sim_link_blocked(a, b) do return
	append(&g_sim_blocked_links, [2]^Node_State{a, b})
}

sim_unblock_link :: proc(a, b: ^Node_State) {
	if !g_sim_initialized do return
	for i in 0 ..< len(g_sim_blocked_links) {
		pair := g_sim_blocked_links[i]
		if sim_pair_matches(pair[0], pair[1], a, b) {
			ordered_remove(&g_sim_blocked_links, i)
			break
		}
	}
	for ep in g_sim_endpoints {
		if ep.closed || ep.peer == nil do continue
		if sim_pair_matches(ep.node, ep.peer.node, a, b) do sim_wake_waiter(ep)
	}
}

sim_sever_link :: proc(a, b: ^Node_State, deliver_error: bool) {
	if !g_sim_initialized do return
	for {
		target: ^Sim_Endpoint
		for ep in g_sim_endpoints {
			if ep.closed || ep.peer == nil || ep.peer.closed do continue
			if sim_pair_matches(ep.node, ep.peer.node, a, b) {
				target = ep
				break
			}
		}
		if target == nil do break
		peer := target.peer
		builtin.clear(&target.inbound)
		target.read_pos = 0
		builtin.clear(&peer.inbound)
		peer.read_pos = 0
		sim_deliver_reset(target, deliver_error)
		sim_deliver_reset(peer, deliver_error)
		sim_close_socket(target.sock)
		sim_close_socket(peer.sock)
	}
}

@(private = "file")
sim_deliver_reset :: proc(ep: ^Sim_Endpoint, deliver_error: bool) {
	ring := ep.ring
	if ring == nil do return
	previous := sim_bind_node(ep.node)
	if ring.pending_recv == &ep.recv_op {
		ep.recv_buf = nil
		ep.recv_op = {}
		ep.recv_op.type = .Recv
		if deliver_error do ep.recv_op.recv.err = net.TCP_Recv_Error.Connection_Closed
		nbio_recv_callback(&ep.recv_op, ring)
	} else {
		notify_ring_error(ring, "connection reset by sever")
	}
	_ = sim_bind_node(previous)
}

@(private = "file")
sim_purge_pending_accepts :: proc(node: ^Node_State) {
	accept_idx := 0
	for accept_idx < len(g_sim_pending_accepts) {
		if g_sim_pending_accepts[accept_idx].node == node {
			sock := g_sim_pending_accepts[accept_idx].sock
			ordered_remove(&g_sim_pending_accepts, accept_idx)
			sim_close_socket(sock)
			continue
		}
		accept_idx += 1
	}
}

sim_transport_drop_node :: proc(node: ^Node_State) {
	if !g_sim_initialized do return
	for {
		removed_port := -1
		for port, owner in g_sim_listeners {
			if owner == node {
				removed_port = port
				break
			}
		}
		if removed_port < 0 do break
		delete_key(&g_sim_listeners, removed_port)
	}
	sim_purge_pending_accepts(node)
	for {
		reopened := false
		for ep in g_sim_endpoints {
			if ep.node == node && !ep.closed {
				sim_close_socket(ep.sock)
				reopened = true
				break
			}
		}
		if !reopened do break
	}
}

@(private = "file")
sim_endpoint_for :: proc(sock: net.TCP_Socket) -> ^Sim_Endpoint {
	if !g_sim_initialized do return nil
	for ep in g_sim_endpoints {
		if ep.sock == sock do return ep
	}
	return nil
}

@(private = "file")
sim_new_endpoint :: proc(node: ^Node_State) -> ^Sim_Endpoint {
	ep := new(Sim_Endpoint, get_system_allocator())
	ep.sock = g_sim_next_socket
	g_sim_next_socket += 1
	ep.node = node
	ep.inbound = make([dynamic]byte, 0, 4096, get_system_allocator())
	append(&g_sim_endpoints, ep)
	return ep
}

@(private = "file")
sim_free_endpoint :: proc(ep: ^Sim_Endpoint) {
	for i in 0 ..< len(g_sim_endpoints) {
		if g_sim_endpoints[i] == ep {
			ordered_remove(&g_sim_endpoints, i)
			break
		}
	}
	if ep.peer != nil do ep.peer.peer = nil
	delete(ep.inbound)
	free(ep, get_system_allocator())
}

@(private = "file")
sim_inbound_len :: proc(ep: ^Sim_Endpoint) -> int {
	return len(ep.inbound) - ep.read_pos
}

@(private = "file")
sim_inbound_take :: proc(ep: ^Sim_Endpoint, dst: []byte) -> int {
	n := min(len(dst), sim_inbound_len(ep))
	if n > 0 {
		copy(dst[:n], ep.inbound[ep.read_pos:ep.read_pos + n])
		ep.read_pos += n
		if ep.read_pos == len(ep.inbound) {
			builtin.clear(&ep.inbound)
			ep.read_pos = 0
		}
	}
	return n
}

@(private = "file")
sim_wake_waiter :: proc(ep: ^Sim_Endpoint) {
	if ep.recv_waiter == nil do return
	handle := ep.recv_waiter
	ep.recv_waiter = nil
	handle.transport_parked = false
	wake_pooled_actor(handle)
}

sim_listen :: proc(port: int) {
	sim_transport_ensure()
	if existing, taken := g_sim_listeners[port]; taken && existing != NODE {
		log.warnf(
			"sim: virtual port %d already claimed by another node, replacing",
			port,
		)
	}
	g_sim_listeners[port] = NODE
	log.infof("Sim node listening on virtual port %d", port)
}

sim_stop_listening :: proc(port: int) {
	if !g_sim_initialized do return
	if g_sim_listeners[port] == NODE do delete_key(&g_sim_listeners, port)
	sim_purge_pending_accepts(NODE)
}

runtime_dial_tcp :: proc(
	endpoint: net.Endpoint,
) -> (
	net.TCP_Socket,
	net.Network_Error,
) {
	if NODE.config.sim_mode do return sim_dial(endpoint)
	return net.dial_tcp(endpoint)
}

@(private = "file")
sim_dial :: proc(
	endpoint: net.Endpoint,
) -> (
	net.TCP_Socket,
	net.Network_Error,
) {
	sim_transport_ensure()
	listener := g_sim_listeners[endpoint.port]
	if listener == nil do return 0, net.Dial_Error.Refused
	if sim_link_blocked(NODE, listener) do return 0, net.Dial_Error.Timeout
	client := sim_new_endpoint(NODE)
	server := sim_new_endpoint(listener)
	client.peer = server
	server.peer = client
	g_sim_next_ephemeral_port += 1
	append(
		&g_sim_pending_accepts,
		Sim_Pending_Accept {
			node = listener,
			sock = server.sock,
			addr = net.Endpoint {
				address = net.IP4_Loopback,
				port = g_sim_next_ephemeral_port,
			},
		},
	)
	return client.sock, nil
}

close_tcp :: proc(sock: net.TCP_Socket) {
	if sim_is_socket(sock) {
		sim_close_socket(sock)
		return
	}
	net.close(sock)
}

@(private = "file")
sim_close_socket :: proc(sock: net.TCP_Socket) {
	ep := sim_endpoint_for(sock)
	if ep == nil || ep.closed do return
	ep.closed = true
	if ep.ring != nil && ep.ring.pending_recv == &ep.recv_op do ep.ring.pending_recv = nil
	ep.ring = nil
	ep.recv_buf = nil
	sim_wake_waiter(ep)
	peer := ep.peer
	if peer != nil && !peer.closed {
		sim_wake_waiter(peer)
		return
	}
	if peer != nil do sim_free_endpoint(peer)
	sim_free_endpoint(ep)
}

sim_drain_available :: proc(
	sock: net.TCP_Socket,
	dst: []byte,
) -> (
	n: int,
	eof: bool,
) {
	ep := sim_endpoint_for(sock)
	if ep == nil || ep.closed do return 0, true
	if ep.peer != nil && sim_link_blocked(ep.node, ep.peer.node) do return 0, false
	n = sim_inbound_take(ep, dst)
	if n == 0 do eof = ep.peer == nil || ep.peer.closed || ep.peer.write_closed
	return
}

sim_shutdown_write :: proc(sock: net.TCP_Socket) {
	ep := sim_endpoint_for(sock)
	if ep == nil || ep.closed || ep.write_closed do return
	ep.write_closed = true
	if ep.peer != nil && !ep.peer.closed do sim_wake_waiter(ep.peer)
}

sim_stream_write :: proc(sock: net.TCP_Socket, data: []byte) -> bool {
	ep := sim_endpoint_for(sock)
	if ep == nil || ep.closed || ep.write_closed || ep.peer == nil || ep.peer.closed do return false
	append(&ep.peer.inbound, ..data)
	sim_wake_waiter(ep.peer)
	return true
}

sim_stream_read_exactly :: proc(
	sock: net.TCP_Socket,
	buf: []byte,
	deadline: time.Time,
) -> bool {
	total := 0
	for total < len(buf) {
		ep := sim_endpoint_for(sock)
		if ep == nil || ep.closed do return false
		blocked := ep.peer != nil && sim_link_blocked(ep.node, ep.peer.node)
		if !blocked {
			total += sim_inbound_take(ep, buf[total:])
			if total == len(buf) do return true
			if ep.peer == nil || ep.peer.closed do return false
		}
		if time.diff(deadline, now()) > 0 do return false
		co := coro.running()
		if co != nil {
			handle := cast(^Pooled_Actor_Handle)coro.get_user_data(co)
			handle.transport_parked = true
			ep.recv_waiter = handle
			coro.yield(co)
			handle.transport_parked = false
			if live := sim_endpoint_for(sock);
			   live != nil && live.recv_waiter == handle {
				live.recv_waiter = nil
			}
		} else if !sim_pump() {
			return false
		}
	}
	return true
}

sim_start_connection_io :: proc(data: ^Connection_Actor_Data) -> bool {
	ring := data.ring
	ep := sim_endpoint_for(ring.tcp_socket)
	if ep == nil {
		log.error("sim: no virtual endpoint for connection ring socket")
		return false
	}
	if !ring_io_attach(ring, get_self_pid()) do return false
	sim_bind_ring(ep, ring)
	return true
}

@(private = "file")
sim_bind_ring :: proc(ep: ^Sim_Endpoint, ring: ^Connection_Ring) {
	sync.atomic_store(&ring.io_stop, 0)
	ep.ring = ring
	ring.pending_recv = nil
	ring.send_in_flight = false
	ring.recv_write_pos = 0
	ring.recv_read_pos = 0
	ring.recv_ended = false
}

sim_attach_pool_ring :: proc(ring: ^Connection_Ring, owner: PID) -> bool {
	ep := sim_endpoint_for(ring.tcp_socket)
	if ep == nil do return false
	sync.atomic_store_explicit(&ring.io_owner, u64(owner), .Release)
	sim_bind_ring(ep, ring)
	return true
}

@(private = "file")
sim_detach_ring :: proc(ring: ^Connection_Ring) {
	if g_sim_initialized {
		for ep in g_sim_endpoints {
			if ep.ring == ring {
				ep.ring = nil
				ep.recv_buf = nil
			}
		}
	}
	ring.pending_recv = nil
	sync.atomic_store_explicit(
		&ring.state,
		Connection_Ring_State.Buffering,
		.Release,
	)
	ring_io_release(ring)
}

sim_stop_connection_io :: proc(ring: ^Connection_Ring) {
	sim_detach_ring(ring)
	pool := ring.pool
	if pool == nil do return
	count := sync.atomic_load_explicit(&pool.ring_count, .Acquire)
	for i in 1 ..< count {
		pool_ring := atomic_load_ring_ptr(&pool.rings[i])
		if pool_ring != nil && pool_ring != ring do sim_detach_ring(pool_ring)
	}
}

sim_ring_send :: proc(ring: ^Connection_Ring, batch_count: u32) {
	ep := sim_endpoint_for(ring.tcp_socket)
	op: nbio.Operation
	op.type = .Send
	if ep == nil ||
	   ep.closed ||
	   ep.write_closed ||
	   ep.peer == nil ||
	   ep.peer.closed {
		op.send.err = net.TCP_Send_Error.Connection_Closed
	} else {
		for buf in ring.send_bufs[:batch_count] {
			append(&ep.peer.inbound, ..buf)
		}
		sim_wake_waiter(ep.peer)
	}
	ring.send_in_flight = true
	nbio_send_callback(&op, ring, batch_count)
}

sim_ring_post_recv :: proc(
	ring: ^Connection_Ring,
	recv_buf: []byte,
) -> ^nbio.Operation {
	ep := sim_endpoint_for(ring.tcp_socket)
	if ep == nil do return nil
	ep.recv_buf = recv_buf
	return &ep.recv_op
}

sim_ring_cancel_recv :: proc(ring: ^Connection_Ring) {
	ep := sim_endpoint_for(ring.tcp_socket)
	if ep == nil {
		ring.pending_recv = nil
		return
	}
	ep.recv_buf = nil
	ep.recv_op = {}
	ep.recv_op.type = .Recv
	ep.recv_op.canceled = true
	ep.recv_op.recv.err = net.TCP_Recv_Error.Interrupted
	nbio_recv_callback(&ep.recv_op, ring)
}

@(private = "file")
sim_deliver_recv :: proc(ep: ^Sim_Endpoint) -> bool {
	ring := ep.ring
	if ring == nil || ring.pending_recv != &ep.recv_op || ep.recv_buf == nil do return false
	if ep.peer != nil && sim_link_blocked(ep.node, ep.peer.node) do return false
	received := 0
	available := sim_inbound_len(ep)
	if available > 0 {
		limit := len(ep.recv_buf)
		if g_sim_recv_chunk > 0 && g_sim_recv_chunk < limit do limit = g_sim_recv_chunk
		received = sim_inbound_take(ep, ep.recv_buf[:limit])
	} else if ep.peer != nil && !ep.peer.closed && !ep.peer.write_closed {
		return false
	}
	ep.recv_buf = nil
	ep.recv_op = {}
	ep.recv_op.type = .Recv
	ep.recv_op.recv.received = received
	sim_trace_record(
		.Wire_Deliver,
		u64(ep.sock) - SIM_SOCKET_BASE,
		u64(received),
	)
	nbio_recv_callback(&ep.recv_op, ring)
	return true
}

sim_service_transport :: proc() -> bool {
	if !g_sim_initialized || g_sim_servicing do return false
	assert(
		sync.current_thread_id() == g_sim_thread_id,
		"sim transport touched from a second thread; the sim is single-threaded by design",
	)
	g_sim_servicing = true
	defer g_sim_servicing = false

	progress := false

	accept_idx := 0
	for accept_idx < len(g_sim_pending_accepts) {
		pending := g_sim_pending_accepts[accept_idx]
		if pending.node != NODE {
			accept_idx += 1
			continue
		}
		ordered_remove(&g_sim_pending_accepts, accept_idx)
		if !accept_incoming_connection(pending.sock, pending.addr) do sim_close_socket(pending.sock)
		progress = true
	}

	for i := 0; i < len(g_sim_endpoints); i += 1 {
		ep := g_sim_endpoints[i]
		if ep.node != NODE || ep.ring == nil || ep.closed do continue
		ring := ep.ring
		if sync.atomic_load(&ring.io_stop) != 0 do continue
		pool := ring.pool
		pooled_secondary :=
			pool != nil &&
			sync.atomic_load_explicit(&pool.ring_count, .Acquire) > 1 &&
			atomic_load_ring_ptr(&pool.rings[0]) != ring
		park := sync.atomic_load(&ring.park_state)
		if sync.atomic_load_explicit(&ring.state, .Acquire) != .Ready &&
		   park == .Active {
			if pooled_secondary {
				if !pool_flip_epoch(pool, ring, .Arm) do continue
			} else {
				sync.atomic_store_explicit(
					&ring.state,
					Connection_Ring_State.Ready,
					.Release,
				)
			}
			progress = true
		}
		if park == .Park_Asked || park == .Park_Fenced {
			if park == .Park_Asked && pooled_secondary {
				if !pool_flip_epoch(pool, ring, .Park) do continue
				progress = true
			}
			if sync.atomic_exchange(&ring.batch_pending, 0) != 0 do batch_flush(ring)
			submit_nbio_sends(ring)
			outbound_empty :=
				!ring.send_in_flight &&
				ring.send_submit_idx >= sync.atomic_load(&ring.send_write_idx)
			if outbound_empty && !ring.park_half_closed {
				ring_shutdown_write(ring)
				ring.park_half_closed = true
				progress = true
			}
			if ring.park_half_closed {
				if sync.atomic_load(&ring.recv_closed) != 0 {
					sim_detach_ring(ring)
					sync.atomic_store(
						&ring.park_state,
						Ring_Park_State.Park_Acked,
					)
					progress = true
				} else {
					if ring.pending_recv == nil do submit_nbio_recv(ring)
					if sim_deliver_recv(ep) do progress = true
				}
			}
			continue
		}
		if park != .Active do continue
		if sync.atomic_exchange(&ring.batch_pending, 0) != 0 do batch_flush(ring)
		submitted_before := ring.send_submit_idx
		submit_nbio_sends(ring)
		if ring.send_submit_idx != submitted_before do progress = true
		if ring.pending_recv == nil && ep.peer != nil && !ep.peer.closed do submit_nbio_recv(ring)
		if sim_deliver_recv(ep) do progress = true
		if pool != nil && sync.atomic_exchange(&pool.fence_dirty, 0) != 0 {
			if sim_service_fence_holds(pool) do progress = true
		}
	}

	return progress
}

@(private = "file")
sim_service_fence_holds :: proc(pool: ^Connection_Pool) -> bool {
	progress := false
	count := sync.atomic_load_explicit(&pool.ring_count, .Acquire)
	for i: u32 = 0; i < count; i += 1 {
		r := atomic_load_ring_ptr(&pool.rings[i])
		if r == nil || r.tcp_socket == 0 do continue
		if ring_recv_held(r) {
			sync.atomic_store(&pool.fence_dirty, u32(1))
			continue
		}
		if ring_recv_unconsumed(r) > 0 {
			before := ring_recv_unconsumed(r)
			process_recv_buffer(r)
			if ring_recv_unconsumed(r) != before do progress = true
		}
	}
	return progress
}
