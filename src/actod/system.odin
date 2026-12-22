package actod

import "../pkgs/coro"
import "../pkgs/threads_act"
import "base:runtime"
import "core:log"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

SYSTEM_MSG :: union {
	Terminate,
	Actor_Stopped,
	Remove_Child,
	Add_Child,
	Set_Parent,
	Get_Stats,
	Rename_Actor,
	Reload_Behaviour,
}

Reload_Behaviour :: struct {
	generation: u32,
}

Terminate :: struct {
	reason: Termination_Reason,
}

Actor_Stopped :: struct {
	child_pid:      PID,
	reason:         Termination_Reason,
	restart_policy: Restart_Policy,
	child_name:     string,
	child_index:    int,
}

Remove_Child :: struct {
	child_pid: PID,
}

Add_Child :: struct {
	spawn_func:           SPAWN,
	existing_pid:         PID,
	spawn_func_name_hash: u64, // remote
	name:                 string,
}

Set_Parent :: struct {
	new_parent: PID,
	spawn_func: SPAWN,
}

// Observer system messages
Get_Stats :: struct {
	requester: PID, // Observer PID
}

Rename_Actor :: struct {
	new_name: string,
}

Actor_Spawned_Broadcast :: struct {
	pid:                PID,
	name:               string,
	actor_type:         Actor_Type,
	parent_pid:         PID,
	source_incarnation: u64,
	source_seq:         u64,
	ttl:                u8,
	source_node_name:   string,
	source_port:        u16,
	source_ip:          u32,
}

Actor_Terminated_Broadcast :: struct {
	pid:                      PID,
	name:                     string,
	reason:                   Termination_Reason,
	source_incarnation:       u64,
	source_seq:               u64,
	ttl:                      u8,
	inferred_from_disconnect: bool,
	source_node_name:         string,
}

Remote_Spawn_Request :: struct {
	request_id:           u64,
	parent_pid:           PID,
	spawn_func_name_hash: u64,
	actor_name:           string,
}

Remote_Spawn_Response :: struct {
	request_id: u64,
	success:    bool,
	pid:        PID,
	error_msg:  string,
}

Subscribe_Remote :: struct {
	type_name_hash: u64,
	count:          u32,
}

Unsubscribe_Remote :: struct {
	type_name_hash: u64,
	count:          u32,
}

Fan_Task :: struct {
	from_pid:   PID,
	exclude:    PID,
	type_hash:  u64,
	actor_type: Actor_Type,
	start:      u32,
	end:        u32,
	payload:    []u8,
}

@(init)
init_system_messages :: proc "contextless" () {
	register_message_type(PID)
	register_internal_message_type(Terminate, .Any_Actor)
	register_internal_message_type(Actor_Stopped, .Any_Actor)
	register_internal_message_type(Remove_Child, .Local_Only)
	register_internal_message_type(Add_Child, .Local_Only)
	register_internal_message_type(Set_Parent, .Local_Only)
	register_internal_message_type(Get_Stats, .Local_Only)
	register_internal_message_type(Connect_Request, .Local_Only)
	register_internal_message_type(Remote_Message, .Local_Only)
	register_internal_message_type(Start_Receiving, .Local_Only)
	register_internal_message_type(Rename_Actor, .Local_Only)
	register_internal_message_type(Close_Connection, .Local_Only)
	register_internal_message_type(Node_Gone, .Local_Only)
	register_internal_message_type(Actor_Spawned_Broadcast, .Connection_Stream)
	register_internal_message_type(
		Actor_Terminated_Broadcast,
		.Connection_Stream,
	)
	register_internal_message_type(Remote_Spawn_Request, .Connection_Stream)
	register_internal_message_type(Remote_Spawn_Response, .Connection_Stream)
	register_internal_message_type(Subscribe_Remote, .Connection_Stream)
	register_internal_message_type(Unsubscribe_Remote, .Connection_Stream)
	register_internal_message_type(Scale_Up_Request, .Local_Only)
	register_internal_message_type(Pool_Ring_Closed, .Local_Only)
	register_internal_message_type(Adopt_Pool_Ring, .Local_Only)
	register_internal_message_type(Reload_Behaviour, .Local_Only)
	register_internal_message_type(Fan_Task, .Local_Only)
}

Node_Actor_Data :: struct {
	name: string,
}

Node_Behaviour :: Actor_Behaviour(Node_Actor_Data) {
	handle_message = handle_node_message,
	init           = system_actor_init,
	terminate      = terminate_system,
}

@(private)
system_actor_init :: proc(data: ^Node_Actor_Data) {
	NODE.node_id = 1
	init_network(NODE.node_id, data.name, NODE.config.loc)
}

@(private)
terminate_system :: proc(data: ^Node_Actor_Data) {
	destroy_all_connection_rings()

	for i in 0 ..< MAX_NODES {
		if NODE.node_registry[i].node_name != "" {
			delete(NODE.node_registry[i].node_name, get_system_allocator())
			delete(NODE.node_registry[i].gossip.ahead)
			NODE.node_registry[i] = {}
		}
	}

	if NODE.node_name_to_id != nil {
		delete(NODE.node_name_to_id)
		NODE.node_name_to_id = nil
	}
	NODE.connection_actors = {}
	NODE.outgoing_without_socket = {}
	NODE.close_requests = {}
	NODE.lifecycle_stream_peers = {}
	if NODE.fanout_pids != nil {
		delete(NODE.fanout_pids, get_system_allocator())
		NODE.fanout_pids = nil
	}
	sync.atomic_store_explicit(&NODE.fanout_ready, false, .Release)
	sync.atomic_store_explicit(&NODE.fanout_claim, 0, .Release)
}

