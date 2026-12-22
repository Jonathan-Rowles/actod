package actod

import "../pkgs/coro"
import "base:intrinsics"
import "base:runtime"
import "core:log"
import "core:mem"
import "core:sync"

Msg_Class :: enum u8 {
	User,
	System,
}

@(private)
make_message_impl :: proc(
	msg: ^Message,
	pool: ^Pool,
	data: rawptr,
	size: int,
	tid: typeid,
	info: ^Message_Type_Info,
	token: u64 = 0,
) -> (
	Alloc_Error,
	int,
) {
	if info.flags == {} {
		if size <= INLINE_MESSAGE_SIZE && token == 0 {
			msg.inline_type = tid
			msg.content = nil
			intrinsics.mem_copy_non_overlapping(
				&msg.inline_data[0],
				data,
				size,
			)
			return .OK, 0
		}

		aligned_size := mem.align_forward_int(
			TYPE_HEADER_SIZE + size,
			CACHE_LINE_SIZE,
		)

		buffer, alloc_err := message_alloc(pool, aligned_size)
		if alloc_err != .OK do return alloc_err, aligned_size

		header := cast(^Type_Header)buffer
		header.type_id = tid
		header.size = i32(aligned_size)

		data_ptr := rawptr(uintptr(buffer) + TYPE_HEADER_SIZE)
		intrinsics.mem_copy_non_overlapping(data_ptr, data, size)

		msg.content = buffer
		msg.inline_type = nil
		msg.ask_token = token
		return .OK, 0
	}

	variable_size := calculate_variable_data_size(data, info)
	total_message_size := size + variable_size

	if total_message_size <= INLINE_MESSAGE_SIZE && token == 0 {
		msg.inline_type = tid
		msg.content = INLINE_NEEDS_FIXUP
		intrinsics.mem_copy_non_overlapping(&msg.inline_data[0], data, size)
		copy_variable_data(
			&msg.inline_data[0],
			&msg.inline_data[0],
			data,
			info,
			size,
		)
		return .OK, 0
	}

	aligned_size := mem.align_forward_int(
		TYPE_HEADER_SIZE + size + variable_size,
		CACHE_LINE_SIZE,
	)

	buffer, alloc_err := message_alloc(pool, aligned_size)
	if alloc_err != .OK do return alloc_err, aligned_size

	header := cast(^Type_Header)buffer
	header.type_id = tid
	header.size = i32(aligned_size)

	data_ptr := rawptr(uintptr(buffer) + TYPE_HEADER_SIZE)
	intrinsics.mem_copy_non_overlapping(data_ptr, data, size)
	copy_variable_data(buffer, data_ptr, data, info, TYPE_HEADER_SIZE + size)

	msg.content = buffer
	msg.inline_type = nil
	msg.ask_token = token
	return .OK, 0
}

@(private)
release_undelivered :: #force_inline proc(
	target: ^Actor,
	msg: ^Message,
	msg_ready: bool,
) {
	if msg_ready && message_owns_page(msg.content) {
		free_message(&target.pool, msg.content)
	}
}

@(private)
send_user_backpressure :: #force_no_inline proc(
	to: PID,
	msg: ^Message,
	msg_ready: bool,
	data: rawptr,
	size: int,
	tid: typeid,
	info: ^Message_Type_Info,
	token: u64 = 0,
	loc := #caller_location,
) -> Send_Error {
	released_depth := 0
	parked_pooled_pin := false
	if coro.running() == nil {
		released_depth = reclaim_unpin_all_levels()
	} else if tls_reclaim_depth > 1 {
		parked_pooled_pin = true
		reclaim_unpin()
	}

	result := send_user_backpressure_loop(
		to,
		msg,
		msg_ready,
		data,
		size,
		tid,
		info,
		token,
		loc,
	)

	reclaim_repin_levels(released_depth)
	if parked_pooled_pin do reclaim_pin()
	return result
}

