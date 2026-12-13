package actod

import "../../test_harness/ti"
_ :: ti
import "../pkgs/coro"
import "base:intrinsics"
import "base:runtime"
import "core:log"
import "core:mem"
_ :: mem
import "../pkgs/threads_act"
import "core:strings"
import "core:sync"
import "core:thread"

@(private)
spawn_fail :: proc(actor: ^Actor, pid: PID) {
	if pid != 0 {
		remove(&NODE.actor_registry, pid)
		reclaim_retire(actor)
		reclaim_scan()
		return
	}
	actor_arena_release(&actor.arena, &actor.arena_slot)
	free(actor, actor_system_allocator)
}

spawn :: proc {
	spawn_default,
	spawn_sized,
}

@(require_results)
spawn_default :: proc(
	name: string,
	data: $T,
	behaviour: Actor_Behaviour(T),
	opts := NODE.config.actor_config,
	parent_pid: PID = 0,
	loc := #caller_location,
) -> (
	PID,
	bool,
) {
	return spawn_impl(
		name,
		data,
		behaviour,
		DEFAULT_MAIL_BOX_SIZE,
		opts,
		parent_pid,
		loc,
	)
}

@(require_results)
spawn_sized :: proc(
	name: string,
	data: $T,
	behaviour: Actor_Behaviour(T),
	$MAILBOX_SIZE: int,
	opts := NODE.config.actor_config,
	parent_pid: PID = 0,
	loc := #caller_location,
) -> (
	PID,
	bool,
) where MAILBOX_SIZE >
	0,
	(MAILBOX_SIZE & (MAILBOX_SIZE - 1)) ==
	0 {
	return spawn_impl(
		name,
		data,
		behaviour,
		MAILBOX_SIZE,
		opts,
		parent_pid,
		loc,
	)
}

Erased_State :: struct {
	ptr:       rawptr,
	size:      int,
	align:     int,
	type_info: ^runtime.Type_Info,
}

