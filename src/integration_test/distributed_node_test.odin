package integration

import "../actod"
import "./network/shared/"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

Distributed_Receiver_Data :: struct {
	messages:       [dynamic]shared.Two_Node_Message,
	expected_count: int,
	done:           ^sync.Sema,
}

Distributed_Receiver_Behaviour :: actod.Actor_Behaviour(
	Distributed_Receiver_Data,
) {
	handle_message = proc(
		data: ^Distributed_Receiver_Data,
		from: actod.PID,
		msg: any,
	) {
		switch m in msg {
		case shared.Two_Node_Message:
			content := shared.get_message_content(m)
			sender := shared.get_message_sender(m)
			log.infof(
				"Received distributed message: %d - %s from %s\n",
				m.id,
				content,
				sender,
			)
			delete(content)
			delete(sender)
			append(&data.messages, m)

			resp := shared.make_two_node_response(
				m.id,
				"ACK",
				actod.get_local_node_name(),
			)
			_ = actod.send_message(from, resp)

			if len(data.messages) >= data.expected_count {
				sync.sema_post(data.done)
			}
		}
	},
}

Distributed_Echo_Actor_Data :: struct {
	name:           string,
	received_count: int,
}

Distributed_Echo_Actor_Behaviour :: actod.Actor_Behaviour(
	Distributed_Echo_Actor_Data,
) {
	handle_message = proc(
		data: ^Distributed_Echo_Actor_Data,
		from: actod.PID,
		msg: any,
	) {
		switch m in msg {
		case shared.Distributed_Echo_Request:
			data.received_count += 1
			response := shared.Distributed_Echo_Response {
				id         = m.id,
				message    = m.message,
				from_actor = data.name,
			}
			target := m.reply_to if m.reply_to != 0 else from
			_ = actod.send_message(target, response)
		}
	},
}

Distributed_Collector_Data :: struct {
	responses:      [dynamic]shared.Distributed_Echo_Response,
	expected_count: int,
	done:           ^sync.Sema,
}

Distributed_Collector_Behaviour :: actod.Actor_Behaviour(
	Distributed_Collector_Data,
) {
	handle_message = proc(
		data: ^Distributed_Collector_Data,
		from: actod.PID,
		msg: any,
	) {
		switch m in msg {
		case shared.Distributed_Echo_Response:
			fmt.printf(
				"[Collector] Received response %d from %s: %s\n",
				m.id,
				m.from_actor,
				m.message,
			)
			append(&data.responses, m)
			fmt.printf(
				"[Collector] Total responses: %d/%d\n",
				len(data.responses),
				data.expected_count,
			)
			if len(data.responses) >= data.expected_count {
				fmt.println("[Collector] All responses received!")
				sync.sema_post(data.done)
			}
		case:
			fmt.printf(
				"[Collector] Received unexpected message type: %T\n",
				msg,
			)
		}
	},
}

test_distributed_communication :: proc(t: ^testing.T) {
	received := sync.Sema{}
	receiver_data := Distributed_Receiver_Data {
		expected_count = 1,
		done           = &received,
	}
	_, ok := actod.spawn(
		"dist_receiver",
		receiver_data,
		Distributed_Receiver_Behaviour,
	)
	expect(t, ok, "Failed to spawn receiver actor")

	node2_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=send_once",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=dist_receiver",
				"AUTH_PASSWORD=test_dist_password",
			},
		),
	}

	remote_process, remote_err := os.process_start(node2_desc)
	if remote_err != nil {
		panic("failed to start node2")
	}

	success := sync.sema_wait_with_timeout(
		&received,
		scaled_timeout(3 * time.Second),
	)
	expect(t, success, "Failed to receive message from remote node")

	_ = os.process_kill(remote_process)
	_, _ = os.process_wait(remote_process)
}

test_distributed_wrong_password_rejected :: proc(t: ^testing.T) {
	received := sync.Sema{}
	receiver_data := Distributed_Receiver_Data {
		expected_count = 1,
		done           = &received,
	}
	_, ok := actod.spawn(
		"dist_receiver",
		receiver_data,
		Distributed_Receiver_Behaviour,
	)
	expect(t, ok, "Failed to spawn receiver actor")

	node2_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=send_once",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=dist_receiver",
				"AUTH_PASSWORD=the_wrong_password",
			},
		),
	}

	remote_process, remote_err := os.process_start(node2_desc)
	if remote_err != nil {
		panic("failed to start node2")
	}

	delivered := sync.sema_wait_with_timeout(
		&received,
		scaled_timeout(2 * time.Second),
	)
	expect(
		t,
		!delivered,
		"Message from a wrong-password peer must be rejected",
	)

	_ = os.process_kill(remote_process)
	_, _ = os.process_wait(remote_process)
}

test_distributed_network_message_routing :: proc(t: ^testing.T) {
	Origin_Data :: struct {
		received_back: bool,
		done:          ^sync.Sema,
	}

	Origin_Behaviour :: actod.Actor_Behaviour(Origin_Data) {
		handle_message = proc(data: ^Origin_Data, from: actod.PID, msg: any) {
			switch m in msg {
			case shared.Network_Test_Response:
				data.received_back = true
				if data.done != nil {
					sync.sema_post(data.done)
				}
			}
		},
	}

	received := sync.Sema{}
	origin_data := Origin_Data {
		done = &received,
	}
	_, ok := actod.spawn("origin_actor", origin_data, Origin_Behaviour)
	expect(t, ok, "Failed to spawn origin actor")

	node2_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=relay_node",
				"NODE_NAME=RelayNode2",
				fmt.tprintf("NODE_PORT=%d", test_base_port + 1),
				"TARGET_NODE=RelayNode3",
				fmt.tprintf("TARGET_PORT=%d", test_base_port + 2),
				"AUTH_PASSWORD=test_dist_password",
				"ORIGIN_NODE=TestNode1",
				fmt.tprintf("ORIGIN_PORT=%d", test_base_port),
				"ORIGIN_ACTOR=origin_actor",
			},
		),
	}

	remote_process, remote_err := os.process_start(node2_desc)
	if remote_err != nil {
		panic("failed to start node2")
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	node3_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=echo_back",
				"NODE_NAME=RelayNode3",
				fmt.tprintf("NODE_PORT=%d", test_base_port + 2),
				"AUTH_PASSWORD=test_dist_password",
				"ECHO_TO_NODE=TestNode1",
				fmt.tprintf("ECHO_TO_PORT=%d", test_base_port),
				"ECHO_TO_ACTOR=origin_actor",
			},
		),
	}

	node3_process, node3_err := os.process_start(node3_desc)
	if node3_err != nil {
		panic("failed to start node3")
	}
	defer {
		_ = os.process_kill(node3_process)
		_, _ = os.process_wait(node3_process)
	}

	time.sleep(200 * time.Millisecond)

	node2_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg2 := actod.register_node(
		"RelayNode2",
		node2_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg2, "Failed to register Node2")

	msg := shared.Network_Test_Request {
		id      = 1,
		message = "Hello from network routing test",
	}
	err := actod.send_message_name("relay_actor@RelayNode2", msg)
	expect(t, err == .OK, "Failed to send to relay node")

	success := sync.sema_wait_with_timeout(
		&received,
		scaled_timeout(3 * time.Second),
	)
	expect(t, success, "Failed to receive message back through network relay")
}