@(private)
send_user_backpressure_loop :: proc(
	to: PID,
	msg: ^Message,
	initial_msg_ready: bool,
	data: rawptr,
	size: int,
	tid: typeid,
	info: ^Message_Type_Info,
	token: u64 = 0,
	loc := #caller_location,
) -> Send_Error {
	co := coro.running()
	msg_ready := initial_msg_ready
	observed_read: u64
	have_observation := false
	receiver_drained := false
	loop_start := mono_now()
	stall_start := loop_start

	for {
		if co != nil {
			handle := cast(^Pooled_Actor_Handle)coro.get_user_data(co)
			handle.wants_reschedule = true
			coro.yield(co)
		} else if NODE.config.sim_mode {
			if !sim_pump() do runtime_sleep(SEND_RETRY_DELAY)
		} else {
			runtime_sleep(SEND_RETRY_DELAY)
		}

		reclaim_pin()
		fresh, ok := get_relaxed(&NODE.actor_registry, to)
		if !ok || fresh == nil {
			reclaim_unpin()
			return .ACTOR_NOT_FOUND
		}
		target := cast(^Actor)fresh
		state := sync.atomic_load(&target.state)
		if state != .RUNNING && state != .IDLE && state != .INIT {
			release_undelivered(target, msg, msg_ready)
			reclaim_unpin()
			return .ACTOR_NOT_FOUND
		}

		current_read := sync.atomic_load_explicit(
			&target.mailbox.read_index,
			.Relaxed,
		)
		current_frees := sync.atomic_load_explicit(
			&target.pool.write_index,
			.Relaxed,
		)

		if !msg_ready {
			pool_allocs := sync.atomic_load_explicit(
				&target.pool.read_index,
				.Relaxed,
			)
			pool_has_room :=
				current_frees != pool_allocs ||
				sync.atomic_load_explicit(
					&target.pool.allocated_count,
					.Relaxed,
				) <
					target.pool.max_pages
			if pool_has_room {
				alloc_err, attempted_size := make_message_impl(
					msg,
					&target.pool,
					data,
					size,
					tid,
					info,
					token,
				)
				if alloc_err == .OK {
					msg_ready = true
				} else if alloc_err != .POOL_EXHAUSTED &&
				   alloc_err != .ALLOC_CONTENDED {
					err := report_alloc_error(
						alloc_err,
						attempted_size,
						&target.pool,
						to,
						tid,
						loc,
					)
					reclaim_unpin()
					return err
				}
			}
		}

		if msg_ready {
			write_idx := sync.atomic_load_explicit(
				&target.mailbox.write_index,
				.Relaxed,
			)
			spin_budget := THREAD_SEND_SPIN_TRIES if co == nil else 1
			for spin := 0; spin < spin_budget; spin += 1 {
				if write_idx - current_read <= target.mailbox.w_mask &&
				   mpsc_push(&target.mailbox, msg^) {
					wake_actor(target)
					handle_set_message_stats(msg.from, to)
					reclaim_unpin()
					return .OK
				}
				intrinsics.cpu_relax()
				write_idx = sync.atomic_load_explicit(
					&target.mailbox.write_index,
					.Relaxed,
				)
				current_read = sync.atomic_load_explicit(
					&target.mailbox.read_index,
					.Relaxed,
				)
			}
		}

		if sync.atomic_load(&NODE.shutting_down) {
			release_undelivered(target, msg, msg_ready)
			reclaim_unpin()
			return .SYSTEM_SHUTTING_DOWN
		}

		stalled := false
		if !have_observation || current_read != observed_read {
			receiver_drained = have_observation
			observed_read = current_read
			have_observation = true
			stall_start = mono_now()
		} else {
			stalled = mono_since(stall_start) > SEND_STALL_TIMEOUT
		}

		if stalled || mono_since(loop_start) > SEND_MAX_BLOCK_TIMEOUT {
			capacity := target.mailbox.w_mask + 1
			release_undelivered(target, msg, msg_ready)
			reclaim_unpin()
			if receiver_drained && !stalled {
				log.debugf(
					"send of %v to %s backlogged: could not claim a mailbox slot within %v, the receiver is draining but stays saturated (capacity %d). If this is expected load, spawn the receiver with a larger mailbox: spawn(name, data, behaviour, N) or -define:ACTOD_MAILBOX_SIZE=N",
					tid,
					actor_origin(to),
					SEND_MAX_BLOCK_TIMEOUT,
					capacity,
					location = loc,
				)
			} else {
				log.errorf(
					"send of %v to %s failed: receiver made no progress for %v, its mailbox or message pool is still full (capacity %d). If this receiver is expected to absorb load like this, spawn it with a larger mailbox: spawn(name, data, behaviour, N) or -define:ACTOD_MAILBOX_SIZE=N",
					tid,
					actor_origin(to),
					SEND_STALL_TIMEOUT if stalled else SEND_MAX_BLOCK_TIMEOUT,
					capacity,
					location = loc,
				)
			}
			return .RECEIVER_BACKLOGGED
		}

		reclaim_unpin()
	}
}

