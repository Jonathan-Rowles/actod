package actod

import "../../test_harness/ti"
import "base:intrinsics"
import "base:runtime"
import "core:log"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

RUNTIME_ACTOR_FREE_TIMEOUT :: 10 * time.Second

Runtime_Ending :: enum {
	Not_Run,
	Idle,
	Without_Idle,
}

Runtime_Snapshot :: struct {
	state:                      Actor_State,
	stopped_head_empty:         bool,
	spawned_head_empty:         bool,
	pending_stop_signals_empty: bool,
	reason:                     Termination_Reason,
	children:                   []PID,
	sends:                      int,
	terminates:                 int,
	timers:                     int,
	timer_cancels:              int,
	spawns:                     int,
	broadcasts:                 int,
	publishes:                  int,
}

Runtime_Actor :: struct {
	actor:            ^Actor,
	pid:              PID,
	data:             rawptr,
	intercept:        ti.Test_Intercept,
	clock:            ti.Det_State,
	sends:            [dynamic]ti.Captured_Send,
	publishes:        [dynamic]ti.Captured_Publish,
	timers:           [dynamic]ti.Captured_Timer,
	timer_cancels:    [dynamic]u32,
	spawns:           [dynamic]ti.Captured_Spawn,
	terminates:       [dynamic]ti.Captured_Terminate,
	broadcasts:       [dynamic]ti.Captured_Broadcast,
	renames:          [dynamic]ti.Captured_Rename,
	subscribes:       [dynamic]ti.Captured_Subscribe,
	topic_subscribes: [dynamic]ti.Captured_Topic_Subscribe,
	children_pids:    [dynamic]u64,
	dead_pids:        map[u64]bool,
	pid_names:        map[string]u64,
	missed_names:     [dynamic]string,
	kept_names:       [dynamic]string,
	registry:         ^PID_Map(rawptr, PID),
	saved_registry:   PID_Map(rawptr, PID),
	owned_line:       string,
	owned_seen:       int,
	previous_logger:  log.Logger,
	ending:           Runtime_Ending,
	snapshot:         Runtime_Snapshot,
	snapshot_taken:   bool,
	cleaned:          bool,
	test_allocator:   runtime.Allocator,
}

@(thread_local, private = "file")
g_runtime_actor: ^Runtime_Actor

@(private = "file")
runtime_actor_log :: proc(
	level: log.Level,
	text: string,
	location: runtime.Source_Code_Location,
) {
	h := g_runtime_actor
	if h == nil do return
	if h.owned_line != "" && strings.contains(text, h.owned_line) {
		h.owned_seen += 1
	}
}

@(private = "file")
runtime_actor_on_idle :: proc(data: rawptr) {
	h := g_runtime_actor
	if !h.snapshot_taken {
		runtime_actor_take_snapshot(h)
		h.ending = .Idle
	}
	err := send(h.pid, Terminate{reason = .NORMAL}, h.actor)
	assert(err == .OK, "the harness could not queue its closing Terminate")
}

@(private = "file")
runtime_actor_take_snapshot :: proc(h: ^Runtime_Actor) {
	h.snapshot_taken = true
	h.snapshot = Runtime_Snapshot {
		state                      = sync.atomic_load(&h.actor.state),
		stopped_head_empty         = sync.atomic_load(
			&h.actor.stopped_head,
		) == nil,
		spawned_head_empty         = sync.atomic_load(
			&h.actor.spawned_head,
		) == nil,
		pending_stop_signals_empty = h.actor.pending_stop_signals == nil,
		reason                     = h.actor.termination_reason,
		sends                      = len(h.sends),
		terminates                 = len(h.terminates),
		timers                     = len(h.timers),
		timer_cancels              = len(h.timer_cancels),
		spawns                     = len(h.spawns),
		broadcasts                 = len(h.broadcasts),
		publishes                  = len(h.publishes),
	}
	h.snapshot.children = make([]PID, len(h.actor.children), h.test_allocator)
	for child, i in h.actor.children do h.snapshot.children[i] = child.pid
}

runtime_actor_open :: proc(
	t: ^testing.T,
	h: ^Runtime_Actor,
	name: string,
	data: $T,
	behaviour: Actor_Behaviour(T),
	owned_line := "",
) -> bool {
	sync.lock(&global_registry_swap_mutex)
	h.registry = make_test_registry()
	clear(h.registry)
	h.saved_registry = NODE.actor_registry
	NODE.actor_registry = h.registry^
	if sync.atomic_load(&NODE.reclaim.epoch) == 0 do sync.atomic_store(&NODE.reclaim.epoch, 1)

	h.owned_line = owned_line
	h.clock = {
		virtual_now     = time.unix(1_700_000_000, 0),
		virtual_tick_ns = 1,
	}

	erased := erase_behaviour(behaviour)
	if !testing.expect(
		t,
		erased.on_idle == nil,
		"the runtime actor harness supplies on_idle itself",
	) {
		return false
	}
	erased.on_idle = runtime_actor_on_idle

	value := data
	state := Erased_State {
		ptr       = &value,
		size      = size_of(T),
		align     = align_of(T),
		type_info = type_info_of(T),
	}
	opts := make_actor_config(
		page_size = 4096,
		use_dedicated_os_thread = true,
		logging = make_log_config(
			level = .Debug,
			custom_logger = runtime_actor_log,
		),
	)
	actor, pid, allocated := spawn_alloc_actor(
		name,
		state,
		erased,
		DEFAULT_MAIL_BOX_SIZE,
		opts,
		0,
	)
	if !testing.expect(t, allocated, "the runtime actor was not allocated") {
		return false
	}
	h.actor = actor
	h.pid = pid
	h.data = actor.data

	h.missed_names = make([dynamic]string)
	h.kept_names = make([dynamic]string)

	h.intercept = ti.Test_Intercept {
		self_pid                = u64(pid),
		self_name               = name,
		next_spawn_pid          = 100,
		send_capture            = &h.sends,
		publish_capture         = &h.publishes,
		timer_capture           = &h.timers,
		timer_cancel_capture    = &h.timer_cancels,
		spawn_capture           = &h.spawns,
		terminate_capture       = &h.terminates,
		broadcast_capture       = &h.broadcasts,
		rename_capture          = &h.renames,
		subscribe_capture       = &h.subscribes,
		topic_subscribe_capture = &h.topic_subscribes,
		children_pids           = &h.children_pids,
		dead_pids               = &h.dead_pids,
		pid_registry            = &h.pid_names,
		missed_send_names       = &h.missed_names,
		kept_names              = &h.kept_names,
	}
	return true
}

