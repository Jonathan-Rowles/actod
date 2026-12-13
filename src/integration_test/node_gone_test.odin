package integration

import "../actod"
import "base:runtime"
import "core:log"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
g_gone_type: actod.Actor_Type

@(private = "file")
g_gone_broadcasts_seen: int

@(private = "file")
g_gone_sends_seen: int

@(private = "file")
g_gone_left_for_a_replacement: int

@(private = "file")
g_gone_hook_peer: actod.Node_ID

@(private = "file")
g_gone_take_over_while_closing: actod.PID

@(private = "file")
g_gone_mark_gone_while_taking_over: bool

@(private = "file")
g_gone_register_while_disconnecting: bool

@(private = "file")
g_gone_waits_seen: int

@(private = "file")
g_gone_mesh: ^actod.Sim_Mesh

@(private = "file")
g_gone_hook_ran: bool

@(private = "file")
g_gone_peer_for_dial: actod.Node_ID

@(private = "file")
g_gone_slot_in_hook: actod.PID

@(private = "file")
g_gone_close_started: int

@(private = "file")
watch_gone_log :: proc(
	level: log.Level,
	text: string,
	location: runtime.Source_Code_Location,
) {
	if strings.contains(text, "waits for node") {
		sync.atomic_add(&g_gone_waits_seen, 1)
	}
	if strings.contains(text, "leaving buffered slots for the replacement") {
		sync.atomic_add(&g_gone_left_for_a_replacement, 1)
	}
	if g_gone_take_over_while_closing != 0 &&
	   strings.contains(text, "on disconnect") {
		sync.atomic_store(
			cast(^u64)&actod.NODE.connection_actors[g_gone_hook_peer],
			u64(g_gone_take_over_while_closing),
		)
		g_gone_take_over_while_closing = 0
	}
	if g_gone_register_while_disconnecting &&
	   strings.contains(text, "on disconnect") {
		g_gone_register_while_disconnecting = false
		gone_register_again(g_gone_mesh)
	}
	if g_gone_mark_gone_while_taking_over &&
	   strings.contains(text, "Replacing outgoing with incoming") {
		actod.NODE.node_registry[g_gone_hook_peer].gone = true
		g_gone_mark_gone_while_taking_over = false
	}
}

Gone_Publisher_Data :: struct {}

@(private = "file")
g_gone_publisher_behaviour: actod.Actor_Behaviour(Gone_Publisher_Data)

Gone_Subscriber_Data :: struct {}

Gone_Subscriber_Behaviour :: actod.Actor_Behaviour(Gone_Subscriber_Data) {
	init = proc(data: ^Gone_Subscriber_Data) {
		_, _ = actod.subscribe_type(g_gone_type)
	},
	handle_message = proc(
		data: ^Gone_Subscriber_Data,
		from: actod.PID,
		msg: any,
	) {
		if m, ok := msg.(Integration_Test_Message); ok {
			if m.payload == "broadcast" do g_gone_broadcasts_seen += 1
			if m.payload == "send" do g_gone_sends_seen += 1
		}
	},
}

@(private = "file")
Gone_Mesh :: struct {
	mesh:      ^actod.Sim_Mesh,
	publisher: actod.PID,
	peer:      actod.Node_ID,
}

@(private = "file")
gone_mesh_create :: proc(
	t: ^testing.T,
	base_port: int,
	watch_log := false,
	higher_port_dials := false,
	nodes := 2,
) -> (
	Gone_Mesh,
	bool,
) {
	g_gone_broadcasts_seen = 0
	g_gone_sends_seen = 0
	sync.atomic_store(&g_gone_left_for_a_replacement, 0)
	g_gone_take_over_while_closing = 0
	g_gone_mark_gone_while_taking_over = false
	g_gone_register_while_disconnecting = false
	sync.atomic_store(&g_gone_waits_seen, 0)
	g_gone_hook_ran = false
	g_gone_slot_in_hook = 0
	g_gone_close_started = 0
	g_gone_type, _ = actod.register_actor_type("gone_publisher")
	g_gone_publisher_behaviour = actod.Actor_Behaviour(Gone_Publisher_Data) {
		actor_type = g_gone_type,
		handle_message = proc(
			data: ^Gone_Publisher_Data,
			from: actod.PID,
			msg: any,
		) {
			if m, ok := msg.(Integration_Test_Message); ok {
				actod.broadcast(
					Integration_Test_Message{id = m.id, payload = "broadcast"},
				)
			}
		},
	}

	g: Gone_Mesh
	g.mesh = actod.sim_mesh_create(
		nodes,
		base_port = base_port,
		log_level = test_log_level(),
	)

	_ = actod.sim_mesh_bind(g.mesh, 1)
	_, subscribed := actod.spawn(
		"gone_subscriber",
		Gone_Subscriber_Data{},
		Gone_Subscriber_Behaviour,
	)
	expect(t, subscribed, "subscriber spawn failed")

	_ = actod.sim_mesh_bind(g.mesh, 0)
	publisher, published := actod.spawn(
		"gone_publisher",
		Gone_Publisher_Data{},
		g_gone_publisher_behaviour,
	)
	expect(t, published, "publisher spawn failed")
	g.publisher = publisher
	if watch_log {
		actod.NODE.config.actor_config.logging.level = .Info
		actod.NODE.config.actor_config.logging.custom_logger = watch_gone_log
	}

	if higher_port_dials {
		_ = actod.sim_mesh_bind(g.mesh, 1)
		lower, known_lower := actod.get_node_by_name(
			actod.sim_mesh_name(g.mesh, 0),
		)
		expect(t, known_lower, "node 1 does not know node 0")
		_ = actod.get_or_create_connection(lower)
		for _ in 0 ..< 4 {
			actod.sim_mesh_advance_clock(g.mesh, 3 * time.Second)
			_ = actod.sim_mesh_run_until_idle(g.mesh)
		}
	} else if !actod.sim_mesh_connect_full(g.mesh) {
		expect(t, false, "mesh connect did not settle")
		return g, false
	}

	_ = actod.sim_mesh_bind(g.mesh, 0)
	peer, known := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, known, "node 0 does not know node 1")
	g.peer = peer
	expect(
		t,
		gone_remote_subscribers(g) > 0,
		"node 0 never learned node 1's subscription",
	)
	return g, known
}

