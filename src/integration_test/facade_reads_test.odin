package integration

import act "../.."
import "../actod"
import "../pkgs/threads_act"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

Stats_Watcher :: struct {}

g_stats_snapshots: int
g_stats_victim_listed: bool

stats_watcher_behaviour := act.Actor_Behaviour(Stats_Watcher) {
	init = proc(d: ^Stats_Watcher) {
		_, _ = act.subscribe_to_stats()
	},
	handle_message = proc(d: ^Stats_Watcher, from: act.PID, msg: any) {
		snapshot, is_snapshot := msg.(act.Stats_Snapshot)
		if !is_snapshot do return
		listed := false
		for i in 0 ..< int(snapshot.actor_count) {
			entry := snapshot.actors[i]
			name := string(entry.name[:entry.name_len])
			if entry.terminated && strings.has_prefix(name, "stats_victim") {
				listed = true
			}
		}
		sync.atomic_store(&g_stats_victim_listed, listed)
		sync.atomic_add(&g_stats_snapshots, 1)
	},
}

snapshots_reached :: proc(state: rawptr) -> bool {
	return sync.atomic_load(&g_stats_snapshots) >= (cast(^int)state)^
}

snapshot_after_trigger :: proc(t: ^testing.T) -> bool {
	target := sync.atomic_load(&g_stats_snapshots) + 1
	_ = act.trigger_stats_collection()
	return expect(
		t,
		poll_until(snapshots_reached, &target, 5 * time.Second),
		"no snapshot followed the trigger",
	)
}

victim_listed_after_trigger :: proc(state: rawptr) -> bool {
	if !snapshot_after_trigger(cast(^testing.T)state) do return false
	return sync.atomic_load(&g_stats_victim_listed)
}

test_clear_terminated_stats_drops_the_terminated_actor_from_the_next_snapshot :: proc(
	t: ^testing.T,
) {
	sync.atomic_store(&g_stats_snapshots, 0)
	_, observing := act.start_observer()
	if !expect(t, observing, "start_observer") do return
	_, watching := act.spawn(
		"stats_watcher",
		Stats_Watcher{},
		stats_watcher_behaviour,
	)
	if !expect(t, watching, "spawn stats_watcher") do return
	victim, spawned := act.spawn(
		"stats_victim",
		Shutdown_Probe{},
		shutdown_probe_behaviour,
	)
	if !expect(t, spawned, "spawn stats_victim") do return
	expect(t, act.terminate_actor(victim), "stats_victim did not stop")

	listed := poll_until(victim_listed_after_trigger, t, 5 * time.Second)
	if !expect(t, listed, "a terminated actor never appeared in a snapshot") {
		return
	}

	expect_value(t, act.clear_terminated_stats(), act.Send_Error.OK)
	if !snapshot_after_trigger(t) do return
	expect(
		t,
		!sync.atomic_load(&g_stats_victim_listed),
		"a terminated actor is still in the snapshot after the clear",
	)
}

test_clear_terminated_stats_without_an_observer_fails_without_logging :: proc(
	t: ^testing.T,
) {
	expect_value(
		t,
		act.clear_terminated_stats(),
		act.Send_Error.ACTOR_NOT_FOUND,
	)
}

g_first_request: bool
g_second_request: bool
g_send_after_request: act.Send_Error

request_shutdown_from_the_blocking_child :: proc() {
	sync.atomic_store(&g_first_request, act.request_shutdown())
	sync.atomic_store(&g_second_request, act.request_shutdown())
	sync.atomic_store(
		&g_send_after_request,
		act.send_message(act.get_self_pid(), Integration_Test_Message{}),
	)
}

spawn_requesting_blocking_child :: proc(
	_name: string,
	_parent: act.PID,
) -> (
	act.PID,
	bool,
) {
	return act.spawn(
		"requesting-blocking-child",
		Blocking_Test_Data{on_init = request_shutdown_from_the_blocking_child},
		Blocking_Test_Behaviour,
	)
}

