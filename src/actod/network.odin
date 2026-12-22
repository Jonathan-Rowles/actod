package actod

import "../pkgs/coro"
import "../pkgs/threads_act"
import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:log"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

RING_SEND_SPIN_RETRIES :: 64
RING_SEND_YIELD_RETRIES :: 256

generate_nonce :: proc() -> u64 {
	nonce: u64
	actod_rand_bytes((cast([^]u8)&nonce)[:size_of(u64)])
	return nonce
}

generate_nonzero_nonce :: proc() -> u64 {
	nonce := generate_nonce()
	for nonce == 0 {
		nonce = generate_nonce()
	}
	return nonce
}

set_tcp_nodelay :: proc(sock: net.TCP_Socket, enabled: bool = true) -> bool {
	if sim_is_socket(sock) do return true
	val: i32 = enabled ? 1 : 0
	result := platform_setsockopt(
		sock,
		IPPROTO_TCP,
		TCP_NODELAY,
		&val,
		size_of(i32),
	)
	return result == 0
}

set_socket_buffers :: proc(
	sock: net.TCP_Socket,
	recv_size: int = 4 * 1024 * 1024,
	send_size: int = 4 * 1024 * 1024,
) -> bool {
	if sim_is_socket(sock) do return true
	recv_val: i32 = i32(recv_size)
	send_val: i32 = i32(send_size)
	r1 := platform_setsockopt(
		sock,
		SOL_SOCKET,
		SO_RCVBUF,
		&recv_val,
		size_of(i32),
	)
	r2 := platform_setsockopt(
		sock,
		SOL_SOCKET,
		SO_SNDBUF,
		&send_val,
		size_of(i32),
	)
	return r1 == 0 && r2 == 0
}

set_recv_timeout :: proc(sock: net.TCP_Socket, seconds: i64) -> bool {
	if sim_is_socket(sock) do return true
	return platform_set_recv_timeout(sock, seconds)
}

Remote_Message :: struct {
	from: PID,
	data: []byte,
}

Transport_Strategy :: enum {
	Same_Process,
	TCP_Custom_Protocol,
}

Node_Origin :: enum u8 {
	Discovered = 0,
	Registered = 1,
}

Node_Info :: struct {
	node_name:   string,
	address:     net.Endpoint,
	transport:   Transport_Strategy,
	origin:      Node_Origin,
	incarnation: u64,
	gossip:      Gossip_Window,
	gone:        bool,
}

Gossip_Window :: struct {
	next_seq: u64,
	ahead:    [dynamic]u64,
}

@(private)
parse_bind_address :: proc(bind_address: string) -> (net.Address, bool) {
	if bind_address == "" do return net.IP4_Loopback, true
	if _, port, _ := net.split_port(bind_address); port != 0 do return nil, false
	addr := net.parse_address(bind_address)
	return addr, addr != nil
}

@(private)
address_is_loopback :: proc(addr: net.Address) -> bool {
	switch a in addr {
	case net.IP4_Address:
		return a[0] == 127
	case net.IP6_Address:
		return a == net.IP6_Loopback
	}
	return false
}

@(private)
get_auth_password :: proc() -> string {
	if NODE.config.network.auth_password != "" do return NODE.config.network.auth_password
	return NODE.auth_password_from_env
}

init_network :: proc(
	local_node_id: Node_ID,
	node_name: string,
	loc := #caller_location,
) {
	sync.rw_mutex_lock(&NODE.node_registry_lock)
	local_addr: net.Endpoint
	if NODE.config.network.port > 0 {
		local_addr = net.Endpoint {
			address = net.IP4_Loopback,
			port    = NODE.config.network.port,
		}
	}
	cloned_name := strings.clone(NODE.name, get_system_allocator())
	NODE.node_registry[local_node_id] = Node_Info {
		node_name = cloned_name,
		address   = local_addr,
		transport = .Same_Process,
	}
	NODE.node_name_to_id[cloned_name] = local_node_id
	sync.rw_mutex_unlock(&NODE.node_registry_lock)


	if NODE.config.network.port == 0 do return
	start_network_listener(loc)
}