test_distributed_concurrent_network_messages :: proc(t: ^testing.T) {
	message_count := 100
	done := sync.Sema{}

	Concurrent_Test_Data :: struct {
		messages:       [dynamic]shared.Two_Node_Message,
		expected_count: int,
		done:           ^sync.Sema,
		start_time:     time.Time,
		first_msg_time: time.Time,
		last_msg_time:  time.Time,
	}

	Concurrent_Test_Behaviour :: actod.Actor_Behaviour(Concurrent_Test_Data) {
		handle_message = proc(
			data: ^Concurrent_Test_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Two_Node_Message:
				if len(data.messages) == 0 {
					data.first_msg_time = time.now()
				}
				append(&data.messages, m)
				data.last_msg_time = time.now()

				if len(data.messages) >= data.expected_count {
					sync.sema_post(data.done)
				}
			}
		},
	}

	test_data := Concurrent_Test_Data {
		expected_count = message_count,
		done           = &done,
		start_time     = time.now(),
	}

	_, ok := actod.spawn(
		"burst_receiver",
		test_data,
		Concurrent_Test_Behaviour,
	)
	expect(t, ok, "Failed to spawn receiver actor")

	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=send_burst",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=burst_receiver",
				"AUTH_PASSWORD=test_dist_password",
				fmt.tprintf("MESSAGE_COUNT=%d", message_count),
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		panic(fmt.tprintf("failed to start remote_process: %v", remote_err))
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	timeout := time.Duration(max(5, message_count / 100) * int(time.Second))
	success := sync.sema_wait_with_timeout(&done, scaled_timeout(timeout))
	expect(
		t,
		success,
		fmt.tprintf(
			"Failed to receive all %d messages in %v",
			message_count,
			timeout,
		),
	)
}

test_connection_lifecycle :: proc(t: ^testing.T) {
	Lifecycle_Test_Data :: struct {
		responses:      [dynamic]shared.Network_Test_Response,
		expected_count: int,
		done:           ^sync.Sema,
	}

	Lifecycle_Test_Behaviour :: actod.Actor_Behaviour(Lifecycle_Test_Data) {
		handle_message = proc(
			data: ^Lifecycle_Test_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Network_Test_Response:
				append(&data.responses, m)
				if len(data.responses) >= data.expected_count {
					sync.sema_post(data.done)
				}
			}
		},
	}

	done := sync.Sema{}
	test_data := Lifecycle_Test_Data {
		expected_count = 3,
		done           = &done,
	}

	_, ok := actod.spawn(
		"lifecycle_test_actor",
		test_data,
		Lifecycle_Test_Behaviour,
	)
	expect(t, ok, "Failed to spawn test actor")

	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=lifecycle_server",
				"NODE_NAME=LifecycleNode",
				fmt.tprintf("NODE_PORT=%d", test_base_port + 1),
				"AUTH_PASSWORD=test_dist_password",
				"HEARTBEAT_INTERVAL_MS=100",
				"HEARTBEAT_TIMEOUT_MS=300",
				"RECONNECT_INITIAL_MS=200",
				"RECONNECT_RETRY_MS=300",
				"REPLY_TO_ACTOR=lifecycle_test_actor",
				"REPLY_TO_NODE=TestNode1",
				fmt.tprintf("REPLY_TO_PORT=%d", test_base_port),
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		expect(t, false, "Failed to start remote node")
		return
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"LifecycleNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(200 * time.Millisecond)

	for i in 0 ..< 3 {
		msg := shared.Network_Test_Request {
			id      = i,
			message = fmt.tprintf("Lifecycle test message %d", i),
		}
		err := actod.send_message_name("lifecycle_echo@LifecycleNode", msg)
		expect(t, err == .OK, fmt.tprintf("Failed to send message %d", i))
		time.sleep(100 * time.Millisecond)
	}

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(3 * time.Second),
	)
	expect(t, success, "Failed to receive all responses")
}

test_lifecycle_broadcast :: proc(t: ^testing.T) {
	_, _ = actod.register_node(
		"BroadcastNode",
		net.Endpoint{address = net.IP4_Loopback, port = test_base_port + 1},
		.TCP_Custom_Protocol,
	)
	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=lifecycle_broadcast",
				"NODE_NAME=BroadcastNode",
				fmt.tprintf("NODE_PORT=%d", test_base_port + 1),
				"AUTH_PASSWORD=test_dist_password",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		expect(t, false, "Failed to start remote broadcast node")
		return
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	found := false
	for _ in 0 ..< scaled_attempts(30) {
		pid, ok := actod.get_actor_pid("broadcast_test_actor@BroadcastNode")
		if ok && pid != 0 {
			expect(
				t,
				!actod.is_local_pid(pid),
				"Broadcast actor should be a remote PID",
			)
			found = true
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	expect(
		t,
		found,
		"Remote actor should appear via lifecycle broadcast within 5 seconds",
	)
}

test_registry_exchange :: proc(t: ^testing.T) {
	_, _ = actod.register_node(
		"RegistryNode",
		net.Endpoint{address = net.IP4_Loopback, port = test_base_port + 1},
		.TCP_Custom_Protocol,
	)
	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=registry_exchange",
				"NODE_NAME=RegistryNode",
				fmt.tprintf("NODE_PORT=%d", test_base_port + 1),
				"AUTH_PASSWORD=test_dist_password",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		expect(t, false, "Failed to start remote registry exchange node")
		return
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	found_actor_1 := false
	found_actor_2 := false
	for _ in 0 ..< scaled_attempts(30) {
		if !found_actor_1 {
			pid1, ok1 := actod.get_actor_pid(
				"pre_existing_actor_1@RegistryNode",
			)
			if ok1 && pid1 != 0 {
				expect(
					t,
					!actod.is_local_pid(pid1),
					"Actor 1 should be a remote PID",
				)
				found_actor_1 = true
			}
		}
		if !found_actor_2 {
			pid2, ok2 := actod.get_actor_pid(
				"pre_existing_actor_2@RegistryNode",
			)
			if ok2 && pid2 != 0 {
				expect(
					t,
					!actod.is_local_pid(pid2),
					"Actor 2 should be a remote PID",
				)
				found_actor_2 = true
			}
		}
		if found_actor_1 && found_actor_2 {
			break
		}
		time.sleep(100 * time.Millisecond)
	}

	expect(
		t,
		found_actor_1,
		"Pre-existing actor 1 should appear via registry snapshot within 5 seconds",
	)
	expect(
		t,
		found_actor_2,
		"Pre-existing actor 2 should appear via registry snapshot within 5 seconds",
	)
}

Spawn_Test_Data :: struct {
	initialized: bool,
	parent:      actod.PID,
}

spawn_test_worker :: proc(
	name: string,
	parent_pid: actod.PID,
) -> (
	actod.PID,
	bool,
) {
	actor_type, _ := actod.register_actor_type("spawn_test_worker")
	data := Spawn_Test_Data{}
	behaviour := actod.Actor_Behaviour(Spawn_Test_Data) {
		actor_type = actor_type,
		init = proc(data: ^Spawn_Test_Data) {
			data.initialized = true
			data.parent = actod.get_actor_parent(actod.get_self_pid())
		},
		handle_message = proc(
			data: ^Spawn_Test_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Network_Test_Request:
				response := shared.Network_Test_Response {
					id        = m.id,
					message   = m.message,
					from_node = "spawn_test",
				}
				_ = actod.send_message(from, response)
			}
		},
	}
	return actod.spawn(name, data, behaviour, parent_pid = parent_pid)
}

test_spawn_by_name :: proc(t: ^testing.T) {
	SPAWN_TEST_TYPE, type_ok := actod.register_actor_type("spawn_test_worker")
	expect(t, type_ok, "Should register actor type")

	reg_ok := actod.register_spawn_func("spawn_test_worker", spawn_test_worker)
	expect(t, reg_ok, "Should register spawn function")

	pid, spawn_ok := actod.spawn_by_name("spawn_test_worker", "test_worker_1")
	expect(t, spawn_ok, "spawn_by_name should succeed")
	expect(t, pid != 0, "PID should not be zero")

	time.sleep(50 * time.Millisecond)

	pid_type := actod.get_pid_actor_type(pid)
	expect(
		t,
		pid_type == SPAWN_TEST_TYPE,
		fmt.tprintf(
			"Actor type in PID should be %d, got %d",
			SPAWN_TEST_TYPE,
			pid_type,
		),
	)

	done := sync.Sema{}
	Collector_Data :: struct {
		response: shared.Network_Test_Response,
		done:     ^sync.Sema,
		target:   actod.PID,
	}
	Collector_Behaviour :: actod.Actor_Behaviour(Collector_Data) {
		handle_message = proc(
			data: ^Collector_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Network_Test_Request:
				_ = actod.send_message(data.target, m)
			case shared.Network_Test_Response:
				data.response = m
				sync.sema_post(data.done)
			}
		},
	}
	collector_pid, col_ok := actod.spawn(
		"spawn_test_collector",
		Collector_Data{done = &done, target = pid},
		Collector_Behaviour,
	)
	expect(t, col_ok, "Should spawn collector")

	time.sleep(50 * time.Millisecond)

	req := shared.Network_Test_Request {
		id      = 42,
		message = "hello from spawn test",
	}
	_ = actod.send_message(collector_pid, req)

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(2 * time.Second),
	)
	expect(t, success, "Should receive response from spawned actor")

	parent_pid := collector_pid
	child_pid, child_ok := actod.spawn_by_name(
		"spawn_test_worker",
		"test_worker_child",
		parent_pid,
	)
	expect(t, child_ok, "spawn_by_name with parent should succeed")

	time.sleep(50 * time.Millisecond)

	actual_parent := actod.get_actor_parent(child_pid)
	expect(
		t,
		actual_parent == parent_pid,
		fmt.tprintf(
			"Parent PID should be %v, got %v",
			parent_pid,
			actual_parent,
		),
	)

	hash := actod.get_spawn_func_hash("spawn_test_worker")
	func_from_hash, hash_found := actod.get_spawn_func_by_hash(hash)
	expect(t, hash_found, "Should find spawn function by hash")
	expect(t, func_from_hash != nil, "Function from hash should not be nil")

	hash_pid, hash_ok := func_from_hash("test_worker_from_hash", 0)
	expect(t, hash_ok, "Spawning via hash-resolved function should succeed")

	hash_pid_type := actod.get_pid_actor_type(hash_pid)
	expect(
		t,
		hash_pid_type == SPAWN_TEST_TYPE,
		"Actor spawned via hash should have correct type",
	)

	_ = actod.terminate_actor(hash_pid)
	_ = actod.terminate_actor(child_pid)
	_ = actod.terminate_actor(pid)
	_ = actod.terminate_actor(collector_pid)
	time.sleep(100 * time.Millisecond)
}