@(private)
send_to_actor_impl :: proc(
	to: PID,
	actor: ^Actor,
	data: rawptr,
	size: int,
	tid: typeid,
	info: ^Message_Type_Info,
	$class: Msg_Class,
	loc := #caller_location,
	token: u64 = 0,
) -> Send_Error {
	when class == .User {
		if sync.atomic_load_explicit(&NODE.shutting_down, .Relaxed) do return .SYSTEM_SHUTTING_DOWN
	}

	current_state := sync.atomic_load(&actor.state)

	when class == .System {
		if current_state == .TERMINATED ||
		   current_state == .THREAD_STOPPED ||
		   current_state == .STOPPING {
			return .ACTOR_NOT_FOUND
		}
	} else {
		if current_state != .RUNNING &&
		   current_state != .IDLE &&
		   current_state != .INIT {
			return .ACTOR_NOT_FOUND
		}
	}

	msg: Message
	msg.from = get_self_pid()

	if info.flags == {} && size <= INLINE_MESSAGE_SIZE && token == 0 {
		msg.inline_type = tid
		msg.content = nil
		intrinsics.mem_copy_non_overlapping(&msg.inline_data[0], data, size)
	} else {
		alloc_err, attempted_size := make_message_impl(
			&msg,
			&actor.pool,
			data,
			size,
			tid,
			info,
			token,
		)
		when class == .User {
			if alloc_err == .POOL_EXHAUSTED || alloc_err == .ALLOC_CONTENDED {
				return send_user_backpressure(
					to,
					&msg,
					false,
					data,
					size,
					tid,
					info,
					token,
					loc,
				)
			}
		}
		if alloc_err != .OK {
			return report_alloc_error(
				alloc_err,
				attempted_size,
				&actor.pool,
				to,
				tid,
				loc,
			)
		}
	}

	when class == .System {
		if !mpsc_push(&actor.system_mailbox, msg) {
			drops := sync.atomic_add(&actor.system_drops, 1) + 1
			if drops == 1 || drops % 100 == 0 {
				log.errorf(
					"system mailbox of %s is full (%d slots), dropping %v (drop #%d), the receiver is not draining",
					actor_origin(to),
					SYSTEM_MAILBOX_SIZE,
					tid,
					drops,
					location = loc,
				)
			}
			if message_owns_page(msg.content) {
				free_message(&actor.pool, msg.content)
			}
			return .RECEIVER_BACKLOGGED
		}
		wake_actor(actor)
		handle_set_message_stats(msg.from, to)
		return .OK
	} else {
		return push_to_mailbox(actor, msg, to, loc)
	}
}

@(private)
send_message_impl :: proc(
	to: PID,
	data: rawptr,
	size: int,
	tid: typeid,
	info: ^Message_Type_Info,
	$class: Msg_Class,
	loc := #caller_location,
	token: u64 = 0,
) -> Send_Error {
	if to == 0 do return .ACTOR_NOT_FOUND

	when class == .User {
		if sync.atomic_load_explicit(&NODE.shutting_down, .Relaxed) do return .SYSTEM_SHUTTING_DOWN
	}

	if !is_local_pid(to) {
		sys_flags: Network_Message_Flags
		when class == .System {
			sys_flags = {.SYSTEM}
		}
		return send_remote_impl(to, data, info, sys_flags, loc, token)
	}

	actor_ptr, home_worker, ok := get_relaxed_loc(&NODE.actor_registry, to)
	if !ok || actor_ptr == nil do return .ACTOR_NOT_FOUND

	if current_worker != nil && home_worker == i32(current_worker.id) + 1 {
		return send_to_actor_impl(
			to,
			cast(^Actor)actor_ptr,
			data,
			size,
			tid,
			info,
			class,
			loc,
			token,
		)
	}

	pinned := reclaim_pin_if_unpinned()
	defer if pinned do reclaim_unpin()
	return send_to_actor_impl(
		to,
		cast(^Actor)actor_ptr,
		data,
		size,
		tid,
		info,
		class,
		loc,
		token,
	)
}