start_listening :: proc(port: int, loc := #caller_location) -> bool {
	network := NODE.config.network
	network.port = port
	bind_addr, _ := parse_bind_address(network.bind_address)
	if port <= 0 {
		log.errorf(
			"start_listening(%d): the port must be above 0",
			port,
			location = loc,
		)
		return false
	}
	if refusal := network_exposure_refusal(
		network,
		bind_addr,
		get_auth_password(),
	); refusal != .None {
		log.errorf(
			"start_listening(%d): refusing to listen on %s:%d, %v; set auth_password and enable_encryption or trusted_network in make_network_config(), or keep the default loopback bind_address",
			port,
			network.bind_address,
			port,
			refusal,
			location = loc,
		)
		return false
	}
	if NODE.network_listener_thread != nil || NODE.config.network.port != 0 {
		log.errorf(
			"start_listening(%d): this node already listens on port %d",
			port,
			NODE.config.network.port,
			location = loc,
		)
		return false
	}
	sync.rw_mutex_lock(&NODE.node_registry_lock)
	sync.atomic_store(&NODE.config.network.port, port)
	local := &NODE.node_registry[NODE.node_id]
	local.address = net.Endpoint {
		address = net.IP4_Loopback,
		port    = port,
	}
	sync.rw_mutex_unlock(&NODE.node_registry_lock)
	start_network_listener(loc)
	return true
}

LISTENER_STOPPED :: 0
LISTENER_RUNNING :: 1
LISTENER_STARTING :: 2

@(private)
start_network_listener :: proc(loc: runtime.Source_Code_Location) {
	if NODE.config.sim_mode {
		sim_listen(NODE.config.network.port)
		return
	}

	if !nbio_available() do return

	if NODE.network_listener_thread != nil {
		log.warnf(
			"Network listener is already running on port %d; node_init was called twice without a matching shutdown",
			NODE.config.network.port,
			location = loc,
		)
		return
	}

	Listener_Context :: struct {
		bind_addr: net.Address,
		port:      int,
		logger:    runtime.Logger,
		loc:       runtime.Source_Code_Location,
	}


	listener_proc :: proc(data: rawptr) {
		listener_ctx := cast(^Listener_Context)data
		context.logger = listener_ctx.logger
		defer free(listener_ctx, get_system_allocator())

		endpoint := net.Endpoint {
			address = listener_ctx.bind_addr,
			port    = listener_ctx.port,
		}

		listen_sock, err := net.listen_tcp(endpoint)
		if err != nil {
			log.errorf(
				"Failed to listen on port %d: %v; another process may already hold it, change port in make_network_config",
				listener_ctx.port,
				err,
				location = listener_ctx.loc,
			)
			sync.atomic_store(&NODE.network_listener_running, LISTENER_STOPPED)
			return
		}
		defer net.close(listen_sock)

		log.infof(
			"Node discoverable on %s port %d",
			net.address_to_string(
				listener_ctx.bind_addr,
				context.temp_allocator,
			),
			listener_ctx.port,
		)
		if _, started := sync.atomic_compare_exchange_strong(
			&NODE.network_listener_running,
			LISTENER_STARTING,
			LISTENER_RUNNING,
		); !started {
			return
		}
		net.set_blocking(listen_sock, false)

		pfd := Poll_Fd {
			fd     = platform_socket_fd(listen_sock),
			events = i16(POLLIN),
		}

		for sync.atomic_load(&NODE.network_listener_running) != 0 {
			pfd.revents = 0
			rc := platform_poll(&pfd, 1, 100) // 100ms timeout, then re-check stop flag
			if rc == 0 do continue // timeout
			if rc < 0 do break // error

			client_sock, client_addr, accept_err := net.accept_tcp(listen_sock)
			if accept_err != nil {
				if accept_err == .Would_Block do continue
				break
			}

			if sync.atomic_load(&NODE.network_listener_running) == 0 {
				net.close(client_sock)
				break
			}

			if !accept_incoming_connection(client_sock, client_addr) do net.close(client_sock)
		}

		sync.atomic_store(&NODE.network_listener_running, 0)
	}

	ctx := new(Listener_Context, get_system_allocator())
	ctx.bind_addr, _ = parse_bind_address(NODE.config.network.bind_address)
	ctx.port = NODE.config.network.port
	ctx.logger = NODE.logger
	ctx.loc = NODE.config.loc

	sync.atomic_store(&NODE.network_listener_running, LISTENER_STARTING)
	prev_allocator := context.allocator
	context.allocator = get_system_allocator()
	NODE.network_listener_thread = threads_act.make_thread_with_stack_size(
		ctx,
		listener_proc,
		SERVICE_THREAD_STACK_SIZE,
	)
	context.allocator = prev_allocator
	if NODE.network_listener_thread == nil {
		sync.atomic_store(&NODE.network_listener_running, LISTENER_STOPPED)
		free(ctx, get_system_allocator())
		log.errorf(
			"Failed to create the network listener thread for port %d; this node will not accept incoming connections",
			NODE.config.network.port,
			location = loc,
		)
	}
}

MAX_PENDING_INCOMING_HANDSHAKES :: 32

g_pending_incoming_handshakes: i32