test_connection_reconnection :: proc(t: ^testing.T) {
	Reconnect_Test_Data :: struct {
		responses:    [dynamic]shared.Network_Test_Response,
		phase1_count: int,
		phase2_count: int,
		phase1_done:  ^sync.Sema,
		phase2_done:  ^sync.Sema,
	}

	Reconnect_Test_Behaviour :: actod.Actor_Behaviour(Reconnect_Test_Data) {
		handle_message = proc(
			data: ^Reconnect_Test_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Network_Test_Response:
				append(&data.responses, m)
				count := len(data.responses)
				if count == data.phase1_count && data.phase1_done != nil {
					sync.sema_post(data.phase1_done)
				}
				if count == data.phase1_count + data.phase2_count &&
				   data.phase2_done != nil {
					sync.sema_post(data.phase2_done)
				}
			}
		},
	}

	phase1_done := sync.Sema{}
	phase2_done := sync.Sema{}
	test_data := Reconnect_Test_Data {
		phase1_count = 2,
		phase2_count = 2,
		phase1_done  = &phase1_done,
		phase2_done  = &phase2_done,
	}

	_, ok := actod.spawn(
		"reconnect_test_actor",
		test_data,
		Reconnect_Test_Behaviour,
	)
	expect(t, ok, "Failed to spawn test actor")

	reconnect_port := test_base_port + 1
	reconnect_base := test_base_port

	start_remote :: proc(
		node_port: int,
		reply_port: int,
	) -> (
		os.Process,
		bool,
	) {
		desc := os.Process_Desc {
			command = []string{INTEGRATION_TEST_BIN},
			stderr  = os.stderr,
			env     = make_test_env(
				[]string {
					"ACTOD_TEST_NODE=lifecycle_server",
					"NODE_NAME=ReconnectNode",
					fmt.tprintf("NODE_PORT=%d", node_port),
					"AUTH_PASSWORD=test_dist_password",
					"HEARTBEAT_INTERVAL_MS=100",
					"HEARTBEAT_TIMEOUT_MS=300",
					"RECONNECT_INITIAL_MS=200",
					"RECONNECT_RETRY_MS=300",
					"REPLY_TO_ACTOR=reconnect_test_actor",
					"REPLY_TO_NODE=TestNode1",
					fmt.tprintf("REPLY_TO_PORT=%d", reply_port),
				},
			),
		}
		proc_handle, err := os.process_start(desc)
		if err != nil {
			return {}, false
		}
		return proc_handle, true
	}

	remote_process, start_ok := start_remote(reconnect_port, reconnect_base)
	expect(t, start_ok, "Failed to start remote node")

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = reconnect_port,
	}
	_, reg_ok := actod.register_node(
		"ReconnectNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(200 * time.Millisecond)

	for i in 0 ..< 2 {
		msg := shared.Network_Test_Request {
			id      = i,
			message = fmt.tprintf("Phase 1 message %d", i),
		}
		err := actod.send_message_name("lifecycle_echo@ReconnectNode", msg)
		expect(
			t,
			err == .OK,
			fmt.tprintf("Failed to send phase 1 message %d", i),
		)
		time.sleep(100 * time.Millisecond)
	}

	phase1_success := sync.sema_wait_with_timeout(
		&phase1_done,
		scaled_timeout(3 * time.Second),
	)
	expect(t, phase1_success, "Failed to complete phase 1")

	_ = os.process_kill(remote_process)
	_, _ = os.process_wait(remote_process)

	time.sleep(200 * time.Millisecond)

	remote_process2, restart_ok := start_remote(reconnect_port, reconnect_base)
	expect(t, restart_ok, "Failed to restart remote node")
	defer {
		_ = os.process_kill(remote_process2)
		_, _ = os.process_wait(remote_process2)
	}

	time.sleep(500 * time.Millisecond)

	for i in 0 ..< 2 {
		msg := shared.Network_Test_Request {
			id      = 100 + i,
			message = fmt.tprintf("Phase 2 message %d", i),
		}
		err := actod.send_message_name("lifecycle_echo@ReconnectNode", msg)
		if err != .OK {
			time.sleep(200 * time.Millisecond)
			err = actod.send_message_name("lifecycle_echo@ReconnectNode", msg)
		}
		expect(
			t,
			err == .OK,
			fmt.tprintf("Failed to send phase 2 message %d: %v", i, err),
		)
		time.sleep(100 * time.Millisecond)
	}

	phase2_success := sync.sema_wait_with_timeout(
		&phase2_done,
		scaled_timeout(5 * time.Second),
	)
	expect(
		t,
		phase2_success,
		"Failed to complete phase 2 - reconnection may have failed",
	)
}