@(private = "file")
gone_remote_subscribers :: proc(g: Gone_Mesh) -> u32 {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	return sync.atomic_load(
		&actod.NODE.type_subscribers[g_gone_type].remote_node_sub_count[g.peer],
	)
}

@(private = "file")
gone_staged_slots :: proc(g: Gone_Mesh) -> int {
	return gone_staged_slots_for(g, g.peer)
}

@(private = "file")
gone_staged_slots_for :: proc(g: Gone_Mesh, node: actod.Node_ID) -> int {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	ring := actod.get_connection_ring(node)
	if ring == nil do return 0
	staged := 0
	for &slot in ring.send_slots[:ring.send_slot_count] {
		if sync.atomic_load(&slot.state) != .FREE do staged += 1
	}
	return staged
}

@(private = "file")
gone_broadcast :: proc(g: Gone_Mesh) {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	_ = actod.send_message(g.publisher, Integration_Test_Message{id = 1})
	_ = actod.sim_mesh_run_until_idle(g.mesh)
}

@(private = "file")
expect_node_closed :: proc(t: ^testing.T, g: Gone_Mesh) {
	expect_value(t, gone_remote_subscribers(g), 0)
	gone_broadcast(g)
	expect_value(t, gone_staged_slots(g), 0)
	expect_value(t, g_gone_broadcasts_seen, 0)
}

test_sim_unregister_node_clears_its_subscriptions_and_ring :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38000)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	actod.sim_mesh_crash(g.mesh, 1)

	expect_node_closed(t, g)
}

@(private = "file")
gone_connection :: proc(g: Gone_Mesh) -> actod.PID {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	return actod.PID(
		sync.atomic_load(cast(^u64)&actod.NODE.connection_actors[g.peer]),
	)
}

@(private = "file")
gone_stop_connection :: proc(t: ^testing.T, g: Gone_Mesh) {
	connection := gone_connection(g)
	expect(t, actod.terminate_actor(connection), "connection did not stop")
	_ = actod.sim_mesh_run_until_idle(g.mesh)
}

@(private = "file")
gone_stage_into_a_stopped_connection :: proc(t: ^testing.T, g: Gone_Mesh) {
	gone_stop_connection(t, g)
	actod.sim_mesh_crash(g.mesh, 1)
	gone_broadcast(g)
	expect(
		t,
		gone_staged_slots(g) > 0,
		"a broadcast to the stopped connection staged nothing",
	)
}

test_sim_unregister_node_while_it_redials_clears_the_ring_left_for_a_replacement :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38100)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	gone_stage_into_a_stopped_connection(t, g)
	expect(t, gone_connection(g) != 0, "nothing redials the stopped node")

	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_value(t, gone_staged_slots(g), 0)
	expect_value(t, gone_connection(g), 0)
	expect_node_closed(t, g)
}

test_sim_unregister_node_with_no_connection_clears_the_ring_left_for_a_replacement :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38500)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	gone_stage_into_a_stopped_connection(t, g)
	gone_stop_connection(t, g)
	expect_value(t, gone_connection(g), 0)
	expect(t, gone_staged_slots(g) > 0, "stopping the redial reset the ring")

	_ = actod.sim_mesh_bind(g.mesh, 0)
	mirror := actod.pack_pid(actod.Handle{idx = 7, gen = 1}, g.peer)
	_, _ = actod.add_remote(
		&actod.NODE.actor_registry,
		mirror,
		"gone_mirror@mesh1",
	)
	_, mirrored := actod.get_actor_pid("gone_mirror@mesh1")
	expect(t, mirrored, "the mirrored actor was not registered")

	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	_, still_mirrored := actod.get_actor_pid("gone_mirror@mesh1")
	expect(t, !still_mirrored, "a gone node's mirrored actor is still found")
	expect_value(t, gone_staged_slots(g), 0)
	expect_node_not_found(t, g)
	expect_node_closed(t, g)
}