test_request_shutdown_stops_a_blocking_child_and_leaves_sends_working :: proc(
	t: ^testing.T,
) {
	reset_test_state()
	sync.atomic_store(&blocking_child_terminated, false)
	sync.atomic_store(&g_first_request, false)
	sync.atomic_store(&g_second_request, true)
	sync.atomic_store(&g_send_after_request, act.Send_Error.ACTOR_NOT_FOUND)

	started := time.tick_now()
	restart_node_with(
		"request-shutdown",
		nil,
		3,
		spawn_requesting_blocking_child,
	)
	elapsed := time.tick_since(started)

	expectf(
		t,
		elapsed < 2 * time.Second,
		"node_init took %v to return after request_shutdown",
		elapsed,
	)
	expect(
		t,
		sync.atomic_load(&blocking_child_terminated),
		"the blocking child's terminate callback must run after request_shutdown",
	)
	expect(
		t,
		sync.atomic_load(&g_first_request),
		"the first request was refused",
	)
	expect(
		t,
		!sync.atomic_load(&g_second_request),
		"a second request was accepted",
	)
	expect_value(t, sync.atomic_load(&g_send_after_request), act.Send_Error.OK)
	expect(
		t,
		!sync.atomic_load(&actod.NODE.shutting_down),
		"request_shutdown marked the node shutting down",
	)
	actod.shutdown_node()
}

g_parking_child_parked: sync.Sema

parking_child_idle :: proc(data: ^Foreign_Wait_Data) {
	sync.sema_post(&g_parking_child_parked)
	foreign_wait_idle(data)
}

Parking_Child_Behaviour :: actod.Actor_Behaviour(Foreign_Wait_Data) {
	handle_message = foreign_wait_handle,
	terminate      = foreign_wait_terminate,
	on_idle        = parking_child_idle,
	on_wake        = foreign_wait_wake,
}

spawn_parking_child :: proc(
	_name: string,
	_parent: act.PID,
) -> (
	act.PID,
	bool,
) {
	return act.spawn(
		"parking-blocking-child",
		Foreign_Wait_Data{},
		Parking_Child_Behaviour,
	)
}

test_request_shutdown_wakes_a_parked_blocking_child :: proc(t: ^testing.T) {
	reset_test_state()
	sync.atomic_store(&blocking_child_terminated, false)
	sync.atomic_store(&foreign_wait_timeouts, 0)
	sync.atomic_store(&g_first_request, false)

	requester := thread.create_and_start(proc() {
		sync.sema_wait(&g_parking_child_parked)
		sync.atomic_store(&g_first_request, act.request_shutdown())
	})
	restart_node_with("request-shutdown-parked", nil, 3, spawn_parking_child)
	thread.join(requester)
	thread.destroy(requester)

	expect(t, sync.atomic_load(&g_first_request), "the request was refused")
	expect(
		t,
		sync.atomic_load(&blocking_child_terminated),
		"the parked child's terminate callback must run after request_shutdown",
	)
	expect(
		t,
		sync.atomic_load(&foreign_wait_timeouts) == 0,
		"request_shutdown did not wake the parked blocking child",
	)
	actod.shutdown_node()
}

test_request_shutdown_releases_await_signal :: proc(t: ^testing.T) {
	released: bool
	waiter := thread.create_and_start_with_data(&released, proc(data: rawptr) {
		act.await_signal()
		sync.atomic_store(cast(^bool)data, true)
	})
	expect(t, act.request_shutdown(), "the request was refused")
	if !expect(
		t,
		poll_until(atomic_flag_raised, &released, 5 * time.Second),
		"await_signal never returned after request_shutdown",
	) {
		return
	}
	thread.join(waiter)
	thread.destroy(waiter)
	expect(t, !actod.NODE.started, "the node is still running after the wait")
}

incarnation_of_peer :: proc(
	mesh: ^actod.Sim_Mesh,
	from, peer: int,
) -> (
	u64,
	bool,
) {
	_ = actod.sim_mesh_bind(mesh, from)
	return act.get_node_incarnation(actod.sim_mesh_name(mesh, peer))
}

test_sim_node_incarnation_is_false_until_the_handshake_and_non_zero_after :: proc(
	t: ^testing.T,
) {
	mesh := actod.sim_mesh_create(
		2,
		base_port = 44100,
		log_level = test_log_level(),
	)
	defer actod.sim_mesh_destroy(mesh)

	_ = actod.sim_mesh_bind(mesh, 0)
	_, unknown := act.get_node_incarnation("no_such_node")
	expect(t, !unknown, "an unregistered name has an incarnation")
	_, before_handshake := incarnation_of_peer(mesh, 0, 1)
	expect(
		t,
		!before_handshake,
		"a registered peer has an incarnation before its handshake",
	)

	expect(t, actod.sim_mesh_connect_full(mesh), "mesh connect did not settle")
	incarnation, after_handshake := incarnation_of_peer(mesh, 0, 1)
	expect(t, after_handshake, "no incarnation after the handshake")
	expect(t, incarnation != 0, "the incarnation is 0")
	_ = actod.sim_mesh_bind(mesh, 1)
	own_incarnation := actod.NODE.incarnation
	expect_value(t, incarnation, own_incarnation)
}