@(private)
spawn_alloc_actor :: proc(
	name: string,
	state: Erased_State,
	behaviour: Erased_Behaviour,
	mailbox_size: int,
	opts: Actor_Config,
	parent_pid: PID,
	loc := #caller_location,
) -> (
	actor: ^Actor,
	pid: PID,
	ok: bool,
) {
	actor = new(Actor, actor_system_allocator)

	if actor.state != .ZERO {
		panic_at(
			loc,
			"spawn('%s'): allocator returned non-zeroed memory for Actor",
			name,
		)
	}

	arena_fresh, arena_ok := actor_arena_acquire(
		&actor.arena,
		&actor.arena_slot,
		state.size,
		mailbox_size,
		opts,
	)
	if !arena_ok {
		panic_at(loc, "spawn('%s'): failed to reserve actor arena", name)
	}
	actor.allocator = actor_arena_allocator(&actor.arena)
	context.allocator = actor.allocator

	actor.name = strings.clone(name, context.allocator)
	actor.published_name = new_clone(actor.name, context.allocator)
	actor.spawn_loc = loc

	data_ptr, data_err := mem.alloc(
		max(state.size, 1),
		state.align,
		actor.allocator,
	)
	if data_err != nil {
		log.errorf(
			"spawn('%s') failed: could not allocate %d B of actor data for %v: %v",
			name,
			state.size,
			state.type_info.id,
			data_err,
			location = loc,
		)
		return actor, 0, false
	}
	if state.size > 0 do intrinsics.mem_copy_non_overlapping(data_ptr, state.ptr, state.size)
	actor.data = data_ptr

	actor.behaviour = behaviour
	actor.handle_message = behaviour.handle_message

	actor.opts = opts
	if opts.children != nil {
		actor.opts.children = make(
			[dynamic]SPAWN,
			0,
			len(opts.children),
			actor.allocator,
		)
		for child in opts.children {
			append(&actor.opts.children, child)
		}
	}
	if actor.opts.page_size <= 0 {
		panic_at(
			loc,
			"spawn('%s'): opts.page_size is %d. Build the config with make_actor_config() rather than a raw Actor_Config{{}}%s",
			name,
			actor.opts.page_size,
			config_origin(actor.opts.loc),
		)
	}

	actor.actor_ctx = new(Actor_Context, actor.allocator)
	actor.msg_ctx = new(Message_Processing_Context, actor.allocator)
	if !opts.use_dedicated_os_thread || NODE.config.sim_mode {
		handle := new(Pooled_Actor_Handle, actor.allocator)
		sync.atomic_store(&handle.in_ready_queue, true)
		actor.pool_handle = handle
	}

	if parent_pid > 0 {
		if is_local_pid(parent_pid) {
			_, parent_alive := get(&NODE.actor_registry, parent_pid)

			if !parent_alive {
				panic_at(
					loc,
					"spawn('%s'): parent_pid %v is not a live actor (never spawned, or already terminated)",
					name,
					parent_pid,
				)
			}
		}

		actor.parent = parent_pid
	}

	assert(
		mailbox_size > 0 && (mailbox_size & (mailbox_size - 1)) == 0,
		"mailbox size must be a power of two",
		loc,
	)
	mailbox_raw, mailbox_alloc_err := mem.alloc_bytes_non_zeroed(
		mailbox_size * size_of(Entry(Message)),
		align_of(Entry(Message)),
		actor.allocator,
	)
	if mailbox_alloc_err != nil {
		log.errorf(
			"spawn('%s') failed: could not allocate a %d-slot mailbox (%d B) from the actor arena: %v",
			name,
			mailbox_size,
			mailbox_size * size_of(Entry(Message)),
			mailbox_alloc_err,
			location = loc,
		)
		return actor, 0, false
	}
	mailbox_entries := mem.slice_data_cast([]Entry(Message), mailbox_raw)
	system_raw, system_alloc_err := mem.alloc_bytes_non_zeroed(
		SYSTEM_MAILBOX_SIZE * size_of(Entry(Message)),
		align_of(Entry(Message)),
		actor.allocator,
	)
	if system_alloc_err != nil {
		log.errorf(
			"spawn('%s') failed: could not allocate the system mailbox from the actor arena: %v",
			name,
			system_alloc_err,
			location = loc,
		)
		return actor, 0, false
	}
	mpsc_init_external(
		&actor.system_mailbox,
		mem.slice_data_cast([]Entry(Message), system_raw),
		entries_zeroed = arena_fresh,
	)
	mpsc_init_external(
		&actor.mailbox,
		mailbox_entries,
		entries_zeroed = arena_fresh,
	)
	pool_init(
		&actor.pool,
		actor.allocator,
		actor.opts.page_size,
		pool_max_pages(mailbox_size),
	)

	pid, ok = add(
		&NODE.actor_registry,
		rawptr(actor),
		name,
		behaviour.actor_type,
		loc,
	)
	if !ok {
		log.errorf(
			"spawn('%s') failed: actor registry is full (%d live actors). Raise actor_registry_size in make_node_config()",
			name,
			NODE.actor_registry.num_items,
			location = loc,
		)
		return actor, 0, false
	}

	actor.pid = pid
	actor.state = .INIT
	actor.termination_reason = .NORMAL
	actor.children = make([dynamic]Supervised_Child, actor.allocator)

	return actor, pid, true
}

@(private)
spawn_impl :: proc(
	name: string,
	data: $T,
	behaviour: Actor_Behaviour(T),
	mailbox_size: int,
	opts := NODE.config.actor_config,
	parent_pid: PID = 0,
	loc := #caller_location,
) -> (
	PID,
	bool,
) {
	when ODIN_TEST {
		if pid, spawned, intercepted := ti.intercept_spawn(name, T); intercepted do return PID(pid), spawned
	}
	data_ptr: rawptr
	when T == any {
		any_data := data
		data_ptr = &any_data
	} else {
		caller_data: any = data
		data_ptr = caller_data.data
	}
	state := Erased_State {
		ptr       = data_ptr,
		size      = size_of(T),
		align     = align_of(T),
		type_info = type_info_of(T),
	}
	return spawn_erased(
		name,
		state,
		erase_behaviour(behaviour),
		mailbox_size,
		opts,
		parent_pid,
		loc,
	)
}