Node_State :: struct {
	pid:                      PID,
	node_id:                  Node_ID,
	next_node_id:             Node_ID,
	name:                     string,
	started:                  bool,
	shutting_down:            bool,
	config:                   System_Config,
	auth_password_from_env:   string,
	actor_registry:           PID_Map(rawptr, PID),
	worker_pool:              Worker_Pool,
	type_subscribers:         [MAX_ACTOR_TYPES]Type_Subscriber_List,
	timer_registry:           Timer_Registry,
	next_timer_id:            u32,
	timer_pid:                PID,
	sim_now:                  time.Time,
	observer_pid:             PID,
	hot_reload_pid:           PID,
	logger:                   runtime.Logger,
	logger_data:              ^Actor_Logger_Data,
	shutdown_leaked_actors:   int,
	signal_wake:              sync.Atomic_Sema,
	stop_requested:           bool,
	blocking_actor:           ^Actor,
	awaiting_signal:          bool,
	failed:                   bool,
	signal_handler_installed: bool,
	signal_relay_wake:        sync.Atomic_Sema,
	signal_relay_stop:        bool,
	signal_relay_thread:      ^thread.Thread,
	root_supervisor_pid:      PID,
	root_supervisor_children: [dynamic]SPAWN,
	reclaim:                  Reclaim_State,
	incarnation:              u64,
	gossip_seq:               u64,
	gossip_relay_rotation:    u64,
	node_registry:            [MAX_NODES]Node_Info,
	connection_rings:         [MAX_NODES]^Connection_Ring, // NODE-owned, see get_or_create_node_ring
	connection_pools:         [MAX_NODES]^Connection_Pool, // NODE-owned, rings park instead of freeing
	ring_id_counter:          u64,
	node_name_to_id:          map[string]Node_ID,
	node_registry_lock:       sync.RW_Mutex,
	connection_actors:        [MAX_NODES]PID,
	outgoing_without_socket:  [MAX_NODES]PID,
	close_requests:           [MAX_NODES]PID,
	lifecycle_stream_peers:   [MAX_NODES]bool,
	fanout_pids:              []PID,
	fanout_claim:             u32,
	fanout_ready:             bool,
	network_listener_thread:  ^thread.Thread,
	network_listener_running: i32,
	shutdown_signal_port:     int, // Port for shutdown signaling
	actor_slab:               Slot_Slab,
	coro_slab:                Slot_Slab,
}

default_node: Node_State
NODE: ^Node_State = &default_node

@(init)
init_default_node :: proc "contextless" () {
	context = runtime.default_context()
	default_node.reclaim.epoch = 1
	default_node.node_id = 1
	default_node.next_node_id = 2
	node_own_config_strings(&default_node, DEFAULT_SYSTEM_CONFIG)
}

@(private)
node_own_config_strings :: proc(node: ^Node_State, opts: System_Config) {
	sys_allocator := get_system_allocator()
	old_auth := node.config.network.auth_password
	old_bind := node.config.network.bind_address
	cloned_auth := strings.clone(opts.network.auth_password, sys_allocator)
	cloned_bind := strings.clone(opts.network.bind_address, sys_allocator)
	node.config = opts
	node.config.network.auth_password = cloned_auth
	node.config.network.bind_address = cloned_bind
	delete(old_auth, sys_allocator)
	delete(old_bind, sys_allocator)

	delete(node.auth_password_from_env, sys_allocator)
	node.auth_password_from_env = os.get_env(
		"ACTOD_AUTH_PASSWORD",
		sys_allocator,
	)
}

get_local_node_name :: proc() -> string {
	return NODE.name
}

get_local_node_pid :: proc() -> PID {
	return NODE.pid
}


get_node_log_ctx :: proc() -> log.Logger {
	return NODE.logger
}

@(private)
Network_Exposure_Refusal :: enum {
	None,
	Missing_Auth_Password,
	Plaintext_On_Untrusted_Network,
}

@(private)
network_exposure_refusal :: proc(
	network: Network_Config,
	bind_addr: net.Address,
	auth_password: string,
) -> Network_Exposure_Refusal {
	if network.port <= 0 || address_is_loopback(bind_addr) do return .None
	if auth_password == "" do return .Missing_Auth_Password
	if !network.enable_encryption && !network.trusted_network do return .Plaintext_On_Untrusted_Network
	return .None
}