test_sim_node_incarnation_survives_a_goodbye_that_hides_the_node :: proc(
	t: ^testing.T,
) {
	mesh := actod.sim_mesh_create(
		2,
		base_port = 44200,
		log_level = test_log_level(),
	)
	defer actod.sim_mesh_destroy(mesh)
	expect(t, actod.sim_mesh_connect_full(mesh), "mesh connect did not settle")
	before, known := incarnation_of_peer(mesh, 0, 1)
	expect(t, known, "no incarnation after the handshake")

	_ = actod.sim_mesh_bind(mesh, 1)
	back, _ := actod.get_node_by_name(actod.sim_mesh_name(mesh, 0))
	actod.send_disconnect_to_ring(actod.get_connection_ring(back), "leaving")
	_ = actod.sim_mesh_run_until_idle(mesh)

	_ = actod.sim_mesh_bind(mesh, 0)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(mesh, 1))
	expect(t, !found, "the node was still found after its goodbye")
	after, still_known := incarnation_of_peer(mesh, 0, 1)
	expect(t, still_known, "a node that said goodbye lost its incarnation")
	expect_value(t, after, before)
}

test_sim_node_incarnation_follows_the_peers_node_not_its_link :: proc(
	t: ^testing.T,
) {
	mesh := actod.sim_mesh_create(
		2,
		base_port = 44300,
		log_level = test_log_level(),
	)
	defer actod.sim_mesh_destroy(mesh)
	expect(t, actod.sim_mesh_connect_full(mesh), "mesh connect did not settle")
	first, known := incarnation_of_peer(mesh, 0, 1)
	expect(t, known, "no incarnation after the handshake")

	actod.sim_mesh_partition(mesh, 0, 1)
	actod.sim_mesh_sever(mesh, 0, 1, deliver_error = true)
	_ = actod.sim_mesh_run_until_idle(mesh)
	actod.sim_mesh_heal(mesh, 0, 1)
	actod.sim_mesh_advance_clock(mesh, 3 * time.Second)
	_ = actod.sim_mesh_run_until_idle(mesh)
	expect(t, actod.sim_mesh_connect_full(mesh), "the link did not come back")
	reconnected, _ := incarnation_of_peer(mesh, 0, 1)
	expect_value(t, reconnected, first)

	actod.sim_mesh_crash(mesh, 1)
	_ = actod.sim_mesh_run_until_idle(mesh)
	_ = actod.sim_mesh_restart(mesh, 1)
	actod.sim_mesh_advance_clock(mesh, 5 * time.Second)
	expect(t, actod.sim_mesh_connect_full(mesh), "the restart did not connect")
	restarted, restarted_known := incarnation_of_peer(mesh, 0, 1)
	expect(t, restarted_known, "no incarnation after the peer restarted")
	expect(
		t,
		restarted != first,
		"the incarnation did not change when the peer's node started again",
	)
}

test_sim_is_node_subscribed_follows_the_peer_that_subscribed_to_the_type :: proc(
	t: ^testing.T,
) {
	subscribed_type, _ := act.register_actor_type("facade_subscribed_kind")
	other_type, _ := act.register_actor_type("facade_other_kind")
	g_subscribed_kind = subscribed_type

	mesh := actod.sim_mesh_create(
		3,
		base_port = 44400,
		log_level = test_log_level(),
	)
	defer actod.sim_mesh_destroy(mesh)

	_ = actod.sim_mesh_bind(mesh, 1)
	_, spawned := act.spawn(
		"facade_subscriber",
		Kind_Subscriber{},
		kind_subscriber_behaviour,
	)
	expect(t, spawned, "subscriber spawn failed")
	expect(t, actod.sim_mesh_connect_full(mesh), "mesh connect did not settle")

	_ = actod.sim_mesh_bind(mesh, 0)
	subscriber_node, known := act.get_node_by_name(
		actod.sim_mesh_name(mesh, 1),
	)
	expect(t, known, "node 0 does not know node 1")
	quiet_node, quiet_known := act.get_node_by_name(
		actod.sim_mesh_name(mesh, 2),
	)
	expect(t, quiet_known, "node 0 does not know node 2")

	expect(
		t,
		act.is_node_subscribed(subscriber_node, subscribed_type),
		"the subscribing peer is not reported as subscribed",
	)
	expect(
		t,
		!act.is_node_subscribed(subscriber_node, other_type),
		"the peer is reported as subscribed to a type it did not subscribe to",
	)
	expect(
		t,
		!act.is_node_subscribed(quiet_node, subscribed_type),
		"a peer that did not subscribe is reported as subscribed",
	)
	expect(
		t,
		!act.is_node_subscribed(act.Node_ID(act.MAX_NODES), subscribed_type),
		"an id at MAX_NODES is reported as subscribed",
	)
	expect(
		t,
		!act.is_node_subscribed(max(act.Node_ID), subscribed_type),
		"the largest id is reported as subscribed",
	)

	actod.unregister_node(subscriber_node)
	_ = actod.sim_mesh_run_until_idle(mesh)
	expect(
		t,
		!act.is_node_subscribed(subscriber_node, subscribed_type),
		"an unregistered peer is still reported as subscribed",
	)
}