test_sim_a_goodbye_clears_the_node_subscriptions_and_ring :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38200)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	_ = actod.sim_mesh_bind(g.mesh, 1)
	back, known := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 0))
	expect(t, known, "node 1 does not know node 0")
	actod.send_disconnect_to_ring(actod.get_connection_ring(back), "leaving")
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_node_not_found(t, g)
	expect_node_closed(t, g)
}

test_sim_a_lost_link_keeps_what_was_staged_for_the_reconnect :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38400)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	actod.sim_mesh_partition(g.mesh, 0, 1)
	actod.sim_mesh_sever(g.mesh, 0, 1, deliver_error = true)
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	_ = actod.send_remote_by_name(
		actod.sim_mesh_name(g.mesh, 1),
		"gone_subscriber",
		Integration_Test_Message{id = 2, payload = "send"},
	)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect(
		t,
		gone_staged_slots(g) > 0,
		"a send while the link was down staged nothing",
	)
	expect_value(t, g_gone_sends_seen, 0)

	actod.sim_mesh_heal(g.mesh, 0, 1)
	actod.sim_mesh_advance_clock(g.mesh, 3 * time.Second)
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_value(t, g_gone_sends_seen, 1)
	expect(
		t,
		gone_remote_subscribers(g) > 0,
		"the reconnect did not bring back node 1's subscription",
	)
	gone_broadcast(g)
	expect_value(t, g_gone_broadcasts_seen, 1)
}

@(private = "file")
expect_node_not_found :: proc(t: ^testing.T, g: Gone_Mesh) {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	_, by_name := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, !by_name, "a gone node is still found by name")
	_, by_id := actod.get_node_info(g.peer)
	expect(t, !by_id, "a gone node is still found by id")
}

test_sim_an_unregistered_node_is_not_found_and_a_send_by_name_to_it_fails :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38600)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	actod.sim_mesh_crash(g.mesh, 1)

	expect_node_not_found(t, g)
	_ = actod.sim_mesh_bind(g.mesh, 0)
	sent := actod.send_remote_by_name(
		actod.sim_mesh_name(g.mesh, 1),
		"gone_subscriber",
		Integration_Test_Message{id = 2, payload = "send"},
	)
	expect(t, sent != .OK, "a send by name to a gone node was accepted")
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect_value(t, gone_staged_slots(g), 0)
}

test_sim_a_node_timed_out_is_not_redialled_once_the_partition_heals :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38700)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	actod.sim_mesh_partition(g.mesh, 0, 1)
	for _ in 0 ..< 4 {
		actod.sim_mesh_advance_clock(g.mesh, 30 * time.Second)
		_ = actod.sim_mesh_run_until_idle(g.mesh)
	}
	actod.sim_mesh_heal(g.mesh, 0, 1)
	for _ in 0 ..< 4 {
		actod.sim_mesh_advance_clock(g.mesh, 3 * time.Second)
		_ = actod.sim_mesh_run_until_idle(g.mesh)
	}

	expect_node_not_found(t, g)
	expect_node_closed(t, g)
}

test_sim_a_node_gone_by_goodbye_gets_its_old_id_when_it_connects_again :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38800)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	_ = actod.sim_mesh_bind(g.mesh, 1)
	back, known := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 0))
	expect(t, known, "node 1 does not know node 0")
	actod.send_disconnect_to_ring(actod.get_connection_ring(back), "leaving")
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect_node_not_found(t, g)

	_ = actod.sim_mesh_bind(g.mesh, 1)
	_, _ = actod.register_node(
		actod.sim_mesh_name(g.mesh, 0),
		{address = net.IP4_Loopback, port = g.mesh.ports[0]},
		.TCP_Custom_Protocol,
		connect = true,
	)
	for _ in 0 ..< 4 {
		actod.sim_mesh_advance_clock(g.mesh, 3 * time.Second)
		_ = actod.sim_mesh_run_until_idle(g.mesh)
	}

	_ = actod.sim_mesh_bind(g.mesh, 0)
	again, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "node 1 is not found after it connected again")
	expect_value(t, again, g.peer)
	expect(
		t,
		gone_remote_subscribers(g) > 0,
		"node 1's subscription did not come back with it",
	)
	gone_broadcast(g)
	expect_value(t, g_gone_broadcasts_seen, 1)
}

test_sim_an_unregistered_node_registered_again_gets_its_old_id :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 38900)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect_node_not_found(t, g)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	again, registered := actod.register_node(
		actod.sim_mesh_name(g.mesh, 1),
		{address = net.IP4_Loopback, port = g.mesh.ports[1]},
		.TCP_Custom_Protocol,
		connect = true,
	)
	expect(t, registered, "registering a gone node again was refused")
	expect_value(t, again, g.peer)
	for _ in 0 ..< 4 {
		actod.sim_mesh_advance_clock(g.mesh, 3 * time.Second)
		_ = actod.sim_mesh_run_until_idle(g.mesh)
	}

	expect(
		t,
		gone_remote_subscribers(g) > 0,
		"node 1's subscription did not come back with it",
	)
	gone_broadcast(g)
	expect_value(t, g_gone_broadcasts_seen, 1)
}