node_init :: proc(name: string, opts := NODE.config, loc := #caller_location) {
	sys_allocator := get_system_allocator()
	cloned_name := strings.clone(name, sys_allocator)
	if len(NODE.name) > 0 do delete(NODE.name, sys_allocator)
	NODE.name = cloned_name

	logging_config := opts.actor_config.logging
	logging_config.ident = NODE.name
	NODE.logger = make_logger(logging_config)
	context.logger = NODE.logger

	node_own_config_strings(NODE, opts)
	if NODE.config.loc.file_path == "" do NODE.config.loc = loc

	if largest_name, largest_bytes := largest_registered_message();
	   largest_bytes > NODE.config.actor_config.page_size {
		panic_at(
			loc,
			"node_init('%s'): actor_config.page_size is %d B but the registered message type %s needs %d B of page%s, so every send of it would fail. Raise page_size, or shrink the type",
			name,
			NODE.config.actor_config.page_size,
			largest_name,
			largest_bytes,
			config_origin(opts.loc),
		)
	}

	bind_addr, bind_ok := parse_bind_address(NODE.config.network.bind_address)
	if !bind_ok {
		panic_at(
			loc,
			"node_init('%s'): network.bind_address must be an IP address (e.g. \"127.0.0.1\", \"0.0.0.0\", \"::\"), got %q%s",
			name,
			NODE.config.network.bind_address,
			config_origin(opts.loc),
		)
	}

	if opts.network.enable_encryption && encryption_hooks.handshake == nil {
		panic_at(
			loc,
			"node_init('%s'): network.enable_encryption is set but the encryption package is not linked, add `import _ \"actod/encryption\"` to the program",
			name,
		)
	}
	if opts.network.enable_encryption && get_auth_password() == "" {
		panic_at(
			loc,
			"node_init('%s'): network.enable_encryption is set but auth_password is empty%s. Set auth_password in make_network_config() or the ACTOD_AUTH_PASSWORD env var, an empty password derives a key shared by every actod process",
			name,
			config_origin(opts.loc),
		)
	}

	switch network_exposure_refusal(
		opts.network,
		bind_addr,
		get_auth_password(),
	) {
	case .None:
	case .Missing_Auth_Password:
		panic_at(
			loc,
			"node_init('%s'): refusing to listen on %s:%d with NO authentication and NO encryption%s. Any host that can reach this port could spawn actors, deliver messages, and terminate actors on this node. Set auth_password in make_network_config() or the ACTOD_AUTH_PASSWORD env var (and preferably enable_encryption), or keep the default loopback bind_address",
			name,
			NODE.config.network.bind_address,
			opts.network.port,
			config_origin(opts.loc),
		)
	case .Plaintext_On_Untrusted_Network:
		panic_at(
			loc,
			"node_init('%s'): refusing to listen on %s:%d in plaintext with trusted_network = false%s. The password exchange is offline-crackable and frames carry no post-auth integrity protection. Set enable_encryption = true, or set trusted_network = true in make_network_config() if every host that can reach this port is trusted, or keep the default loopback bind_address",
			name,
			NODE.config.network.bind_address,
			opts.network.port,
			config_origin(opts.loc),
		)
	}
	if opts.network.port > 0 &&
	   !address_is_loopback(bind_addr) &&
	   !opts.network.enable_encryption {
		log.warnf(
			"node_init('%s'): listening on %s:%d with plaintext authentication%s. The password exchange is offline-crackable and frames carry no post-auth integrity protection; set enable_encryption = true unless the network is trusted",
			name,
			NODE.config.network.bind_address,
			opts.network.port,
			config_origin(opts.loc),
		)
	}

	NODE.started = true
	NODE.shutting_down = false
	sync.atomic_store(&NODE.failed, false)
	NODE.shutdown_leaked_actors = 0
	NODE.incarnation = generate_nonzero_nonce()
	sync.atomic_store(&NODE.gossip_seq, 0)
	if NODE.node_name_to_id == nil {
		NODE.node_name_to_id = make(map[string]Node_ID, get_system_allocator())
	}

	NODE.connection_actors = {}
	NODE.outgoing_without_socket = {}
	NODE.close_requests = {}
	NODE.lifecycle_stream_peers = {}

	registry_size := opts.actor_registry_size
	if registry_size == 0 do registry_size = 256
	pid_map_init(&NODE.actor_registry, registry_size)

	if opts.actor_slab_slots > 0 {
		slot_size := actor_arena_slot_size(opts.actor_config)
		if !slot_slab_init(
			&NODE.actor_slab,
			slot_size,
			u64(opts.actor_slab_slots),
		) {
			log.warnf(
				"node_init('%s'): could not reserve an actor slab of %d slots x %d B, falling back to a dedicated mapping per actor",
				name,
				opts.actor_slab_slots,
				slot_size,
			)
		}
		if !slot_slab_init(
			&NODE.coro_slab,
			coro_slot_size(uint(opts.actor_config.coro_stack_size)),
			u64(opts.actor_slab_slots),
		) {
			log.warnf(
				"node_init('%s'): could not reserve a coro slab of %d slots, falling back to a dedicated mapping per coroutine",
				name,
				opts.actor_slab_slots,
			)
		}
	}

	worker_count := opts.worker_count
	if worker_count == 0 do worker_count = threads_act.get_cpu_count()
	worker_pool_init(worker_count)

	system_config := opts.actor_config

	system_children: [dynamic]SPAWN
	append(&system_children, spawn_timer_child)
	if opts.enable_observer do append(&system_children, spawn_observer_child)
	if opts.hot_reload_dev {
		if hot_reload_hooks.spawn_child == nil {
			panic_at(
				loc,
				"node_init('%s'): hot_reload_dev = true but the hot reload package is not linked, add `import _ \"actod/hot_reload_dev\"` to the program",
				name,
			)
		}
		append(&system_children, hot_reload_hooks.spawn_child)
	}
	append(&system_children, spawn_root_supervisor_child)
	NODE.root_supervisor_children = system_config.children
	NODE.config.actor_config.children = nil
	system_config.children = system_children

	spawning_node_actor = true
	NODE.pid, NODE.started = spawn(
		name,
		Node_Actor_Data{name = NODE.name},
		Node_Behaviour,
		system_config,
		0,
		loc,
	)
	spawning_node_actor = false
	delete(system_children)
	delete(NODE.root_supervisor_children)
	NODE.root_supervisor_children = nil
	if !NODE.started do panic_at(loc, "node_init('%s'): the node actor could not be spawned", name)

	if opts.blocking_child != nil {
		log.info("Starting blocking child on main thread")
		setup_signal_handler()
		start_signal_relay()
		spawning_blocking_child = true
		opts.blocking_child("", 0)
		spawning_blocking_child = false
		stop_signal_relay()
	}

}