g_subscribed_kind: act.Actor_Type

Kind_Subscriber :: struct {}

kind_subscriber_behaviour := act.Actor_Behaviour(Kind_Subscriber) {
	init = proc(d: ^Kind_Subscriber) {
		_, _ = act.subscribe_type(g_subscribed_kind)
	},
	handle_message = proc(d: ^Kind_Subscriber, from: act.PID, msg: any) {},
}

force_ring_indices :: proc(
	ring: ^actod.Connection_Ring,
	written, completed: u32,
) {
	sync.atomic_store(&ring.send_write_idx, written)
	sync.atomic_store(&ring.send_complete_idx, completed)
}

test_sim_link_info_counts_the_rings_of_a_link :: proc(t: ^testing.T) {
	mesh := actod.sim_mesh_create(
		2,
		base_port = 44500,
		log_level = test_log_level(),
	)
	defer actod.sim_mesh_destroy(mesh)
	expect(t, actod.sim_mesh_connect_full(mesh), "mesh connect did not settle")

	_ = actod.sim_mesh_bind(mesh, 0)
	peer, known := act.get_node_by_name(actod.sim_mesh_name(mesh, 1))
	expect(t, known, "node 0 does not know node 1")
	_ = actod.send_message(
		actod.NODE.connection_actors[peer],
		actod.Scale_Up_Request{},
	)
	_ = actod.sim_mesh_run_until_idle(mesh)

	_ = actod.sim_mesh_bind(mesh, 0)
	pool := actod.get_connection_pool(peer)
	if !expect(t, pool != nil, "no pool after the scale up") do return
	if !expect_value(t, int(actod.pool_active_count(pool)), 2) do return
	first := actod.get_pool_ring_at(pool, 0)
	second := actod.get_pool_ring_at(pool, 1)
	slots := int(first.send_slot_count)

	idle, open := act.get_link_info(peer)
	expect(t, open, "a linked node reports no ring")
	expect(t, idle.ready, "a linked node is not ready")
	expect_value(t, idle.rings, 2)
	expect_value(t, idle.queued, 0)
	expect_value(t, idle.room, slots)

	force_ring_indices(first, 7, 2)
	force_ring_indices(second, 4, 1)
	busy, _ := act.get_link_info(peer)
	expect_value(t, busy.rings, 2)
	expect_value(t, busy.queued, 8)
	expect_value(t, busy.room, slots - 5)

	force_ring_indices(first, 0, 5)
	closing, _ := act.get_link_info(peer)
	expect_value(t, closing.queued, 3)
	expect_value(t, closing.room, slots - 3)

	force_ring_indices(first, 0, 0)
	force_ring_indices(second, 0, 0)

	_, unknown_open := act.get_link_info(act.Node_ID(200))
	expect(t, !unknown_open, "a node with no ring reports one")

	actod.sim_mesh_partition(mesh, 0, 1)
	actod.sim_mesh_sever(mesh, 0, 1, deliver_error = true)
	_ = actod.sim_mesh_run_until_idle(mesh)
	_ = actod.sim_mesh_bind(mesh, 0)
	lost, _ := act.get_link_info(peer)
	expect(t, !lost.ready, "a link that was lost is still ready")
}

g_handler_local_address: uintptr

Memory_Probe :: struct {}

memory_probe_behaviour := act.Actor_Behaviour(Memory_Probe) {
	handle_message = proc(d: ^Memory_Probe, from: act.PID, msg: any) {
		local := 0
		sync.atomic_store(&g_handler_local_address, uintptr(&local))
	},
}

handler_local_reported :: proc(_: rawptr) -> bool {
	return sync.atomic_load(&g_handler_local_address) != 0
}