@(private)
g_supervision_target_node: string

@(private)
g_remote_child_counter: u64

local_supervision_worker_stub :: proc(
	name: string,
	parent_pid: actod.PID,
) -> (
	actod.PID,
	bool,
) {
	return 0, false
}

create_remote_crash_child :: proc() -> actod.SPAWN {
	return proc(_name: string, _parent_pid: actod.PID) -> (actod.PID, bool) {
			idx := sync.atomic_add(&g_remote_child_counter, 1)
			name := fmt.tprintf("remote-crash-child-%d", idx)
			return actod.spawn_remote(
				"supervision_worker",
				name,
				g_supervision_target_node,
				_parent_pid,
			)
		}
}

start_supervision_server :: proc(
	node_port: int,
	base_port: int,
) -> (
	os.Process,
	bool,
) {
	desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=supervision_server",
				"NODE_NAME=SupervisionNode",
				fmt.tprintf("NODE_PORT=%d", node_port),
				"AUTH_PASSWORD=test_dist_password",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", base_port),
			},
		),
	}
	proc_handle, err := os.process_start(desc)
	if err != nil {
		return {}, false
	}
	return proc_handle, true
}

test_remote_spawn_basic :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	pid, spawn_ok := actod.spawn_remote(
		"supervision_worker",
		"remote-worker-1",
		"SupervisionNode",
	)
	expect(t, spawn_ok, "spawn_remote should succeed")
	expect(t, pid != 0, "Remote PID should not be zero")
	expect(t, !actod.is_local_pid(pid), "Remote PID should not be local")

	done := sync.Sema{}

	Pong_Collector_Data :: struct {
		response: shared.Supervision_Pong,
		done:     ^sync.Sema,
		target:   actod.PID,
	}

	Pong_Collector_Behaviour :: actod.Actor_Behaviour(Pong_Collector_Data) {
		handle_message = proc(
			data: ^Pong_Collector_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Supervision_Ping:
				_ = actod.send_message(data.target, m)
			case shared.Supervision_Pong:
				data.response = m
				sync.sema_post(data.done)
			}
		},
	}

	collector_pid, col_ok := actod.spawn(
		"pong_collector",
		Pong_Collector_Data{done = &done, target = pid},
		Pong_Collector_Behaviour,
	)
	expect(t, col_ok, "Should spawn collector")

	time.sleep(50 * time.Millisecond)

	ping := shared.Supervision_Ping {
		id = 1,
	}
	err := actod.send_message(collector_pid, ping)
	expect(t, err == .OK, "Should send ping via the collector")

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(3 * time.Second),
	)
	expect(t, success, "Should receive pong from remote actor")

	_ = actod.terminate_actor(collector_pid)
}

test_remote_child_crash_notification :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	done := sync.Sema{}

	Observer_Data :: struct {
		observed_reason: actod.Termination_Reason,
		done:            ^sync.Sema,
	}

	Observer_Behaviour :: actod.Actor_Behaviour(Observer_Data) {
		handle_message = proc(
			data: ^Observer_Data,
			from: actod.PID,
			msg: any,
		) {},
		on_child_terminated = proc(
			data: ^Observer_Data,
			child_pid: actod.PID,
			reason: actod.Termination_Reason,
			will_restart: bool,
		) {
			data.observed_reason = reason
			sync.sema_post(data.done)
		},
	}

	observer_pid, obs_ok := actod.spawn(
		"crash_observer",
		Observer_Data{done = &done},
		Observer_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .TEMPORARY,
		),
	)
	expect(t, obs_ok, "Should spawn observer")

	time.sleep(50 * time.Millisecond)

	child_pid, spawn_ok := actod.spawn_remote(
		"supervision_worker",
		"crash-test-child",
		"SupervisionNode",
		observer_pid,
	)
	expect(t, spawn_ok, "spawn_remote should succeed")
	expect(t, child_pid != 0, "Child PID should not be zero")

	spawn_hash := actod.get_spawn_func_hash("supervision_worker")
	adopt_ok := actod.add_child_existing(
		observer_pid,
		child_pid,
		local_supervision_worker_stub,
		spawn_hash,
	)
	expect(t, adopt_ok, "Observer should adopt the remote child")
	expect(
		t,
		wait_for_child_count(observer_pid, 1, 2000),
		"Observer should have 1 child",
	)

	time.sleep(200 * time.Millisecond)

	crash_cmd := shared.Supervision_Crash_Command {
		reason = .INTERNAL_ERROR,
	}
	err := actod.send_message(child_pid, crash_cmd)
	expect(t, err == .OK, "Should send crash command to remote child")

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(3 * time.Second),
	)
	expect(
		t,
		success,
		"Observer should observe child termination via on_child_terminated",
	)

	_ = actod.terminate_actor(observer_pid)
}

test_remote_one_for_one_restart :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	g_supervision_target_node = "SupervisionNode"
	sync.atomic_store(&g_remote_child_counter, 0)

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	supervisor_data := Supervisor_Test_Data {
		id = 200,
	}
	supervisor_pid, sup_ok := actod.spawn(
		"remote-one-for-one-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 5,
		),
	)
	expect(t, sup_ok, "Failed to spawn supervisor")

	time.sleep(100 * time.Millisecond)

	add_ok := actod.add_child(supervisor_pid, create_remote_crash_child())
	expect(t, add_ok, "Should add remote child")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 2000),
		"Should have 1 child",
	)

	children := actod.get_children(supervisor_pid)
	defer delete(children)
	if !expect(t, len(children) == 1, "Should have exactly one child") {
		return
	}
	child_pid := children[0]
	expect(t, child_pid != 0, "Child PID should not be zero")
	expect(t, !actod.is_local_pid(child_pid), "Child should be remote")

	time.sleep(200 * time.Millisecond)
	crash_cmd := shared.Supervision_Crash_Command {
		reason = .INTERNAL_ERROR,
	}
	err := actod.send_message(child_pid, crash_cmd)
	expect(t, err == .OK, "Should send crash to remote child")

	new_pid, changed := wait_for_child_pid_change(
		supervisor_pid,
		child_pid,
		0,
		5000,
	)
	expect(t, changed, "Remote child should be restarted with new PID")
	expect(t, new_pid != child_pid, "New PID should differ from old")
	expect(
		t,
		!actod.is_local_pid(new_pid),
		"Restarted child should still be remote",
	)

	verify_child_count(t, supervisor_pid, 1)

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
	time.sleep(200 * time.Millisecond)
}