send_node_msg :: proc(content: SYSTEM_MSG, loc := #caller_location) -> bool {
	actor, ok := get_actor_from_pointer(
		get(&NODE.actor_registry, NODE.pid),
		true,
	)
	if !ok {
		log.errorf(
			"cannot deliver %v to the node actor: the node is not running, call node_init() first",
			content,
			location = loc,
		)
		return false
	}

	switch v in content {
	case Terminate:
		return send(NODE.pid, v, actor, loc) == .OK
	case Actor_Stopped:
		return send_to_node_mailbox(actor, v, loc)
	case Remove_Child:
		return send_to_node_mailbox(actor, v, loc)
	case Add_Child:
		return send_to_node_mailbox(actor, v, loc)
	case Set_Parent:
		return send_to_node_mailbox(actor, v, loc)
	case Get_Stats:
		return send_to_node_mailbox(actor, v, loc)
	case Rename_Actor:
		return send_to_node_mailbox(actor, v, loc)
	case Reload_Behaviour:
		return send_to_node_mailbox(actor, v, loc) // forwarded to target actors
	}

	unreachable()
}

@(private)
send_to_node_mailbox :: #force_inline proc(
	actor: ^Actor,
	content: $T,
	loc := #caller_location,
) -> bool {
	state := sync.atomic_load(&actor.state)
	if state == .TERMINATED || state == .THREAD_STOPPED {
		log.errorf(
			"cannot deliver %v to the node actor: it is already %v",
			typeid_of(T),
			state,
			location = loc,
		)
		return false
	}

	msg: Message
	msg.from = get_self_pid()
	info := get_validated_message_info_ptr(T, loc)

	alloc_err, attempted_size := create_message(
		&msg,
		&actor.pool,
		content,
		info,
	)
	if alloc_err != .OK {
		report_alloc_error(
			alloc_err,
			attempted_size,
			&actor.pool,
			NODE.pid,
			typeid_of(T),
			loc,
		)
		return false
	}

	result := push_to_mailbox(actor, msg, NODE.pid, loc)
	if result != .OK {
		log.errorf(
			"cannot deliver %v to the node actor: %v",
			typeid_of(T),
			result,
			location = loc,
		)
		if message_owns_page(msg.content) {
			free_message(&actor.pool, msg.content)
		}
		return false
	}
	return true
}

@(private)
handle_node_message :: proc(data: ^Node_Actor_Data, from: PID, msg: any) {
	switch v in msg {
	case Actor_Stopped:
		if !valid(&NODE.actor_registry, from) {
			log.errorf(
				"ignoring Actor_Stopped from PID %v, which is not a valid handle (child '%s')",
				from,
				v.child_name,
			)
			return
		}

		actor_ptr, active := get(&NODE.actor_registry, from)
		if !active || actor_ptr == nil {
			log.errorf(
				"ignoring Actor_Stopped from PID %v (child '%s'), which is no longer in the registry",
				from,
				v.child_name,
			)
			return
		}

		state_ptr := cast(^Actor_State)(uintptr(actor_ptr) +
			offset_of(Actor, state))
		current_state := sync.atomic_load(state_ptr)

		if current_state == .THREAD_STOPPED || current_state == .STOPPING {
			cleanup_terminated_actor(from, actor_ptr)
		} else {
			log.errorf(
				"ignoring Actor_Stopped for actor %v in unexpected state %v",
				from,
				current_state,
			)
		}
	case Remove_Child:
		a, _ := get_actor_from_pointer(
			get(&NODE.actor_registry, NODE.pid),
			true,
		)
		handle_remove_child(a, v)
	case Add_Child:
		hand_add_child_to_root_supervisor(from, v)
	case Set_Parent:
		a, _ := get_actor_from_pointer(
			get(&NODE.actor_registry, NODE.pid),
			true,
		)
		handle_set_parent(a, v)
	case Get_Stats:
		a, _ := get_actor_from_pointer(
			get(&NODE.actor_registry, NODE.pid),
			true,
		)
		handle_get_stats_request(a, v)
	case Terminate:
		log.warnf(
			"the node actor ignores Terminate (requested by %s), call shutdown_node() instead",
			actor_origin(from),
		)
	case Rename_Actor:
		log.warnf(
			"the node actor cannot be renamed to '%s' (requested by %s), Rename_Actor is not handled here",
			v.new_name,
			actor_origin(from),
		)
	case string:
		log.debugf(
			"node received a string message from %s: %s",
			actor_origin(from),
			v,
		)
		err := send_message(from, "received message")
		if err != .OK do log.warnf("node could not reply to %s: %v", actor_origin(from), err)
	case:
		log.warnf(
			"the node actor received a message of type %T from %s that it does not handle",
			v,
			actor_origin(from),
		)
	}
}