address_inside :: proc(address: uintptr, range: []byte) -> bool {
	start := uintptr(raw_data(range))
	return address >= start && address < start + uintptr(len(range))
}

same_range :: proc(a, b: []byte) -> bool {
	return raw_data(a) == raw_data(b) && len(a) == len(b)
}

test_runtime_memory_gives_each_range_its_own_owner :: proc(t: ^testing.T) {
	sync.atomic_store(&g_handler_local_address, 0)
	probe, spawned := act.spawn(
		"memory_probe",
		Memory_Probe{},
		memory_probe_behaviour,
	)
	if !expect(t, spawned, "spawn memory_probe") do return
	expect_value(
		t,
		act.send_message(probe, Integration_Test_Message{}),
		act.Send_Error.OK,
	)
	expect(
		t,
		poll_until(handler_local_reported, nil, 5 * time.Second),
		"the probe never handled its message",
	)

	memory := act.get_runtime_memory()
	node := actod.NODE
	expect(t, len(memory.actor_slab) > 0, "the actor slab is empty")
	expect(t, len(memory.coro_slab) > 0, "the coroutine slab is empty")

	actor_ptr, _ := actod.get(&node.actor_registry, probe)
	actor := cast(^actod.Actor)actor_ptr
	if !expect(t, actor != nil, "the probe is not in the registry") do return
	expect(
		t,
		address_inside(uintptr(actor.data), memory.actor_slab),
		"the state of a slab actor is not inside the actor slab",
	)
	expect(
		t,
		!address_inside(uintptr(actor.data), memory.coro_slab),
		"the state of a slab actor is inside the coroutine slab",
	)
	expect(
		t,
		address_inside(
			sync.atomic_load(&g_handler_local_address),
			memory.coro_slab,
		),
		"a handler's local is not inside the coroutine slab",
	)
	expect(
		t,
		!address_inside(
			sync.atomic_load(&g_handler_local_address),
			memory.actor_slab,
		),
		"a handler's local is inside the actor slab",
	)
	expect(
		t,
		same_range(memory.registry_entries, node.actor_registry.items_backing),
		"registry_entries is not the registry's entries",
	)
	expect(
		t,
		same_range(
			memory.registry_free_list,
			node.actor_registry.unused_backing,
		),
		"registry_free_list is not the registry's free list",
	)
	expect(
		t,
		same_range(
			memory.registry_names,
			node.actor_registry.name_buckets_backing,
		),
		"registry_names is not the registry's name buckets",
	)
	expect(
		t,
		len(memory.registry_entries) != len(memory.registry_free_list) &&
		len(memory.registry_free_list) != len(memory.registry_names) &&
		len(memory.registry_entries) != len(memory.registry_names),
		"two registry ranges have the same length",
	)
}

listed_actor :: proc(name: string) -> (info: act.Actor_Info, found: bool) {
	actors, err := act.list_actors()
	if err != nil do return {}, false
	defer delete(actors)
	for &actor in actors {
		if string(actor.name[:actor.name_len]) == name do return actor, true
	}
	return {}, false
}

listed_as :: proc(state: rawptr) -> bool {
	_, found := listed_actor((cast(^string)state)^)
	return found
}

Listed_Probe :: struct {}

g_listed_thread: uintptr
g_listed_spill_address: uintptr
g_listed_parked_entered: sync.Sema
g_listed_parked_release: sync.Sema
g_listed_parked_blocked: bool

listed_probe_behaviour := act.Actor_Behaviour(Listed_Probe) {
	handle_message = proc(d: ^Listed_Probe, from: act.PID, msg: any) {
		if text, is_text := msg.(string); is_text && text == "spill" {
			buffer := make([]byte, mem.Megabyte)
			buffer[0] = 1
			sync.atomic_store(&g_listed_spill_address, uintptr(&buffer[0]))
			return
		}
		sync.atomic_store(&g_listed_thread, threads_act.current_thread_id())
	},
}

listed_parked_behaviour := act.Actor_Behaviour(Listed_Probe) {
	handle_message = proc(d: ^Listed_Probe, from: act.PID, msg: any) {
		if sync.atomic_exchange(&g_listed_parked_blocked, true) do return
		sync.post(&g_listed_parked_entered)
		sync.wait(&g_listed_parked_release)
	},
}

dedicated_config :: proc() -> act.Actor_Config {
	return act.make_actor_config(use_dedicated_os_thread = true)
}