@(private)
log_send_outside_actor :: proc(
	send_proc: string,
	tid: typeid,
	loc: runtime.Source_Code_Location,
) {
	context.logger = diagnostic_logger(context.logger)
	log.errorf(
		"%s(%v) failed: must be called from inside an actor",
		send_proc,
		tid,
		location = loc,
	)
}

@(private)
send_self_impl :: proc(
	data: rawptr,
	size: int,
	tid: typeid,
	info: ^Message_Type_Info,
	$class: Msg_Class,
	loc := #caller_location,
) -> Send_Error {
	if current_actor_context == nil {
		log_send_outside_actor("send_self", tid, loc)
		return .ACTOR_NOT_FOUND
	}
	actor, ok := get_actor_from_pointer(
		get(&NODE.actor_registry, get_self_pid()),
	)
	if !ok do return .ACTOR_NOT_FOUND
	return send_to_actor_impl(
		actor.pid,
		actor,
		data,
		size,
		tid,
		info,
		class,
		loc,
	)
}

@(private)
send_message_to_parent_impl :: proc(
	data: rawptr,
	size: int,
	tid: typeid,
	info: ^Message_Type_Info,
	$class: Msg_Class,
	loc := #caller_location,
) -> Send_Error {
	if current_actor_context == nil {
		log_send_outside_actor("send_message_to_parent", tid, loc)
		return .ACTOR_NOT_FOUND
	}
	actor, ok := get_actor_from_pointer(
		get(&NODE.actor_registry, get_self_pid()),
	)
	if !ok do return .ACTOR_NOT_FOUND
	if actor.parent == 0 {
		log.errorf(
			"send_message_to_parent(%v) failed: actor '%s' has no parent (it was spawned without one)",
			tid,
			actor.name,
			location = loc,
		)
		return .ACTOR_NOT_FOUND
	}
	if !is_local_pid(actor.parent) {
		return send_message_impl(
			actor.parent,
			data,
			size,
			tid,
			info,
			class,
			loc,
		)
	}
	pinned := reclaim_pin_unless_coroutine()
	defer if pinned do reclaim_unpin()
	parent_actor, got_parent := get_actor_from_pointer(
		get(&NODE.actor_registry, actor.parent),
	)
	if !got_parent {
		log.errorf(
			"send_message_to_parent(%v) failed: parent %v of actor '%s' is no longer alive",
			tid,
			actor.parent,
			actor.name,
			location = loc,
		)
		return .ACTOR_NOT_FOUND
	}
	return send_to_actor_impl(
		actor.parent,
		parent_actor,
		data,
		size,
		tid,
		info,
		class,
		loc,
	)
}

@(private)
send_message_to_children_impl :: proc(
	data: rawptr,
	size: int,
	tid: typeid,
	info: ^Message_Type_Info,
	$class: Msg_Class,
	loc := #caller_location,
) -> Send_Error {
	if current_actor_context == nil {
		log_send_outside_actor("send_message_to_children", tid, loc)
		return .ACTOR_NOT_FOUND
	}
	actor, ok := get_actor_from_pointer(
		get(&NODE.actor_registry, get_self_pid()),
	)
	if !ok do return .ACTOR_NOT_FOUND
	for child in actor.children {
		child_pid := child.pid
		if !is_local_pid(child_pid) {
			err := send_message_impl(
				child_pid,
				data,
				size,
				tid,
				info,
				class,
				loc,
			)
			if err != .OK do return err
			continue
		}
		pinned := reclaim_pin_unless_coroutine()
		defer if pinned do reclaim_unpin()
		child_actor, child_ok := get_actor_from_pointer(
			get(&NODE.actor_registry, child_pid),
		)
		if !child_ok {
			log.errorf(
				"send_message_to_children(%v) stopped: child %v of actor '%s' is no longer alive",
				tid,
				child_pid,
				actor.name,
				location = loc,
			)
			return .ACTOR_NOT_FOUND
		}
		err := send_to_actor_impl(
			child_pid,
			child_actor,
			data,
			size,
			tid,
			info,
			class,
			loc,
		)
		if err != .OK do return err
	}
	return .OK
}