@(private)
hand_add_child_to_root_supervisor :: proc(from: PID, msg: Add_Child) {
	refusal := forward_add_child_to_root_supervisor(from, msg)
	if refusal == "" do return
	log.warnf(
		"the node actor recorded no child for Add_Child(existing_pid=%v) from %s: %s; call add_child or adopt_child on the node that owns the child",
		msg.existing_pid,
		actor_origin(from),
		refusal,
	)
}

@(private)
forward_add_child_to_root_supervisor :: proc(
	from: PID,
	msg: Add_Child,
) -> string {
	if !is_local_pid(from) do return "it came from another node, and the pids it carries are numbered by that node"
	root := NODE.root_supervisor_pid
	if root == 0 do return "there is no root supervisor to hand it to"
	root_actor, ok := get_actor_from_pointer(
		get(&NODE.actor_registry, root),
		true,
	)
	if !ok do return "the root supervisor is no longer running"
	if send(root, msg, root_actor) != .OK do return "the root supervisor could not take it"
	return ""
}

@(private)
cleanup_terminated_actor :: proc(pid: PID, actor_ptr: rawptr) {
	if _, active := get(&NODE.actor_registry, pid); !active do return

	remove(&NODE.actor_registry, pid)

	actor_typed := cast(^Actor)actor_ptr
	sync.atomic_store(&actor_typed.stopped_closed, true)
	if pid != NODE.pid do drain_stop_signals_to_node(actor_typed)

	state_ptr := cast(^Actor_State)(uintptr(actor_ptr) +
		offset_of(Actor, state))
	current := sync.atomic_load(state_ptr)

	if current == .TERMINATED do return

	if current == .STOPPING || current == .THREAD_STOPPED {
		pool_handle_ptr := cast(^^Pooled_Actor_Handle)(uintptr(actor_ptr) +
			offset_of(Actor, pool_handle))
		if pool_handle_ptr^ != nil {
			wait_for_pool_handle_terminated(pool_handle_ptr^)
		} else if actor_typed.blocking {
			wait_for_blocking_actor_finished(actor_typed)
		} else {
			when ODIN_TEST {
				if dedicated_thread_reap_hook != nil do dedicated_thread_reap_hook(pid, actor_typed.thread != nil)
			}
			cleanup_actor_thread(actor_ptr)
		}

		current = sync.atomic_load(state_ptr)
		if current != .THREAD_STOPPED {
			log.errorf(
				"actor %v in unexpected state %v after thread join, leaking it instead of freeing a live stack",
				pid,
				current,
			)
		}
	} else if current == .RUNNING || current == .IDLE {
		sync.atomic_store(state_ptr, .STOPPING)
		pool_handle_ptr := cast(^^Pooled_Actor_Handle)(uintptr(actor_ptr) +
			offset_of(Actor, pool_handle))
		if pool_handle_ptr^ != nil {
			wake_pooled_actor(pool_handle_ptr^)
			wait_for_pool_handle_terminated(pool_handle_ptr^)
		} else {
			sync.atomic_sema_post(
				cast(^sync.Atomic_Sema)(uintptr(actor_ptr) +
					offset_of(Actor, wake_sema)),
			)
			if actor_typed.blocking {
				wait_for_blocking_actor_finished(actor_typed)
			} else {
				cleanup_actor_thread(actor_ptr)
			}
		}

		current = sync.atomic_load(state_ptr)
	}

	if !try_transition_state(state_ptr, .THREAD_STOPPED, .TERMINATED) do return
	assert(
		actor_typed.pending_stop_signals == nil,
		"a terminated actor still holds stop signals it took off its chain, their children would never be reaped",
	)

	sync.atomic_store(&actor_typed.spawned_closed, true)
	release_spawn_signals(actor_typed)

	children_ptr := cast(^[dynamic]Supervised_Child)(uintptr(actor_ptr) +
		offset_of(Actor, children))

	if children_ptr != nil && len(children_ptr^) > 0 {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		child_pids := make(
			[dynamic]PID,
			len(children_ptr^),
			context.temp_allocator,
		)
		for child, i in children_ptr^ do child_pids[i] = child.pid

		for child_pid in child_pids {
			if !terminate_actor(child_pid, .SHUTDOWN) {
				log.warnf(
					"could not shut down child %s of parent %s",
					actor_origin(child_pid),
					actor_origin(pid),
				)
			}
		}
	}

	reclaim_retire_and_scan(actor_ptr)

	if pid == NODE.pid do NODE.pid = 0
}

@(private)
wait_for_pool_handle_terminated :: proc(handle: ^Pooled_Actor_Handle) {
	for i := 0; i < 10000; i += 1 {
		if sync.atomic_load_explicit(&handle.terminated, .Acquire) do break
		if NODE.config.sim_mode && sim_pump() do continue
		runtime_sleep(100 * time.Microsecond)
	}
}

@(private)
wait_for_blocking_actor_finished :: proc(actor: ^Actor) {
	for !sync.atomic_load_explicit(&actor.blocking_finished, .Acquire) do runtime_sleep(100 * time.Microsecond)
}