test_remote_one_for_all_restart :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	g_supervision_target_node = "SupervisionNode"
	sync.atomic_store(&g_remote_child_counter, 0)

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	supervisor_data := Supervisor_Test_Data {
		id = 201,
	}
	supervisor_pid, sup_ok := actod.spawn(
		"remote-one-for-all-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ALL,
			restart_policy = .PERMANENT,
			max_restarts = 5,
		),
	)
	expect(t, sup_ok, "Failed to spawn supervisor")

	time.sleep(100 * time.Millisecond)

	for _ in 0 ..< 3 {
		add_ok := actod.add_child(supervisor_pid, create_remote_crash_child())
		expect(t, add_ok, "Should add remote child")
	}

	expect(
		t,
		wait_for_child_count(supervisor_pid, 3, 3000),
		"Should have 3 children",
	)

	initial_children := actod.get_children(supervisor_pid)
	defer delete(initial_children)
	expect_value(t, len(initial_children), 3)

	if len(initial_children) > 0 {
		crash_cmd := shared.Supervision_Crash_Command {
			reason = .INTERNAL_ERROR,
		}
		err := actod.send_message(initial_children[0], crash_cmd)
		expect(t, err == .OK, "Should crash first child")

		time.sleep(1 * time.Second)

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)

		expect_value(t, len(new_children), 3)
		for new_pid, i in new_children {
			expect(
				t,
				new_pid != initial_children[i],
				fmt.tprintf("Child %d should have new PID", i),
			)
			expect(
				t,
				!actod.is_local_pid(new_pid),
				fmt.tprintf("Child %d should be remote", i),
			)
		}
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
	time.sleep(200 * time.Millisecond)
}

test_remote_rest_for_one_restart :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	g_supervision_target_node = "SupervisionNode"
	sync.atomic_store(&g_remote_child_counter, 0)

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	supervisor_data := Supervisor_Test_Data {
		id = 202,
	}
	supervisor_pid, sup_ok := actod.spawn(
		"remote-rest-for-one-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .REST_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 5,
		),
	)
	expect(t, sup_ok, "Failed to spawn supervisor")

	time.sleep(100 * time.Millisecond)

	for _ in 0 ..< 4 {
		add_ok := actod.add_child(supervisor_pid, create_remote_crash_child())
		expect(t, add_ok, "Should add remote child")
	}

	expect(
		t,
		wait_for_child_count(supervisor_pid, 4, 3000),
		"Should have 4 children",
	)

	initial_children := actod.get_children(supervisor_pid)
	defer delete(initial_children)
	expect_value(t, len(initial_children), 4)

	if len(initial_children) >= 3 {
		crash_cmd := shared.Supervision_Crash_Command {
			reason = .INTERNAL_ERROR,
		}
		err := actod.send_message(initial_children[1], crash_cmd)
		expect(t, err == .OK, "Should crash second child")

		time.sleep(1 * time.Second)

		new_children := actod.get_children(supervisor_pid)
		defer delete(new_children)

		expect_value(t, len(new_children), 4)

		expect_value(t, new_children[0], initial_children[0])

		for i in 1 ..< 4 {
			expect(
				t,
				new_children[i] != initial_children[i],
				fmt.tprintf("Child %d should have new PID", i),
			)
			expect(
				t,
				!actod.is_local_pid(new_children[i]),
				fmt.tprintf("Child %d should be remote", i),
			)
		}
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
	time.sleep(200 * time.Millisecond)
}

test_remote_restart_via_registry_lookup :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	supervisor_data := Supervisor_Test_Data {
		id = 203,
	}
	supervisor_pid, sup_ok := actod.spawn(
		"remote-registry-restart-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ONE,
			restart_policy = .PERMANENT,
			max_restarts = 5,
		),
	)
	expect(t, sup_ok, "Failed to spawn supervisor")

	time.sleep(100 * time.Millisecond)

	remote_pid, spawn_ok := actod.spawn_remote(
		"supervision_worker",
		"registry-restart-child",
		"SupervisionNode",
		supervisor_pid,
	)
	expect(t, spawn_ok, "spawn_remote should succeed")
	expect(t, remote_pid != 0, "Remote PID should not be zero")
	expect(t, !actod.is_local_pid(remote_pid), "Child should be remote")

	spawn_hash := actod.get_spawn_func_hash("supervision_worker")

	adopt_ok := actod.add_child_existing(
		supervisor_pid,
		remote_pid,
		local_supervision_worker_stub,
		spawn_hash,
	)
	expect(t, adopt_ok, "Should adopt remote child")

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 2000),
		"Should have 1 child",
	)

	children := actod.get_children(supervisor_pid)
	defer delete(children)
	expect_value(t, len(children), 1)
	if len(children) > 0 {
		expect_value(t, children[0], remote_pid)
	}

	time.sleep(200 * time.Millisecond)
	crash_cmd := shared.Supervision_Crash_Command {
		reason = .INTERNAL_ERROR,
	}
	err := actod.send_message(remote_pid, crash_cmd)
	expect(t, err == .OK, "Should send crash to remote child")

	new_pid, changed := wait_for_child_pid_change(
		supervisor_pid,
		remote_pid,
		0,
		5000,
	)
	expect(t, changed, "Remote child should be restarted with new PID")
	expect(t, new_pid != remote_pid, "New PID should differ from old")
	expect(
		t,
		!actod.is_local_pid(new_pid),
		"Restarted child should still be remote",
	)

	verify_child_count(t, supervisor_pid, 1)

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
	time.sleep(200 * time.Millisecond)
}

test_remote_spawn_invalid_func_name :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	pid, spawn_ok := actod.spawn_remote(
		"nonexistent_worker_type",
		"should-fail-actor",
		"SupervisionNode",
	)
	expect(t, !spawn_ok, "spawn_remote with invalid func name should fail")
	expect_value(t, pid, actod.PID(0))
}

test_remote_spawn_timeout :: proc(t: ^testing.T) {
	dead_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"DeadNode",
		dead_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register dead node")

	pid, spawn_ok := actod.spawn_remote(
		"supervision_worker",
		"should-timeout-actor",
		"DeadNode",
		timeout = 500 * time.Millisecond,
	)
	expect(t, !spawn_ok, "spawn_remote to dead node should fail (timeout)")
	expect_value(t, pid, actod.PID(0))
}