runtime_actor_data :: proc(h: ^Runtime_Actor, $T: typeid) -> ^T {
	return cast(^T)h.data
}

runtime_actor_queue :: proc(
	h: ^Runtime_Actor,
	content: $T,
	from: PID = 0,
	token: u64 = 0,
) -> Send_Error {
	v := content
	previous_intercept := ti.test_intercept
	ti.test_intercept = &h.intercept
	h.intercept.self_pid = u64(from)
	defer {
		h.intercept.self_pid = u64(h.pid)
		ti.test_intercept = previous_intercept
	}
	CLASS ::
		Msg_Class.System when intrinsics.type_is_variant_of(
			SYSTEM_MSG,
			T,
		) else Msg_Class.User
	return send_to_actor_impl(
		h.pid,
		h.actor,
		&v,
		size_of(T),
		typeid_of(T),
		get_validated_message_info_ptr(T),
		CLASS,
		token = token,
	)
}

runtime_actor_run :: proc(h: ^Runtime_Actor) {
	g_runtime_actor = h
	h.test_allocator = context.allocator
	h.previous_logger = context.logger
	ti.test_intercept = &h.intercept
	ti.det = &h.clock
	actor_loop(h.actor)
	ti.test_intercept = nil
	ti.det = nil
	g_runtime_actor = nil
	context.logger = h.previous_logger
	if !h.snapshot_taken {
		runtime_actor_take_snapshot(h)
		h.ending = .Without_Idle
	}
}

runtime_actor_cleanup :: proc(t: ^testing.T, h: ^Runtime_Actor) {
	_, registered := get(&NODE.actor_registry, h.pid)
	testing.expect(
		t,
		registered,
		"the harness actor left the registry before its cleanup",
	)
	cleanup_terminated_actor(h.pid, rawptr(h.actor))
	h.cleaned = true
	_, still := get(&NODE.actor_registry, h.pid)
	testing.expect(t, !still, "cleanup left the harness actor registered")
}

runtime_actor_close :: proc(t: ^testing.T, h: ^Runtime_Actor) {
	if h.actor != nil {
		if !h.cleaned do runtime_actor_cleanup(t, h)
		actor_ptr := rawptr(h.actor)

		started := time.tick_now()
		for runtime_actor_pending_free(actor_ptr) {
			reclaim_scan()
			if time.tick_diff(started, time.tick_now()) >
			   RUNTIME_ACTOR_FREE_TIMEOUT {
				testing.expect(t, false, "the harness actor was never freed")
				break
			}
			time.sleep(time.Millisecond)
		}
	}
	delete(h.snapshot.children)
	for cap in h.sends do free(cap.data)
	for cap in h.publishes do free(cap.data)
	for cap in h.broadcasts do free(cap.data)
	delete(h.sends)
	delete(h.publishes)
	delete(h.timers)
	delete(h.timer_cancels)
	delete(h.spawns)
	delete(h.terminates)
	delete(h.broadcasts)
	delete(h.renames)
	delete(h.subscribes)
	delete(h.topic_subscribes)
	delete(h.children_pids)
	delete(h.dead_pids)
	delete(h.pid_names)
	for name in h.missed_names do delete(name, h.missed_names.allocator)
	delete(h.missed_names)
	for name in h.kept_names do delete(name, h.kept_names.allocator)
	delete(h.kept_names)
	NODE.actor_registry = h.saved_registry
	free(h.registry)
	sync.unlock(&global_registry_swap_mutex)
}

@(private = "file")
runtime_actor_pending_free :: proc(actor_ptr: rawptr) -> bool {
	sync.mutex_lock(&NODE.reclaim.retire_mutex)
	defer sync.mutex_unlock(&NODE.reclaim.retire_mutex)
	for retired in NODE.reclaim.retire_list {
		if retired.actor_ptr == actor_ptr do return true
	}
	return false
}

runtime_actor_open_node_ring :: proc(
	t: ^testing.T,
	node_id: Node_ID,
	config: Connection_Ring_Config,
) -> ^Connection_Ring {
	ring := get_or_create_node_ring(node_id, config)
	testing.expect(t, ring != nil, "could not create the node's ring")
	return ring
}

runtime_actor_close_node_ring :: proc(node_id: Node_ID) {
	ring := get_connection_ring(node_id)
	if ring == nil do return
	pool := ring.pool
	sync.atomic_store(cast(^u64)&NODE.connection_rings[node_id], u64(0))
	sync.atomic_store(cast(^u64)&NODE.connection_pools[node_id], u64(0))
	destroy_connection_ring(ring, get_system_allocator())
	free(pool, get_system_allocator())
}
