package actod

import "core:mem"
import vmem "core:mem/virtual"
import "core:sync"
import "core:testing"
import "core:thread"

ARENA_TEST_SLOT :: 64 * mem.Kilobyte

@(private = "file")
make_slot_arena :: proc(arena: ^Actor_Arena, slot: []byte) -> mem.Allocator {
	arena^ = {}
	_ = vmem.arena_init_buffer(&arena.primary, slot)
	actor_arena_set_spill(arena, 4 * mem.Megabyte)
	return actor_arena_allocator(arena)
}

@(test)
test_actor_arena_keeps_small_allocations_in_its_slot :: proc(t: ^testing.T) {
	slot := make([]byte, ARENA_TEST_SLOT)
	defer delete(slot)

	arena: Actor_Arena
	allocator := make_slot_arena(&arena, slot)
	defer vmem.arena_destroy(&arena.overflow)

	data, err := mem.alloc_bytes(1024, allocator = allocator)
	testing.expect(t, err == nil, "a small allocation should succeed")
	testing.expect(
		t,
		arena.overflow.curr_block == nil,
		"a small allocation should not open the spill arena",
	)
	testing.expect(
		t,
		raw_data(data) >= raw_data(slot) &&
		raw_data(data) < raw_data(slot[len(slot):]),
		"a small allocation should come from the slot",
	)
}

@(test)
test_actor_arena_spills_past_its_slot :: proc(t: ^testing.T) {
	slot := make([]byte, ARENA_TEST_SLOT)
	defer delete(slot)

	arena: Actor_Arena
	allocator := make_slot_arena(&arena, slot)
	defer vmem.arena_destroy(&arena.overflow)

	small, small_err := mem.alloc_bytes(1024, allocator = allocator)
	testing.expect(t, small_err == nil, "the first allocation should succeed")
	small[0] = 0xAB
	small[len(small) - 1] = 0xCD

	big, big_err := mem.alloc_bytes(ARENA_TEST_SLOT * 4, allocator = allocator)
	testing.expect(
		t,
		big_err == nil,
		"an allocation larger than the slot should spill, not fail",
	)
	testing.expect(
		t,
		arena.overflow.curr_block != nil,
		"the spill arena should be open",
	)

	big[0] = 0x11
	big[len(big) - 1] = 0x22
	testing.expect(
		t,
		big[0] == 0x11 && big[len(big) - 1] == 0x22,
		"spilled memory should be writable",
	)
	testing.expect(
		t,
		small[0] == 0xAB && small[len(small) - 1] == 0xCD,
		"spilling must not disturb allocations already in the slot",
	)
}

@(test)
test_actor_arena_resize_across_the_slot_boundary_keeps_contents :: proc(
	t: ^testing.T,
) {
	slot := make([]byte, ARENA_TEST_SLOT)
	defer delete(slot)

	arena: Actor_Arena
	allocator := make_slot_arena(&arena, slot)
	defer vmem.arena_destroy(&arena.overflow)

	data, err := mem.alloc_bytes(2048, allocator = allocator)
	testing.expect(t, err == nil, "the initial allocation should succeed")
	for i in 0 ..< len(data) {
		data[i] = u8(i)
	}

	grown, grow_err := mem.resize_bytes(
		data,
		ARENA_TEST_SLOT * 4,
		allocator = allocator,
	)
	testing.expect(
		t,
		grow_err == nil,
		"growing past the slot should spill, not fail",
	)
	testing.expect(
		t,
		len(grown) == ARENA_TEST_SLOT * 4,
		"the grown allocation should have the requested size",
	)

	intact := true
	for i in 0 ..< 2048 {
		if grown[i] != u8(i) {
			intact = false
			break
		}
	}
	testing.expect(
		t,
		intact,
		"growing across the slot boundary should copy the old contents",
	)
}

@(test)
test_actor_arena_free_all_resets_both_tiers :: proc(t: ^testing.T) {
	slot := make([]byte, ARENA_TEST_SLOT)
	defer delete(slot)

	arena: Actor_Arena
	allocator := make_slot_arena(&arena, slot)
	defer vmem.arena_destroy(&arena.overflow)

	_, _ = mem.alloc_bytes(1024, allocator = allocator)
	_, _ = mem.alloc_bytes(ARENA_TEST_SLOT * 4, allocator = allocator)
	testing.expect(
		t,
		arena.overflow.curr_block != nil,
		"the spill arena should be open before free_all",
	)

	free_all(allocator)

	testing.expect(
		t,
		vmem.arena_total_used(&arena.primary) == 0,
		"free_all should reset the slot",
	)
	testing.expect(
		t,
		vmem.arena_total_used(&arena.overflow) == 0,
		"free_all should reset the spill arena",
	)

	again, err := mem.alloc_bytes(1024, allocator = allocator)
	testing.expect(
		t,
		err == nil,
		"the arena should be reusable after free_all",
	)
	testing.expect(
		t,
		raw_data(again) >= raw_data(slot) &&
		raw_data(again) < raw_data(slot[len(slot):]),
		"after free_all the slot should be used again before spilling",
	)
}

SPILL_RACE_THREADS :: 8
SPILL_RACE_ROUNDS :: 2000
SPILL_RACE_BLOCKS :: 32
SPILL_RACE_BLOCK_SIZE :: 4096

@(private = "file")
Spill_Race :: struct {
	allocator: mem.Allocator,
	barrier:   sync.Barrier,
	blocks:    [SPILL_RACE_THREADS][SPILL_RACE_BLOCKS][]byte,
}

@(private = "file")
Spill_Racer :: struct {
	race:  ^Spill_Race,
	index: int,
}