test_mesh_discovery :: proc(t: ^testing.T) {
	node_b_port := test_base_port + 1
	node_b_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=mesh_middle",
				"NODE_NAME=MeshNodeB",
				fmt.tprintf("NODE_PORT=%d", node_b_port),
				"AUTH_PASSWORD=test_dist_password",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
			},
		),
	}

	node_b_process, node_b_err := os.process_start(node_b_desc)
	if node_b_err != nil {
		expect(t, false, "Failed to start MeshNodeB")
		return
	}
	defer {
		_ = os.process_kill(node_b_process)
		_, _ = os.process_wait(node_b_process)
	}

	node_c_port := test_base_port + 2
	node_c_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=mesh_leaf",
				"NODE_NAME=MeshNodeC",
				fmt.tprintf("NODE_PORT=%d", node_c_port),
				"AUTH_PASSWORD=test_dist_password",
				"TARGET_NODE=MeshNodeB",
				fmt.tprintf("TARGET_PORT=%d", node_b_port),
			},
		),
	}

	node_c_process, node_c_err := os.process_start(node_c_desc)
	if node_c_err != nil {
		expect(t, false, "Failed to start MeshNodeC")
		return
	}
	defer {
		_ = os.process_kill(node_c_process)
		_, _ = os.process_wait(node_c_process)
	}

	time.sleep(200 * time.Millisecond)

	node_b_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = node_b_port,
	}
	node_b_id, _ := actod.register_node(
		"MeshNodeB",
		node_b_addr,
		.TCP_Custom_Protocol,
		connect = true,
	)
	expect(t, node_b_id != 0, "Failed to register MeshNodeB")

	node_c_id: actod.Node_ID
	node_c_known := false
	for _ in 0 ..< scaled_attempts(30) {
		if id, ok := actod.get_node_by_name("MeshNodeC"); ok {
			node_c_id = id
			node_c_known = true
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	expect(
		t,
		node_c_known,
		"MeshNodeC should be discovered by TestNode1 via MeshNodeB's node directory",
	)
	if !node_c_known {
		return
	}

	_, premature := actod.get_actor_pid("mesh_actor@MeshNodeC")
	expect(
		t,
		!premature,
		"actors of an unregistered node must not be mirrored",
	)

	node_c_info, node_c_info_ok := actod.get_node_info(node_c_id)
	expect(
		t,
		node_c_info_ok,
		"discovered MeshNodeC must expose its directory address",
	)
	_, _ = actod.register_node(
		"MeshNodeC",
		node_c_info.address,
		.TCP_Custom_Protocol,
		connect = true,
	)

	found := false
	mesh_actor_pid: actod.PID
	for _ in 0 ..< scaled_attempts(30) {
		pid, ok := actod.get_actor_pid("mesh_actor@MeshNodeC")
		if ok && pid != 0 {
			expect(
				t,
				!actod.is_local_pid(pid),
				"mesh_actor should be a remote PID",
			)
			mesh_actor_pid = pid
			found = true
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	expect(
		t,
		found,
		"registering MeshNodeC should deliver its actor snapshot within 8 seconds",
	)

	if !found {
		return
	}

	done := sync.Sema{}

	Mesh_Collector_Data :: struct {
		response: shared.Network_Test_Response,
		done:     ^sync.Sema,
		target:   actod.PID,
	}

	Mesh_Collector_Behaviour :: actod.Actor_Behaviour(Mesh_Collector_Data) {
		handle_message = proc(
			data: ^Mesh_Collector_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Network_Test_Request:
				_ = actod.send_message(data.target, m)
			case shared.Network_Test_Response:
				data.response = m
				sync.sema_post(data.done)
			}
		},
	}

	collector_pid, col_ok := actod.spawn(
		"mesh_collector",
		Mesh_Collector_Data{done = &done, target = mesh_actor_pid},
		Mesh_Collector_Behaviour,
	)
	expect(t, col_ok, "Should spawn mesh collector")

	time.sleep(50 * time.Millisecond)

	req := shared.Network_Test_Request {
		id      = 99,
		message = "hello from mesh test",
	}
	send_err := actod.send_message(collector_pid, req)
	expect(
		t,
		send_err == .OK,
		"Should send message to mesh-discovered actor on MeshNodeC",
	)

	got_response := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(3 * time.Second),
	)
	expect(
		t,
		got_response,
		"Should receive response from MeshNodeC's mesh_actor via lazy connection",
	)

	_ = actod.terminate_actor(collector_pid)
	time.sleep(50 * time.Millisecond)

	_ = os.process_kill(node_c_process)
	_, _ = os.process_wait(node_c_process)

	removed := false
	for _ in 0 ..< scaled_attempts(30) {
		_, ok := actod.get_actor_pid("mesh_actor@MeshNodeC")
		if !ok {
			removed = true
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	expect(
		t,
		removed,
		"mesh_actor@MeshNodeC should be removed from A's registry after C disconnects from B",
	)
}

PUBSUB_BROADCAST_PUBLISHER_TYPE: actod.Actor_Type
PUBSUB_BROADCAST_SUBSCRIBER_COUNT :: 5

test_distributed_pubsub_broadcast :: proc(t: ^testing.T) {
	PUBSUB_BROADCAST_PUBLISHER_TYPE, _ = actod.register_actor_type(
		"pubsub_broadcast_publisher",
	)

	ack_count: i32 = 0
	done := sync.Sema{}

	Ack_Collector_Data :: struct {
		ack_count: ^i32,
		expected:  int,
		done:      ^sync.Sema,
	}

	Ack_Collector_Behaviour :: actod.Actor_Behaviour(Ack_Collector_Data) {
		handle_message = proc(
			data: ^Ack_Collector_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Pubsub_Broadcast_Ack:
				count := sync.atomic_add(data.ack_count, 1) + 1
				if int(count) >= data.expected {
					sync.sema_post(data.done)
				}
			}
		},
	}

	collector_pid, col_ok := actod.spawn(
		"pubsub_ack_collector",
		Ack_Collector_Data {
			ack_count = &ack_count,
			expected = PUBSUB_BROADCAST_SUBSCRIBER_COUNT,
			done = &done,
		},
		Ack_Collector_Behaviour,
	)
	expect(t, col_ok, "Should spawn ack collector")

	Pubsub_Bcast_Publisher_Data :: struct {}

	pub_behaviour := actod.Actor_Behaviour(Pubsub_Bcast_Publisher_Data) {
		actor_type = PUBSUB_BROADCAST_PUBLISHER_TYPE,
		handle_message = proc(
			data: ^Pubsub_Bcast_Publisher_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case string:
				if m == "publish" {
					actod.broadcast(
						shared.Pubsub_Broadcast_Msg {
							value = 42,
							timestamp = 12345,
						},
					)
				}
			}
		},
	}

	pub_pid, pub_ok := actod.spawn(
		"pubsub_bcast_publisher",
		Pubsub_Bcast_Publisher_Data{},
		pub_behaviour,
	)
	expect(t, pub_ok, "Should spawn publisher")

	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=pubsub_subscriber",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"AUTH_PASSWORD=test_dist_password",
				"ACK_ACTOR=pubsub_ack_collector",
				fmt.tprintf(
					"SUBSCRIBER_COUNT=%d",
					PUBSUB_BROADCAST_SUBSCRIBER_COUNT,
				),
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		expect(t, false, "Failed to start remote pubsub node")
		return
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	for _ in 0 ..< scaled_attempts(30) {
		count := actod.get_subscriber_count(PUBSUB_BROADCAST_PUBLISHER_TYPE)
		if count >= PUBSUB_BROADCAST_SUBSCRIBER_COUNT {
			break
		}
		time.sleep(100 * time.Millisecond)
	}

	sub_count := actod.get_subscriber_count(PUBSUB_BROADCAST_PUBLISHER_TYPE)
	expectf(
		t,
		sub_count >= PUBSUB_BROADCAST_SUBSCRIBER_COUNT,
		"Should have %d subscribers, got %d",
		PUBSUB_BROADCAST_SUBSCRIBER_COUNT,
		sub_count,
	)

	_ = actod.send_message(pub_pid, "publish")

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(5 * time.Second),
	)
	expectf(
		t,
		success,
		"All %d remote subscribers should ACK, got %d",
		PUBSUB_BROADCAST_SUBSCRIBER_COUNT,
		sync.atomic_load(&ack_count),
	)

	_ = actod.terminate_actor(collector_pid)
	_ = actod.terminate_actor(pub_pid)
	time.sleep(100 * time.Millisecond)
}