@(private)
fixup_inline_pointers :: proc(
	inline_data: ^[INLINE_MESSAGE_SIZE]byte,
	type_id: typeid,
) {
	info, ok := get_type_info_ptr(type_id)
	if !ok || info.flags == {} do return

	struct_size := info.type_info.size
	offset := struct_size

	if .Has_Var_Fields in info.flags {
		for field in info.var_fields {
			f := cast(^mem.Raw_Slice)(uintptr(inline_data) + field.offset)
			if f.len > 0 {
				f.data = rawptr(uintptr(inline_data) + uintptr(offset))
				offset += f.len
			}
		}
	}

	if .Has_Unions in info.flags {
		for uf in info.union_fields {
			variant, variant_ok := get_active_union_variant(inline_data, uf)
			if !variant_ok do continue
			for field in variant.var_fields {
				f := cast(^mem.Raw_Slice)(uintptr(inline_data) + field.offset)
				if f.len > 0 {
					f.data = rawptr(uintptr(inline_data) + uintptr(offset))
					offset += f.len
				}
			}
		}
	}
}

@(private)
calculate_variable_data_size :: #force_inline proc(
	value_ptr: rawptr,
	info: ^Message_Type_Info,
) -> int {
	total := 0

	if .Has_Var_Fields in info.flags {
		for field in info.var_fields {
			f := cast(^mem.Raw_Slice)(uintptr(value_ptr) + field.offset)
			total += f.len
		}
	}

	if .Has_Unions in info.flags {
		for uf in info.union_fields {
			variant, ok := get_active_union_variant(value_ptr, uf)
			if !ok do continue
			for field in variant.var_fields {
				f := cast(^mem.Raw_Slice)(uintptr(value_ptr) + field.offset)
				total += f.len
			}
		}
	}

	return total
}

@(private)
copy_variable_data :: #force_inline proc(
	dest_base: rawptr,
	struct_ptr: rawptr,
	src_value_ptr: rawptr,
	info: ^Message_Type_Info,
	start_offset: int,
) {
	offset := start_offset

	if .Has_Var_Fields in info.flags {
		for field in info.var_fields {
			src := cast(^mem.Raw_Slice)(uintptr(src_value_ptr) + field.offset)
			dst := cast(^mem.Raw_Slice)(uintptr(struct_ptr) + field.offset)

			if src.len > 0 {
				dest := rawptr(uintptr(dest_base) + uintptr(offset))
				intrinsics.mem_copy_non_overlapping(dest, src.data, src.len)
				dst^ = mem.Raw_Slice {
					data = dest,
					len  = src.len,
				}
				offset += src.len
			} else {
				dst^ = mem.Raw_Slice{}
			}
		}
	}

	if .Has_Unions in info.flags {
		for uf in info.union_fields {
			variant, ok := get_active_union_variant(src_value_ptr, uf)
			if !ok do continue
			for field in variant.var_fields {
				src := cast(^mem.Raw_Slice)(uintptr(src_value_ptr) +
					field.offset)
				dst := cast(^mem.Raw_Slice)(uintptr(struct_ptr) + field.offset)

				if src.len > 0 {
					dest := rawptr(uintptr(dest_base) + uintptr(offset))
					intrinsics.mem_copy_non_overlapping(
						dest,
						src.data,
						src.len,
					)
					dst^ = mem.Raw_Slice {
						data = dest,
						len  = src.len,
					}
					offset += src.len
				} else {
					dst^ = mem.Raw_Slice{}
				}
			}
		}
	}
}