when ODIN_TEST {
	blocking_actor_last_touch_hook: proc(actor: ^Actor, pid: PID)
	spawner_resumed_after_start_hook: proc(
		actor: ^Actor,
		pid: PID,
		name: string,
	)
	dedicated_thread_started_hook: proc(pid: PID, name: string)
	dedicated_thread_starting_hook: proc(
		pid: PID,
		stored_thread: ^thread.Thread,
	)
	dedicated_thread_reap_hook: proc(pid: PID, joins_thread: bool)
	actor_registered_hook: proc(pid: PID, name: string)
}

@(private)
spawn_erased :: proc(
	name: string,
	state: Erased_State,
	behaviour: Erased_Behaviour,
	mailbox_size: int,
	opts: Actor_Config,
	parent_pid: PID,
	loc := #caller_location,
) -> (
	PID,
	bool,
) {
	context.logger = diagnostic_logger(context.logger)

	if !NODE.started {
		panic_at(
			loc,
			"spawn('%s'): node_init() must be called before spawning any actor",
			name,
		)
	}

	if behaviour.handle_message == nil {
		panic_at(
			loc,
			"spawn('%s'): Actor_Behaviour(%v).handle_message must not be nil",
			name,
			state.type_info.id,
		)
	}

	pooled := !opts.use_dedicated_os_thread && !spawning_blocking_child
	if pooled && (behaviour.on_idle != nil || behaviour.on_wake != nil) {
		log.errorf(
			"spawn('%s') failed: on_idle and on_wake are only called on a dedicated OS thread, so a pooled actor cannot have them. Set use_dedicated_os_thread = true in make_actor_config()%s",
			name,
			config_origin(opts.loc),
			location = loc,
		)
		return 0, false
	}

	actor, pid, allocated := spawn_alloc_actor(
		name,
		state,
		behaviour,
		mailbox_size,
		opts,
		parent_pid,
		loc,
	)
	if !allocated {
		spawn_fail(actor, 0)
		return 0, false
	}
	when ODIN_TEST {
		if actor_registered_hook != nil do actor_registered_hook(pid, name)
	}
	if spawning_node_actor {
		spawning_node_actor = false
		NODE.pid = pid
	}
	context.allocator = actor.allocator

	if parent_pid > 0 && is_local_pid(parent_pid) do attach_to_parent(parent_pid, pid)

	broadcast_actor_spawned(pid, name, behaviour.actor_type, parent_pid)

	if spawning_blocking_child {
		if current_actor_context != nil {
			panic_at(
				loc,
				"spawn('%s'): a blocking actor can only be spawned from the main thread, not from inside actor '%s'",
				name,
				current_actor_context.name,
			)
		}
		actor.blocking = true
		actor.opts.use_dedicated_os_thread = true
		actor.pool_handle = nil
		spawning_blocking_child = false
		sync.atomic_store(&NODE.blocking_actor, actor)
		actor_loop(actor)
		when ODIN_TEST {
			if blocking_actor_last_touch_hook != nil do blocking_actor_last_touch_hook(actor, pid)
		}
		sync.atomic_store_explicit(&actor.blocking_finished, true, .Release)
		return pid, true
	}

	needs_first_run_wait := behaviour.init != nil || opts.children != nil
	started: bool = false
	if needs_first_run_wait do actor.started = &started

	pool_this_actor := !opts.use_dedicated_os_thread
	if NODE.config.sim_mode do pool_this_actor = true
	if pool_this_actor && NODE.worker_pool.initialized {
		if !spawn_schedule_pooled(actor, name, pid, loc) {
			spawn_fail(actor, pid)
			return 0, false
		}
	} else {
		actor.pool_handle = nil
		dedicated_thread := threads_act.make_unstarted_thread_with_stack_size(
			actor,
			proc(actor_ptr: rawptr) {
				actor_loop(cast(^Actor)actor_ptr)
			},
			uint(actor.opts.stack_size_dedicated_os_thread),
		)
		if dedicated_thread == nil {
			log.errorf(
				"spawn('%s') failed: could not create a dedicated OS thread with a %d B stack (PID %v)",
				name,
				actor.opts.stack_size_dedicated_os_thread,
				pid,
				location = loc,
			)
			spawn_fail(actor, pid)
			return 0, false
		}
		actor.thread = dedicated_thread
		sync.atomic_store(
			&actor.own_thread,
			threads_act.thread_id_of(dedicated_thread),
		)
		when ODIN_TEST {
			if dedicated_thread_starting_hook != nil do dedicated_thread_starting_hook(pid, actor.thread)
		}
		thread.start(dedicated_thread)
		when ODIN_TEST {
			if dedicated_thread_started_hook != nil do dedicated_thread_started_hook(pid, name)
		}
	}

	if needs_first_run_wait do spawn_wait_started(&started)
	when ODIN_TEST {
		if spawner_resumed_after_start_hook != nil do spawner_resumed_after_start_hook(actor, pid, name)
	}

	if NODE.config.hot_reload_dev do hot_reload_hooks.register_actor(state, pid, name)

	return pid, true
}