test_sim_an_unregistered_node_leaves_no_ring_for_a_replacement :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 39000, watch_log = true)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_value(t, gone_connection(g), 0)
	expect_value(t, sync.atomic_load(&g_gone_left_for_a_replacement), 0)
}

test_sim_a_node_timed_out_is_reached_again_when_the_lower_port_dials_the_higher :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 39100, higher_port_dials = true)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	actod.sim_mesh_partition(g.mesh, 0, 1)
	for _ in 0 ..< 4 {
		actod.sim_mesh_advance_clock(g.mesh, 30 * time.Second)
		_ = actod.sim_mesh_run_until_idle(g.mesh)
	}
	actod.sim_mesh_heal(g.mesh, 0, 1)
	expect_node_not_found(t, g)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	again, registered := actod.register_node(
		actod.sim_mesh_name(g.mesh, 1),
		{address = net.IP4_Loopback, port = g.mesh.ports[1]},
		.TCP_Custom_Protocol,
		connect = true,
	)
	expect(t, registered, "registering a timed out node again was refused")
	expect_value(t, again, g.peer)
	for _ in 0 ..< 4 {
		actod.sim_mesh_advance_clock(g.mesh, 3 * time.Second)
		_ = actod.sim_mesh_run_until_idle(g.mesh)
	}

	_ = actod.sim_mesh_bind(g.mesh, 1)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 0))
	expect(t, found, "node 1 does not find node 0 after node 0 dialled it")
	expect(
		t,
		gone_remote_subscribers(g) > 0,
		"node 1's subscription did not come back once node 0 dialled it",
	)
	gone_broadcast(g)
	expect_value(t, g_gone_broadcasts_seen, 1)
}

test_sim_unregister_node_whose_connection_refuses_the_close_still_closes_the_node :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 39200, watch_log = true)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	connection := gone_connection_actor(g)
	sync.atomic_store(&connection.state, actod.Actor_State.ZERO)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	actod.sim_mesh_crash(g.mesh, 1)

	expect_value(t, gone_connection(g), 0)
	expect_value(t, sync.atomic_load(&g_gone_left_for_a_replacement), 0)
	expect_node_not_found(t, g)
	expect_node_closed(t, g)
}

@(private = "file")
gone_connection_actor :: proc(g: Gone_Mesh) -> ^actod.Actor {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	found, _ := actod.get(&actod.NODE.actor_registry, gone_connection(g))
	return cast(^actod.Actor)found
}

test_sim_unregister_node_whose_connection_does_not_stop_leaves_the_node_as_it_was :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 39400)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	stuck := gone_connection(g)
	connection := gone_connection_actor(g)
	state := sync.atomic_load(&connection.state)
	sync.atomic_store(&connection.state, actod.Actor_State.STOPPING)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_bind(g.mesh, 0)
	sync.atomic_store(&connection.state, state)

	expect_value(t, gone_connection(g), stuck)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "a node whose connection did not stop is not found")
	expect(
		t,
		gone_remote_subscribers(g) > 0,
		"a node whose connection did not stop lost its subscription",
	)
}

test_sim_a_goodbye_to_a_connection_no_longer_the_node_s_leaves_the_node_found :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 39300)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	active := gone_connection(g)
	_ = actod.sim_mesh_bind(g.mesh, 0)
	sync.atomic_store(
		cast(^u64)&actod.NODE.connection_actors[g.peer],
		u64(g.publisher),
	)

	_ = actod.sim_mesh_bind(g.mesh, 1)
	back, known := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 0))
	expect(t, known, "node 1 does not know node 0")
	actod.send_disconnect_to_ring(actod.get_connection_ring(back), "leaving")
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	sync.atomic_store(
		cast(^u64)&actod.NODE.connection_actors[g.peer],
		u64(active),
	)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "a goodbye to a stale connection marked the node gone")
}

test_sim_a_node_unregistered_while_another_connection_takes_it_over_is_left_found :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 39500, watch_log = true)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	actod.sim_mesh_partition(g.mesh, 0, 1)
	actod.sim_mesh_sever(g.mesh, 0, 1, deliver_error = true)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	_ = actod.sim_mesh_bind(g.mesh, 0)
	_ = actod.send_remote_by_name(
		actod.sim_mesh_name(g.mesh, 1),
		"gone_subscriber",
		Integration_Test_Message{id = 2, payload = "send"},
	)
	expect(
		t,
		gone_staged_slots(g) > 0,
		"a send while the link was down staged nothing",
	)

	g_gone_hook_peer = g.peer
	g_gone_take_over_while_closing = g.publisher
	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect_value(t, g_gone_take_over_while_closing, 0)

	expect_value(t, gone_connection(g), g.publisher)
	sync.atomic_store(cast(^u64)&actod.NODE.connection_actors[g.peer], 0)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "closing a connection taken over marked the node gone")
}