@(private)
create_message_from_payload :: #force_inline proc(
	msg: ^Message,
	pool: ^Pool,
	payload: []byte,
	info: ^Message_Type_Info,
	token: u64 = 0,
) -> (
	Alloc_Error,
	int,
) {
	struct_size := info.size

	if len(payload) < struct_size do return .MALFORMED_PAYLOAD, 0

	if info.flags == {} {
		if len(payload) != struct_size do return .MALFORMED_PAYLOAD, 0
		if struct_size <= INLINE_MESSAGE_SIZE && token == 0 {
			msg.inline_type = info.type_id
			msg.content = nil
			intrinsics.mem_copy_non_overlapping(
				&msg.inline_data[0],
				raw_data(payload),
				struct_size,
			)
			return .OK, 0
		}

		aligned_size := mem.align_forward_int(
			TYPE_HEADER_SIZE + struct_size,
			CACHE_LINE_SIZE,
		)
		buffer, alloc_err := message_alloc(pool, aligned_size)
		if alloc_err != .OK do return alloc_err, aligned_size

		header := cast(^Type_Header)buffer
		header.type_id = info.type_id
		header.size = i32(aligned_size)
		intrinsics.mem_copy_non_overlapping(
			rawptr(uintptr(buffer) + TYPE_HEADER_SIZE),
			raw_data(payload),
			struct_size,
		)

		msg.content = buffer
		msg.inline_type = nil
		msg.ask_token = token
		return .OK, 0
	}

	// SLOW PATH
	variable_size := len(payload) - struct_size
	total_message_size := struct_size + variable_size

	if total_message_size <= INLINE_MESSAGE_SIZE && token == 0 {
		msg.inline_type = info.type_id
		msg.content = INLINE_NEEDS_FIXUP
		intrinsics.mem_copy_non_overlapping(
			&msg.inline_data[0],
			raw_data(payload),
			struct_size,
		)
		if !copy_variable_data_from_payload(
			&msg.inline_data[0],
			&msg.inline_data[0],
			payload,
			info,
			struct_size,
		) {
			return .MALFORMED_PAYLOAD, 0
		}
		return .OK, 0
	}

	aligned_size := mem.align_forward_int(
		TYPE_HEADER_SIZE + total_message_size,
		CACHE_LINE_SIZE,
	)
	buffer, alloc_err := message_alloc(pool, aligned_size)
	if alloc_err != .OK do return alloc_err, aligned_size

	header := cast(^Type_Header)buffer
	header.type_id = info.type_id
	header.size = i32(aligned_size)

	data_ptr := rawptr(uintptr(buffer) + TYPE_HEADER_SIZE)
	intrinsics.mem_copy_non_overlapping(
		data_ptr,
		raw_data(payload),
		struct_size,
	)
	if !copy_variable_data_from_payload(
		buffer,
		data_ptr,
		payload,
		info,
		TYPE_HEADER_SIZE + struct_size,
	) {
		free_message(pool, buffer)
		return .MALFORMED_PAYLOAD, 0
	}

	msg.content = buffer
	msg.inline_type = nil
	msg.ask_token = token
	return .OK, 0
}

@(private)
copy_variable_data_from_payload :: #force_inline proc(
	dest_base: rawptr,
	struct_ptr: rawptr,
	payload: []byte,
	info: ^Message_Type_Info,
	dest_start_offset: int,
) -> bool {
	dest_offset := dest_start_offset
	payload_offset := info.size
	payload_len := len(payload)

	if .Has_Var_Fields in info.flags {
		for field in info.var_fields {
			f := cast(^mem.Raw_Slice)(uintptr(struct_ptr) + field.offset)
			field_len := f.len

			if field_len > 0 {
				if field_len > payload_len - payload_offset do return false
				dest := rawptr(uintptr(dest_base) + uintptr(dest_offset))
				intrinsics.mem_copy_non_overlapping(
					dest,
					raw_data(payload[payload_offset:]),
					field_len,
				)
				f^ = mem.Raw_Slice {
					data = dest,
					len  = field_len,
				}
				dest_offset += field_len
				payload_offset += field_len
			} else {
				f^ = mem.Raw_Slice{}
			}
		}
	}

	if .Has_Unions in info.flags {
		for uf in info.union_fields {
			variant, ok := get_active_union_variant(struct_ptr, uf)
			if !ok do continue
			for field in variant.var_fields {
				f := cast(^mem.Raw_Slice)(uintptr(struct_ptr) + field.offset)
				field_len := f.len

				if field_len > 0 {
					if field_len > payload_len - payload_offset do return false
					dest := rawptr(uintptr(dest_base) + uintptr(dest_offset))
					intrinsics.mem_copy_non_overlapping(
						dest,
						raw_data(payload[payload_offset:]),
						field_len,
					)
					f^ = mem.Raw_Slice {
						data = dest,
						len  = field_len,
					}
					dest_offset += field_len
					payload_offset += field_len
				} else {
					f^ = mem.Raw_Slice{}
				}
			}
		}
	}

	return payload_offset == payload_len
}
