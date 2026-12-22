package integration

import "../actod"
import "./network/shared/"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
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
		command = []string{running_test_binary()},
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

	relay_node: Node_Role_Process
	relay_ok := start_node_role(
		&relay_node,
		[]string {
			"ACTOD_TEST_NODE=relay_node",
			"NODE_NAME=RelayNode2",
			fmt.tprintf("NODE_PORT=%d", test_port(1)),
			"TARGET_NODE=RelayNode3",
			fmt.tprintf("TARGET_PORT=%d", test_port(2)),
			"AUTH_PASSWORD=test_dist_password",
			"ORIGIN_NODE=TestNode1",
			fmt.tprintf("ORIGIN_PORT=%d", test_base_port),
			"ORIGIN_ACTOR=origin_actor",
		},
	)
	if !relay_ok do panic("failed to start node2")
	defer stop_node_role(&relay_node)

	echo_node: Node_Role_Process
	echo_ok := start_node_role(
		&echo_node,
		[]string {
			"ACTOD_TEST_NODE=echo_back",
			"NODE_NAME=RelayNode3",
			fmt.tprintf("NODE_PORT=%d", test_port(2)),
			"AUTH_PASSWORD=test_dist_password",
			"ECHO_TO_NODE=TestNode1",
			fmt.tprintf("ECHO_TO_PORT=%d", test_base_port),
			"ECHO_TO_ACTOR=origin_actor",
		},
	)
	if !echo_ok do panic("failed to start node3")
	defer stop_node_role(&echo_node)

	expect(
		t,
		wait_for_node_role_ready(&relay_node),
		"RelayNode2 never reported READY",
	)
	expect(
		t,
		wait_for_node_role_ready(&echo_node),
		"RelayNode3 never reported READY",
	)

	node2_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_port(1),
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
		command = []string{running_test_binary()},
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