make_connection_actor_data :: proc(
	node_id: Node_ID,
	address: net.Endpoint,
) -> Connection_Actor_Data {
	return Connection_Actor_Data {
		node_id = node_id,
		state = .Disconnected,
		address = address,
		heartbeat_interval = NODE.config.network.heartbeat_interval,
		heartbeat_timeout = NODE.config.network.heartbeat_timeout,
		reconnect_initial_delay = NODE.config.network.reconnect_initial_delay,
		reconnect_retry_delay = NODE.config.network.reconnect_retry_delay,
		auth_password = get_auth_password(),
		ring_config = NODE.config.network.connection_ring,
	}
}

accept_incoming_connection :: proc(
	sock: net.TCP_Socket,
	addr: net.Endpoint,
) -> bool {
	pending := sync.atomic_add(&g_pending_incoming_handshakes, 1)
	if pending >= MAX_PENDING_INCOMING_HANDSHAKES {
		sync.atomic_sub(&g_pending_incoming_handshakes, 1)
		log.warnf(
			"Rejecting connection from %v: too many pending handshakes",
			addr,
		)
		return false
	}

	conn_data := make_connection_actor_data(0, addr)
	conn_data.tcp_socket = sock
	conn_data.is_incoming = true

	actor_name := fmt.tprintf(
		"incoming_%v_%d",
		addr,
		time.to_unix_nanoseconds(now()),
	)

	conn_config := make_actor_config(
		restart_policy = .TRANSIENT,
		use_dedicated_os_thread = true,
	)

	conn_pid, ok := spawn(
		actor_name,
		conn_data,
		Connection_Actor_Behaviour,
		conn_config,
		parent_pid = NODE.pid,
	)
	if !ok {
		sync.atomic_sub(&g_pending_incoming_handshakes, 1)
		return false
	}

	_ = send_message(conn_pid, Start_Receiving{})

	return true
}

tcp_send_all :: proc(socket: net.TCP_Socket, data: []byte) -> bool {
	if len(data) == 0 do return true

	if sim_is_socket(socket) do return sim_stream_write(socket, data)

	total_sent := 0
	wouldblock_spins: u32 = 0
	for total_sent < len(data) {
		n, err := net.send_tcp(socket, data[total_sent:])
		if err != nil {
			if err == .Would_Block {
				wouldblock_spins += 1
				if wouldblock_spins > 100_000 do return false
				intrinsics.cpu_relax()
				continue
			}
			log.errorf("TCP send error: %v", err)
			return false
		}
		if n == 0 {
			log.error("TCP send returned 0 bytes")
			return false
		}
		total_sent += n
		wouldblock_spins = 0
	}
	return true
}

tcp_recv_framed_message :: proc(
	sock: net.TCP_Socket,
	deadline: time.Time,
) -> []byte {
	size_buf: [4]byte
	if !tcp_recv_exactly(sock, size_buf[:], deadline) do return nil

	msg_size := endian.unchecked_get_u32le(size_buf[:])
	if msg_size == 0 || msg_size > HANDSHAKE_MAX_FRAME_SIZE do return nil

	msg := make([]byte, msg_size, actor_system_allocator)
	if !tcp_recv_exactly(sock, msg, deadline) {
		delete(msg, actor_system_allocator)
		return nil
	}
	return msg
}

tcp_recv_exactly :: proc(
	sock: net.TCP_Socket,
	buf: []byte,
	deadline: time.Time,
) -> bool {
	if sim_is_socket(sock) do return sim_stream_read_exactly(sock, buf, deadline)

	total := 0
	for total < len(buf) {
		n, err := net.recv_tcp(sock, buf[total:])
		if err != nil || n == 0 do return false
		total += n
		if total < len(buf) && time.diff(deadline, now()) > 0 do return false
	}
	return true
}


stop_network_listener :: proc() {
	if NODE.config.sim_mode {
		sim_stop_listening(NODE.config.network.port)
		return
	}

	if NODE.network_listener_thread != nil {
		sync.atomic_store(&NODE.network_listener_running, 0)
		thread.join(NODE.network_listener_thread)
		thread.destroy(NODE.network_listener_thread)
		NODE.network_listener_thread = nil
	}
}