@(private)
attach_to_parent :: proc(parent_pid: PID, child_pid: PID) {
	reclaim_pin()
	defer reclaim_unpin()

	parent_ptr := get(&NODE.actor_registry, parent_pid)
	if parent_ptr == nil {
		if !terminate_actor(child_pid, .SHUTDOWN) {
			log.warnf(
				"could not shut down child %s of parent %s",
				actor_origin(child_pid),
				actor_origin(parent_pid),
			)
		}
		return
	}

	parent_actor := cast(^Actor)parent_ptr
	if current_actor_context != nil &&
	   current_actor_context.pid == parent_pid {
		record_direct_child(parent_actor, child_pid)
	} else {
		signal_spawn_to_parent(parent_actor, child_pid)
	}
}

@(private)
spawn_schedule_pooled :: proc(
	actor: ^Actor,
	name: string,
	pid: PID,
	loc := #caller_location,
) -> bool {
	handle := actor.pool_handle
	if handle == nil do handle = new(Pooled_Actor_Handle, actor.allocator)
	handle.actor_ptr = actor
	handle.mailbox = &actor.mailbox
	handle.system_mailbox = &actor.system_mailbox
	handle.main_fn = proc(ptr: rawptr) {
		actor_loop(cast(^Actor)ptr)
	}
	handle.resume_fn = proc(ptr: rawptr) {
		actor_resume(cast(^Actor)ptr)
	}

	coro_stack := uint(actor.opts.coro_stack_size)
	if coro_stack < coro.MIN_STACK_SIZE do coro_stack = coro.MIN_STACK_SIZE
	handle.coro_stack = coro_stack
	desc := coro.desc_init(coro_entry, coro_stack)
	desc.user_data = handle
	co, co_res := coro_acquire(&desc, &handle.coro_slot, coro_stack)
	if co_res != .Success {
		log.errorf(
			"spawn('%s') failed: could not create coroutine with a %d B stack: %v",
			name,
			coro_stack,
			co_res,
			location = loc,
		)
		return false
	}
	handle.co = co
	actor.pool_handle = handle

	idx := -1
	if actor.opts.home_worker >= 0 {
		if actor.opts.home_worker >= NODE.worker_pool.worker_count {
			panic_at(
				loc,
				"spawn('%s'): home_worker=%d but this node has only %d workers (valid indices 0-%d)%s",
				name,
				actor.opts.home_worker,
				NODE.worker_pool.worker_count,
				NODE.worker_pool.worker_count - 1,
				config_origin(actor.opts.loc),
			)
		}
		idx = actor.opts.home_worker
	} else if affinity_pid, affinity_ok := resolve_actor_ref(
		actor.opts.affinity,
	); affinity_ok {
		affinity_actor := get(&NODE.actor_registry, affinity_pid)
		if affinity_actor != nil {
			affinity_handle := (cast(^Actor)affinity_actor).pool_handle
			if affinity_handle != nil && affinity_handle.home_worker != nil {
				for i in 0 ..< NODE.worker_pool.worker_count {
					if &NODE.worker_pool.workers[i] ==
					   affinity_handle.home_worker {
						idx = i
						break
					}
				}
			}
		}
	}
	if idx < 0 {
		idx =
			sync.atomic_add(&NODE.worker_pool.next_worker, 1) %
			NODE.worker_pool.worker_count
		if current_worker != nil &&
		   &NODE.worker_pool.workers[idx] == current_worker &&
		   NODE.worker_pool.worker_count > 1 {
			idx =
				sync.atomic_add(&NODE.worker_pool.next_worker, 1) %
				NODE.worker_pool.worker_count
		}
	}
	home_worker := &NODE.worker_pool.workers[idx]
	handle.home_worker = home_worker
	set_entry_home_worker(&NODE.actor_registry, pid, idx)
	sync.atomic_store(&handle.in_ready_queue, true)
	ready_push(home_worker, handle)
	sync.atomic_sema_post(&home_worker.wake_sema)

	return true
}

