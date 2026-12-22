package integration

import "../../hot_reload_dev"
import "../actod"
import "../pkgs/hot_reload"
import hot_reload_shared "../pkgs/hot_reload/mocks/shared"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

HR_Counter_State :: struct {
	count: i32,
}

HR_TEST_SRC_DIR :: "src/pkgs/hot_reload/mocks"

@(private)
hr_build_counter: u64

hr_build_test_module :: proc(
	name: string,
) -> (
	so_path: string,
	tmp_dir: string,
	ok: bool,
) {
	uid := sync.atomic_add(&hr_build_counter, 1)
	sys_tmp, _ := os.temp_directory(context.temp_allocator)
	tmp, _ := filepath.join(
		{
			sys_tmp,
			fmt.tprintf("actod_hr_integration_%d_%d", os.get_pid(), uid),
		},
		context.temp_allocator,
	)
	os.make_directory(tmp)

	src, _ := filepath.join({HR_TEST_SRC_DIR, name}, context.temp_allocator)
	out, _ := filepath.join(
		{tmp, fmt.tprintf("%s%s", name, hot_reload.SHARED_LIB_EXT)},
		context.temp_allocator,
	)

	result := hot_reload.compile_module(src, out)
	if !result.ok {
		fmt.eprintf("compile_module(%s) failed: %s\n", src, result.error_msg)
		return "", tmp, false
	}
	return out, tmp, true
}

hr_handle_message_v1 :: proc(
	data: ^HR_Counter_State,
	from: actod.PID,
	content: any,
) {
	data.count += 1
}

hr_init :: proc(data: ^HR_Counter_State) {
	data.count = 0
}

HR_V1_Behaviour :: actod.Actor_Behaviour(HR_Counter_State) {
	handle_message = hr_handle_message_v1,
	init           = hr_init,
}

hr_read_count :: proc(pid: actod.PID) -> (i32, bool) {
	actor_ptr, active := actod.get(&actod.NODE.actor_registry, pid)
	if !active || actor_ptr == nil {
		return 0, false
	}

	data_ptr := cast(^rawptr)(uintptr(actor_ptr) +
		offset_of(actod.Actor, data))
	if data_ptr^ == nil {
		return 0, false
	}
	state := cast(^HR_Counter_State)data_ptr^
	return state.count, true
}

HR_Count_Probe :: struct {
	pid:      actod.PID,
	expected: i32,
}

hr_count_reached :: proc(state: rawptr) -> bool {
	probe := cast(^HR_Count_Probe)state
	count, ok := hr_read_count(probe.pid)
	return ok && count >= probe.expected
}

hr_wait_for_count :: proc(
	pid: actod.PID,
	expected: i32,
	max_ms: int = 500,
) -> bool {
	probe := HR_Count_Probe {
		pid      = pid,
		expected = expected,
	}
	return poll_until(
		hr_count_reached,
		&probe,
		time.Duration(max_ms) * time.Millisecond,
	)
}

test_hot_reload_basic :: proc(t: ^testing.T) {
	pid, spawned := actod.spawn(
		"hr-counter",
		HR_Counter_State{},
		HR_V1_Behaviour,
	)
	expect(t, spawned, "Failed to spawn counter actor")
	if !spawned do return

	mod: ^hot_reload.Hot_Module
	defer {
		_ = actod.terminate_actor(pid)
		actod.wait_for_pids([]actod.PID{pid})
		if mod != nil {
			delete_key(&hot_reload_dev.hot_module_table, 1)
			hot_reload.unload_module(mod)
		}
	}

	time.sleep(10 * time.Millisecond)

	for _ in 0 ..< 3 {
		err := actod.send_message(pid, "tick")
		expect(t, err == .OK, "Failed to send message")
	}

	expect(t, hr_wait_for_count(pid, 3), "v1 should have incremented to 3")

	v2_path, tmp, built := hr_build_test_module("counter_v2")
	defer os.remove_all(tmp)
	expect(t, built, "Failed to build counter_v2.so")
	if !built do return

	specs := []hot_reload.Symbol_Spec {
		{name = "handle_message", required = true},
	}
	load_err: hot_reload.Load_Error
	mod, load_err = hot_reload.load_module(
		v2_path,
		specs,
		size_of(HR_Counter_State),
		"Counter_State",
		generation = 1,
	)
	expect_value(t, load_err.kind, hot_reload.Load_Error_Kind.None)
	if mod == nil do return
	hot_reload_dev.hot_module_table[1] = mod

	reload_err := hot_reload_dev.send_reload_behaviour(pid, 1)
	expect(t, reload_err == .OK, "Failed to send reload")

	time.sleep(20 * time.Millisecond)

	for _ in 0 ..< 2 {
		err := actod.send_message(pid, "tick")
		expect(t, err == .OK, "Failed to send message after reload")
	}

	expect(t, hr_wait_for_count(pid, 23), "v2 should have incremented to 23")

	count, ok := hr_read_count(pid)
	expect(t, ok, "should be able to read count")
	expect_value(t, count, i32(23))
}