deliver_to_target :: #force_inline proc(
	remote_node_id: Node_ID,
	flags: Network_Message_Flags,
	type_hash: u64,
	from_handle: Handle,
	to_handle: Handle,
	to_name: string,
	payload: []byte,
	token: u64,
	$under_batch_pin: bool,
) -> bool {
	filter := NODE.config.network.inbound_filter
	if .BROADCAST in flags {
		if filter != nil &&
		   inbound_refused(
			   filter,
			   remote_node_id,
			   flags,
			   type_hash,
			   from_handle,
			   0,
			   "",
		   ) {
			if type_info, known := get_type_info_by_hash(type_hash);
			   known && type_info.wire_policy != .Any_Actor {
				log_refused_wire_broadcast(type_info, remote_node_id)
			}
			return false
		}
		return deliver_broadcast_locally(
			remote_node_id,
			type_hash,
			from_handle,
			to_handle,
			payload,
			flags,
			under_batch_pin,
		)
	}

	to_pid: PID
	if .BY_NAME in flags {
		found: bool
		to_pid, found = get_actor_pid(to_name)
		if !found {
			log.warnf("Actor '%s' not found for direct delivery", to_name)
			return false
		}
	} else {
		to_pid = pack_pid(to_handle, NODE.node_id)
	}

	type_info, type_ok := get_type_info_by_hash(type_hash)
	if !type_ok {
		log.warnf("Unknown message type hash: %x", type_hash)
		return false
	}

	if filter != nil &&
	   inbound_refused(
		   filter,
		   remote_node_id,
		   flags,
		   type_hash,
		   from_handle,
		   to_pid,
		   to_name,
	   ) {
		if type_info.wire_policy != .Any_Actor do log_refused_wire_type(type_info, remote_node_id)
		return false
	}

	from_pid := pack_pid(from_handle, remote_node_id)
	if type_info.wire_policy != .Any_Actor {
		log_refused_wire_type(type_info, remote_node_id)
		return false
	}

	if .SYSTEM in flags {
		return(
			send_system_from_payload(to_pid, from_pid, payload, type_info) ==
			.OK \
		)
	}

	when under_batch_pin {
		return(
			send_from_payload_under_pin(
				to_pid,
				from_pid,
				payload,
				type_info,
				token,
			) ==
			.OK \
		)
	} else {
		return(
			send_from_payload(to_pid, from_pid, payload, type_info, token) ==
			.OK \
		)
	}
}

@(private)
inbound_refused :: proc(
	filter: Inbound_Filter,
	remote_node_id: Node_ID,
	flags: Network_Message_Flags,
	type_hash: u64,
	from_handle: Handle,
	to_pid: PID,
	to_name: string,
) -> bool {
	type_info, known := get_type_info_by_hash(type_hash)
	if !known do return false
	reclaim_pin()
	defer reclaim_unpin()
	return(
		!filter(
			Inbound_Message {
				from_node = remote_node_id,
				from = pack_pid(from_handle, remote_node_id),
				to = to_pid,
				to_name = to_name if .BY_NAME in flags || to_pid == 0 else get_actor_name(to_pid),
				type_id = type_info.type_id,
				system = .SYSTEM in flags,
				broadcast = .BROADCAST in flags,
			},
		) \
	)
}

@(private)
lifecycle_refused :: proc(from_node: Node_ID, type_id: typeid) -> bool {
	filter := NODE.config.network.inbound_filter
	if filter == nil do return false
	return(
		!filter(
			Inbound_Message {
				from_node = from_node,
				from = pack_pid(Handle{}, from_node),
				type_id = type_id,
				lifecycle = true,
				subscription = type_id == Subscribe_Remote ||
				type_id == Unsubscribe_Remote,
			},
		) \
	)
}

@(private)
control_refused :: proc(from_node: Node_ID, control: Inbound_Control) -> bool {
	filter := NODE.config.network.inbound_filter
	if filter == nil do return false
	return(
		!filter(
			Inbound_Message {
				from_node = from_node,
				from = pack_pid(Handle{}, from_node),
				control = control,
			},
		) \
	)
}

deliver_broadcast_locally :: proc(
	remote_node_id: Node_ID,
	type_hash: u64,
	from_handle: Handle,
	to_handle: Handle,
	payload: []byte,
	flags: Network_Message_Flags,
	$under_batch_pin: bool,
) -> bool {
	actor_type_hash := transmute(u64)to_handle
	local_type, type_found := get_actor_type_by_hash(actor_type_hash)
	if !type_found {
		log.warnf("Unknown actor type hash in broadcast: %x", actor_type_hash)
		return false
	}

	type_info, info_ok := get_type_info_by_hash(type_hash)
	if !info_ok {
		log.warnf("Unknown message type hash in broadcast: %x", type_hash)
		return false
	}
	if type_info.wire_policy != .Any_Actor {
		log_refused_wire_broadcast(type_info, remote_node_id)
		return false
	}

	from_pid := pack_pid(from_handle, remote_node_id)
	list := &NODE.type_subscribers[local_type]
	n := sync.atomic_load_explicit(&list.local_count, .Acquire)
	block := load_subscriber_block(list)
	if block == nil do return true

	if n >= FANOUT_SHARD_THRESHOLD &&
	   sync.atomic_load_explicit(&NODE.fanout_ready, .Acquire) {
		deliver_broadcast_sharded(from_pid, type_hash, local_type, n, payload)
		return true
	}

	for i in 0 ..< n {
		pid := PID(sync.atomic_load_explicit(&block.pids[i], .Acquire))
		if pid == 0 do continue
		when under_batch_pin {
			send_from_payload_under_pin(pid, from_pid, payload, type_info)
		} else {
			send_from_payload(pid, from_pid, payload, type_info)
		}
	}

	return true
}

