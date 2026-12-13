package actod

import "base:runtime"
import vmem "core:mem/virtual"
import "core:sync"

ACTOR_INFO_NAME_BYTES :: 128

Actor_Info :: struct {
	pid:             PID,
	name:            [ACTOR_INFO_NAME_BYTES]byte,
	name_len:        u8,
	worker:          int,
	own_thread:      uintptr,
	mailbox_size:    int,
	own_arena:       []byte,
	spill:           []byte,
	spill_committed: uint,
}

when ODIN_TEST {
	list_actors_after_load_hook: proc(pid: PID)
}

@(require_results)
list_actors :: proc(
	allocator := context.allocator,
) -> (
	actors: []Actor_Info,
	err: runtime.Allocator_Error,
) {
	listed := make([dynamic]Actor_Info, 0, 0, allocator) or_return
	reclaim_pin()
	defer reclaim_unpin()

	it := make_iter(&NODE.actor_registry)
	for {
		_, pid, more := iter(&it)
		if !more do break
		info, found := read_actor_info(pid)
		if !found do continue
		if _, append_err := append(&listed, info); append_err != nil {
			delete(listed)
			return nil, append_err
		}
	}
	return listed[:], nil
}

@(private = "file")
read_actor_info :: proc(pid: PID) -> (info: Actor_Info, found: bool) {
	entry, valid := validate_entry(&NODE.actor_registry, pid, .Acquire)
	if !valid do return {}, false
	actor := cast(^Actor)entry.data
	if actor == nil do return {}, false
	home_worker := sync.atomic_load_explicit(&entry.home_worker, .Acquire)

	info.pid = pid
	info.worker = int(home_worker) - 1
	info.own_thread = sync.atomic_load_explicit(&actor.own_thread, .Acquire)
	info.mailbox_size = mpsc_size(&actor.mailbox)
	info.name_len = u8(copy(info.name[:], load_published_name(actor)))
	if actor.arena_slot == 0 {
		info.own_arena, _ = arena_block_range(&actor.arena.primary)
	}
	info.spill, info.spill_committed = arena_block_range(&actor.arena.overflow)

	when ODIN_TEST {
		if list_actors_after_load_hook != nil do list_actors_after_load_hook(pid)
	}
	if !valid_entry_pid(pid) do return {}, false
	return info, true
}

@(private = "file")
valid_entry_pid :: proc(pid: PID) -> bool {
	_, valid := validate_entry(&NODE.actor_registry, pid, .Acquire)
	return valid
}

@(private = "file")
arena_block_range :: proc(
	arena: ^vmem.Arena,
) -> (
	memory: []byte,
	committed: uint,
) {
	sync.mutex_guard(&arena.mutex)
	block := arena.curr_block
	if block == nil do return nil, 0
	return block.base[:block.reserved], block.committed
}