node_shutdown :: shutdown_node

Runtime_Memory :: struct {
	actor_slab:         []byte,
	coro_slab:          []byte,
	registry_entries:   []byte,
	registry_free_list: []byte,
	registry_names:     []byte,
}

@(require_results)
get_runtime_memory :: proc() -> Runtime_Memory {
	return Runtime_Memory {
		actor_slab = NODE.actor_slab.memory,
		coro_slab = NODE.coro_slab.memory,
		registry_entries = NODE.actor_registry.items_backing,
		registry_free_list = NODE.actor_registry.unused_backing,
		registry_names = NODE.actor_registry.name_buckets_backing,
	}
}

@(private)
request_node_shutdown :: proc() {
	sync.atomic_store(&NODE.shutting_down, true)
	_ = post_stop_request()
	wake_blocking_actor()
}

request_shutdown :: proc() -> bool {
	return post_stop_request()
}

@(private)
post_stop_request :: proc "contextless" () -> bool {
	if sync.atomic_exchange(&NODE.stop_requested, true) do return false
	sync.atomic_sema_post(&NODE.signal_wake)
	sync.atomic_sema_post(&NODE.signal_relay_wake)
	return true
}

@(private)
wake_blocking_actor :: proc() {
	reclaim_pin()
	defer reclaim_unpin()
	if blocking := sync.atomic_load(&NODE.blocking_actor); blocking != nil do wake_actor(blocking)
}

node_failed :: proc() -> bool {
	return sync.atomic_load(&NODE.failed)
}

@(private)
node_has_shutdown_host :: proc() -> bool {
	return(
		sync.atomic_load(&NODE.awaiting_signal) ||
		sync.atomic_load(&NODE.blocking_actor) != nil \
	)
}

@(private)
escalate_node_failure :: proc(what: string) {
	sync.atomic_store(&NODE.failed, true)
	if node_has_shutdown_host() {
		log.errorf("shutting the node down: %s", what)
		request_node_shutdown()
		return
	}
	log.fatalf(
		"exiting: %s. Nothing is parked in await_signal or running as a blocking child, so the node cannot shut down gracefully",
		what,
	)
	os.exit(1)
}

SERVICE_THREAD_STACK_SIZE :: 128 * 1024
SERVICE_THREAD_MIN_USABLE_STACK :: 64 * 1024
#assert(
	SERVICE_THREAD_STACK_SIZE - size_of(Net_Staging) >=
	SERVICE_THREAD_MIN_USABLE_STACK,
)

@(private)
start_signal_relay :: proc() {
	sync.atomic_store(&NODE.signal_relay_stop, false)
	NODE.signal_relay_thread = threads_act.make_thread_with_stack_size(nil, proc(_: rawptr) {
			for {
				sync.atomic_sema_wait(&NODE.signal_relay_wake)
				if sync.atomic_load(&NODE.signal_relay_stop) do return
				wake_blocking_actor()
			}
		}, SERVICE_THREAD_STACK_SIZE)
	if NODE.signal_relay_thread == nil {
		log.error(
			"could not create the signal relay thread, SIGINT and SIGTERM will not stop the blocking child gracefully",
		)
	}
}

@(private)
stop_signal_relay :: proc() {
	if NODE.signal_relay_thread == nil do return
	sync.atomic_store(&NODE.signal_relay_stop, true)
	sync.atomic_sema_post(&NODE.signal_relay_wake)
	thread.join(NODE.signal_relay_thread)
	thread.destroy(NODE.signal_relay_thread)
	NODE.signal_relay_thread = nil
}

shutdown_node :: proc(loc := #caller_location) {
	context.logger = NODE.logger
	if !NODE.started || NODE.pid == 0 {
		log.debug(
			"shutdown_node ignored: the node is not running (already shut down, or node_init was never called)",
			location = loc,
		)
		report_pins_held_across_reset()
		cleanup_logger_and_context()
		reset_node_state()
		return
	}

	if coro.running() != nil {
		log.debug(
			"shutdown_node called from inside an actor: signalling shutdown and returning, the node will stop once this actor yields",
			location = loc,
		)
		request_node_shutdown()
		return
	}

	sync.atomic_store(&NODE.shutting_down, true)

	stop_network_listener()
	cleanup_remote_proxy_entries()
	send_terminate_to_active_actors_and_wait()

	broadcast_graceful_disconnect("shutdown")
	terminate_connection_actors_and_wait()
	staging_drop_node_rings()

	clear_all_subscriptions()

	if NODE.observer_pid != {} do stop_observer()

	if NODE.hot_reload_pid != 0 do hot_reload_hooks.stop()

	wait_until_actors_leave(is_local_user_actor)

	stop_timer_actor()

	cleanup_node_actor()
	shutdown_worker_pool()

	free_retired_actors_when_unpinned()

	NODE.shutdown_leaked_actors = num_used(&NODE.actor_registry)
	destroy(&NODE.actor_registry)

	report_pins_held_across_reset()
	cleanup_logger_and_context()
	reset_node_state()
}

@(private)
shutdown_terminate_delivered: map[PID]struct{}

send_terminate_to_active_actors_and_wait :: proc() {
	defer {
		delete(shutdown_terminate_delivered)
		shutdown_terminate_delivered = {}
	}
	terminate_user_actors_without_live_parent()
	wait_until_actors_leave(
		is_local_user_actor_outside_connections,
		on_poll = terminate_user_actors_without_live_parent,
	)
}