@(private)
log_refused_wire_type :: proc(
	type_info: ^Message_Type_Info,
	remote_node_id: Node_ID,
) {
	node_name, _ := get_node_name(remote_node_id)
	switch type_info.wire_policy {
	case .Local_Only:
		log.warnf(
			"Refused a %s from node %d (%s): the type is only accepted from local senders",
			type_info.name,
			remote_node_id,
			node_name,
		)
	case .Connection_Stream:
		log.warnf(
			"Refused a %s from node %d (%s): the type is only accepted on the connection's lifecycle stream",
			type_info.name,
			remote_node_id,
			node_name,
		)
	case .Any_Actor:
	}
}

@(private)
log_refused_wire_broadcast :: proc(
	type_info: ^Message_Type_Info,
	remote_node_id: Node_ID,
) {
	if type_info.wire_policy == .Local_Only {
		log_refused_wire_type(type_info, remote_node_id)
		return
	}
	node_name, _ := get_node_name(remote_node_id)
	log.warnf(
		"Refused a %s from node %d (%s): a broadcast only carries types any peer may send to any actor",
		type_info.name,
		remote_node_id,
		node_name,
	)
}

send_remote :: #force_inline proc(
	to: PID,
	content: $T,
	loc := #caller_location,
) -> Send_Error {
	v := content
	return send_remote_impl(to, &v, get_validated_message_info_ptr(T), {}, loc)
}

get_or_create_connection :: proc(node_id: Node_ID) -> PID {
	if node_id == 0 || node_id >= MAX_NODES do return 0

	if !nbio_available() do return 0

	node_info, info_ok := get_node_info(node_id)
	if !info_ok do return 0

	existing_pid := PID(
		sync.atomic_load_explicit(
			cast(^u64)&NODE.connection_actors[node_id],
			.Acquire,
		),
	)

	if existing_pid == CLOSING_PID do return 0

	if existing_pid != 0 {
		actor_ptr, actor_exists := get(&NODE.actor_registry, existing_pid)
		if actor_exists && actor_ptr != nil {
			if node_info.address.port == 0 do return existing_pid
			_ = send_message(
				existing_pid,
				Connect_Request {
					node_id = node_id,
					address = node_info.address,
				},
			)
			return existing_pid
		}
		_, _ = sync.atomic_compare_exchange_strong_explicit(
			cast(^u64)&NODE.connection_actors[node_id],
			u64(existing_pid),
			u64(0),
			.Acq_Rel,
			.Acquire,
		)
	}

	if node_info.address.port == 0 do return 0

	if get_or_create_node_ring(node_id, NODE.config.network.connection_ring) == nil do return 0

	conn_data := make_connection_actor_data(node_id, node_info.address)
	conn_data.node_name = node_info.node_name

	conn_config := make_actor_config(
		restart_policy = .PERMANENT,
		max_restarts = 5,
		restart_window = 60 * time.Second,
		use_dedicated_os_thread = true,
	)

	conn_pid, spawn_ok := spawn(
		fmt.tprintf("%s_connection_pending", node_info.node_name),
		conn_data,
		Connection_Actor_Behaviour,
		conn_config,
		parent_pid = NODE.pid,
	)
	if !spawn_ok {
		log.errorf(
			"Failed to spawn the connection actor for node '%s'; the actor registry may be full",
			node_info.node_name,
		)
		return 0
	}

	_, cas_ok := sync.atomic_compare_exchange_strong_explicit(
		cast(^u64)&NODE.connection_actors[node_id],
		u64(0),
		u64(conn_pid),
		.Acq_Rel,
		.Acquire,
	)
	if !cas_ok {
		existing := PID(
			sync.atomic_load_explicit(
				cast(^u64)&NODE.connection_actors[node_id],
				.Acquire,
			),
		)
		_ = terminate_actor(conn_pid, .SHUTDOWN)
		if existing == CLOSING_PID do return 0
		return existing
	}

	if node_is_gone(node_id) {
		_ = terminate_actor(conn_pid, .SHUTDOWN)
		return 0
	}

	_ = send_message(
		conn_pid,
		Connect_Request{node_id = node_id, address = node_info.address},
	)

	return conn_pid
}

