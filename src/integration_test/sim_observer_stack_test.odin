package integration

import "../actod"
import "../pkgs/coro"
import "core:fmt"
import "core:mem"
import "core:sync"
import "core:testing"

OBSERVER_STACK_WATCHED :: 128 * 1024
OBSERVER_STACK_BOUND :: 64 * mem.Kilobyte * 3 / 4
OBSERVER_STACK_FLOWS_PER_ACTOR :: 8

Observer_Stack_Peers :: struct {
	peers: [OBSERVER_STACK_FLOWS_PER_ACTOR]actod.PID,
}

Observer_Stack_Actor :: struct {}

observer_stack_actor_behaviour := actod.Actor_Behaviour(Observer_Stack_Actor) {
	handle_message = proc(
		data: ^Observer_Stack_Actor,
		from: actod.PID,
		msg: any,
	) {
		if m, ok := msg.(Observer_Stack_Peers); ok {
			for peer in m.peers do _ = actod.send_message(peer, u64(1))
		}
	},
}

Observer_Stack_Received :: struct {
	snapshots:   int,
	actor_count: u16,
	flow_count:  u16,
}

@(private = "file")
g_observer_stack_received: [2]Observer_Stack_Received

Observer_Stack_Subscriber :: struct {
	node: int,
}

observer_stack_subscriber_behaviour := actod.Actor_Behaviour(
	Observer_Stack_Subscriber,
) {
	init = proc(data: ^Observer_Stack_Subscriber) {
		_, _ = actod.subscribe_to_stats()
	},
	handle_message = proc(
		data: ^Observer_Stack_Subscriber,
		from: actod.PID,
		msg: any,
	) {
		if m, ok := msg.(actod.Stats_Snapshot); ok {
			received := &g_observer_stack_received[data.node]
			received.snapshots += 1
			received.actor_count = m.actor_count
			received.flow_count = m.flow_count
		}
	},
}

@(private = "file")
run_watching_the_observer_stack :: proc(mesh: ^actod.Sim_Mesh) -> int {
	node := actod.sim_mesh_node(mesh, 0)
	slab := &node.coro_slab
	region := coro.region_size(coro.page_align(OBSERVER_STACK_WATCHED))
	deepest := 0
	for actod.sim_mesh_pump(mesh) {
		observer, ok := actod.get_actor_from_pointer(
			actod.get(&node.actor_registry, node.observer_pid),
			true,
		)
		if !ok do return 0

		for i in 0 ..< min(sync.atomic_load(&slab.cursor), slab.slot_count) {
			slot := actod.slot_slab_slot(slab, u32(i))
			co := cast(^coro.Coro)&slot[region - coro.header_size()]
			if co.magic_number != coro.MAGIC_NUMBER || co.state != .Dead do continue

			words := cast([^]u64)co.stack_base
			count := int(co.stack_size / size_of(u64))
			if co.user_data == rawptr(observer.pool_handle) {
				for j in 0 ..< count {
					if words[j] == 0 do continue
					deepest = max(deepest, (count - j) * size_of(u64))
					break
				}
			}
			mem.zero(co.stack_base, int(co.stack_size))
		}
	}
	return deepest
}

test_sim_observer_broadcast_leaves_a_quarter_of_its_stack_spare :: proc(
	t: ^testing.T,
) {
	g_observer_stack_received = {}

	defaults := actod.DEFAULT_SYSTEM_CONFIG
	defer actod.DEFAULT_SYSTEM_CONFIG = defaults
	actod.DEFAULT_SYSTEM_CONFIG.actor_config.coro_stack_size =
		OBSERVER_STACK_WATCHED

	mesh := actod.sim_mesh_create(2, base_port = 38000, log_level = .Error)
	defer actod.sim_mesh_destroy(mesh)

	_ = actod.sim_mesh_bind(mesh, 0)
	_, started := actod.start_observer()
	expect(t, started, "observer did not start")
	if !started do return
	expect(t, actod.sim_mesh_connect_full(mesh), "mesh connect did not settle")

	for node in 0 ..< 2 {
		_ = actod.sim_mesh_bind(mesh, node)
		_, ok := actod.spawn(
			"observer-stack-subscriber",
			Observer_Stack_Subscriber{node = node},
			observer_stack_subscriber_behaviour,
		)
		expect(t, ok, "subscriber spawn failed")
	}
	_ = actod.sim_mesh_run_until_idle(mesh)

	_ = actod.sim_mesh_bind(mesh, 0)
	pids: [actod.MAX_SNAPSHOT_ACTORS * 2]actod.PID
	for &pid, i in pids {
		spawned: bool
		pid, spawned = actod.spawn(
			fmt.tprintf("observer-stack-actor-%d", i),
			Observer_Stack_Actor{},
			observer_stack_actor_behaviour,
		)
		expect(t, spawned, "actor spawn failed")
	}
	for pid, i in pids {
		peers: Observer_Stack_Peers
		for &peer, j in peers.peers do peer = pids[(i + j + 1) % len(pids)]
		_ = actod.send_message(pid, peers)
	}
	_ = actod.sim_mesh_run_until_idle(mesh)

	used := 0
	for _ in 0 ..< 2 {
		_ = actod.sim_mesh_bind(mesh, 0)
		expect(t, actod.trigger_stats_collection(), "collection not triggered")
		used = max(used, run_watching_the_observer_stack(mesh))
	}

	for received, node in g_observer_stack_received {
		expectf(
			t,
			received.snapshots == 2 &&
			received.actor_count == actod.MAX_SNAPSHOT_ACTORS &&
			received.flow_count == actod.MAX_SNAPSHOT_FLOWS,
			"node %d subscriber: %d snapshots, last with %d actors and %d flows",
			node,
			received.snapshots,
			received.actor_count,
			received.flow_count,
		)
	}

	expectf(
		t,
		used > 0 && used <= OBSERVER_STACK_BOUND,
		"broadcasting a full snapshot takes %d B of the observer's stack, over the %d B that leaves a quarter of a 64 KB stack spare",
		used,
		OBSERVER_STACK_BOUND,
	)
}