@(private)
spawn_wait_started :: proc(started: ^bool) {
	co := coro.running()
	if co != nil {
		for !sync.atomic_load_explicit(started, .Acquire) {
			handle := cast(^Pooled_Actor_Handle)coro.get_user_data(co)
			handle.wants_reschedule = true
			coro.yield(co)
		}
	} else {
		for !sync.atomic_load_explicit(started, .Acquire) {
			if NODE.config.sim_mode {
				sim_pump()
			} else {
				intrinsics.cpu_relax()
			}
		}
	}
}

spawn_child :: proc {
	spawn_child_default,
	spawn_child_sized,
}

@(require_results)
spawn_child_default :: proc(
	name: string,
	data: $T,
	behaviour: Actor_Behaviour(T),
	opts := NODE.config.actor_config,
	loc := #caller_location,
) -> (
	PID,
	bool,
) {
	when ODIN_TEST {
		if pid, spawned, intercepted := ti.intercept_spawn_child(name, T); intercepted do return PID(pid), spawned
	}

	if current_actor_context == nil {
		panic_at(
			loc,
			"spawn_child('%s'): must be called from inside an actor. Use spawn() with an explicit parent_pid outside one",
			name,
		)
	}
	self_pid := get_self_pid()
	return spawn_impl(
		name,
		data,
		behaviour,
		DEFAULT_MAIL_BOX_SIZE,
		opts,
		self_pid,
		loc,
	)
}

@(require_results)
spawn_child_sized :: proc(
	name: string,
	data: $T,
	behaviour: Actor_Behaviour(T),
	$MAILBOX_SIZE: int,
	opts := NODE.config.actor_config,
	loc := #caller_location,
) -> (
	PID,
	bool,
) where MAILBOX_SIZE >
	0,
	(MAILBOX_SIZE & (MAILBOX_SIZE - 1)) ==
	0 {
	when ODIN_TEST {
		if pid, spawned, intercepted := ti.intercept_spawn_child(name, T); intercepted do return PID(pid), spawned
	}

	if current_actor_context == nil {
		panic_at(
			loc,
			"spawn_child('%s'): must be called from inside an actor. Use spawn() with an explicit parent_pid outside one",
			name,
		)
	}
	self_pid := get_self_pid()
	return spawn_impl(name, data, behaviour, MAILBOX_SIZE, opts, self_pid, loc)
}