test_distributed_union_messages :: proc(t: ^testing.T) {
	ack_count: i32 = 0
	done := sync.Sema{}
	expected_acks: i32 = 3

	Union_Receiver_Data :: struct {
		ack_count: ^i32,
		done:      ^sync.Sema,
		expected:  i32,
		ping_ok:   bool,
		chat_ok:   bool,
	}

	Union_Receiver_Behaviour :: actod.Actor_Behaviour(Union_Receiver_Data) {
		handle_message = proc(
			data: ^Union_Receiver_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Network_Union_Message:
				switch v in m {
				case shared.Network_Union_Ping:
					data.ping_ok = v.seq == 42
				case shared.Network_Union_Chat:
					data.chat_ok =
						v.name == "alice" && v.content == "hello from remote"
				}

				ack := shared.Network_Union_Ack{}
				switch v in m {
				case shared.Network_Union_Ping:
					ack.variant_id = 1
					ack.seq = v.seq
				case shared.Network_Union_Chat:
					ack.variant_id = 2
				}
				_ = actod.send_message(from, ack)

				count := sync.atomic_add(data.ack_count, 1)
				if count + 1 >= data.expected {
					sync.sema_post(data.done)
				}
			}
		},
	}

	receiver_data := Union_Receiver_Data {
		ack_count = &ack_count,
		done      = &done,
		expected  = expected_acks,
	}
	_, ok := actod.spawn(
		"union_receiver",
		receiver_data,
		Union_Receiver_Behaviour,
	)
	expect(t, ok, "Failed to spawn union receiver actor")

	node2_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=union_sender",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=union_receiver",
				"AUTH_PASSWORD=test_dist_password",
			},
		),
	}

	remote_process, remote_err := os.process_start(node2_desc)
	if remote_err != nil {
		panic("failed to start union_sender node")
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(5 * time.Second),
	)
	expectf(
		t,
		success,
		"Timed out waiting for distributed union messages, got %d/%d",
		sync.atomic_load(&ack_count),
		expected_acks,
	)
}

test_distributed_byte_slice_messages :: proc(t: ^testing.T) {
	ack_count: i32 = 0
	intact_count: i32 = 0
	done := sync.Sema{}
	expected_acks: i32 = 3

	expected_blob := make([]u8, 200)
	defer delete(expected_blob)
	for i in 0 ..< len(expected_blob) {
		expected_blob[i] = u8((i * 7 + 3) & 0xff)
	}
	expected_checksum := shared.bytes_checksum(expected_blob)

	Bytes_Receiver_Data :: struct {
		ack_count:         ^i32,
		intact_count:      ^i32,
		done:              ^sync.Sema,
		expected:          i32,
		expected_len:      int,
		expected_checksum: u32,
	}

	Bytes_Receiver_Behaviour :: actod.Actor_Behaviour(Bytes_Receiver_Data) {
		handle_message = proc(
			data: ^Bytes_Receiver_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case shared.Network_Bytes_Message:
				if len(m.blob) == data.expected_len &&
				   shared.bytes_checksum(m.blob) == data.expected_checksum &&
				   m.label == "payload" {
					sync.atomic_add(data.intact_count, 1)
				}

				_ = actod.send_message(
					from,
					shared.Network_Bytes_Ack {
						id = m.id,
						blob_len = len(m.blob),
						checksum = shared.bytes_checksum(m.blob),
					},
				)

				count := sync.atomic_add(data.ack_count, 1)
				if count + 1 >= data.expected {
					sync.sema_post(data.done)
				}
			}
		},
	}

	receiver_data := Bytes_Receiver_Data {
		ack_count         = &ack_count,
		intact_count      = &intact_count,
		done              = &done,
		expected          = expected_acks,
		expected_len      = len(expected_blob),
		expected_checksum = expected_checksum,
	}
	_, ok := actod.spawn(
		"bytes_receiver",
		receiver_data,
		Bytes_Receiver_Behaviour,
	)
	expect(t, ok, "Failed to spawn bytes receiver actor")

	node2_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=bytes_sender",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=bytes_receiver",
				"AUTH_PASSWORD=test_dist_password",
			},
		),
	}

	remote_process, remote_err := os.process_start(node2_desc)
	if remote_err != nil {
		panic("failed to start bytes_sender node")
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(5 * time.Second),
	)
	expectf(
		t,
		success,
		"Timed out waiting for distributed byte slice messages, got %d/%d",
		sync.atomic_load(&ack_count),
		expected_acks,
	)

	expectf(
		t,
		sync.atomic_load(&intact_count) == expected_acks,
		"Every cross-node []u8 payload should arrive byte-for-byte intact, got %d/%d",
		sync.atomic_load(&intact_count),
		expected_acks,
	)
}

Count_Receiver_Data :: struct {
	received: int,
	expected: int,
	done:     ^sync.Sema,
	counter:  ^int,
}

Count_Receiver_Behaviour :: actod.Actor_Behaviour(Count_Receiver_Data) {
	handle_message = proc(
		data: ^Count_Receiver_Data,
		from: actod.PID,
		msg: any,
	) {
		switch m in msg {
		case shared.Two_Node_Message:
			_ = m
			data.received += 1
			if data.counter != nil {
				sync.atomic_store(data.counter, data.received)
			}
			if data.received == data.expected {
				sync.sema_post(data.done)
			}
		}
	},
}

test_encrypted_distributed_burst :: proc(t: ^testing.T) {
	message_count := 200
	done := sync.Sema{}
	received: int
	receiver_data := Count_Receiver_Data {
		expected = message_count,
		done     = &done,
		counter  = &received,
	}
	_, ok := actod.spawn(
		"secure_receiver",
		receiver_data,
		Count_Receiver_Behaviour,
	)
	expect(t, ok, "Failed to spawn receiver actor")

	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=send_burst",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=secure_receiver",
				"AUTH_PASSWORD=test_dist_password",
				fmt.tprintf("MESSAGE_COUNT=%d", message_count),
				"ENABLE_ENCRYPTION=1",
				"RING_SCALE_THRESHOLD=1",
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		panic("failed to start encrypted sender")
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(20 * time.Second),
	)
	expectf(
		t,
		success,
		"Did not receive all messages over the encrypted connection, got %d of %d",
		sync.atomic_load(&received),
		message_count,
	)

	adopted_rings: u32 = 0
	if node_id, found := actod.get_node_by_name("BurstSenderNode"); found {
		if pool := actod.get_connection_pool(node_id); pool != nil {
			for _ in 0 ..< scaled_attempts(20) {
				adopted_rings = actod.pool_active_count(pool)
				if adopted_rings >= 2 {
					break
				}
				time.sleep(50 * time.Millisecond)
			}
		}
	}
	expectf(
		t,
		adopted_rings >= 2,
		"the sender forces ring scaling, the receiving pool should have adopted extra rings, got %d",
		adopted_rings,
	)
}

test_encryption_mismatch_rejected :: proc(t: ^testing.T) {
	done := sync.Sema{}
	receiver_data := Count_Receiver_Data {
		expected = 1,
		done     = &done,
	}
	_, ok := actod.spawn(
		"mismatch_receiver",
		receiver_data,
		Count_Receiver_Behaviour,
	)
	expect(t, ok, "Failed to spawn receiver actor")

	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=send_once",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=mismatch_receiver",
				"AUTH_PASSWORD=test_dist_password",
				"ENABLE_ENCRYPTION=1",
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		panic("failed to start mismatched sender")
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(2 * time.Second),
	)
	expect(
		t,
		!success,
		"Message must not be delivered between encrypted and plaintext nodes",
	)
}

test_udp_send_unreliable :: proc(t: ^testing.T) {
	message_count := 50
	expected := 40 // loopback rarely drops, but UDP makes no promises
	done := sync.Sema{}
	receiver_data := Count_Receiver_Data {
		expected = expected,
		done     = &done,
	}
	_, ok := actod.spawn(
		"udp_receiver",
		receiver_data,
		Count_Receiver_Behaviour,
	)
	expect(t, ok, "Failed to spawn receiver actor")

	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=send_burst",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=udp_receiver",
				"AUTH_PASSWORD=test_dist_password",
				fmt.tprintf("MESSAGE_COUNT=%d", message_count),
				"ENABLE_ENCRYPTION=1",
				fmt.tprintf("UDP_PORT=%d", test_base_port + 4),
				"USE_UDP=1",
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		panic("failed to start udp sender")
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(15 * time.Second),
	)
	expect(
		t,
		success,
		"Did not receive enough messages over the encrypted UDP lane",
	)
}