ipv4_to_u32 :: proc(addr: net.Address) -> u32 {
	ip4: net.IP4_Address
	switch a in addr {
	case net.IP4_Address:
		ip4 = a
	case net.IP6_Address:
		return 0
	}
	return(
		u32(ip4[0]) << 24 |
		u32(ip4[1]) << 16 |
		u32(ip4[2]) << 8 |
		u32(ip4[3]) \
	)
}

u32_to_ipv4 :: proc(ip: u32) -> net.IP4_Address {
	return net.IP4_Address {
		u8(ip >> 24),
		u8(ip >> 16 & 0xFF),
		u8(ip >> 8 & 0xFF),
		u8(ip & 0xFF),
	}
}

build_endpoint_from_broadcast :: proc(
	msg: Actor_Spawned_Broadcast,
) -> net.Endpoint {
	if msg.source_port == 0 {
		return {}
	}
	return net.Endpoint {
		address = u32_to_ipv4(msg.source_ip),
		port = int(msg.source_port),
	}
}

DEFAULT_BROADCAST_TTL :: 3

broadcast_actor_spawned :: proc(
	pid: PID,
	name: string,
	actor_type: Actor_Type,
	parent_pid: PID,
) {
	if NODE.shutting_down do return

	if pid == NODE.pid || pid == NODE.observer_pid do return

	if sync.atomic_load(&NODE.next_node_id) <= 2 do return

	local_info := NODE.node_registry[NODE.node_id]

	msg := Actor_Spawned_Broadcast {
		pid                = pid,
		name               = name,
		actor_type         = actor_type,
		parent_pid         = parent_pid,
		source_incarnation = NODE.incarnation,
		source_seq         = sync.atomic_add(&NODE.gossip_seq, 1) + 1,
		ttl                = DEFAULT_BROADCAST_TTL,
		source_node_name   = NODE.name,
		source_port        = u16(local_info.address.port),
		source_ip          = ipv4_to_u32(local_info.address.address),
	}

	broadcast_to_others(msg, only_stream_peers = true)
}

broadcast_actor_terminated :: proc(
	pid: PID,
	name: string,
	reason: Termination_Reason,
) {
	if NODE.shutting_down do return

	if pid == NODE.pid || pid == NODE.observer_pid do return

	if sync.atomic_load(&NODE.next_node_id) <= 2 do return

	msg := Actor_Terminated_Broadcast {
		pid                = pid,
		name               = name,
		reason             = reason,
		source_incarnation = NODE.incarnation,
		source_seq         = sync.atomic_add(&NODE.gossip_seq, 1) + 1,
		ttl                = DEFAULT_BROADCAST_TTL,
		source_node_name   = NODE.name,
	}

	broadcast_to_others(msg, only_stream_peers = true)
}

broadcast_to_others :: proc(
	msg: $T,
	except: Node_ID = 0,
	only_stream_peers := false,
) {
	stack_buf: [((size_of(T) + WIRE_FORMAT_OVERHEAD + 63) / 64) * 64]byte
	frame: []byte
	registered_limit := int(sync.atomic_load(&NODE.next_node_id))
	for node_id in 2 ..< registered_limit {
		if Node_ID(node_id) == except do continue
		if only_stream_peers && !sync.atomic_load(&NODE.lifecycle_stream_peers[node_id]) do continue
		ring := get_connection_ring(Node_ID(node_id))
		if ring != nil && sync.atomic_load(&ring.state) == .Ready {
			if frame == nil {
				built: bool
				frame, built = build_lifecycle_frame(stack_buf[:], msg)
				if !built do return
			}
			if !batch_append_message_retry(ring, frame) {
				log.warnf(
					"Failed to append lifecycle message to ring for node %d",
					ring.node_id,
				)
			}
		}
	}
}

GOSSIP_RELAY_FANOUT :: 3

relay_broadcast :: proc(msg: $T, from_node: Node_ID, source_node: Node_ID) {
	registered_limit := int(sync.atomic_load(&NODE.next_node_id))
	span := registered_limit - 2
	if span <= 0 do return
	stack_buf: [((size_of(T) + WIRE_FORMAT_OVERHEAD + 63) / 64) * 64]byte
	frame: []byte
	relayed := 0
	offset := int(sync.atomic_add(&NODE.gossip_relay_rotation, 1))
	for i in 0 ..< span {
		node_id := Node_ID(2 + (offset + i) % span)
		if node_id == from_node || node_id == source_node do continue
		if !sync.atomic_load(&NODE.lifecycle_stream_peers[node_id]) do continue
		ring := get_connection_ring(node_id)
		if ring == nil || sync.atomic_load(&ring.state) != .Ready do continue
		if frame == nil {
			built: bool
			frame, built = build_lifecycle_frame(stack_buf[:], msg)
			if !built do return
		}
		_ = batch_append_message(ring, frame)
		relayed += 1
		if relayed == GOSSIP_RELAY_FANOUT do break
	}
}