test_sim_a_node_marked_gone_while_its_dial_takes_over_is_found_once_the_dial_holds_it :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 39600, watch_log = true)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	actod.sim_mesh_crash(g.mesh, 1)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect(
		t,
		gone_connection(g) != 0,
		"node 0 dropped its connection to node 1",
	)
	_ = actod.sim_mesh_restart(g.mesh, 1)

	_ = actod.sim_mesh_bind(g.mesh, 1)
	lower, known := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 0))
	expect(t, known, "the restarted node 1 does not know node 0")
	_ = actod.get_or_create_connection(lower)

	g_gone_hook_peer = g.peer
	g_gone_mark_gone_while_taking_over = true
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect(
		t,
		!g_gone_mark_gone_while_taking_over,
		"node 1's dial did not take over node 0's own connection",
	)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "the dial that took the node over left it gone")
}

test_sim_unregister_node_with_no_connection_ends_its_lifecycle_stream_and_tells_the_other_stream_peers_its_actors_ended :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 39700, nodes = 3)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	gone_stage_into_a_stopped_connection(t, g)
	gone_stop_connection(t, g)
	expect_value(t, gone_connection(g), 0)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	third, known := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 2))
	expect(t, known, "node 0 does not know node 2")
	expect(
		t,
		sync.atomic_load(&actod.NODE.lifecycle_stream_peers[third]),
		"node 2 does not stream node 0's lifecycle",
	)
	mirror := actod.pack_pid(actod.Handle{idx = 7, gen = 1}, g.peer)
	_, _ = actod.add_remote(
		&actod.NODE.actor_registry,
		mirror,
		"gone_mirror@mesh1",
	)
	sync.atomic_store(&actod.NODE.lifecycle_stream_peers[g.peer], true)
	staged_before := gone_staged_slots_for(g, third)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	expect(
		t,
		!sync.atomic_load(&actod.NODE.lifecycle_stream_peers[g.peer]),
		"a gone node still streams this node's lifecycle",
	)
	expect(
		t,
		gone_staged_slots_for(g, third) > staged_before,
		"node 2 was not told the gone node's mirrored actor ended",
	)
}

@(private = "file")
gone_slot :: proc(g: Gone_Mesh) -> actod.PID {
	return gone_connection(g)
}

@(private = "file")
gone_stop_connection_and_keep_it_in_the_slot :: proc(
	t: ^testing.T,
	g: Gone_Mesh,
) -> actod.PID {
	dead := gone_connection(g)
	gone_stop_connection(t, g)
	_ = actod.sim_mesh_bind(g.mesh, 0)
	sync.atomic_store(
		cast(^u64)&actod.NODE.connection_actors[g.peer],
		u64(dead),
	)
	return dead
}

@(private = "file")
gone_peer_dials :: proc(mesh: ^actod.Sim_Mesh, max_steps: int) {
	_ = actod.sim_mesh_bind(mesh, 1)
	lower, known := actod.get_node_by_name(actod.sim_mesh_name(mesh, 0))
	if known do _ = actod.get_or_create_connection(lower)
	_ = actod.sim_mesh_run_until_idle(mesh, max_steps)
}

@(private = "file")
expect_fresh_link_kept :: proc(t: ^testing.T, g: Gone_Mesh, dead: actod.PID) {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	holder := gone_connection(g)
	expect(t, holder != 0 && holder != dead, "the fresh link lost the slot")
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "a fresh link's node was closed")
	ring := actod.get_connection_ring(g.peer)
	expect(
		t,
		ring != nil && sync.atomic_load(&ring.state) == .Ready,
		"the fresh link's ring is not ready",
	)
	expect(
		t,
		gone_remote_subscribers(g) > 0,
		"the fresh link lost its subscription",
	)
	gone_broadcast(g)
	expect_value(t, g_gone_broadcasts_seen, 1)
}

test_sim_a_handshake_between_unregister_node_s_check_and_its_close_keeps_the_fresh_link :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42000)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.unregister_before_claim_hook = nil
	if !ok do return

	dead := gone_stop_connection_and_keep_it_in_the_slot(t, g)
	g_gone_mesh = g.mesh
	actod.unregister_before_claim_hook = proc(node: actod.Node_ID) {
		g_gone_hook_ran = true
		gone_peer_dials(g_gone_mesh, 1_000_000)
		_ = actod.sim_mesh_bind(g_gone_mesh, 0)
		g_gone_slot_in_hook = actod.PID(
			sync.atomic_load(cast(^u64)&actod.NODE.connection_actors[node]),
		)
	}
	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	actod.unregister_before_claim_hook = nil
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect(t, g_gone_hook_ran, "the handshake hook never ran")
	expect(
		t,
		g_gone_slot_in_hook != 0 && g_gone_slot_in_hook != dead,
		"the handshake did not complete inside the window",
	)
	expect_value(t, gone_connection(g), g_gone_slot_in_hook)
	expect_fresh_link_kept(t, g, dead)
}