test_rollback :: proc(t: ^testing.T) {
	pid, spawned := actod.spawn(
		"hr-rollback-test",
		HR_Counter_State{},
		HR_V1_Behaviour,
	)
	expect(t, spawned, "Failed to spawn")
	if !spawned do return

	v2_mod: ^hot_reload.Hot_Module
	v1_mod: ^hot_reload.Hot_Module
	defer {
		_ = actod.terminate_actor(pid)
		actod.wait_for_pids([]actod.PID{pid})
		if v2_mod != nil {
			delete_key(&hot_reload_dev.hot_module_table, 5)
			hot_reload.unload_module(v2_mod)
		}
		if v1_mod != nil {
			delete_key(&hot_reload_dev.hot_module_table, 4)
			hot_reload.unload_module(v1_mod)
		}
	}

	time.sleep(10 * time.Millisecond)

	v1_path, tmp1, v1_built := hr_build_test_module("counter_v1")
	defer os.remove_all(tmp1)
	if !v1_built {
		expect(t, false, "Failed to build counter_v1.so")
		return
	}

	v2_path, tmp2, v2_built := hr_build_test_module("counter_v2")
	defer os.remove_all(tmp2)
	if !v2_built {
		expect(t, false, "Failed to build counter_v2.so")
		return
	}

	specs := []hot_reload.Symbol_Spec {
		{name = "handle_message", required = true},
	}

	v1_err: hot_reload.Load_Error
	v1_mod, v1_err = hot_reload.load_module(
		v1_path,
		specs,
		size_of(HR_Counter_State),
		"Counter_State",
		generation = 4,
	)
	expect_value(t, v1_err.kind, hot_reload.Load_Error_Kind.None)
	if v1_mod == nil do return

	v2_err: hot_reload.Load_Error
	v2_mod, v2_err = hot_reload.load_module(
		v2_path,
		specs,
		size_of(HR_Counter_State),
		"Counter_State",
		generation = 5,
	)
	expect_value(t, v2_err.kind, hot_reload.Load_Error_Kind.None)
	if v2_mod == nil do return

	hot_reload_dev.hot_module_table[4] = v1_mod
	hot_reload_dev.hot_module_table[5] = v2_mod

	for _ in 0 ..< 2 {
		_ = actod.send_message(pid, "tick")
	}
	expect(t, hr_wait_for_count(pid, 2), "should reach 2")

	hot_reload_dev.send_reload_behaviour(pid, 5)
	time.sleep(20 * time.Millisecond)

	_ = actod.send_message(pid, "tick")
	expect(t, hr_wait_for_count(pid, 12), "v2 should reach 12")

	hot_reload_dev.send_reload_behaviour(pid, 4)
	time.sleep(20 * time.Millisecond)

	_ = actod.send_message(pid, "tick")
	expect(
		t,
		hr_wait_for_count(pid, 13),
		"after rollback should increment by 1 to 13",
	)

	count, ok := hr_read_count(pid)
	expect(t, ok, "should read count")
	expect_value(t, count, i32(13))
}