@(private)
build_lifecycle_frame :: proc(buf: []byte, msg: $T) -> ([]byte, bool) {
	from_handle, _ := unpack_pid(get_self_pid())

	value := msg
	info := get_validated_message_info_ptr(T)
	needed :=
		4 +
		NETWORK_HEADER_SIZE +
		info.size +
		calculate_variable_data_size(&value, info)
	frame := buf
	if needed > len(frame) do frame = make([]byte, needed, context.temp_allocator)

	msg_len := build_wire_format_into_buffer(
		frame,
		msg,
		Handle{},
		from_handle,
		{.LIFECYCLE_EVENT},
		"",
	)
	if msg_len == 0 {
		log.warnf(
			"Failed to build lifecycle message wire format for %v, needed %d bytes",
			typeid_of(T),
			needed,
		)
		return nil, false
	}
	return frame[:msg_len], true
}

send_lifecycle_message :: proc(ring: ^Connection_Ring, msg: $T) {
	if ring == nil do return

	stack_buf: [((size_of(T) + WIRE_FORMAT_OVERHEAD + 63) / 64) * 64]byte
	frame, built := build_lifecycle_frame(stack_buf[:], msg)
	if !built do return

	if !batch_append_message_retry(ring, frame) {
		log.warnf(
			"Failed to append lifecycle message to ring for node %d",
			ring.node_id,
		)
	}
}

get_node_name :: proc(node_id: Node_ID) -> (string, bool) {
	info, ok := get_node_info(node_id)
	if !ok do return "", false
	return info.node_name, true
}

send_remote_by_name :: #force_inline proc(
	node_name: string,
	actor_name: string,
	content: $T,
	loc := #caller_location,
) -> Send_Error {
	v := content
	return send_remote_by_name_impl(
		node_name,
		actor_name,
		&v,
		get_validated_message_info_ptr(T),
		loc,
	)
}

MAX_PENDING_SPAWNS :: 64
SPAWN_REMOTE_TIMEOUT :: 5 * time.Second

@(private)
Pending_Spawn :: struct {
	sema:      sync.Atomic_Sema,
	response:  Remote_Spawn_Response,
	error_buf: [256]u8,
	error_len: int,
	active:    bool,
}

@(private)
g_pending_spawns: [MAX_PENDING_SPAWNS]Pending_Spawn
@(private)
g_pending_spawn_ids: [MAX_PENDING_SPAWNS]u64
@(private)
g_spawn_request_counter: u64

@(require_results)
spawn_remote :: proc(
	spawn_func_name: string,
	actor_name: string,
	target_node: string,
	parent_pid: PID = 0,
	timeout: time.Duration = SPAWN_REMOTE_TIMEOUT,
	loc := #caller_location,
) -> (
	PID,
	bool,
) {
	return spawn_remote_impl(
		spawn_func_name,
		actor_name,
		target_node,
		supervising_parent(parent_pid),
		timeout,
		true,
		loc,
	)
}