@(private)
terminate_user_actors_without_live_parent :: proc() {
	active_states := Actor_State_Set{.INIT, .RUNNING, .IDLE}

	it := make_iter(&NODE.actor_registry)
	for {
		_, pid, ok := iter(&it)
		if !ok do break
		if !is_local_user_actor_outside_connections(pid) do continue
		if pid in shutdown_terminate_delivered do continue

		actor_ptr, _, valid := get_valid_actor(
			pid,
			active_states,
			system_operation = true,
		)
		if !valid do continue
		parent_ptr := cast(^PID)(uintptr(actor_ptr) + offset_of(Actor, parent))
		if has_live_local_parent(parent_ptr^) do continue
		if terminate_actor(pid) do shutdown_terminate_delivered[pid] = {}
	}
}

@(private)
has_live_local_parent :: proc(parent: PID) -> bool {
	if parent == 0 || parent == NODE.pid || !is_local_pid(parent) do return false
	_, active := get(&NODE.actor_registry, parent)
	return active
}

@(private)
is_local_user_actor :: proc(pid: PID) -> bool {
	return is_local_pid(pid) && !is_system_actod_pid(pid)
}

@(private)
is_local_user_actor_outside_connections :: proc(pid: PID) -> bool {
	return is_local_user_actor(pid) && !is_connection_actor(pid)
}

SHUTDOWN_POLL_INTERVAL :: 10 * time.Millisecond
SHUTDOWN_REPORT_INTERVAL :: 1 * time.Second

@(private)
wait_until_actors_leave :: proc(
	awaited: proc(pid: PID) -> bool,
	on_poll: proc() = nil,
) {
	last_report := mono_now()
	for {
		drain_node_stop_signals()
		if on_poll != nil do on_poll()
		report_due := mono_since(last_report) >= SHUTDOWN_REPORT_INTERVAL
		if count_awaited_actors(awaited, report_due) == 0 do return
		if report_due do last_report = mono_now()
		if NODE.config.sim_mode && sim_pump() do continue
		runtime_sleep(SHUTDOWN_POLL_INTERVAL)
	}
}

@(private)
count_awaited_actors :: proc(
	awaited: proc(pid: PID) -> bool,
	report: bool,
) -> int {
	remaining := 0
	it := make_iter(&NODE.actor_registry)
	for {
		_, pid, ok := iter(&it)
		if !ok do break
		if !awaited(pid) do continue
		remaining += 1
		if report do report_awaited_actor(pid)
	}
	return remaining
}

@(private)
shutdown_awaited_pids: []PID

@(private)
is_shutdown_awaited_pid :: proc(pid: PID) -> bool {
	for awaited in shutdown_awaited_pids do if awaited == pid do return true
	return false
}

@(private)
wait_until_pids_leave :: proc(pids: []PID) {
	shutdown_awaited_pids = pids
	defer shutdown_awaited_pids = nil
	wait_until_actors_leave(is_shutdown_awaited_pid)
}

@(private)
report_awaited_actor :: proc(pid: PID) {
	reclaim_pin()
	defer reclaim_unpin()
	actor_ptr, active := get(&NODE.actor_registry, pid)
	if !active || actor_ptr == nil do return
	actor := cast(^Actor)actor_ptr
	execution := "pooled" if actor.pool_handle != nil else "dedicated thread"
	log.warnf(
		"shutdown is waiting for %s, state %v, %s",
		actor_origin(pid),
		sync.atomic_load(&actor.state),
		execution,
	)
}

@(private)
free_retired_actors_when_unpinned :: proc() {
	last_report := mono_now()
	for {
		reclaim_scan()
		remaining := reclaim_retired_count()
		if remaining == 0 do return
		if mono_since(last_report) >= SHUTDOWN_REPORT_INTERVAL {
			last_report = mono_now()
			log.warnf(
				"shutdown is waiting for a sender to release its reclaim pin before freeing %d terminated actors",
				remaining,
			)
		}
		runtime_sleep(SHUTDOWN_POLL_INTERVAL)
	}
}

cleanup_remote_proxy_entries :: proc() {
	for node_id in 2 ..< Node_ID(MAX_NODES) {
		handle_node_disconnect(node_id)
	}
}

// Connection actors must be fully terminated before terminate_system frees the
// NODE-owned rings they adopt; they are skipped by the general actor sweep.
terminate_connection_actors_and_wait :: proc() {
	conn_actors: [dynamic]PID
	defer delete(conn_actors)

	for i in 0 ..< MAX_NODES {
		conn_pid := PID(
			sync.atomic_load_explicit(
				cast(^u64)&NODE.connection_actors[i],
				.Acquire,
			),
		)
		if conn_pid != 0 && terminate_actor(conn_pid, .SHUTDOWN) do append(&conn_actors, conn_pid)
	}

	wait_until_pids_leave(conn_actors[:])
}

is_connection_actor :: proc(pid: PID) -> bool {
	for i in 0 ..< MAX_NODES {
		conn_pid := PID(
			sync.atomic_load_explicit(
				cast(^u64)&NODE.connection_actors[i],
				.Acquire,
			),
		)
		if conn_pid != 0 && conn_pid == pid do return true
	}
	return false
}