test_file_watcher_detection :: proc(t: ^testing.T) {
	uid := sync.atomic_add(&hr_build_counter, 1)
	sys_tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := filepath.join(
		{sys_tmp, fmt.tprintf("actod_test_file_watcher_%d", uid)},
		context.temp_allocator,
	)
	os.make_directory(dir)
	defer os.remove_all(dir)

	callback_fired: bool
	callback_name: [64]u8
	callback_name_len: int

	Cb_Data :: struct {
		fired:    ^bool,
		name:     ^[64]u8,
		name_len: ^int,
	}

	cb :: proc(event: hot_reload.Watch_Event, user_data: rawptr) {
		data := cast(^Cb_Data)user_data
		sync.atomic_store_explicit(data.fired, true, .Release)
		name_len := min(len(event.actor_name), 64)
		for i in 0 ..< name_len {
			data.name[i] = event.actor_name[i]
		}
		data.name_len^ = name_len
	}

	cb_data := Cb_Data {
		fired    = &callback_fired,
		name     = &callback_name,
		name_len = &callback_name_len,
	}

	w, ok := hot_reload.make_watcher(cb, &cb_data)
	expect(t, ok, "should create watcher")
	if !ok do return
	defer hot_reload.destroy_watcher(w)
	w.debounce_ms = 10

	expect(t, hot_reload.add_watch(w, dir, "test_actor"), "should add watch")
	hot_reload.start_watcher(w)

	detected := false
	for attempt in 0 ..< 100 {
		test_file, _ := filepath.join(
			{dir, fmt.tprintf("test_%d.odin", attempt)},
			context.temp_allocator,
		)
		_ = os.write_entire_file(
			test_file,
			transmute([]u8)string("package test\n"),
		)

		for _ in 0 ..< 5 {
			if sync.atomic_load_explicit(&callback_fired, .Acquire) {
				detected = true
				break
			}
			time.sleep(20 * time.Millisecond)
		}
		if detected do break
	}

	expect(t, detected, "callback should fire on .odin file change")
	if detected {
		name := string(callback_name[:callback_name_len])
		expect_value(t, name, "test_actor")
	}
}

HR_DRAIN_QUESTION :: "drain"

@(private = "file")
hr_loaded_handle_message: proc(data: rawptr, from: actod.PID, content: any)

@(private = "file")
hr_drain_answered: sync.Sema

@(private = "file")
hr_v2_handled: i32

@(private = "file")
hr_answer_drain :: proc(data: rawptr, from: actod.PID, content: any) {
	if word, is_word := content.(string);
	   is_word && word == HR_DRAIN_QUESTION {
		sync.sema_post(&hr_drain_answered)
		return
	}
	hr_v2_handled += 1
	hr_loaded_handle_message(data, from, content)
}

test_hot_reload_under_load :: proc(t: ^testing.T) {
	pid, spawned := actod.spawn(
		"hr-load-test",
		HR_Counter_State{},
		HR_V1_Behaviour,
	)
	expect(t, spawned, "Failed to spawn counter actor")
	if !spawned do return

	mod: ^hot_reload.Hot_Module
	defer {
		_ = actod.terminate_actor(pid)
		actod.wait_for_pids([]actod.PID{pid})
		if mod != nil {
			delete_key(&hot_reload_dev.hot_module_table, 100)
			hot_reload.unload_module(mod)
		}
	}

	time.sleep(10 * time.Millisecond)

	done: bool
	msg_count: i32

	sender_thread :: proc(data: rawptr) {
		ctx := cast(^struct {
			pid:   actod.PID,
			done:  ^bool,
			count: ^i32,
		})data
		for !sync.atomic_load_explicit(ctx.done, .Acquire) {
			err := actod.send_message(ctx.pid, "tick")
			if err == .OK {
				sync.atomic_add(ctx.count, 1)
			}
			time.sleep(1 * time.Millisecond)
		}
	}

	Sender_Ctx :: struct {
		pid:   actod.PID,
		done:  ^bool,
		count: ^i32,
	}
	sender_ctx := Sender_Ctx {
		pid   = pid,
		done  = &done,
		count = &msg_count,
	}

	sender := thread.create_and_start_with_data(&sender_ctx, sender_thread)

	time.sleep(20 * time.Millisecond)

	v2_path, tmp, built := hr_build_test_module("counter_v2")
	defer os.remove_all(tmp)
	if !built {
		sync.atomic_store_explicit(&done, true, .Release)
		thread.join(sender)
		thread.destroy(sender)
		expect(t, false, "Failed to build counter_v2.so")
		return
	}

	specs := []hot_reload.Symbol_Spec {
		{name = "handle_message", required = true},
	}
	load_err: hot_reload.Load_Error
	mod, load_err = hot_reload.load_module(
		v2_path,
		specs,
		size_of(HR_Counter_State),
		"Counter_State",
		generation = 100,
	)
	if load_err.kind != .None {
		sync.atomic_store_explicit(&done, true, .Release)
		thread.join(sender)
		thread.destroy(sender)
		expect(t, false, "Failed to load module")
		return
	}
	for &symbol in mod.symbols {
		if symbol.name != "handle_message" do continue
		hr_loaded_handle_message = auto_cast symbol.ptr
		symbol.ptr = rawptr(hr_answer_drain)
	}
	hot_reload_dev.hot_module_table[100] = mod

	hot_reload_dev.send_reload_behaviour(pid, 100)
	time.sleep(50 * time.Millisecond)

	sync.atomic_store_explicit(&done, true, .Release)
	thread.join(sender)
	thread.destroy(sender)

	asked := actod.send_message(pid, HR_DRAIN_QUESTION)
	if !expect(t, asked == .OK, "Failed to send the drain question") do return
	answered := sync.sema_wait_with_timeout(
		&hr_drain_answered,
		scaled_timeout(5 * time.Second),
	)
	if !expect(
		t,
		answered,
		"Timed out waiting for the actor to answer the drain question",
	) {
		return
	}

	count_before, ok := hr_read_count(pid)
	expect(t, ok, "should read count")
	expect(t, count_before > 0, "should have processed messages")
	expect_value(t, count_before - 9 * hr_v2_handled, msg_count)

	_ = actod.send_message(pid, "tick")
	expect(
		t,
		hr_wait_for_count(pid, count_before + 10),
		"post-reload tick should add 10",
	)

	count_after, ok2 := hr_read_count(pid)
	expect(t, ok2, "should read count after")
	expect_value(t, count_after, count_before + 10)
}