@(private = "file")
spill_racer :: proc(data: rawptr) {
	racer := cast(^Spill_Racer)data
	race := racer.race
	sync.barrier_wait(&race.barrier)
	for i in 0 ..< SPILL_RACE_BLOCKS {
		block, err := mem.alloc_bytes_non_zeroed(
			SPILL_RACE_BLOCK_SIZE,
			64,
			race.allocator,
		)
		if err != nil do continue
		mem.set(raw_data(block), u8(racer.index + 1), len(block))
		race.blocks[racer.index][i] = block
	}
}

@(test)
test_actor_arena_spill_opened_by_many_threads_at_once_is_writable :: proc(
	t: ^testing.T,
) {
	slot := make([]byte, ARENA_TEST_SLOT)
	defer delete(slot)

	for _ in 0 ..< SPILL_RACE_ROUNDS {
		arena: Actor_Arena
		race: Spill_Race
		race.allocator = make_slot_arena(&arena, slot)
		sync.barrier_init(&race.barrier, SPILL_RACE_THREADS)

		racers: [SPILL_RACE_THREADS]Spill_Racer
		threads: [SPILL_RACE_THREADS]^thread.Thread
		for i in 0 ..< SPILL_RACE_THREADS {
			racers[i] = {&race, i}
			threads[i] = thread.create_and_start_with_data(
				&racers[i],
				spill_racer,
			)
		}
		for th in threads {
			thread.join(th)
			thread.destroy(th)
		}

		for i in 0 ..< SPILL_RACE_THREADS {
			for block in race.blocks[i] {
				if !testing.expect(
					t,
					len(block) == SPILL_RACE_BLOCK_SIZE,
					"every racing allocation should succeed",
				) {
					vmem.arena_destroy(&arena.overflow)
					return
				}
				for b in block {
					if b == u8(i + 1) do continue
					testing.expect(
						t,
						false,
						"every racing allocation should be its own memory",
					)
					vmem.arena_destroy(&arena.overflow)
					return
				}
			}
		}
		vmem.arena_destroy(&arena.overflow)
	}
}

@(test)
test_get_children_returns_nil_when_the_caller_arena_is_exhausted :: proc(
	t: ^testing.T,
) {
	sync.lock(&global_registry_swap_mutex)
	defer sync.unlock(&global_registry_swap_mutex)
	saved_registry := NODE.actor_registry
	defer NODE.actor_registry = saved_registry
	test_registry := make_test_registry()
	defer free(test_registry)
	NODE.actor_registry = test_registry^
	if sync.atomic_load(&NODE.reclaim.epoch) == 0 do sync.atomic_store(&NODE.reclaim.epoch, 1)

	parent: Actor
	parent.state = .RUNNING
	parent.children = make([dynamic]Supervised_Child)
	defer delete(parent.children)
	parent_pid, added := add(
		&NODE.actor_registry,
		rawptr(&parent),
		"exhausted-parent",
	)
	testing.expect(t, added, "the parent should register")
	parent.pid = parent_pid
	append(
		&parent.children,
		Supervised_Child{pid = pack_pid(Handle{idx = 91, gen = 1})},
	)
	append(
		&parent.children,
		Supervised_Child{pid = pack_pid(Handle{idx = 92, gen = 1})},
	)

	slot := make([]byte, ARENA_TEST_SLOT)
	defer delete(slot)
	arena: Actor_Arena
	_ = vmem.arena_init_buffer(&arena.primary, slot)
	exhausted_arena := actor_arena_allocator(&arena)
	for chunk := mem.Kilobyte; chunk > 0; chunk /= 2 {
		for {
			_, err := mem.alloc_bytes(chunk, 1, exhausted_arena)
			if err == .Out_Of_Memory do break
		}
	}

	context.allocator = exhausted_arena
	children := get_children(parent_pid)
	testing.expect(
		t,
		children == nil,
		"get_children should return nil when the arena cannot hold the copy",
	)
}

@(private = "file")
Renamed_When_Full :: struct {
	actor:         ^Actor,
	rename_queued: Send_Error,
}

@(private = "file")
fill_arena_then_ask_for_a_rename :: proc(
	data: ^Renamed_When_Full,
	from: PID,
	content: any,
) {
	for chunk := mem.Megabyte; chunk > 0; chunk /= 2 {
		for {
			_, err := mem.alloc_bytes(chunk, 1)
			if err == .Out_Of_Memory do break
		}
	}
	data.rename_queued = send(
		data.actor.pid,
		Rename_Actor{new_name = "after-rename"},
		data.actor,
	)
}

@(test)
test_rename_keeps_the_old_name_when_the_arena_is_exhausted :: proc(
	t: ^testing.T,
) {
	h: Runtime_Actor
	defer runtime_actor_close(t, &h)
	opened := runtime_actor_open(
		t,
		&h,
		"before-rename",
		Renamed_When_Full{},
		Actor_Behaviour(Renamed_When_Full) {
			handle_message = fill_arena_then_ask_for_a_rename,
		},
		"keeps its name, its arena cannot hold the new name",
	)
	if !opened do return
	data := runtime_actor_data(&h, Renamed_When_Full)
	data.actor = h.actor
	data.rename_queued = .ACTOR_NOT_FOUND
	published_before := h.actor.published_name

	testing.expect_value(t, runtime_actor_queue(&h, 1), Send_Error.OK)
	runtime_actor_run(&h)

	testing.expect_value(t, h.ending, Runtime_Ending.Idle)
	testing.expect_value(t, data.rename_queued, Send_Error.OK)
	testing.expect_value(t, h.owned_seen, 1)
	testing.expect_value(t, h.actor.name, "before-rename")
	testing.expect(
		t,
		h.actor.published_name == published_before,
		"the published record should stay the old one",
	)
	testing.expect_value(t, h.actor.published_name^, "before-rename")
}