test_sim_a_handshake_while_unregister_node_closes_waits_for_the_close_and_keeps_its_link :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42100, watch_log = true)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.node_close_starts_hook = nil
	if !ok do return

	gone_stop_connection(t, g)
	expect_value(t, gone_connection(g), 0)
	g_gone_mesh = g.mesh
	actod.node_close_starts_hook = proc(node: actod.Node_ID) {
		g_gone_hook_ran = true
		gone_peer_dials(g_gone_mesh, 400)
		_ = actod.sim_mesh_bind(g_gone_mesh, 0)
		g_gone_slot_in_hook = actod.PID(
			sync.atomic_load(cast(^u64)&actod.NODE.connection_actors[node]),
		)
	}
	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	actod.node_close_starts_hook = nil
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect(t, g_gone_hook_ran, "the close hook never ran")
	expect(
		t,
		sync.atomic_load(&g_gone_waits_seen) > 0,
		"the handshake did not wait for the close",
	)
	expect_value(t, g_gone_slot_in_hook, actod.CLOSING_PID)
	expect_fresh_link_kept(t, g, 0)
}

test_sim_a_dial_spawned_across_a_whole_unregister_node_is_not_left_holding_the_node :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42200)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.spawner_resumed_after_start_hook = nil
	if !ok do return

	gone_stop_connection(t, g)
	expect_value(t, gone_connection(g), 0)
	g_gone_mesh = g.mesh
	actod.spawner_resumed_after_start_hook = proc(
		actor: ^actod.Actor,
		pid: actod.PID,
		name: string,
	) {
		if !strings.contains(name, "_connection_pending") do return
		if g_gone_hook_ran do return
		g_gone_hook_ran = true
		actod.unregister_node(g_gone_peer_for_dial)
	}
	g_gone_peer_for_dial = g.peer
	_ = actod.sim_mesh_bind(g.mesh, 0)
	dialled := actod.get_or_create_connection(g.peer)
	actod.spawner_resumed_after_start_hook = nil
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect(t, g_gone_hook_ran, "the spawn hook never ran")
	expect_value(t, dialled, actod.PID(0))
	expect_value(t, gone_connection(g), 0)
	expect_node_not_found(t, g)
}

@(private = "file")
gone_count_close_starts :: proc(node: actod.Node_ID) {
	g_gone_close_started += 1
}

@(private = "file")
gone_mirror_peer_actor :: proc(t: ^testing.T, g: Gone_Mesh) {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	mirror := actod.pack_pid(actod.Handle{idx = 7, gen = 1}, g.peer)
	_, _ = actod.add_remote(
		&actod.NODE.actor_registry,
		mirror,
		"gone_mirror@mesh1",
	)
	_, mirrored := actod.get_actor_pid("gone_mirror@mesh1")
	expect(t, mirrored, "the mirrored actor was not registered")
}

@(private = "file")
expect_mirror_gone :: proc(t: ^testing.T, g: Gone_Mesh) {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	_, still := actod.get_actor_pid("gone_mirror@mesh1")
	expect(t, !still, "a gone node's mirrored actor is still found")
}

test_sim_a_dial_made_while_unregister_node_waits_for_its_claim_is_closed_too :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42300)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.unregister_before_claim_hook = nil
	if !ok do return

	dead := gone_stop_connection_and_keep_it_in_the_slot(t, g)
	actod.sim_mesh_crash(g.mesh, 1)
	g_gone_mesh = g.mesh
	actod.unregister_before_claim_hook = proc(node: actod.Node_ID) {
		g_gone_hook_ran = true
		_ = actod.sim_mesh_bind(g_gone_mesh, 0)
		_ = actod.send_remote_by_name(
			actod.sim_mesh_name(g_gone_mesh, 1),
			"gone_subscriber",
			Integration_Test_Message{id = 2, payload = "send"},
		)
		g_gone_slot_in_hook = actod.PID(
			sync.atomic_load(cast(^u64)&actod.NODE.connection_actors[node]),
		)
	}
	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	actod.unregister_before_claim_hook = nil
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect(t, g_gone_hook_ran, "the dial hook never ran")
	expect(
		t,
		g_gone_slot_in_hook != 0 && g_gone_slot_in_hook != dead,
		"the send by name did not dial inside the window",
	)
	expect_value(t, gone_connection(g), 0)
	expect_node_not_found(t, g)
	expect_value(t, gone_staged_slots(g), 0)
}

test_sim_a_connection_stopped_before_it_reads_the_close_request_still_closes_the_node :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42400, watch_log = true)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	gone_mirror_peer_actor(t, g)
	connection := gone_connection(g)
	expect(
		t,
		actod.send_message(connection, actod.Terminate{reason = .SHUTDOWN}) ==
		.OK,
		"the terminate was not queued",
	)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_value(t, gone_connection(g), 0)
	expect_value(t, sync.atomic_load(&g_gone_left_for_a_replacement), 0)
	expect_mirror_gone(t, g)
	expect_node_not_found(t, g)
	expect_node_closed(t, g)
}

test_sim_an_accepted_close_closes_the_node_once_in_the_connection_that_read_it :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42500)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.node_close_starts_hook = nil
	if !ok do return

	actod.node_close_starts_hook = gone_count_close_starts
	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_node_not_found(t, g)
	expect_node_closed(t, g)
	expect_value(t, g_gone_close_started, 0)
}