@(private)
spawn_remote_impl :: proc(
	spawn_func_name: string,
	actor_name: string,
	target_node: string,
	parent_pid: PID,
	timeout: time.Duration,
	register_with_parent: bool,
	loc := #caller_location,
) -> (
	PID,
	bool,
) {
	context.logger = diagnostic_logger(context.logger)
	_, registered := get_spawn_func_by_hash(fnv1a_hash(spawn_func_name))
	if !registered {
		log.errorf(
			"Spawn function '%s' is not registered locally, it likely won't exist on node '%s' either; register it with the same name on both nodes",
			spawn_func_name,
			target_node,
			location = loc,
		)
	}

	node_id, ok := get_node_by_name(target_node)
	if !ok {
		log.errorf(
			"Cannot spawn '%s' remotely: node '%s' is not known; check the spelling and register it with register_node first",
			actor_name,
			target_node,
			location = loc,
		)
		return 0, false
	}

	request_id := sync.atomic_add(&g_spawn_request_counter, 1) + 1
	slot_idx := -1
	for i in 0 ..< MAX_PENDING_SPAWNS {
		_, exchanged := sync.atomic_compare_exchange_strong_explicit(
			&g_pending_spawn_ids[i],
			0,
			request_id,
			.Acquire,
			.Relaxed,
		)
		if exchanged {
			slot_idx = i
			break
		}
	}
	if slot_idx == -1 {
		log.errorf(
			"Cannot spawn '%s' on node '%s': all %d remote spawn slots are in flight; wait for outstanding spawn_remote calls to finish",
			actor_name,
			target_node,
			MAX_PENDING_SPAWNS,
			location = loc,
		)
		return 0, false
	}
	defer sync.atomic_store_explicit(
		&g_pending_spawn_ids[slot_idx],
		0,
		.Release,
	)

	pending := &g_pending_spawns[slot_idx]
	for sync.atomic_sema_wait_with_timeout(&pending.sema, time.Microsecond) {
	}
	pending.active = true
	pending.response = {}
	pending.error_len = 0

	request := Remote_Spawn_Request {
		request_id           = request_id,
		parent_pid           = parent_pid,
		spawn_func_name_hash = fnv1a_hash(spawn_func_name),
		actor_name           = actor_name,
	}

	ring := ensure_ring_for_node(node_id)
	if ring == nil {
		log.errorf(
			"Cannot spawn '%s' on node '%s': no connection to that node could be established; check it is running and reachable",
			actor_name,
			target_node,
			location = loc,
		)
		return 0, false
	}
	send_lifecycle_message(ring, request)

	if !spawn_response_wait(&pending.sema, timeout) {
		log.errorf(
			"Remote spawn of '%s' via '%s' on node '%s' timed out after %v; the node may be unreachable or not draining its ring",
			actor_name,
			spawn_func_name,
			target_node,
			timeout,
			location = loc,
		)
		return 0, false
	}

	response := pending.response

	if response.request_id != request_id {
		log.errorf(
			"Remote spawn of '%s' on node '%s' received a stale response (request %d, got %d), treating as failed",
			actor_name,
			target_node,
			request_id,
			response.request_id,
			location = loc,
		)
		return 0, false
	}

	if !response.success {
		log.errorf(
			"Remote spawn of '%s' via '%s' failed on node '%s': %s",
			actor_name,
			spawn_func_name,
			target_node,
			string(pending.error_buf[:pending.error_len]),
			location = loc,
		)
		return 0, false
	}

	remote_handle, _ := unpack_pid(response.pid)
	child_pid := pack_pid(remote_handle, node_id)

	if register_with_parent && parent_pid != 0 {
		add_child_msg := Add_Child {
			existing_pid         = child_pid,
			spawn_func_name_hash = request.spawn_func_name_hash,
			name                 = actor_name,
		}
		if err := send_message(parent_pid, add_child_msg); err != .OK {
			log.warnf(
				"spawn_remote('%s'): spawned %v on '%s' but could not register it with parent %v (%v); the parent will not supervise it or see its termination",
				actor_name,
				child_pid,
				target_node,
				parent_pid,
				err,
				location = loc,
			)
		}
	}

	return child_pid, true
}

@(private)
spawn_response_wait :: proc(
	sema: ^sync.Atomic_Sema,
	timeout: time.Duration,
) -> bool {
	if !NODE.config.sim_mode do return sync.atomic_sema_wait_with_timeout(sema, timeout)
	deadline := time.time_add(now(), timeout)
	co := coro.running()
	for _ in 0 ..< 1_000_000 {
		if sync.atomic_sema_wait_with_timeout(sema, time.Microsecond) do return true
		if time.diff(deadline, now()) > 0 do return false
		if co != nil {
			handle := cast(^Pooled_Actor_Handle)coro.get_user_data(co)
			handle.wants_reschedule = true
			coro.yield(co)
		} else if !sim_pump_any() {
			runtime_sleep(1 * time.Millisecond)
			sim_wake_transport_waiters()
		}
	}
	return false
}

@(private)
resolve_spawn_request :: proc(response: Remote_Spawn_Response) {
	for i in 0 ..< MAX_PENDING_SPAWNS {
		if sync.atomic_load_explicit(&g_pending_spawn_ids[i], .Acquire) ==
		   response.request_id {
			stored := response
			n := min(
				len(response.error_msg),
				len(g_pending_spawns[i].error_buf),
			)
			copy(
				g_pending_spawns[i].error_buf[:n],
				transmute([]u8)response.error_msg[:n],
			)
			g_pending_spawns[i].error_len = n
			stored.error_msg = ""
			g_pending_spawns[i].response = stored
			sync.atomic_sema_post(&g_pending_spawns[i].sema)
			return
		}
	}
	log.warnf(
		"Received Remote_Spawn_Response for unknown request_id %d",
		response.request_id,
	)
}