cleanup_node_actor :: proc() {
	if NODE.pid == 0 do return

	drain_node_stop_signals()

	node_ptr, active := get(&NODE.actor_registry, NODE.pid)
	if !active || node_ptr == nil do return

	n, ok := get_actor_from_pointer(node_ptr, true)
	if ok && n != nil do n.termination_reason = .SHUTDOWN

	cleanup_terminated_actor(NODE.pid, node_ptr)
}

reset_node_state :: proc() {
	reclaim_reset()
	sync.atomic_store(&NODE.next_node_id, 2)
	NODE.node_id = 1
	NODE.started = false
	if len(NODE.name) > 0 {
		delete(NODE.name, get_system_allocator())
		NODE.name = ""
	}
	node_own_config_strings(NODE, DEFAULT_SYSTEM_CONFIG)
	// NOTE: shutting_down stays true until node_init to prevent
	// concurrent senders from accessing freed actor memory.
	NODE.pid = 0

	NODE.observer_pid = {}
	NODE.timer_pid = 0
	NODE.hot_reload_pid = 0
	NODE.root_supervisor_pid = 0
	sync.atomic_store(&NODE.stop_requested, false)
	sync.atomic_store(&NODE.blocking_actor, nil)
	sync.atomic_store(&NODE.awaiting_signal, false)
	NODE.signal_wake = {}
	NODE.signal_relay_wake = {}
	NODE.sim_now = {}
	reset_timer_registry()

	if NODE.node_name_to_id != nil {
		delete(NODE.node_name_to_id)
		NODE.node_name_to_id = nil
	}
	NODE.connection_actors = {}
	NODE.outgoing_without_socket = {}
	NODE.close_requests = {}
	NODE.lifecycle_stream_peers = {}
	NODE.network_listener_thread = nil
	sync.atomic_store(&NODE.network_listener_running, 0)

	NODE.node_registry = {}

	slot_slab_destroy(&NODE.actor_slab)
	slot_slab_destroy(&NODE.coro_slab)
}

@(private)
drain_node_stop_signals :: proc() {
	if NODE.pid == 0 do return
	node_ptr, active := get(&NODE.actor_registry, NODE.pid)
	if !active || node_ptr == nil do return
	node_actor, ok := get_actor_from_pointer(node_ptr, true)
	if !ok || node_actor == nil do return
	reap_stop_signals_at_node(node_actor, take_stop_signals(node_actor), false)
}

wait_for_pids :: proc(
	pids: []PID,
	poll_interval_ms: int = 10,
	max_wait_ms: int = 5000,
	loc := #caller_location,
	supervisor: ^Actor = nil,
) {
	start := now()
	max_wait := time.Duration(max_wait_ms) * time.Millisecond
	poll_interval := time.Duration(poll_interval_ms) * time.Millisecond
	co := coro.running()

	for {
		if supervisor != nil do hand_waited_stop_signals_to_node(supervisor, pids)
		all_done := true
		stuck_pid: PID = 0
		for pid in pids {
			if !is_local_pid(pid) do continue
			if _, active := get(&NODE.actor_registry, pid); active {
				all_done = false
				stuck_pid = pid
				break
			}
		}
		if all_done do return
		elapsed := wall_since(start)
		if elapsed > max_wait {
			log.warnf(
				"shutdown timed out after %d ms waiting for %s to terminate, giving up",
				max_wait_ms,
				actor_origin(stuck_pid),
				location = loc,
			)
			return
		}

		if co != nil {
			handle := cast(^Pooled_Actor_Handle)coro.get_user_data(co)
			handle.wants_reschedule = true
			coro.yield(co)
		} else if NODE.config.sim_mode {
			if !sim_pump() do runtime_sleep(poll_interval)
		} else {
			runtime_sleep(poll_interval)
		}
	}
}

cleanup_actor_arena :: proc(actor_ptr: rawptr) {
	pool_handle_ptr := cast(^^Pooled_Actor_Handle)(uintptr(actor_ptr) +
		offset_of(Actor, pool_handle))
	if pool_handle_ptr^ != nil && pool_handle_ptr^.co != nil {
		if res := coro_release(
			pool_handle_ptr^.co,
			&pool_handle_ptr^.coro_slot,
			true,
		); res != .Success {
			log.errorf(
				"leaking the coroutine stack of a terminated actor: %s",
				coro.result_description(res),
			)
		}
		pool_handle_ptr^.co = nil
	}

	arena_ptr := cast(^Actor_Arena)(uintptr(actor_ptr) +
		offset_of(Actor, arena))
	slot_ptr := cast(^u32)(uintptr(actor_ptr) + offset_of(Actor, arena_slot))
	actor_arena_release(arena_ptr, slot_ptr)
}

await_signal :: proc() {
	setup_signal_handler()
	sync.atomic_store(&NODE.awaiting_signal, true)
	sync.atomic_sema_wait(&NODE.signal_wake)
	sync.atomic_store(&NODE.awaiting_signal, false)
	if NODE.pid != 0 do shutdown_node()
}

is_system_actod_pid :: proc(pid: PID) -> bool {
	return(
		pid == 0 ||
		pid == NODE.pid ||
		pid == NODE.observer_pid ||
		pid == NODE.timer_pid ||
		pid == NODE.hot_reload_pid \
	)
}