test_list_actors_reports_where_each_actor_runs_and_what_it_holds :: proc(
	t: ^testing.T,
) {
	sync.atomic_store(&g_listed_thread, 0)
	sync.atomic_store(&g_listed_spill_address, 0)
	sync.atomic_store(&g_listed_parked_blocked, false)

	pooled, pooled_ok := act.spawn(
		"listed_pooled",
		Listed_Probe{},
		listed_probe_behaviour,
		act.make_actor_config(home_worker = 1),
	)
	dedicated, dedicated_ok := act.spawn(
		"listed_dedicated",
		Listed_Probe{},
		listed_probe_behaviour,
		dedicated_config(),
	)
	parked, parked_ok := act.spawn(
		"listed_parked",
		Listed_Probe{},
		listed_parked_behaviour,
		dedicated_config(),
	)
	if !expect(
		t,
		pooled_ok && dedicated_ok && parked_ok,
		"a probe did not spawn",
	) {
		return
	}

	info, found := listed_actor("listed_pooled")
	expect(t, found, "the pooled actor is not listed")
	expect_value(t, info.pid, pooled)
	expect_value(t, info.worker, 1)
	expect_value(t, info.own_thread, uintptr(0))
	expect(
		t,
		info.own_arena == nil,
		"a slab actor reports an arena of its own",
	)
	expect(t, info.spill == nil, "an actor that never spilled reports a spill")

	expect_value(
		t,
		act.send_message(dedicated, Integration_Test_Message{}),
		act.Send_Error.OK,
	)
	expect(
		t,
		poll_until(thread_reported, nil, 5 * time.Second),
		"the dedicated actor never handled its message",
	)
	info, found = listed_actor("listed_dedicated")
	expect(t, found, "the dedicated actor is not listed")
	expect_value(t, info.worker, -1)
	expect(t, info.own_thread != 0, "a dedicated actor reports no thread")
	expect_value(t, info.own_thread, sync.atomic_load(&g_listed_thread))

	expect(t, act.rename_actor(pooled, "listed_renamed"), "rename refused")
	renamed := "listed_renamed"
	expect(
		t,
		poll_until(listed_as, &renamed, 5 * time.Second),
		"the new name was never listed",
	)
	_, still_old := listed_actor("listed_pooled")
	expect(t, !still_old, "the old name is still listed")

	expect_value(
		t,
		act.send_message(parked, Integration_Test_Message{}),
		act.Send_Error.OK,
	)
	sync.wait(&g_listed_parked_entered)
	for _ in 0 ..< 3 {
		expect_value(
			t,
			act.send_message(parked, Integration_Test_Message{}),
			act.Send_Error.OK,
		)
	}
	info, found = listed_actor("listed_parked")
	expect(t, found, "the parked actor is not listed")
	expect_value(t, info.mailbox_size, 3)
	sync.post(&g_listed_parked_release)

	expect_value(t, act.send_message(pooled, "spill"), act.Send_Error.OK)
	expect(
		t,
		poll_until(spill_reported, nil, 5 * time.Second),
		"the pooled actor never allocated its spill",
	)
	info, found = listed_actor("listed_renamed")
	expect(t, found, "the spilled actor is not listed")
	expect(
		t,
		address_inside(sync.atomic_load(&g_listed_spill_address), info.spill),
		"a spilled allocation is not inside the actor's spill range",
	)
	expect(
		t,
		info.spill_committed >= mem.Megabyte,
		"the spill range commits less than the actor holds",
	)
	expect(
		t,
		info.spill_committed < uint(len(info.spill)),
		"the spill range reports all it reserves as committed",
	)
	actor_ptr, _ := actod.get(&actod.NODE.actor_registry, pooled)
	actor := cast(^actod.Actor)actor_ptr
	if !expect(t, actor != nil, "the pooled actor is not registered") do return
	expect_value(
		t,
		info.spill_committed,
		actor.arena.overflow.curr_block.committed,
	)
}

thread_reported :: proc(_: rawptr) -> bool {
	return sync.atomic_load(&g_listed_thread) != 0
}

spill_reported :: proc(_: rawptr) -> bool {
	return sync.atomic_load(&g_listed_spill_address) != 0
}