test_sim_a_refused_close_tells_the_other_peers_once :: proc(t: ^testing.T) {
	g, ok := gone_mesh_create(t, 42600, watch_log = true, nodes = 3)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.node_close_starts_hook = nil
	if !ok do return

	actod.sim_mesh_crash(g.mesh, 1)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect(
		t,
		gone_connection(g) != 0,
		"node 0 dropped its connection to node 1",
	)

	_ = actod.sim_mesh_bind(g.mesh, 2)
	peer_on_third, peer_known := actod.get_node_by_name(
		actod.sim_mesh_name(g.mesh, 1),
	)
	expect(t, peer_known, "node 2 does not know node 1")
	_, _ = actod.add_remote(
		&actod.NODE.actor_registry,
		actod.pack_pid(actod.Handle{idx = 7, gen = 1}, peer_on_third),
		"gone_mirror@mesh1",
	)
	_, mirrored_on_third := actod.get_actor_pid("gone_mirror@mesh1")
	expect(t, mirrored_on_third, "node 2's mirrored actor was not registered")
	gone_mirror_peer_actor(t, g)
	sync.atomic_store(&actod.NODE.lifecycle_stream_peers[g.peer], true)
	actod.node_close_starts_hook = gone_count_close_starts

	connection := gone_connection_actor(g)
	sync.atomic_store(&connection.state, actod.Actor_State.ZERO)
	actod.unregister_node(g.peer)

	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_value(t, g_gone_close_started, 1)
	_ = actod.sim_mesh_bind(g.mesh, 2)
	_, still_on_third := actod.get_actor_pid("gone_mirror@mesh1")
	expect(
		t,
		!still_on_third,
		"node 2 was not told the gone node's mirrored actor ended",
	)
	expect_mirror_gone(t, g)
	expect_node_not_found(t, g)
}

@(private = "file")
gone_time_out_an_unregister :: proc(g: Gone_Mesh) -> ^actod.Actor {
	connection := gone_connection_actor(g)
	state := sync.atomic_load(&connection.state)
	sync.atomic_store(&connection.state, actod.Actor_State.STOPPING)
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_bind(g.mesh, 0)
	sync.atomic_store(&connection.state, state)
	return connection
}

test_sim_a_connection_that_stops_after_unregister_node_timed_out_closes_the_node :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42700)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	stuck := gone_connection(g)
	_ = gone_time_out_an_unregister(g)
	expect_value(t, gone_connection(g), stuck)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "the node closed before its connection stopped")

	expect(t, actod.terminate_actor(stuck), "the connection did not stop")
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_value(t, gone_connection(g), 0)
	expect_node_not_found(t, g)
	expect_node_closed(t, g)
}

@(private = "file")
gone_register_again :: proc(mesh: ^actod.Sim_Mesh) {
	_ = actod.sim_mesh_bind(mesh, 0)
	_, _ = actod.register_node(
		actod.sim_mesh_name(mesh, 1),
		{address = net.IP4_Loopback, port = mesh.ports[1]},
		.TCP_Custom_Protocol,
	)
}

@(private = "file")
gone_register_again_while_closing :: proc(node: actod.Node_ID) {
	g_gone_hook_ran = true
	gone_register_again(g_gone_mesh)
}

@(private = "file")
expect_registered_again :: proc(t: ^testing.T, g: Gone_Mesh) {
	_ = actod.sim_mesh_bind(g.mesh, 0)
	again, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "a node registered again was left closed")
	expect_value(t, again, g.peer)
	sends_before := g_gone_sends_seen
	_ = actod.send_remote_by_name(
		actod.sim_mesh_name(g.mesh, 1),
		"gone_subscriber",
		Integration_Test_Message{id = 2, payload = "send"},
	)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect_value(t, g_gone_sends_seen, sends_before + 1)
}

test_sim_a_node_registered_again_after_unregister_node_timed_out_stays_registered_when_the_connection_stops :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42800)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	stuck := gone_connection(g)
	_ = gone_time_out_an_unregister(g)

	gone_register_again(g.mesh)
	expect(t, actod.terminate_actor(stuck), "the connection did not stop")
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "a node registered again was closed by a late stop")
}

test_sim_a_node_registered_again_while_unregister_node_closes_it_stays_registered :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 42900)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.node_close_starts_hook = nil
	if !ok do return

	gone_stop_connection(t, g)
	expect_value(t, gone_connection(g), 0)
	g_gone_mesh = g.mesh
	actod.node_close_starts_hook = gone_register_again_while_closing
	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	actod.node_close_starts_hook = nil
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect(t, g_gone_hook_ran, "the close hook never ran")
	expect_registered_again(t, g)
}

test_sim_a_node_registered_again_while_its_stopping_connection_closes_it_stays_registered :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 43000)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.node_close_starts_hook = nil
	if !ok do return

	stuck := gone_connection(g)
	_ = gone_time_out_an_unregister(g)
	g_gone_mesh = g.mesh
	actod.node_close_starts_hook = gone_register_again_while_closing
	expect(t, actod.terminate_actor(stuck), "the connection did not stop")
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	actod.node_close_starts_hook = nil

	expect(t, g_gone_hook_ran, "the close hook never ran")
	expect_value(t, gone_connection(g), 0)
	expect_registered_again(t, g)
}