@(init)
register_hot_reload_messages :: proc "contextless" () {
	actod.register_message_type(hot_reload_shared.Bump)
}

test_hot_reload_delivers_package_qualified_type :: proc(t: ^testing.T) {
	info, registered := actod.get_type_info_ptr(hot_reload_shared.Bump)
	expect(t, registered, "hot_reload_shared.Bump is registered")
	if !registered do return
	expect_value(t, info.name, "hot_reload_shared.Bump")

	pid, spawned := actod.spawn(
		"hr-named",
		HR_Counter_State{},
		HR_V1_Behaviour,
	)
	expect(t, spawned, "Failed to spawn counter actor")
	if !spawned do return

	mod: ^hot_reload.Hot_Module
	defer {
		_ = actod.terminate_actor(pid)
		actod.wait_for_pids([]actod.PID{pid})
		if mod != nil {
			delete_key(&hot_reload_dev.hot_module_table, 200)
			hot_reload.unload_module(mod)
		}
	}

	so_path, tmp, built := hr_build_test_module("counter_named")
	defer os.remove_all(tmp)
	expect(t, built, "Failed to build counter_named.so")
	if !built do return

	specs := []hot_reload.Symbol_Spec {
		{name = "handle_message", required = true},
	}
	load_err: hot_reload.Load_Error
	mod, load_err = hot_reload.load_module(
		so_path,
		specs,
		size_of(HR_Counter_State),
		"Counter_State",
		generation = 200,
	)
	expect_value(t, load_err.kind, hot_reload.Load_Error_Kind.None)
	if mod == nil do return
	hot_reload_dev.hot_module_table[200] = mod

	reload_err := hot_reload_dev.send_reload_behaviour(pid, 200)
	expect(t, reload_err == .OK, "Failed to send reload")

	time.sleep(20 * time.Millisecond)

	for _ in 0 ..< 3 {
		err := actod.send_message(
			pid,
			hot_reload_shared.Bump {
				amount = 7,
				label = hot_reload_shared.BUMP_LABEL,
			},
		)
		expect(t, err == .OK, "Failed to send Bump after reload")
	}

	expect(
		t,
		hr_wait_for_count(pid, 21),
		"the reloaded handler should match hot_reload_shared.Bump three times",
	)
	count, ok := hr_read_count(pid)
	expect(t, ok, "should read count")
	expect_value(t, count, i32(21))
}