test_list_actors_gives_an_actor_without_a_slab_slot_its_own_arena :: proc(
	t: ^testing.T,
) {
	actod.shutdown_node()
	actod.node_init(
		"listed-no-slab",
		actod.make_node_config(
			actor_slab_slots = 0,
			actor_config = actod.make_actor_config(
				logging = actod.make_log_config(level = test_log_level()),
			),
		),
	)
	wait_for_node()

	pid, spawned := act.spawn(
		"listed_own_arena",
		Listed_Probe{},
		listed_probe_behaviour,
	)
	if !expect(t, spawned, "spawn listed_own_arena") do return
	info, found := listed_actor("listed_own_arena")
	expect(t, found, "the actor is not listed")
	expect_value(t, info.pid, pid)
	if !expect(t, info.own_arena != nil, "no arena reported") do return
	actor_ptr, _ := actod.get(&actod.NODE.actor_registry, pid)
	actor := cast(^actod.Actor)actor_ptr
	expect(
		t,
		address_inside(uintptr(actor.data), info.own_arena),
		"the state of an actor with no slab slot is outside its own arena",
	)
	expect_value(t, len(act.get_runtime_memory().actor_slab), 0)
}

g_registered_info: act.Actor_Info
g_registered_found: bool
g_registered_name: string
g_started_info: act.Actor_Info
g_started_found: bool

record_when_registered :: proc(pid: act.PID, name: string) {
	if name != g_registered_name do return
	g_registered_info, g_registered_found = listed_actor(name)
}

test_list_actors_reads_a_pooled_actor_before_it_is_placed_as_having_no_worker :: proc(
	t: ^testing.T,
) {
	g_registered_name = "listed_unplaced"
	g_registered_found = false
	actod.actor_registered_hook = record_when_registered
	defer actod.actor_registered_hook = nil

	_, spawned := act.spawn(
		"listed_unplaced",
		Listed_Probe{},
		listed_probe_behaviour,
		act.make_actor_config(home_worker = 2),
	)
	expect(t, spawned, "spawn listed_unplaced")
	expect(t, g_registered_found, "the new actor was not listed")
	expect_value(t, g_registered_info.worker, -1)
	expect_value(t, g_registered_info.own_thread, uintptr(0))
	placed, found := listed_actor("listed_unplaced")
	expect(t, found, "the placed actor is not listed")
	expect_value(t, placed.worker, 2)
}

g_blocking_init_info: act.Actor_Info
g_blocking_init_found: bool

list_blocking_child_from_init :: proc() {
	g_blocking_init_info, g_blocking_init_found = listed_actor(
		g_registered_name,
	)
	_ = act.request_shutdown()
}

spawn_listed_blocking_child :: proc(
	_name: string,
	_parent: act.PID,
) -> (
	act.PID,
	bool,
) {
	return act.spawn(
		"listed_blocking",
		Blocking_Test_Data{on_init = list_blocking_child_from_init},
		Blocking_Test_Behaviour,
	)
}

test_list_actors_reads_the_blocking_child_as_having_no_worker_and_no_thread :: proc(
	t: ^testing.T,
) {
	reset_test_state()
	g_registered_name = "listed_blocking"
	g_registered_found = false
	g_blocking_init_found = false
	actod.actor_registered_hook = record_when_registered
	defer actod.actor_registered_hook = nil

	restart_node_with("listed-blocking", nil, 3, spawn_listed_blocking_child)

	expect(t, g_registered_found, "the blocking child was not listed")
	expect_value(t, g_registered_info.worker, -1)
	expect_value(t, g_registered_info.own_thread, uintptr(0))
	expect(
		t,
		g_blocking_init_found,
		"the blocking child was not listed in init",
	)
	expect_value(t, g_blocking_init_info.worker, -1)
	expect_value(t, g_blocking_init_info.own_thread, uintptr(0))
	actod.shutdown_node()
}

g_stored_thread_id: uintptr

record_when_thread_stored :: proc(
	pid: act.PID,
	stored_thread: ^thread.Thread,
) {
	g_started_info, g_started_found = listed_actor("listed_starting")
	g_stored_thread_id = threads_act.thread_id_of(stored_thread)
}

test_list_actors_reads_a_dedicated_actor_before_its_thread_runs :: proc(
	t: ^testing.T,
) {
	g_started_found = false
	actod.dedicated_thread_starting_hook = record_when_thread_stored
	defer actod.dedicated_thread_starting_hook = nil

	_, spawned := act.spawn(
		"listed_starting",
		Listed_Probe{},
		listed_probe_behaviour,
		dedicated_config(),
	)
	expect(t, spawned, "spawn listed_starting")
	expect(t, g_started_found, "the starting actor was not listed")
	expect_value(t, g_started_info.worker, -1)
	expect(t, g_stored_thread_id != 0, "the hook saw no thread")
	expect_value(t, g_started_info.own_thread, g_stored_thread_id)
}