test_sim_a_node_registered_again_before_its_connection_reads_the_close_keeps_its_link :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 43100)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	connection := gone_connection(g)
	actod.unregister_node(g.peer)
	_, read := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, read, "the connection read the close before the registration")
	gone_register_again(g.mesh)
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_value(t, gone_connection(g), connection)
	expect_fresh_link_kept(t, g, 0)
	expect_registered_again(t, g)
}

test_sim_a_node_registered_again_while_its_connection_acts_on_the_close_stays_registered :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 43200, watch_log = true)
	defer actod.sim_mesh_destroy(g.mesh)
	if !ok do return

	actod.sim_mesh_partition(g.mesh, 0, 1)
	actod.sim_mesh_sever(g.mesh, 0, 1, deliver_error = true)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	_ = actod.sim_mesh_bind(g.mesh, 0)
	_ = actod.send_remote_by_name(
		actod.sim_mesh_name(g.mesh, 1),
		"gone_subscriber",
		Integration_Test_Message{id = 2, payload = "send"},
	)
	expect(
		t,
		gone_staged_slots(g) > 0,
		"a send while the link was down staged nothing",
	)

	g_gone_mesh = g.mesh
	g_gone_register_while_disconnecting = true
	actod.unregister_node(g.peer)
	_ = actod.sim_mesh_run_until_idle(g.mesh)
	expect(
		t,
		!g_gone_register_while_disconnecting,
		"the connection never acted on the close",
	)

	_ = actod.sim_mesh_bind(g.mesh, 0)
	_, found := actod.get_node_by_name(actod.sim_mesh_name(g.mesh, 1))
	expect(t, found, "a node registered again was left closed")
}

@(private = "file")
g_gone_dialled_in_hook: actod.PID

@(private = "file")
gone_dial_while_closing :: proc(node: actod.Node_ID) {
	g_gone_hook_ran = true
	gone_register_again(g_gone_mesh)
	g_gone_dialled_in_hook = actod.get_or_create_connection(node)
	g_gone_slot_in_hook = actod.PID(
		sync.atomic_load(cast(^u64)&actod.NODE.connection_actors[node]),
	)
}

test_sim_a_dial_made_while_unregister_node_closes_does_not_take_the_slot :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 43300)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.node_close_starts_hook = nil
	if !ok do return

	gone_stop_connection(t, g)
	expect_value(t, gone_connection(g), 0)
	g_gone_mesh = g.mesh
	g_gone_dialled_in_hook = 1
	actod.node_close_starts_hook = gone_dial_while_closing
	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	actod.node_close_starts_hook = nil
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect(t, g_gone_hook_ran, "the close hook never ran")
	expect_value(t, g_gone_dialled_in_hook, actod.PID(0))
	expect_value(t, g_gone_slot_in_hook, actod.CLOSING_PID)
}

test_sim_a_dial_that_finds_the_slot_closing_after_it_spawned_returns_no_connection :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 43400)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.spawner_resumed_after_start_hook = nil
	if !ok do return

	gone_stop_connection(t, g)
	expect_value(t, gone_connection(g), 0)
	g_gone_mesh = g.mesh
	actod.spawner_resumed_after_start_hook = proc(
		actor: ^actod.Actor,
		pid: actod.PID,
		name: string,
	) {
		if !strings.contains(name, "_connection_pending") do return
		if g_gone_hook_ran do return
		g_gone_hook_ran = true
		sync.atomic_store(
			cast(^u64)&actod.NODE.connection_actors[g_gone_peer_for_dial],
			u64(actod.CLOSING_PID),
		)
	}
	g_gone_peer_for_dial = g.peer
	_ = actod.sim_mesh_bind(g.mesh, 0)
	dialled := actod.get_or_create_connection(g.peer)
	actod.spawner_resumed_after_start_hook = nil
	sync.atomic_store(cast(^u64)&actod.NODE.connection_actors[g.peer], u64(0))
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect(t, g_gone_hook_ran, "the spawn hook never ran")
	expect_value(t, dialled, actod.PID(0))
}

@(private = "file")
gone_unregister_again_while_closing :: proc(node: actod.Node_ID) {
	g_gone_close_started += 1
	if g_gone_close_started > 1 do return
	actod.unregister_node(node)
	g_gone_slot_in_hook = actod.PID(
		sync.atomic_load(cast(^u64)&actod.NODE.connection_actors[node]),
	)
}

test_sim_a_second_unregister_node_during_the_close_leaves_the_close_to_the_first :: proc(
	t: ^testing.T,
) {
	g, ok := gone_mesh_create(t, 43500)
	defer actod.sim_mesh_destroy(g.mesh)
	defer actod.node_close_starts_hook = nil
	if !ok do return

	gone_stop_connection(t, g)
	expect_value(t, gone_connection(g), 0)
	actod.node_close_starts_hook = gone_unregister_again_while_closing
	_ = actod.sim_mesh_bind(g.mesh, 0)
	actod.unregister_node(g.peer)
	actod.node_close_starts_hook = nil
	_ = actod.sim_mesh_run_until_idle(g.mesh)

	expect_value(t, g_gone_close_started, 1)
	expect_value(t, g_gone_slot_in_hook, actod.CLOSING_PID)
}