test_udp_fallback_to_tcp :: proc(t: ^testing.T) {
	message_count := 20
	done := sync.Sema{}
	receiver_data := Count_Receiver_Data {
		expected = message_count,
		done     = &done,
	}
	_, ok := actod.spawn(
		"fallback_receiver",
		receiver_data,
		Count_Receiver_Behaviour,
	)
	expect(t, ok, "Failed to spawn receiver actor")

	// This node has no UDP port, so the sender's send_unreliable must fall
	// back to TCP and deliver every message.
	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=send_burst",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"TARGET_ACTOR=fallback_receiver",
				"AUTH_PASSWORD=test_dist_password",
				fmt.tprintf("MESSAGE_COUNT=%d", message_count),
				fmt.tprintf("UDP_PORT=%d", test_base_port + 4),
				"USE_UDP=1",
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		panic("failed to start fallback sender")
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	success := sync.sema_wait_with_timeout(
		&done,
		scaled_timeout(10 * time.Second),
	)
	expect(
		t,
		success,
		"send_unreliable must fall back to TCP when the peer has no UDP lane",
	)
}

test_remote_spawn_parent_link :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func("hello_probe", spawn_hello_probe)

	child_msg := sync.Sema{}
	child_gone := sync.Sema{}

	Remote_Parent_Data :: struct {
		child_msg:  ^sync.Sema,
		child_gone: ^sync.Sema,
	}

	parent_behaviour := actod.Actor_Behaviour(Remote_Parent_Data) {
		handle_message = proc(
			data: ^Remote_Parent_Data,
			from: actod.PID,
			msg: any,
		) {
			switch m in msg {
			case string:
				if m == "go" {
					_, spawned := actod.spawn_remote(
						"hello_probe",
						"hp1",
						"SupervisionNode",
						actod.get_self_pid(),
					)
					if !spawned {
						fmt.println("spawn_remote hello_probe failed")
					}
				}
			case shared.Two_Node_Message:
				sync.sema_post(data.child_msg)
			}
		},
		on_child_terminated = proc(
			data: ^Remote_Parent_Data,
			child_pid: actod.PID,
			reason: actod.Termination_Reason,
			will_restart: bool,
		) {
			sync.sema_post(data.child_gone)
		},
	}

	parent_pid, parent_ok := actod.spawn(
		"remote_probe_parent",
		Remote_Parent_Data{child_msg = &child_msg, child_gone = &child_gone},
		parent_behaviour,
	)
	expect(t, parent_ok, "Should spawn the local parent")

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	if !start_ok {
		expect(t, false, "Failed to start the supervision server")
		return
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	_ = actod.send_message(parent_pid, "go")

	got_msg := sync.sema_wait_with_timeout(
		&child_msg,
		scaled_timeout(5 * time.Second),
	)
	expect(
		t,
		got_msg,
		"The remote child's send_message_to_parent must reach the local parent",
	)

	got_term := sync.sema_wait_with_timeout(
		&child_gone,
		scaled_timeout(5 * time.Second),
	)
	expect(
		t,
		got_term,
		"on_child_terminated must fire when the remote child self-terminates",
	)

	_ = actod.terminate_actor(parent_pid)
	time.sleep(100 * time.Millisecond)
}

test_pubsub_subscribe_before_connect :: proc(t: ^testing.T) {
	publisher_type, _ := actod.register_actor_type(
		"pubsub_broadcast_publisher",
	)
	got_broadcast := sync.Sema{}

	Late_Sub_Data :: struct {
		got_broadcast:  ^sync.Sema,
		publisher_type: actod.Actor_Type,
	}

	sub_behaviour := actod.Actor_Behaviour(Late_Sub_Data) {
		init = proc(data: ^Late_Sub_Data) {
			_, _ = actod.subscribe_type(data.publisher_type)
		},
		handle_message = proc(
			data: ^Late_Sub_Data,
			from: actod.PID,
			msg: any,
		) {
			switch _ in msg {
			case shared.Pubsub_Broadcast_Msg:
				sync.sema_post(data.got_broadcast)
			}
		},
	}

	sub_pid, sub_ok := actod.spawn(
		"late_subscriber",
		Late_Sub_Data {
			got_broadcast = &got_broadcast,
			publisher_type = publisher_type,
		},
		sub_behaviour,
	)
	expect(t, sub_ok, "Should spawn the subscriber")

	time.sleep(200 * time.Millisecond)

	remote_desc := os.Process_Desc {
		command = []string{INTEGRATION_TEST_BIN},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=latecomer_publisher",
				"TARGET_NODE=TestNode1",
				fmt.tprintf("TARGET_PORT=%d", test_base_port),
				"AUTH_PASSWORD=test_dist_password",
			},
		),
	}

	remote_process, remote_err := os.process_start(remote_desc)
	if remote_err != nil {
		expect(t, false, "Failed to start the latecomer publisher")
		return
	}
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	delivered := sync.sema_wait_with_timeout(
		&got_broadcast,
		scaled_timeout(8 * time.Second),
	)
	expect(
		t,
		delivered,
		"A subscriber that existed before the publisher's node connected must receive broadcasts",
	)

	_ = actod.terminate_actor(sub_pid)
	time.sleep(100 * time.Millisecond)
}

Remote_Child_Probe :: struct {
	parent: actod.PID,
	pid:    actod.PID,
	index:  int,
}

remote_child_listed :: proc(state: rawptr) -> bool {
	probe := cast(^Remote_Child_Probe)state
	children := actod.get_children(probe.parent)
	defer delete(children)
	for child, idx in children {
		if actod.is_local_pid(child) do continue
		probe.pid = child
		probe.index = idx
		return true
	}
	return false
}

test_node_remote_child_restart :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	g_supervision_target_node = "SupervisionNode"
	sync.atomic_store(&g_remote_child_counter, 0)

	remote_process, start_ok := start_supervision_server(
		test_base_port + 1,
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer {
		_ = os.process_kill(remote_process)
		_, _ = os.process_wait(remote_process)
	}

	time.sleep(200 * time.Millisecond)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_base_port + 1,
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	time.sleep(300 * time.Millisecond)

	node_pid := actod.get_local_node_pid()
	expect(
		t,
		actod.add_child(node_pid, create_remote_crash_child()),
		"Should add a remote child to the node",
	)

	probe := Remote_Child_Probe {
		parent = node_pid,
	}
	if !expect(t, poll_until(remote_child_listed, &probe, 2 * time.Second), "The node should list its remote child") do return
	child_pid := probe.pid
	child_index := probe.index

	time.sleep(200 * time.Millisecond)
	crash_cmd := shared.Supervision_Crash_Command {
		reason = .INTERNAL_ERROR,
	}
	err := actod.send_message(child_pid, crash_cmd)
	expect(t, err == .OK, "Should send crash to remote child")

	new_pid, changed := wait_for_child_pid_change(
		node_pid,
		child_pid,
		child_index,
		5000,
	)
	expect(t, changed, "The node should restart its remote child")
	expect(
		t,
		!actod.is_local_pid(new_pid),
		"Restarted child should still be remote",
	)
}