test_lifecycle_broadcast :: proc(t: ^testing.T) {
	_, _ = actod.register_node(
		"BroadcastNode",
		net.Endpoint{address = net.IP4_Loopback, port = test_port(1)},
		.TCP_Custom_Protocol,
	)
	remote_desc := os.Process_Desc {
		command = []string{running_test_binary()},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=lifecycle_broadcast",
				"NODE_NAME=BroadcastNode",
				fmt.tprintf("NODE_PORT=%d", test_port(1)),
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
		net.Endpoint{address = net.IP4_Loopback, port = test_port(1)},
		.TCP_Custom_Protocol,
	)
	remote_desc := os.Process_Desc {
		command = []string{running_test_binary()},
		stderr  = os.stderr,
		env     = make_test_env(
			[]string {
				"ACTOD_TEST_NODE=registry_exchange",
				"NODE_NAME=RegistryNode",
				fmt.tprintf("NODE_PORT=%d", test_port(1)),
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
	actod.wait_for_pids([]actod.PID{hash_pid, child_pid, pid, collector_pid})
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

	reconnect_port := test_port(1)
	reconnect_base := test_base_port

	start_remote :: proc(
		role: ^Node_Role_Process,
		node_port: int,
		reply_port: int,
	) -> bool {
		return start_node_role(
			role,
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
		)
	}

	first_node: Node_Role_Process
	start_ok := start_remote(&first_node, reconnect_port, reconnect_base)
	expect(t, start_ok, "Failed to start remote node")
	expect(
		t,
		wait_for_node_role_ready(&first_node),
		"Remote node never reported READY",
	)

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

	stop_node_role(&first_node)

	killed_node := "ReconnectNode"
	expect(
		t,
		poll_until(connection_lost, &killed_node, 5 * time.Second),
		"The connection to the killed node should be seen as lost",
	)

	restarted_node: Node_Role_Process
	restart_ok := start_remote(&restarted_node, reconnect_port, reconnect_base)
	expect(t, restart_ok, "Failed to restart remote node")
	defer stop_node_role(&restarted_node)
	expect(
		t,
		wait_for_node_role_ready(&restarted_node),
		"Restarted remote node never reported READY",
	)
	expect(
		t,
		wait_for_connection_ready("ReconnectNode"),
		"The connection to the restarted node should become Ready again",
	)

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

Node_Role_Process :: struct {
	process: os.Process,
	stdout:  ^os.File,
	reader:  ^thread.Thread,
	ready:   sync.Sema,
}

NODE_ROLE_READY_LINE :: "READY\n"

start_node_role :: proc(role: ^Node_Role_Process, vars: []string) -> bool {
	stdout_read, stdout_write, pipe_err := os.pipe()
	if pipe_err != nil do return false
	desc := os.Process_Desc {
		command = []string{running_test_binary()},
		stdout  = stdout_write,
		stderr  = os.stderr,
		env     = make_test_env(vars),
	}
	process, start_err := os.process_start(desc)
	os.close(stdout_write)
	if start_err != nil {
		os.close(stdout_read)
		return false
	}
	role.process = process
	role.stdout = stdout_read
	role.reader = thread.create_and_start_with_data(
		role,
		scan_node_role_stdout,
	)
	return true
}

scan_node_role_stdout :: proc(data: rawptr) {
	role := cast(^Node_Role_Process)data
	ready_line := NODE_ROLE_READY_LINE
	matched := 0
	buf: [512]byte
	for {
		n, err := os.read(role.stdout, buf[:])
		if n <= 0 do return
		for b in buf[:n] {
			if matched == len(ready_line) do break
			if b == ready_line[matched] {
				matched += 1
				if matched == len(ready_line) do sync.sema_post(&role.ready)
			} else {
				matched = 1 if b == ready_line[0] else 0
			}
		}
		if err != nil do return
	}
}

wait_for_node_role_ready :: proc(role: ^Node_Role_Process) -> bool {
	return sync.sema_wait_with_timeout(
		&role.ready,
		scaled_timeout(5 * time.Second),
	)
}

stop_node_role :: proc(role: ^Node_Role_Process) {
	if role.reader == nil do return
	_ = os.process_kill(role.process)
	_, _ = os.process_wait(role.process)
	thread.join(role.reader)
	thread.destroy(role.reader)
	os.close(role.stdout)
	role.reader = nil
}

connection_lost :: proc(state: rawptr) -> bool {
	return !connection_ready(state)
}

start_supervision_server :: proc(
	role: ^Node_Role_Process,
	node_port: int,
	base_port: int,
) -> bool {
	return start_node_role(
		role,
		[]string {
			"ACTOD_TEST_NODE=supervision_server",
			"NODE_NAME=SupervisionNode",
			fmt.tprintf("NODE_PORT=%d", node_port),
			"AUTH_PASSWORD=test_dist_password",
			"TARGET_NODE=TestNode1",
			fmt.tprintf("TARGET_PORT=%d", base_port),
		},
	)
}

@(private = "file")
Child_Restart_Probe :: struct {
	parent:  actod.PID,
	initial: []actod.PID,
	from:    int,
}

@(private = "file")
children_restarted_from :: proc(state: rawptr) -> bool {
	probe := cast(^Child_Restart_Probe)state
	children := actod.get_children(probe.parent)
	defer delete(children)
	if len(children) != len(probe.initial) do return false
	for i in probe.from ..< len(children) {
		if children[i] == 0 || children[i] == probe.initial[i] do return false
	}
	return true
}

@(private = "file")
Subscriber_Count_Probe :: struct {
	actor_type: actod.Actor_Type,
	expected:   u32,
}

@(private = "file")
subscriber_count_reached :: proc(state: rawptr) -> bool {
	probe := cast(^Subscriber_Count_Probe)state
	return actod.get_subscriber_count(probe.actor_type) >= probe.expected
}

test_remote_one_for_one_restart :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	g_supervision_target_node = "SupervisionNode"
	sync.atomic_store(&g_remote_child_counter, 0)

	supervision_node: Node_Role_Process
	start_ok := start_supervision_server(
		&supervision_node,
		test_port(1),
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer stop_node_role(&supervision_node)
	expect(
		t,
		wait_for_node_role_ready(&supervision_node),
		"Supervision server never reported READY",
	)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_port(1),
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	supervisor_data := Supervisor_Test_Data {
		id = 200,
	}
	supervisor_pid, sup_ok := actod.spawn(
		"remote-one-for-one-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ONE,
			max_restarts = 5,
		),
	)
	expect(t, sup_ok, "Failed to spawn supervisor")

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

test_remote_rest_for_one_restart :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	g_supervision_target_node = "SupervisionNode"
	sync.atomic_store(&g_remote_child_counter, 0)

	supervision_node: Node_Role_Process
	start_ok := start_supervision_server(
		&supervision_node,
		test_port(1),
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer stop_node_role(&supervision_node)
	expect(
		t,
		wait_for_node_role_ready(&supervision_node),
		"Supervision server never reported READY",
	)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_port(1),
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	supervisor_data := Supervisor_Test_Data {
		id = 202,
	}
	supervisor_pid, sup_ok := actod.spawn(
		"remote-rest-for-one-supervisor",
		supervisor_data,
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .REST_FOR_ONE,
			max_restarts = 5,
		),
	)
	expect(t, sup_ok, "Failed to spawn supervisor")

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

		restart_probe := Child_Restart_Probe {
			parent  = supervisor_pid,
			initial = initial_children,
			from    = 1,
		}
		expect(
			t,
			poll_until(
				children_restarted_from,
				&restart_probe,
				5 * time.Second,
			),
			"Children after the crashed one should all be restarted with new PIDs",
		)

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

@(private = "file")
g_declared_remote_starts: i32

Declared_Remote_Supervisor_Data :: struct {}

Declared_Remote_Supervisor_Behaviour :: actod.Actor_Behaviour(
	Declared_Remote_Supervisor_Data,
) {
	handle_message = proc(
		data: ^Declared_Remote_Supervisor_Data,
		from: actod.PID,
		msg: any,
	) {},
	on_child_started = proc(
		data: ^Declared_Remote_Supervisor_Data,
		child_pid: actod.PID,
	) {
		sync.atomic_add(&g_declared_remote_starts, 1)
	},
}

@(private = "file")
Started_Count_Probe :: struct {
	expected: i32,
}

@(private = "file")
declared_remote_starts_reached :: proc(state: rawptr) -> bool {
	probe := cast(^Started_Count_Probe)state
	return sync.atomic_load(&g_declared_remote_starts) >= probe.expected
}

test_remote_declared_child_restart :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	g_supervision_target_node = "SupervisionNode"
	sync.atomic_store(&g_remote_child_counter, 0)
	sync.atomic_store(&g_declared_remote_starts, 0)

	supervision_node: Node_Role_Process
	start_ok := start_supervision_server(
		&supervision_node,
		test_port(1),
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer stop_node_role(&supervision_node)
	expect(
		t,
		wait_for_node_role_ready(&supervision_node),
		"Supervision server never reported READY",
	)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_port(1),
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	declared := actod.make_children(create_remote_crash_child())
	defer delete(declared)
	supervisor_pid, sup_ok := actod.spawn(
		"remote-declared-supervisor",
		Declared_Remote_Supervisor_Data{},
		Declared_Remote_Supervisor_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ONE,
			max_restarts = 5,
			children = declared,
		),
	)
	expect(t, sup_ok, "Failed to spawn supervisor")
	if !sup_ok do return

	expect(
		t,
		wait_for_child_count(supervisor_pid, 1, 2000),
		"Should have 1 declared child",
	)
	children := actod.get_children(supervisor_pid)
	defer delete(children)
	if !expect(t, len(children) == 1, "Should have exactly one child") do return
	child_pid := children[0]
	expect(
		t,
		!actod.is_local_pid(child_pid),
		"Declared child should be remote",
	)

	time.sleep(200 * time.Millisecond)
	expect_value(t, sync.atomic_load(&g_declared_remote_starts), 1)
	verify_child_count(t, supervisor_pid, 1)

	for round in 0 ..< 2 {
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
		expectf(
			t,
			changed,
			"Remote declared child should restart with a new PID, round %d",
			round,
		)
		if !changed do break
		expect(
			t,
			!actod.is_local_pid(new_pid),
			"Restarted child should still be remote",
		)
		child_pid = new_pid

		starts := Started_Count_Probe {
			expected = i32(round + 2),
		}
		expect(
			t,
			poll_until(
				declared_remote_starts_reached,
				&starts,
				2 * time.Second,
			),
			"on_child_started fires once per restart",
		)
		time.sleep(200 * time.Millisecond)
		expect_value(
			t,
			sync.atomic_load(&g_declared_remote_starts),
			i32(round + 2),
		)
		verify_child_count(t, supervisor_pid, 1)
	}

	_ = actod.send_message(supervisor_pid, actod.Terminate{reason = .NORMAL})
	time.sleep(200 * time.Millisecond)
}

@(private = "file")
NAMED_CHILDREN :: [3]string {
	"restart-named-declared",
	"restart-named-first",
	"restart-named-second",
}

@(private = "file")
Named_Child_Probe :: struct {
	parent:   actod.PID,
	name:     string,
	previous: actod.PID,
	pid:      actod.PID,
}

@(private = "file")
named_child_found :: proc(state: rawptr) -> bool {
	probe := cast(^Named_Child_Probe)state
	pid, found := actod.get_actor_pid(
		fmt.tprintf("%s@SupervisionNode", probe.name),
	)
	if !found || pid == probe.previous do return false
	children := actod.get_children(probe.parent)
	defer delete(children)
	if !slice.contains(children, pid) do return false
	probe.pid = pid
	return true
}

test_remote_child_keeps_its_name_across_restarts :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	g_supervision_target_node = "SupervisionNode"

	supervision_node: Node_Role_Process
	start_ok := start_supervision_server(
		&supervision_node,
		test_port(1),
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer stop_node_role(&supervision_node)
	expect(
		t,
		wait_for_node_role_ready(&supervision_node),
		"Supervision server never reported READY",
	)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_port(1),
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	names := NAMED_CHILDREN
	declared := actod.make_children(
		proc(_: string, parent: actod.PID) -> (actod.PID, bool) {
			names := NAMED_CHILDREN
			return actod.spawn_remote(
				"supervision_worker",
				names[0],
				g_supervision_target_node,
				parent,
			)
		},
	)
	defer delete(declared)
	supervisor_pid, sup_ok := actod.spawn(
		"remote-named-supervisor",
		Supervisor_Test_Data{id = 203},
		Supervisor_Test_Behaviour,
		actod.make_actor_config(
			supervision_strategy = .ONE_FOR_ONE,
			max_restarts = 10,
			children = declared,
		),
	)
	if !expect(t, sup_ok, "Failed to spawn supervisor") do return

	for name in names[1:] {
		_, spawned := actod.spawn_remote(
			"supervision_worker",
			name,
			"SupervisionNode",
			supervisor_pid,
		)
		expectf(t, spawned, "Failed to spawn %s", name)
	}
	if !expect(t, wait_for_child_count(supervisor_pid, 3, 3000), "Should have 3 children") do return

	for round in 0 ..< 2 {
		for name in names {
			probe := Named_Child_Probe {
				parent = supervisor_pid,
				name   = name,
			}
			if !expectf(t, poll_until(named_child_found, &probe, 5 * time.Second), "round %d: %s is not a child found by its name", round, name) do return

			crash_cmd := shared.Supervision_Crash_Command {
				reason = .INTERNAL_ERROR,
			}
			err := actod.send_message(probe.pid, crash_cmd)
			expect(t, err == .OK, "Should send crash to remote child")

			probe.previous = probe.pid
			if !expectf(t, poll_until(named_child_found, &probe, 5 * time.Second), "round %d: the restarted %s is not found by its first name", round, name) do return
		}
	}
	verify_child_count(t, supervisor_pid, 3)
}

test_remote_child_of_the_node_restarts :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	supervision_node: Node_Role_Process
	start_ok := start_supervision_server(
		&supervision_node,
		test_port(1),
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer stop_node_role(&supervision_node)
	expect(
		t,
		wait_for_node_role_ready(&supervision_node),
		"Supervision server never reported READY",
	)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_port(1),
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

	node_pid := actod.get_local_node_pid()
	remote_pid, spawn_ok := actod.spawn_remote(
		"supervision_worker",
		"node-remote-child",
		"SupervisionNode",
		node_pid,
	)
	expect(t, spawn_ok, "spawn_remote with the node as parent should succeed")
	if !spawn_ok do return
	expect(t, !actod.is_local_pid(remote_pid), "Child should be remote")

	expect(
		t,
		wait_for_child_count(node_pid, 1, 2000),
		"A remote child spawned under the node must be supervised by the root supervisor",
	)

	crash_cmd := shared.Supervision_Crash_Command {
		reason = .INTERNAL_ERROR,
	}
	err := actod.send_message(remote_pid, crash_cmd)
	expect(t, err == .OK, "Should send crash to remote child")

	new_pid, changed := wait_for_child_pid_change(
		node_pid,
		remote_pid,
		0,
		5000,
	)
	expect(
		t,
		changed,
		"A remote child of the node should be restarted with a new PID",
	)
	if !changed do return
	expect(
		t,
		!actod.is_local_pid(new_pid),
		"Restarted child should still be remote",
	)
	verify_child_count(t, node_pid, 1)

	expect(
		t,
		actod.remove_child(node_pid, new_pid),
		"Should remove the restarted child",
	)
	expect(
		t,
		wait_for_child_count(node_pid, 0, 2000),
		"The root supervisor should drop the removed child",
	)

	adopted_pid, adopted_ok := actod.spawn_remote(
		"supervision_worker",
		"node-adopted-remote-child",
		"SupervisionNode",
	)
	expect(t, adopted_ok, "spawn_remote without a parent should succeed")
	if !adopted_ok do return
	raw_add_child := actod.Add_Child {
		existing_pid         = adopted_pid,
		spawn_func_name_hash = actod.get_spawn_func_hash("supervision_worker"),
	}
	expect(
		t,
		actod.send_message(node_pid, raw_add_child) == .OK,
		"Should deliver a raw Add_Child to the node",
	)
	expect(
		t,
		wait_for_child_count(node_pid, 1, 2000),
		"A raw Add_Child of a remote pid sent to the node must reach the root supervisor",
	)
	children := actod.get_children(node_pid)
	defer delete(children)
	expect(
		t,
		len(children) == 1 && children[0] == adopted_pid,
		"The root supervisor should hold the remote pid the node was asked to adopt",
	)
}

test_remote_spawn_invalid_func_name :: proc(t: ^testing.T) {
	_ = actod.register_spawn_func(
		"supervision_worker",
		local_supervision_worker_stub,
	)

	supervision_node: Node_Role_Process
	start_ok := start_supervision_server(
		&supervision_node,
		test_port(1),
		test_base_port,
	)
	expect(t, start_ok, "Failed to start supervision server")
	defer stop_node_role(&supervision_node)
	expect(
		t,
		wait_for_node_role_ready(&supervision_node),
		"Supervision server never reported READY",
	)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_port(1),
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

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
		port    = test_port(1),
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
	node_b_port := test_port(1)
	node_b: Node_Role_Process
	node_b_ok := start_node_role(
		&node_b,
		[]string {
			"ACTOD_TEST_NODE=mesh_middle",
			"NODE_NAME=MeshNodeB",
			fmt.tprintf("NODE_PORT=%d", node_b_port),
			"AUTH_PASSWORD=test_dist_password",
			"TARGET_NODE=TestNode1",
			fmt.tprintf("TARGET_PORT=%d", test_base_port),
		},
	)
	if !node_b_ok {
		expect(t, false, "Failed to start MeshNodeB")
		return
	}
	defer stop_node_role(&node_b)

	node_c_port := test_port(2)
	node_c: Node_Role_Process
	node_c_ok := start_node_role(
		&node_c,
		[]string {
			"ACTOD_TEST_NODE=mesh_leaf",
			"NODE_NAME=MeshNodeC",
			fmt.tprintf("NODE_PORT=%d", node_c_port),
			"AUTH_PASSWORD=test_dist_password",
			"TARGET_NODE=MeshNodeB",
			fmt.tprintf("TARGET_PORT=%d", node_b_port),
		},
	)
	if !node_c_ok {
		expect(t, false, "Failed to start MeshNodeC")
		return
	}
	defer stop_node_role(&node_c)

	expect(
		t,
		wait_for_node_role_ready(&node_b),
		"MeshNodeB never reported READY",
	)
	expect(
		t,
		wait_for_node_role_ready(&node_c),
		"MeshNodeC never reported READY",
	)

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

	stop_node_role(&node_c)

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
		command = []string{running_test_binary()},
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
		command = []string{running_test_binary()},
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
		command = []string{running_test_binary()},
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
		command = []string{running_test_binary()},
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
		command = []string{running_test_binary()},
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
			child_name: string,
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

	supervision_node: Node_Role_Process
	if !start_supervision_server(
		&supervision_node,
		test_port(1),
		test_base_port,
	) {
		expect(t, false, "Failed to start the supervision server")
		return
	}
	defer stop_node_role(&supervision_node)
	expect(
		t,
		wait_for_node_role_ready(&supervision_node),
		"Supervision server never reported READY",
	)

	remote_addr := net.Endpoint {
		address = net.IP4_Loopback,
		port    = test_port(1),
	}
	_, reg_ok := actod.register_node(
		"SupervisionNode",
		remote_addr,
		.TCP_Custom_Protocol,
	)
	expect(t, reg_ok, "Failed to register remote node")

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

	subscribed := Subscriber_Count_Probe {
		actor_type = publisher_type,
		expected   = 1,
	}
	expect(
		t,
		poll_until(subscriber_count_reached, &subscribed, 2 * time.Second),
		"The local subscriber should be registered before the publisher connects",
	)

	remote_desc := os.Process_Desc {
		command = []string{running_test_binary()},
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