g_stopping_victim: act.PID
g_retired_while_listing: int
g_stopped_in_hook: bool

stop_victim_after_the_load :: proc(pid: act.PID) {
	if pid != g_stopping_victim || g_stopped_in_hook do return
	g_stopped_in_hook = true
	_ = act.terminate_actor(pid)
	poll_until(some_actor_retired, nil, 5 * time.Second, 50 * time.Microsecond)
	g_retired_while_listing = retired_actor_count()
}

some_actor_retired :: proc(_: rawptr) -> bool {
	return retired_actor_count() > 0
}

test_list_actors_holds_an_actor_that_stops_while_it_is_copied :: proc(
	t: ^testing.T,
) {
	expect(
		t,
		poll_until(retire_list_empty, nil, 2 * time.Second),
		"the retire list never emptied before the test",
	)
	victim, spawned := act.spawn(
		"listed_stopping",
		Listed_Probe{},
		listed_probe_behaviour,
	)
	if !expect(t, spawned, "spawn listed_stopping") do return
	g_stopping_victim = victim
	g_stopped_in_hook = false
	g_retired_while_listing = 0
	actod.list_actors_after_load_hook = stop_victim_after_the_load
	defer actod.list_actors_after_load_hook = nil

	actors, err := act.list_actors()
	defer delete(actors)
	expect_value(t, err, nil)
	actod.list_actors_after_load_hook = nil
	expect(t, len(actors) > 0, "no actor was listed")
	for actor in actors {
		expect(
			t,
			actor.pid != victim,
			"an actor that stopped while it was copied is listed",
		)
	}

	expect(t, g_stopped_in_hook, "the hook never ran")
	expect(
		t,
		g_retired_while_listing > 0,
		"a stopping actor was freed while a listing held it",
	)
}

g_worker_threads_seen: [DEFAULT_TEST_WORKERS]uintptr

Worker_Probe :: struct {
	worker: int,
}

worker_probe_behaviour := act.Actor_Behaviour(Worker_Probe) {
	handle_message = proc(d: ^Worker_Probe, from: act.PID, msg: any) {
		sync.atomic_store(
			&g_worker_threads_seen[d.worker],
			threads_act.current_thread_id(),
		)
	},
}

all_worker_threads_seen :: proc(_: rawptr) -> bool {
	for &seen in g_worker_threads_seen {
		if sync.atomic_load(&seen) == 0 do return false
	}
	return true
}

test_get_worker_threads_gives_each_worker_the_thread_its_handlers_run_on :: proc(
	t: ^testing.T,
) {
	for worker in 0 ..< DEFAULT_TEST_WORKERS {
		pid, spawned := act.spawn(
			"worker_probe",
			Worker_Probe{worker = worker},
			worker_probe_behaviour,
			act.make_actor_config(home_worker = worker),
		)
		if !expect(t, spawned, "spawn worker_probe") do return
		expect_value(
			t,
			act.send_message(pid, Integration_Test_Message{}),
			act.Send_Error.OK,
		)
	}
	expect(
		t,
		poll_until(all_worker_threads_seen, nil, 5 * time.Second),
		"a worker never ran its probe",
	)

	threads: [DEFAULT_TEST_WORKERS]uintptr
	expect_value(t, act.get_worker_threads(threads[:]), DEFAULT_TEST_WORKERS)
	for worker in 0 ..< DEFAULT_TEST_WORKERS {
		expect_value(
			t,
			threads[worker],
			sync.atomic_load(&g_worker_threads_seen[worker]),
		)
	}

	short: [DEFAULT_TEST_WORKERS + 1]uintptr
	for &slot in short do slot = max(uintptr)
	expect_value(
		t,
		act.get_worker_threads(short[:DEFAULT_TEST_WORKERS - 1]),
		DEFAULT_TEST_WORKERS,
	)
	expect_value(t, short[DEFAULT_TEST_WORKERS - 1], max(uintptr))
	expect_value(t, short[DEFAULT_TEST_WORKERS], max(uintptr))
	expect_value(t, short[0], threads[0])
}

test_sim_get_worker_threads_writes_zero_for_a_worker_with_no_thread :: proc(
	t: ^testing.T,
) {
	threads: [4]uintptr
	for &slot in threads do slot = max(uintptr)
	expect_value(t, act.get_worker_threads(threads[:]), 2)
	expect_value(t, threads[0], uintptr(0))
	expect_value(t, threads[1], uintptr(0))
	expect_value(t, threads[2], max(uintptr))
}
