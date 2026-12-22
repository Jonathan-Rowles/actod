package actod

import "../pkgs/threads_act"
import "base:intrinsics"
import "core:encoding/endian"
import "core:nbio"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"

make_test_msg :: proc(total_size: int, fill_byte: u8 = 0) -> []byte {
	msg := make([]byte, total_size)
	if total_size >= 4 {
		endian.put_u32(msg[0:4], .Little, u32(total_size - 4))
	}
	for i in 4 ..< total_size {
		msg[i] = fill_byte
	}
	return msg
}

count_messages_in_data :: proc(data: []byte) -> int {
	count := 0
	offset := 0
	for offset + 4 <= len(data) {
		msg_size := int(endian.unchecked_get_u32le(data[offset:offset + 4]))
		if msg_size == 0 {
			break
		}
		if offset + 4 + msg_size > len(data) {
			break
		}
		offset += 4 + msg_size
		count += 1
	}
	return count
}

make_test_ring :: proc(slot_count: u32, slot_size: u32) -> ^Connection_Ring {
	config := Connection_Ring_Config {
		send_slot_count  = slot_count,
		send_slot_size   = slot_size,
		recv_buffer_size = 1024,
	}
	ring := make_connection_ring(config)
	if ring != nil {
		ring.state = .Ready
	}
	return ring
}


Drainer_Context :: struct {
	ring:     ^Connection_Ring,
	stop:     bool, // atomic
	flushed:  int,
	recycled: int,
}

drainer_drain_ready :: proc(ring: ^Connection_Ring) -> int {
	recycled := 0
	write_idx := sync.atomic_load(&ring.send_write_idx)
	for ring.send_submit_idx < write_idx {
		slot_idx := ring.send_submit_idx & ring.send_mask
		slot := &ring.send_slots[slot_idx]
		if sync.atomic_load(&slot.state) != .READY {
			break
		}
		assert(
			sync.atomic_load(&slot.active_writers) == 0,
			"drained a READY slot that still has an active writer",
		)
		slot.length = 0
		sync.atomic_store(&slot.state, .FREE)
		ring.send_submit_idx += 1
		recycled += 1
	}
	if recycled > 0 {
		sync.atomic_add(&ring.send_complete_idx, u32(recycled))
	}
	return recycled
}

drainer_thread_proc :: proc(data: rawptr) {
	ctx := cast(^Drainer_Context)data
	ring := ctx.ring
	flushed := 0
	recycled := 0

	for !sync.atomic_load(&ctx.stop) {
		if sync.atomic_exchange(&ring.batch_pending, 0) != 0 {
			batch_flush(ring)
			flushed += 1
		}
		recycled += drainer_drain_ready(ring)
		for _ in 0 ..< 1000 {
			intrinsics.cpu_relax()
		}
	}

	batch_flush(ring)
	flushed += 1
	recycled += drainer_drain_ready(ring)

	ctx.flushed = flushed
	ctx.recycled = recycled
}


Writer_Context :: struct {
	ring:      ^Connection_Ring,
	msg_count: int,
	msg_size:  int,
	thread_id: u8,
	sent:      int,
	failures:  int,
}

writer_thread_proc :: proc(data: rawptr) {
	ctx := cast(^Writer_Context)data
	msg := make([]byte, ctx.msg_size)
	defer delete(msg)
	endian.put_u32(msg[0:4], .Little, u32(ctx.msg_size - 4))
	for i in 4 ..< ctx.msg_size {
		msg[i] = ctx.thread_id
	}
	sent := 0
	failures := 0
	for _ in 0 ..< ctx.msg_count {
		retries := 0
		for !batch_append_message(ctx.ring, msg) {
			retries += 1
			if retries > 1_000_000 {
				failures += 1
				break
			}
			if retries % 64 == 0 {
				thread.yield()
			} else {
				intrinsics.cpu_relax()
			}
		}
		if retries <= 1_000_000 {
			sent += 1
		}
	}
	ctx.sent = sent
	ctx.failures = failures
}


Test_Empty :: struct {}
Test_Inline :: struct {
	data: [32]byte,
}
Test_Medium :: struct {
	data: [256]byte,
}
Test_Large :: struct {
	data: [1024]byte,
}
Test_XLarge :: struct {
	data: [4096]byte,
}

register_ring_test_types :: proc "contextless" () {
	register_message_type(Test_Empty)
	register_message_type(Test_Inline)
	register_message_type(Test_Medium)
	register_message_type(Test_Large)
	register_message_type(Test_XLarge)
}

Send_Ring_Context :: struct {
	ring:      ^Connection_Ring,
	msg_count: int,
	msg_type:  int, // 0=empty, 1=inline, 2=medium, 3=large
	sent:      int,
	failures:  int,
}

send_ring_thread_proc :: proc(data: rawptr) {
	ctx := cast(^Send_Ring_Context)data
	sent := 0
	failures := 0
	for _ in 0 ..< ctx.msg_count {
		err: Send_Error
		retries := 0
		for {
			switch ctx.msg_type {
			case 0:
				err = send_to_connection_ring(ctx.ring, PID(0), Test_Empty{})
			case 1:
				err = send_to_connection_ring(ctx.ring, PID(0), Test_Inline{})
			case 2:
				err = send_to_connection_ring(ctx.ring, PID(0), Test_Medium{})
			case 3:
				err = send_to_connection_ring(ctx.ring, PID(0), Test_Large{})
			}
			if err == .OK {
				sent += 1
				break
			}
			retries += 1
			if retries > 1_000_000 {
				failures += 1
				break
			}
			if retries % 64 == 0 {
				thread.yield()
			} else {
				intrinsics.cpu_relax()
			}
		}
	}
	ctx.sent = sent
	ctx.failures = failures
}

@(test)
test_create_destroy_connection_ring :: proc(t: ^testing.T) {
	config := Connection_Ring_Config {
		send_slot_count  = 8,
		send_slot_size   = 1024,
		recv_buffer_size = 4096,
		tcp_nodelay      = true,
	}

	ring := make_connection_ring(config)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	testing.expect(t, ring.send_slot_count == 8, "Slot count mismatch")
	testing.expect(t, ring.send_slot_size == 1024, "Slot size mismatch")
	testing.expect(t, ring.send_mask == 7, "Mask should be count-1")
	testing.expect(
		t,
		ring.recv_buffer_size == 4096,
		"Recv buffer size mismatch",
	)
	testing.expect(
		t,
		ring.state == .Buffering,
		"Initial state should be Buffering",
	)
	testing.expect(t, len(ring.send_slots) == 8, "Send slots length mismatch")
	testing.expect(
		t,
		len(ring.recv_buffer) == 4096,
		"Recv buffer length mismatch",
	)

	for i in 0 ..< 8 {
		testing.expect(
			t,
			ring.send_slots[i].state == .FREE,
			"Slot should start FREE",
		)
	}

	testing.expect(
		t,
		len(ring.send_data_buffer) == 8 * 1024,
		"Send data buffer size mismatch",
	)
}

@(test)
test_connection_ring_config_validation :: proc(t: ^testing.T) {
	valid_counts := []u32{1, 2, 4, 8, 16, 32, 64}
	for count in valid_counts {
		config := Connection_Ring_Config {
			send_slot_count  = count,
			send_slot_size   = 1024,
			recv_buffer_size = 4096,
		}
		ring := make_connection_ring(config)
		if ring != nil {
			testing.expect(
				t,
				ring.send_slot_count == count,
				"Slot count should match",
			)
			destroy_connection_ring(ring)
		}
	}
}

@(test)
test_acquire_slot :: proc(t: ^testing.T) {
	config := Connection_Ring_Config {
		send_slot_count  = 4,
		send_slot_size   = 256,
		recv_buffer_size = 1024,
	}

	ring := make_connection_ring(config)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	ring.state = .Ready

	slot1, idx1, ok1 := acquire_slot(ring)
	testing.expect(t, ok1, "Should acquire first slot")
	testing.expect(t, slot1 != nil, "Slot pointer should not be nil")
	testing.expect(t, idx1 == 0, "First slot index should be 0")
	testing.expect(
		t,
		slot1.state == .WRITING,
		"Slot should be in WRITING state",
	)

	slot1.length = 100
	sync.atomic_store_explicit(&slot1.state, .READY, .Release)

	slot2, idx2, ok2 := acquire_slot(ring)
	testing.expect(t, ok2, "Should acquire second slot")
	testing.expect(t, idx2 == 1, "Second slot index should be 1")

	sync.atomic_store_explicit(&slot1.state, .FREE, .Release)
	sync.atomic_add(&ring.send_complete_idx, 1)

	slot2.length = 50
	sync.atomic_store_explicit(&slot2.state, .READY, .Release)
}

@(test)
test_validate_batch_messages_valid :: proc(t: ^testing.T) {
	valid_single := make([]byte, 20)
	defer delete(valid_single)
	endian.put_u32(valid_single[0:4], .Little, 16)

	testing.expect(
		t,
		validate_batch_messages(valid_single, 0, 20),
		"Valid single message should pass",
	)

	valid_two := make([]byte, 24)
	defer delete(valid_two)
	endian.put_u32(valid_two[0:4], .Little, 8)
	endian.put_u32(valid_two[12:16], .Little, 4)

	testing.expect(
		t,
		validate_batch_messages(valid_two[:20], 0, 20),
		"Valid two messages should pass",
	)

	valid_three := make([]byte, 36)
	defer delete(valid_three)
	endian.put_u32(valid_three[0:4], .Little, 8)
	endian.put_u32(valid_three[12:16], .Little, 4)
	endian.put_u32(valid_three[20:24], .Little, 8)

	testing.expect(
		t,
		validate_batch_messages(valid_three[:32], 0, 32),
		"Valid three messages should pass",
	)
}

@(test)
test_batch_append_message :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 16 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	msg1 := make([]byte, 20)
	defer delete(msg1)
	endian.put_u32(msg1[0:4], .Little, 16)

	ok1 := batch_append_message(ring, msg1)
	testing.expect(t, ok1, "First message should append")
	testing.expect(
		t,
		ring.batch_slot_idx >= 0,
		"Should have active batch slot",
	)
	testing.expect(t, ring.batch_write_pos == 20, "Write pos should be 20")

	msg2 := make([]byte, 12)
	defer delete(msg2)
	endian.put_u32(msg2[0:4], .Little, 8)

	ok2 := batch_append_message(ring, msg2)
	testing.expect(t, ok2, "Second message should append")
	testing.expect(t, ring.batch_write_pos == 32, "Write pos should be 32")

	batch_flush(ring)
	testing.expect(
		t,
		ring.batch_slot_idx == -1,
		"Batch slot should be cleared",
	)
	testing.expect(t, ring.batch_write_pos == 0, "Write pos should be reset")
}

@(test)
test_batch_append_empty_message :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 256)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	empty := []byte{}
	ok := batch_append_message(ring, empty)
	testing.expect(t, ok, "Empty message should return true")
	testing.expect(
		t,
		ring.batch_slot_idx == -1,
		"Should not acquire slot for empty message",
	)
}


@(test)
test_batch_small_messages_pack :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 16 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	for _ in 0 ..< 10 {
		msg := make_test_msg(20)
		defer delete(msg)
		ok := batch_append_message(ring, msg)
		testing.expect(t, ok, "Should append small message")
	}

	testing.expect(t, ring.batch_slot_idx >= 0, "Batch should still be open")
	testing.expect(
		t,
		ring.batch_write_pos == 200,
		"Write pos should be 10 * 20",
	)

	batch_flush(ring)

	slot := &ring.send_slots[0]
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"Slot should be READY",
	)
	testing.expect(t, slot.length == 200, "Slot length should be 200")

	data := slot_data(ring, 0)
	testing.expect(
		t,
		validate_batch_messages(data[:200], 0, 200),
		"Messages should validate",
	)
	testing.expect(
		t,
		count_messages_in_data(data[:200]) == 10,
		"Should count 10 messages",
	)
}

@(test)
test_batch_large_message_auto_seals :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	msg := make_test_msg(3200)
	defer delete(msg)
	ok := batch_append_message(ring, msg)
	testing.expect(t, ok, "Should append large message")

	testing.expect(t, ring.batch_slot_idx == -1, "Batch should be auto-sealed")

	slot := &ring.send_slots[0]
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"Slot should be READY",
	)
	testing.expect(t, slot.length == 3200, "Slot length should be 3200")
}

@(test)
test_batch_spills_to_next_slot :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	msg1 := make_test_msg(2500)
	defer delete(msg1)
	ok1 := batch_append_message(ring, msg1)
	testing.expect(t, ok1, "First message should append")
	testing.expect(t, ring.batch_slot_idx >= 0, "Batch should be open")

	msg2 := make_test_msg(2000)
	defer delete(msg2)
	ok2 := batch_append_message(ring, msg2)
	testing.expect(t, ok2, "Second message should append")

	slot0 := &ring.send_slots[0]
	testing.expect(
		t,
		sync.atomic_load(&slot0.state) == .READY,
		"Slot 0 should be READY",
	)
	testing.expect(t, slot0.length == 2500, "Slot 0 length should be 2500")

	testing.expect(
		t,
		ring.batch_write_pos == 2000,
		"Slot 1 write pos should be 2000",
	)

	batch_flush(ring)

	slot1 := &ring.send_slots[1]
	testing.expect(
		t,
		sync.atomic_load(&slot1.state) == .READY,
		"Slot 1 should be READY",
	)
	testing.expect(t, slot1.length == 2000, "Slot 1 length should be 2000")
}


@(test)
test_partial_flush_two_messages :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 16 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	msg := make_test_msg(20)
	defer delete(msg)

	batch_append_message(ring, msg)
	batch_append_message(ring, msg)

	testing.expect(
		t,
		ring.batch_slot_idx >= 0,
		"Batch should be open (not auto-sealed)",
	)
	testing.expect(t, ring.batch_write_pos == 40, "Write pos should be 40")
	testing.expect(
		t,
		sync.atomic_load(&ring.batch_pending) == 1,
		"batch_pending should be set",
	)

	batch_flush(ring)

	testing.expect(t, ring.batch_slot_idx == -1, "Batch should be sealed")
	testing.expect(t, ring.batch_write_pos == 0, "Write pos should be reset")

	slot := &ring.send_slots[0]
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"Slot should be READY",
	)
	testing.expect(t, slot.length == 40, "Slot length should be 40")

	data := slot_data(ring, 0)
	testing.expect(
		t,
		count_messages_in_data(data[:40]) == 2,
		"Should have exactly 2 messages",
	)
	testing.expect(
		t,
		validate_batch_messages(data[:40], 0, 40),
		"Messages should validate",
	)
}

@(test)
test_batch_pending_set_on_fast_path :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 16 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	testing.expect(
		t,
		sync.atomic_load(&ring.batch_pending) == 0,
		"batch_pending should start at 0",
	)

	msg := make_test_msg(20)
	defer delete(msg)

	batch_append_message(ring, msg)
	testing.expect(
		t,
		sync.atomic_load(&ring.batch_pending) == 1,
		"batch_pending should be 1 after first msg",
	)

	sync.atomic_exchange(&ring.batch_pending, 0)

	batch_append_message(ring, msg)
	testing.expect(
		t,
		sync.atomic_load(&ring.batch_pending) == 1,
		"batch_pending should be 1 again after second msg on fast path",
	)

	batch_flush(ring)
}


@(test)
test_sealed_by_nearly_full :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	dst, sid, ok, _ := batch_reserve(ring, 3200, nil, 0)
	testing.expect(t, ok, "Reserve should succeed")
	testing.expect(t, len(dst) == 3200, "Dst should be 3200 bytes")

	slot := &ring.send_slots[sid]
	testing.expect(
		t,
		slot_state_kind(sync.atomic_load(&slot.state)) == .SEALED,
		"Slot should be SEALED (active writer prevents READY)",
	)
	testing.expect(
		t,
		sync.atomic_load(&slot.active_writers) == 1,
		"Should have 1 active writer",
	)
	testing.expect(
		t,
		ring.batch_slot_idx == -1,
		"Batch should be cleared by seal",
	)

	endian.put_u32(dst[0:4], .Little, u32(3200 - 4))

	batch_commit(ring, sid)

	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"Commit should promote SEALED to READY",
	)
	testing.expect(
		t,
		sync.atomic_load(&slot.active_writers) == 0,
		"No active writers remain",
	)
	testing.expect(
		t,
		sync.atomic_load(&ring.batch_pending) == 1,
		"batch_pending should be set on READY transition",
	)
}

@(test)
test_sealed_multiple_writers_last_promotes :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	dst1, sid1, ok1, _ := batch_reserve(ring, 1500, nil, 0)
	testing.expect(t, ok1, "Reserve 1 should succeed")
	endian.put_u32(dst1[0:4], .Little, u32(1500 - 4))

	dst2, sid2, ok2, _ := batch_reserve(ring, 1500, nil, 0)
	testing.expect(t, ok2, "Reserve 2 should succeed")
	testing.expect(t, sid2 == sid1, "Should be same slot")
	endian.put_u32(dst2[0:4], .Little, u32(1500 - 4))

	dst3, sid3, ok3, _ := batch_reserve(ring, 1000, nil, 0)
	testing.expect(t, ok3, "Reserve 3 should succeed")
	testing.expect(t, sid3 == sid1, "Should be same slot")
	endian.put_u32(dst3[0:4], .Little, u32(1000 - 4))

	slot := &ring.send_slots[sid1]
	testing.expect(
		t,
		slot_state_kind(sync.atomic_load(&slot.state)) == .SEALED,
		"Should be SEALED",
	)
	testing.expect(
		t,
		sync.atomic_load(&slot.active_writers) == 3,
		"Should have 3 writers",
	)

	batch_commit(ring, sid1)
	testing.expect(
		t,
		slot_state_kind(sync.atomic_load(&slot.state)) == .SEALED,
		"Still SEALED after 1st commit",
	)

	batch_commit(ring, sid2)
	testing.expect(
		t,
		slot_state_kind(sync.atomic_load(&slot.state)) == .SEALED,
		"Still SEALED after 2nd commit",
	)

	batch_commit(ring, sid3)
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"READY after 3rd (last) commit",
	)
	testing.expect(
		t,
		sync.atomic_load(&slot.active_writers) == 0,
		"No writers remain",
	)
}

@(test)
test_lazy_seal_skips_active_writers :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 16 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	dst, sid, ok, _ := batch_reserve(ring, 100, nil, 0)
	testing.expect(t, ok, "Reserve should succeed")
	endian.put_u32(dst[0:4], .Little, u32(100 - 4))

	saved_batch_idx := ring.batch_slot_idx
	testing.expect(t, saved_batch_idx >= 0, "Batch should be open")

	batch_flush(ring)

	testing.expect(
		t,
		ring.batch_slot_idx == saved_batch_idx,
		"Batch should still be open (lazy seal skipped)",
	)
	slot := &ring.send_slots[sid]
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .WRITING,
		"Slot should still be WRITING",
	)

	batch_commit(ring, sid)

	batch_flush(ring)

	testing.expect(t, ring.batch_slot_idx == -1, "Batch should be sealed now")
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"Slot should be READY",
	)
}


@(test)
test_all_slots_exhausted :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	for _ in 0 ..< 4 {
		slot, _, ok := acquire_slot(ring)
		testing.expect(t, ok, "Should acquire slot")
		slot.length = 100
		sync.atomic_store(&slot.state, .READY)
	}

	_, _, ok := acquire_slot(ring)
	testing.expect(t, !ok, "Should fail when all slots are used")

	ring.send_slots[0].length = 0
	sync.atomic_store(&ring.send_slots[0].state, .FREE)
	sync.atomic_add(&ring.send_complete_idx, 1)

	_, _, ok2 := acquire_slot(ring)
	testing.expect(t, ok2, "Should succeed after freeing a slot")
}

@(test)
test_batch_abort_preserves_stream :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 16 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	msg := make_test_msg(100)
	defer delete(msg)
	batch_append_message(ring, msg)

	dst, sid, ok, _ := batch_reserve(ring, 200, nil, 0)
	testing.expect(t, ok, "Reserve should succeed")
	batch_abort(ring, sid, dst)

	batch_flush(ring)

	slot := &ring.send_slots[0]
	if sync.atomic_load(&slot.state) == .READY {
		data := slot_data(ring, 0)
		testing.expect(
			t,
			validate_batch_messages(data[:slot.length], 0, slot.length),
			"Stream should still be valid after abort",
		)
	}
}


@(test)
test_build_wire_format_pod :: proc(t: ^testing.T) {
	buffer := make([]byte, 256)
	defer delete(buffer)

	to_handle := Handle {
		idx = 1,
		gen = 2,
	}
	from_handle := Handle {
		idx = 3,
		gen = 4,
	}

	Pod_Message :: struct {
		value: i32,
	}
	register_message_type(Pod_Message)

	pod_msg := Pod_Message {
		value = 123,
	}
	written := build_wire_format_into_buffer(
		buffer,
		pod_msg,
		to_handle,
		from_handle,
		{},
		"",
	)

	testing.expect(t, written > 0, "Should write POD message")

	msg_size := endian.unchecked_get_u32le(buffer[0:4])
	testing.expect(t, msg_size == written - 4, "Size prefix should match")

	header, ok := parse_network_header(buffer[4:written])
	testing.expect(t, ok, "Should parse header")
	testing.expect(
		t,
		header.from_handle == from_handle,
		"From handle mismatch",
	)
	testing.expect(t, header.to_handle == to_handle, "To handle mismatch")
}

@(test)
test_build_wire_format_with_name :: proc(t: ^testing.T) {
	Named_Pod_Message :: struct {
		value: i32,
	}
	register_message_type(Named_Pod_Message)

	buffer := make([]byte, 256)
	defer delete(buffer)

	msg := Named_Pod_Message {
		value = 999,
	}
	actor_name := "target_actor"

	to_handle := Handle {
		idx = u32(len(actor_name)),
		gen = 0,
	}
	from_handle := Handle {
		idx = 5,
		gen = 6,
	}

	written := build_wire_format_into_buffer(
		buffer,
		msg,
		to_handle,
		from_handle,
		{.BY_NAME},
		actor_name,
	)

	testing.expect(t, written > 0, "Should write message with name")

	header, ok := parse_network_header(buffer[4:written])
	testing.expect(t, ok, "Should parse header")
	testing.expect(t, .BY_NAME in header.flags, "BY_NAME flag should be set")
	testing.expect(t, header.to_name == actor_name, "Actor name mismatch")
}

@(test)
test_wire_format_exact_size_matches_build :: proc(t: ^testing.T) {
	register_ring_test_types()
	buf: [8192]byte
	to := Handle {
		idx = 1,
		gen = 2,
	}
	from := Handle {
		idx = 3,
		gen = 4,
	}

	{
		msg := Test_Empty{}
		exact := wire_format_exact_size(msg, 0)
		built := build_wire_format_into_buffer(buf[:], msg, to, from, {}, "")
		testing.expect(t, exact == built, "Empty: exact_size != built size")
		testing.expect(
			t,
			exact == u32(4 + NETWORK_HEADER_SIZE),
			"Empty: wrong size",
		)
	}
	{
		msg := Test_Inline{}
		exact := wire_format_exact_size(msg, 0)
		built := build_wire_format_into_buffer(buf[:], msg, to, from, {}, "")
		testing.expect(t, exact == built, "Inline: exact_size != built size")
	}
	{
		msg := Test_Medium{}
		exact := wire_format_exact_size(msg, 0)
		built := build_wire_format_into_buffer(buf[:], msg, to, from, {}, "")
		testing.expect(t, exact == built, "Medium: exact_size != built size")
		testing.expect(
			t,
			exact == u32(4 + NETWORK_HEADER_SIZE + size_of(Test_Medium)),
			"Medium: wrong size",
		)
	}
	{
		msg := Test_Large{}
		exact := wire_format_exact_size(msg, 0)
		built := build_wire_format_into_buffer(buf[:], msg, to, from, {}, "")
		testing.expect(t, exact == built, "Large: exact_size != built size")
	}
	{
		msg := Test_Inline{}
		name := "test_actor_name"
		exact := wire_format_exact_size(msg, len(name))
		to_named := Handle {
			idx = u32(len(name)),
			gen = 0,
		}
		built := build_wire_format_into_buffer(
			buf[:],
			msg,
			to_named,
			from,
			{.BY_NAME},
			name,
		)
		testing.expect(t, exact == built, "Named: exact_size != built size")
	}
}

@(test)
test_send_to_ring_all_sizes :: proc(t: ^testing.T) {
	register_ring_test_types()
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	for _ in 0 ..< 100 {
		testing.expect(
			t,
			send_to_connection_ring(ring, PID(0), Test_Empty{}) == .OK,
			"Empty send should succeed",
		)
		testing.expect(
			t,
			send_to_connection_ring(ring, PID(0), Test_Inline{}) == .OK,
			"Inline send should succeed",
		)
		testing.expect(
			t,
			send_to_connection_ring(ring, PID(0), Test_Medium{}) == .OK,
			"Medium send should succeed",
		)
		testing.expect(
			t,
			send_to_connection_ring(ring, PID(0), Test_Large{}) == .OK,
			"Large send should succeed",
		)
	}

	batch_flush(ring)

	total_messages := 0
	for i in 0 ..< u32(16) {
		slot := &ring.send_slots[i]
		if sync.atomic_load(&slot.state) != .READY {
			continue
		}
		data := slot_data(ring, i)
		testing.expect(
			t,
			validate_batch_messages(data[:slot.length], i32(i), slot.length),
			"Slot data should validate",
		)
		total_messages += count_messages_in_data(data[:slot.length])
	}

	testing.expect(t, total_messages == 400, "Should have 400 messages total")
}


@(test)
test_stress_with_drainer_small :: proc(t: ^testing.T) {
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	num_threads :: 8
	MSGS_PER_THREAD :: 50_000

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctxs: [num_threads]Writer_Context
	threads: [num_threads]^thread.Thread

	for i in 0 ..< num_threads {
		ctxs[i] = Writer_Context {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
			msg_size  = 20,
			thread_id = u8(i + 1),
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			writer_thread_proc,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	total_failures := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
		total_failures += ctxs[i].failures
	}

	testing.expect(
		t,
		total_sent == num_threads * MSGS_PER_THREAD,
		"All sends should succeed",
	)
	testing.expect(t, total_failures == 0, "No send failures")
}

@(test)
test_stress_with_drainer_medium :: proc(t: ^testing.T) {
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	num_threads :: 8
	MSGS_PER_THREAD :: 10_000

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctxs: [num_threads]Writer_Context
	threads: [num_threads]^thread.Thread

	for i in 0 ..< num_threads {
		ctxs[i] = Writer_Context {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
			msg_size  = 286,
			thread_id = u8(i + 1),
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			writer_thread_proc,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	total_failures := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
		total_failures += ctxs[i].failures
	}

	testing.expect(
		t,
		total_sent == num_threads * MSGS_PER_THREAD,
		"All sends should succeed",
	)
	testing.expect(t, total_failures == 0, "No send failures")
}

@(test)
test_stress_with_drainer_large :: proc(t: ^testing.T) {
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	num_threads :: 8
	MSGS_PER_THREAD :: 5_000

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctxs: [num_threads]Writer_Context
	threads: [num_threads]^thread.Thread

	for i in 0 ..< num_threads {
		ctxs[i] = Writer_Context {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
			msg_size  = 1058,
			thread_id = u8(i + 1),
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			writer_thread_proc,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	total_failures := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
		total_failures += ctxs[i].failures
	}

	testing.expect(
		t,
		total_sent == num_threads * MSGS_PER_THREAD,
		"All sends should succeed",
	)
	testing.expect(t, total_failures == 0, "No send failures")
}


@(test)
test_stress_send_ring_empty :: proc(t: ^testing.T) {
	register_ring_test_types()
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	num_threads :: 8
	MSGS_PER_THREAD :: 100_000

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctxs: [num_threads]Send_Ring_Context
	threads: [num_threads]^thread.Thread
	for i in 0 ..< num_threads {
		ctxs[i] = Send_Ring_Context {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
			msg_type  = 0,
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			send_ring_thread_proc,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	total_failures := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
		total_failures += ctxs[i].failures
	}
	testing.expect(
		t,
		total_sent == num_threads * MSGS_PER_THREAD,
		"All sends should succeed",
	)
	testing.expect(t, total_failures == 0, "No failures")
}

@(test)
test_stress_send_ring_medium :: proc(t: ^testing.T) {
	register_ring_test_types()
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	num_threads :: 8
	MSGS_PER_THREAD :: 10_000

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctxs: [num_threads]Send_Ring_Context
	threads: [num_threads]^thread.Thread
	for i in 0 ..< num_threads {
		ctxs[i] = Send_Ring_Context {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
			msg_type  = 2,
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			send_ring_thread_proc,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	total_failures := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
		total_failures += ctxs[i].failures
	}
	testing.expect(
		t,
		total_sent == num_threads * MSGS_PER_THREAD,
		"All sends should succeed",
	)
	testing.expect(t, total_failures == 0, "No failures")
}

@(test)
test_stress_send_ring_large :: proc(t: ^testing.T) {
	register_ring_test_types()
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	num_threads :: 8
	MSGS_PER_THREAD :: 5_000

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctxs: [num_threads]Send_Ring_Context
	threads: [num_threads]^thread.Thread
	for i in 0 ..< num_threads {
		ctxs[i] = Send_Ring_Context {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
			msg_type  = 3,
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			send_ring_thread_proc,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	total_failures := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
		total_failures += ctxs[i].failures
	}
	testing.expect(
		t,
		total_sent == num_threads * MSGS_PER_THREAD,
		"All sends should succeed",
	)
	testing.expect(t, total_failures == 0, "No failures")
}

@(test)
test_stress_send_ring_1m_baseline :: proc(t: ^testing.T) {
	register_ring_test_types()
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctx := Send_Ring_Context {
		ring      = ring,
		msg_count = 1_000_000,
		msg_type  = 0,
	}
	send_ring_thread_proc(&ctx)

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	testing.expect(t, ctx.sent == 1_000_000, "All 1M sends should succeed")
	testing.expect(t, ctx.failures == 0, "No failures")
}


@(test)
test_ring_full_rate_medium_messages :: proc(t: ^testing.T) {
	register_ring_test_types()
	ring := make_test_ring(64, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	num_threads :: 8
	MSGS_PER_THREAD :: 50_000

	Stat_Context :: struct {
		ring:      ^Connection_Ring,
		msg_count: int,
		sent:      int,
		failed:    int,
	}

	stat_thread_proc :: proc(data: rawptr) {
		ctx := cast(^Stat_Context)data
		sent := 0
		failed := 0
		for _ in 0 ..< ctx.msg_count {
			result := send_to_connection_ring(ctx.ring, PID(0), Test_Medium{})
			if result == .OK {
				sent += 1
			} else {
				failed += 1
			}
		}
		ctx.sent = sent
		ctx.failed = failed
	}

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctxs: [num_threads]Stat_Context
	threads: [num_threads]^thread.Thread

	for i in 0 ..< num_threads {
		ctxs[i] = Stat_Context {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			stat_thread_proc,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	total_failed := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
		total_failed += ctxs[i].failed
	}

	total := num_threads * MSGS_PER_THREAD
	drop_pct := f64(total_failed) * 100.0 / f64(total)

	testing.expectf(
		t,
		drop_pct < 1.0,
		"Drop rate %.2f%% too high (%d/%d failed), ring not draining fast enough",
		drop_pct,
		total_failed,
		total,
	)
}

@(test)
test_ring_full_rate_large_messages :: proc(t: ^testing.T) {
	register_ring_test_types()
	ring := make_test_ring(64, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	num_threads :: 8
	MSGS_PER_THREAD :: 25_000

	Stat_Context_L :: struct {
		ring:      ^Connection_Ring,
		msg_count: int,
		sent:      int,
		failed:    int,
	}

	stat_thread_proc_l :: proc(data: rawptr) {
		ctx := cast(^Stat_Context_L)data
		sent := 0
		failed := 0
		for _ in 0 ..< ctx.msg_count {
			result := send_to_connection_ring(ctx.ring, PID(0), Test_Large{})
			if result == .OK {
				sent += 1
			} else {
				failed += 1
			}
		}
		ctx.sent = sent
		ctx.failed = failed
	}

	drainer_ctx := Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(
		&drainer_ctx,
		drainer_thread_proc,
	)

	ctxs: [num_threads]Stat_Context_L
	threads: [num_threads]^thread.Thread

	for i in 0 ..< num_threads {
		ctxs[i] = Stat_Context_L {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			stat_thread_proc_l,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&drainer_ctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	total_failed := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
		total_failed += ctxs[i].failed
	}

	total := num_threads * MSGS_PER_THREAD
	drop_pct := f64(total_failed) * 100.0 / f64(total)

	testing.expectf(
		t,
		drop_pct < 1.0,
		"Drop rate %.2f%% too high (%d/%d failed)",
		drop_pct,
		total_failed,
		total,
	)
}

@(test)
test_drainer_flush_not_starved :: proc(t: ^testing.T) {
	register_ring_test_types()
	ring := make_test_ring(16, 64 * 1024)
	testing.expect(t, ring != nil, "Ring should be created")
	defer destroy_connection_ring(ring)

	Flush_Drainer_Context :: struct {
		ring:          ^Connection_Ring,
		stop:          bool,
		flush_success: int,
		flush_skipped: int,
		recycled:      int,
	}

	flush_drainer_proc :: proc(data: rawptr) {
		ctx := cast(^Flush_Drainer_Context)data
		ring := ctx.ring

		for !sync.atomic_load(&ctx.stop) {
			if sync.atomic_load(&ring.batch_pending) != 0 {
				if sync.mutex_try_lock(&ring.batch_mutex) {
					sync.atomic_store(&ring.batch_pending, 0)
					batch_seal_locked(ring)
					sync.mutex_unlock(&ring.batch_mutex)
					ctx.flush_success += 1
				} else {
					ctx.flush_skipped += 1
				}
			}
			ctx.recycled += drainer_drain_ready(ring)
			for _ in 0 ..< 100 {
				intrinsics.cpu_relax()
			}
		}

		batch_flush(ring)
		ctx.recycled += drainer_drain_ready(ring)
	}

	MSGS_PER_THREAD :: 20_000
	num_threads := max(2, min(8, threads_act.get_cpu_count() - 1))

	fctx := Flush_Drainer_Context {
		ring = ring,
		stop = false,
	}
	drainer := thread.create_and_start_with_data(&fctx, flush_drainer_proc)

	ctxs := make([]Send_Ring_Context, num_threads)
	defer delete(ctxs)
	threads := make([]^thread.Thread, num_threads)
	defer delete(threads)
	for i in 0 ..< num_threads {
		ctxs[i] = Send_Ring_Context {
			ring      = ring,
			msg_count = MSGS_PER_THREAD,
			msg_type  = 2, // medium 256B
		}
		threads[i] = thread.create_and_start_with_data(
			&ctxs[i],
			send_ring_thread_proc,
		)
	}

	for i in 0 ..< num_threads {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	sync.atomic_store(&fctx.stop, true)
	thread.join(drainer)
	thread.destroy(drainer)

	total_sent := 0
	for i in 0 ..< num_threads {
		total_sent += ctxs[i].sent
	}

	total_flushes := fctx.flush_success + fctx.flush_skipped

	testing.expectf(
		t,
		total_sent == num_threads * MSGS_PER_THREAD,
		"All sends should succeed (got %d/%d)",
		total_sent,
		num_threads * MSGS_PER_THREAD,
	)

	testing.expectf(
		t,
		fctx.flush_success > 0,
		"Drainer never acquired batch_mutex (%d/%d), writers fully starving the IO thread",
		fctx.flush_success,
		total_flushes,
	)

	testing.expectf(
		t,
		fctx.recycled > 0,
		"Drainer should have recycled slots (recycled=%d)",
		fctx.recycled,
	)
}

@(private = "file")
pool_test_config :: Connection_Ring_Config {
	send_slot_count               = 4,
	send_slot_size                = 1024,
	recv_buffer_size              = 4096,
	tcp_nodelay                   = false,
	max_pool_rings                = 4,
	scale_up_contention_threshold = 2,
	scale_down_idle_seconds       = 1,
}

@(test)
test_pool_add_park_reuse :: proc(t: ^testing.T) {
	pool := make_connection_pool(5, pool_test_config)
	defer free(pool)

	ring0 := make_connection_ring(pool_test_config)
	defer destroy_connection_ring(ring0)
	ring0.pool = pool
	atomic_store_ring_ptr(&pool.rings[0], ring0)
	sync.atomic_store(&pool.ring_count, u32(1))

	ring1 := make_connection_ring(pool_test_config)
	defer destroy_connection_ring(ring1)

	testing.expect(t, pool_add_ring(pool, ring1), "add should succeed")
	testing.expect(t, pool_active_count(pool) == 2, "two active rings")
	testing.expect(t, ring1.pool == pool, "ring linked to pool")

	testing.expect(t, pool_remove_active(pool, ring1), "remove should succeed")
	testing.expect(
		t,
		pool_active_count(pool) == 1,
		"one active ring after remove",
	)
	testing.expect(
		t,
		!pool_remove_active(pool, ring0),
		"primary must never be removed",
	)

	pool_park(pool, ring1)
	testing.expect(t, pool.parked_count == 1, "ring parked")

	reused := pool_take_parked(pool)
	testing.expect(t, reused == ring1, "parked ring reused")
	testing.expect(t, pool.parked_count == 0, "parked list empty after reuse")
	testing.expect(
		t,
		pool_take_parked(pool) == nil,
		"empty parked list returns nil",
	)
}

@(test)
test_pool_pick_is_sticky_and_skips_fenced :: proc(t: ^testing.T) {
	pool := make_connection_pool(6, pool_test_config)
	defer free(pool)

	rings: [3]^Connection_Ring
	for i in 0 ..< 3 {
		rings[i] = make_connection_ring(pool_test_config)
		rings[i].state = .Ready
	}
	defer for i in 0 ..< 3 do destroy_connection_ring(rings[i])

	rings[0].pool = pool
	atomic_store_ring_ptr(&pool.rings[0], rings[0])
	sync.atomic_store(&pool.ring_count, u32(1))
	testing.expect(t, pool_add_ring(pool, rings[1]), "add ring 1")
	testing.expect(t, pool_add_ring(pool, rings[2]), "add ring 2")

	seen: [3]bool
	for key: u64 = 1; key <= 64; key += 1 {
		r := pool_pick_ring(pool, key)
		for i in 0 ..< 3 {
			if r == rings[i] do seen[i] = true
		}
		testing.expect(
			t,
			pool_pick_ring(pool, key) == r,
			"same key must pick the same ring",
		)
	}
	testing.expect(
		t,
		seen[0] && seen[1] && seen[2],
		"keys should spread across all rings",
	)

	testing.expect(
		t,
		pool_pick_ring(pool, 0) == rings[0],
		"keyless senders pin the primary",
	)

	sync.atomic_store(&rings[1].park_state, Ring_Park_State.Park_Asked)
	picked_asked := false
	for key: u64 = 1; key <= 64; key += 1 {
		if pool_pick_ring(pool, key) == rings[1] do picked_asked = true
	}
	testing.expect(
		t,
		picked_asked,
		"Park_Asked stays pickable until the fence flip",
	)

	sync.atomic_store(&rings[1].park_state, Ring_Park_State.Park_Fenced)
	for key: u64 = 1; key <= 64; key += 1 {
		testing.expect(
			t,
			pool_pick_ring(pool, key) != rings[1],
			"fenced ring must be skipped",
		)
	}
}

@(test)
test_pool_contention_sets_scale_request :: proc(t: ^testing.T) {
	pool := make_connection_pool(7, pool_test_config)
	defer free(pool)

	saved_key := g_thread_send_key
	defer g_thread_send_key = saved_key

	g_thread_send_key = 101
	for _ in 0 ..< 8 do pool_note_contention(pool)
	testing.expect(
		t,
		sync.atomic_load(&pool.scale_up_requested) == 0,
		"one sender must never trigger scale-up",
	)
	g_thread_send_key = 202
	pool_note_contention(pool)
	testing.expect(
		t,
		sync.atomic_load(&pool.scale_up_requested) == 0,
		"below threshold",
	)
	g_thread_send_key = 101
	pool_note_contention(pool)
	pool_note_contention(pool)
	testing.expect(
		t,
		sync.atomic_load(&pool.scale_up_requested) == 1,
		"threshold crossed",
	)
}

@(test)
test_park_decommit_and_reuse :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil do return
	defer destroy_connection_ring(ring)

	msg := make_test_msg(100)
	defer delete(msg)
	testing.expect(
		t,
		batch_append_message(ring, msg),
		"append before park should succeed",
	)
	batch_flush(ring)
	testing.expect(
		t,
		drainer_drain_ready(ring) == 1,
		"slot should drain before park",
	)

	ring_reset(ring)
	testing.expect(
		t,
		ring_decommit_buffers(ring),
		"an idle ring should decommit",
	)
	testing.expect(t, ring.buffers_decommitted, "decommit should be recorded")
	testing.expect(
		t,
		!ring_decommit_buffers(ring),
		"a decommitted ring must not decommit again",
	)

	testing.expect(t, ring_commit_buffers(ring), "recommit should succeed")
	testing.expect(t, !ring.buffers_decommitted, "recommit should be recorded")
	testing.expect(
		t,
		ring_commit_buffers(ring),
		"recommit on a committed ring is a no-op",
	)

	testing.expect(
		t,
		batch_append_message(ring, msg),
		"append after recommit should succeed",
	)
	batch_flush(ring)
	testing.expect(
		t,
		drainer_drain_ready(ring) == 1,
		"recommitted pages should carry traffic",
	)
}

@(test)
test_decommit_skips_discarded_writer :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil do return
	defer destroy_connection_ring(ring)

	dst, sid, ok, _ := batch_reserve(ring, 128, nil, 0)
	testing.expect(t, ok, "reserve failed")
	if !ok do return

	ring_reset(ring)
	testing.expect(
		t,
		sync.atomic_load(&ring.send_slots[sid].state) == .DISCARDED,
		"the outstanding writer's slot should be discarded",
	)
	testing.expect(
		t,
		!ring_decommit_buffers(ring),
		"must not decommit while a stranded writer holds a buffer pointer",
	)

	for i in 0 ..< len(dst) {
		dst[i] = 0
	}
	batch_commit(ring, sid)

	testing.expect(
		t,
		ring_decommit_buffers(ring),
		"decommit once the writer released",
	)
	testing.expect(t, ring_commit_buffers(ring), "recommit should succeed")
}

@(test)
test_trim_idle_send_and_reuse :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil do return
	defer destroy_connection_ring(ring)

	msg := make_test_msg(100)
	defer delete(msg)
	testing.expect(
		t,
		batch_append_message(ring, msg),
		"append before trim should succeed",
	)
	batch_flush(ring)
	testing.expect(
		t,
		drainer_drain_ready(ring) == 1,
		"slot should drain before trim",
	)

	testing.expect(
		t,
		ring_trim_send_buffer(ring),
		"an idle ring should trim its send buffer",
	)
	testing.expect(
		t,
		ring.batch_slot_idx == RING_BATCH_COLD,
		"trim should be recorded",
	)
	testing.expect(
		t,
		!ring_trim_send_buffer(ring),
		"a cold ring must not trim again",
	)

	testing.expect(
		t,
		batch_append_message(ring, msg),
		"append should rewarm a trimmed ring",
	)
	testing.expect(
		t,
		ring.batch_slot_idx != RING_BATCH_COLD,
		"reserve should have recommitted the send buffer",
	)
	batch_flush(ring)
	testing.expect(
		t,
		drainer_drain_ready(ring) == 1,
		"rewarmed pages should carry traffic",
	)
}

@(test)
test_trim_skips_busy_ring :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil do return
	defer destroy_connection_ring(ring)

	msg := make_test_msg(100)
	defer delete(msg)
	testing.expect(t, batch_append_message(ring, msg), "append failed")
	testing.expect(t, ring.batch_slot_idx >= 0, "batch should be open")
	testing.expect(
		t,
		!ring_trim_send_buffer(ring),
		"must not trim under an open batch",
	)

	batch_flush(ring)
	slot := &ring.send_slots[0]
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"slot should be READY",
	)
	testing.expect(
		t,
		!ring_trim_send_buffer(ring),
		"must not trim with an undrained READY slot",
	)

	dst, sid, ok, _ := batch_reserve(ring, 3200, nil, 0)
	testing.expect(t, ok, "reserve failed")
	if !ok do return
	testing.expect(
		t,
		!ring_trim_send_buffer(ring),
		"must not trim under an outstanding writer",
	)
	endian.put_u32(dst[0:4], .Little, u32(3200 - 4))
	batch_commit(ring, sid)
	testing.expect(
		t,
		drainer_drain_ready(ring) == 2,
		"both slots should drain",
	)

	testing.expect(
		t,
		ring_trim_send_buffer(ring),
		"trim should succeed once quiet",
	)
}

@(test)
test_fence_rewarms_trimmed_ring :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil do return
	defer destroy_connection_ring(ring)

	testing.expect(
		t,
		ring_trim_send_buffer(ring),
		"fresh idle ring should trim",
	)

	sync.mutex_lock(&ring.batch_mutex)
	appended := append_ring_fence_locked(ring, 1, false)
	sync.mutex_unlock(&ring.batch_mutex)
	testing.expect(
		t,
		appended,
		"fence append should rewarm and succeed on a trimmed ring",
	)
	testing.expect(
		t,
		ring.batch_slot_idx != RING_BATCH_COLD,
		"fence append should have recommitted",
	)

	slot := &ring.send_slots[0]
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"fence slot should be READY",
	)
	testing.expect(
		t,
		slot.length == u32(RING_FENCE_FRAME_SIZE),
		"fence frame should be the slot's only content",
	)
}

@(test)
test_pool_scale_up_skips_portless_peer :: proc(t: ^testing.T) {
	pool := make_connection_pool(11, pool_test_config)
	defer free(pool)

	ring := make_connection_ring(pool_test_config)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil do return
	defer destroy_connection_ring(ring)
	ring.pool = pool
	atomic_store_ring_ptr(&pool.rings[0], ring)
	sync.atomic_store(&pool.ring_count, u32(1))

	data: Connection_Actor_Data
	data.ring = ring
	data.peer_join_token = 12345
	data.peer_listen_port = 0

	testing.expect(
		t,
		!establish_pool_ring(&data),
		"scale-up toward a peer with no listen port must be refused",
	)
	testing.expect(
		t,
		pool_active_count(pool) == 1,
		"no ring should have been added",
	)
}

@(test)
test_pool_take_parked_recommits :: proc(t: ^testing.T) {
	pool := make_connection_pool(9, pool_test_config)
	defer free(pool)

	ring := make_connection_ring(pool_test_config)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil do return
	defer destroy_connection_ring(ring)

	testing.expect(
		t,
		ring_decommit_buffers(ring),
		"fresh ring should decommit",
	)
	pool_park(pool, ring)

	got := pool_take_parked(pool)
	testing.expect(t, got == ring, "parked ring should be returned")
	testing.expect(
		t,
		!ring.buffers_decommitted,
		"taking a parked ring must recommit its buffers",
	)
	ring.send_data_buffer[0] = 1
	ring.recv_buffer[0] = 1
}

@(test)
test_stale_promote_after_slot_lap_does_not_publish :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil {
		return
	}
	defer destroy_connection_ring(ring)

	dst, sid, ok, _ := batch_reserve(ring, 3200, nil, 0)
	testing.expect(t, ok, "first lap reserve failed")
	if !ok {
		return
	}
	endian.put_u32(dst[0:4], .Little, u32(3200 - 4))
	for i in 4 ..< len(dst) {
		dst[i] = 0xAA
	}

	slot := &ring.send_slots[sid]
	testing.expect(
		t,
		slot_state_kind(sync.atomic_load(&slot.state)) == .SEALED,
		"first lap should force-seal",
	)
	stale_sealed := sync.atomic_load(&slot.state)

	batch_commit(ring, sid)
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"first lap last commit promotes",
	)
	testing.expect(t, drainer_drain_ready(ring) == 1, "first lap should drain")

	for _ in 0 ..< 3 {
		fill, fill_sid, fill_ok, _ := batch_reserve(ring, 3200, nil, 0)
		testing.expect(t, fill_ok, "lap fill reserve failed")
		if !fill_ok {
			return
		}
		endian.put_u32(fill[0:4], .Little, u32(3200 - 4))
		batch_commit(ring, fill_sid)
		testing.expect(
			t,
			drainer_drain_ready(ring) == 1,
			"lap fill should drain",
		)
	}

	dst2, sid2, ok2, _ := batch_reserve(ring, 3200, nil, 0)
	testing.expect(t, ok2, "second lap reserve failed")
	if !ok2 {
		return
	}
	testing.expect(
		t,
		sid2 == sid,
		"second lap must land in the same physical slot",
	)
	endian.put_u32(dst2[0:4], .Little, u32(3200 - 4))
	testing.expect(
		t,
		slot_state_kind(sync.atomic_load(&slot.state)) == .SEALED,
		"second lap should force-seal",
	)
	testing.expect(
		t,
		sync.atomic_load(&slot.active_writers) == 1,
		"second lap writer should be outstanding",
	)

	batch_promote_sealed(ring, sid, stale_sealed)

	testing.expectf(
		t,
		!(sync.atomic_load(&slot.state) == .READY &&
			sync.atomic_load(&slot.active_writers) > 0),
		"a stale first-lap promote published a slot with an active writer, the consumer would drain the first lap's bytes again and free the slot under the writer: state=%v active_writers=%d",
		sync.atomic_load(&slot.state),
		sync.atomic_load(&slot.active_writers),
	)

	for i in 4 ..< len(dst2) {
		dst2[i] = 0xBB
	}
	batch_commit(ring, sid2)
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"the real last commit publishes",
	)
	testing.expect(
		t,
		sync.atomic_load(&slot.active_writers) == 0,
		"no writers remain",
	)
	data := slot_data(ring, sid)
	testing.expect(
		t,
		slot.length == 3200,
		"second lap length should be published",
	)
	testing.expect(
		t,
		data[3199] == 0xBB,
		"published bytes must be the second lap's",
	)
}

@(test)
test_commit_delayed_past_seal_does_not_publish :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil {
		return
	}
	defer destroy_connection_ring(ring)

	dst_a, sid_a, ok_a, _ := batch_reserve(ring, 100, nil, 0)
	testing.expect(t, ok_a, "first reserve failed")
	if !ok_a {
		return
	}
	endian.put_u32(dst_a[0:4], .Little, u32(100 - 4))
	slot := &ring.send_slots[sid_a]
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .WRITING,
		"batch should stay open",
	)

	old := sync.atomic_sub(&slot.active_writers, 1)
	testing.expect(
		t,
		old == 1,
		"the first writer's decrement should see itself as last",
	)

	dst_b, sid_b, ok_b, _ := batch_reserve(ring, 3200, nil, 0)
	testing.expect(t, ok_b, "second reserve failed")
	if !ok_b {
		return
	}
	testing.expect(
		t,
		sid_b == sid_a,
		"second reserve must extend the same batch slot",
	)
	testing.expect(
		t,
		slot_state_kind(sync.atomic_load(&slot.state)) == .SEALED,
		"second reserve should force-seal the batch",
	)
	testing.expect(
		t,
		sync.atomic_load(&slot.active_writers) == 1,
		"the second writer should be outstanding",
	)

	batch_commit_finish(ring, sid_a)

	testing.expectf(
		t,
		slot_state_kind(sync.atomic_load(&slot.state)) == .SEALED,
		"a commit delayed past the seal published the slot while the sealing writer is still copying: state_word=%d active_writers=%d",
		u32(sync.atomic_load(&slot.state)),
		sync.atomic_load(&slot.active_writers),
	)

	endian.put_u32(dst_b[0:4], .Little, u32(3200 - 4))
	batch_commit(ring, sid_b)
	testing.expect(
		t,
		sync.atomic_load(&slot.state) == .READY,
		"the true last commit publishes",
	)
	testing.expect(
		t,
		sync.atomic_load(&slot.active_writers) == 0,
		"no writers remain",
	)
	testing.expect(
		t,
		slot.length == 3300,
		"both frames should be in the published slot",
	)
	testing.expect(
		t,
		drainer_drain_ready(ring) == 1,
		"the published slot drains",
	)
}

@(test)
test_ring_reset_keeps_outstanding_writer_count :: proc(t: ^testing.T) {
	ring := make_test_ring(4, 4096)
	testing.expect(t, ring != nil, "could not create the ring")
	if ring == nil {
		return
	}
	defer destroy_connection_ring(ring)

	dst, sid, ok, _ := batch_reserve(ring, 128, nil, 0)
	testing.expect(t, ok, "reserve failed")
	if !ok {
		return
	}
	for i in 0 ..< len(dst) {
		dst[i] = 0
	}

	testing.expect(
		t,
		sync.atomic_load(&ring.send_slots[sid].active_writers) == 1,
		"the reserve should be counted",
	)

	ring_reset(ring)

	testing.expectf(
		t,
		sync.atomic_load(&ring.send_slots[sid].active_writers) == 1,
		"ring_reset dropped an outstanding writer's count, so its commit will underflow: active_writers is %d",
		sync.atomic_load(&ring.send_slots[sid].active_writers),
	)

	testing.expect(
		t,
		sync.atomic_load(&ring.send_slots[sid].state) == .DISCARDED,
		"a slot with an outstanding writer must be discarded, not freed for reuse",
	)

	batch_commit(ring, sid)

	testing.expectf(
		t,
		sync.atomic_load(&ring.send_slots[sid].active_writers) == 0,
		"after the outstanding writer commits the count should be back to zero, got %d",
		sync.atomic_load(&ring.send_slots[sid].active_writers),
	)
	testing.expect(
		t,
		sync.atomic_load(&ring.send_slots[sid].state) == .FREE,
		"the last writer on a discarded slot should release it for reuse",
	)
}

@(test)
test_ring_posts_no_recv_after_a_recv_error :: proc(t: ^testing.T) {
	expect_no_recv_after_recv_end(t, net.TCP_Recv_Error.Connection_Closed)
}

@(test)
test_ring_posts_no_recv_after_the_peer_closes :: proc(t: ^testing.T) {
	expect_no_recv_after_recv_end(t, nil)
}

expect_no_recv_after_recv_end :: proc(t: ^testing.T, err: net.Recv_Error) {
	loop_err := nbio.acquire_thread_event_loop()
	if !testing.expectf(t, loop_err == nil, "No event loop: %v", loop_err) do return
	defer nbio.release_thread_event_loop()

	listener, listen_err := net.listen_tcp(
		{address = net.IP4_Loopback, port = 0},
	)
	if !testing.expectf(t, listen_err == nil, "Listen failed: %v", listen_err) do return
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	client, dial_err := net.dial_tcp(endpoint)
	if !testing.expectf(t, dial_err == nil, "Dial failed: %v", dial_err) do return
	defer net.close(client)
	associate_err := nbio.associate_socket(client)
	if !testing.expectf(t, associate_err == nil, "Associate failed: %v", associate_err) do return

	ring := make_test_ring(4, 4096)
	defer destroy_connection_ring(ring)
	ring.tcp_socket = client
	sync.atomic_store(&ring.io_stop, 1)

	ended: nbio.Operation
	ended.type = .Recv
	ended.recv.err = err
	nbio_recv_callback(&ended, ring)
	submit_nbio_recv(ring)

	posted := ring.pending_recv != nil
	ring_cancel_recv(ring)
	testing.expect(
		t,
		!posted,
		"A ring whose recv ended should post no further recv",
	)
}

@(test)
test_ring_takes_no_bytes_after_its_in_flight_recv_is_cancelled :: proc(
	t: ^testing.T,
) {
	loop_err := nbio.acquire_thread_event_loop()
	if !testing.expectf(t, loop_err == nil, "No event loop: %v", loop_err) do return
	defer nbio.release_thread_event_loop()

	ring := make_test_ring(4, 4096)
	defer destroy_connection_ring(ring)
	client, peer, connected := connect_ring_socket(t, ring)
	if !connected do return
	defer net.close(client)
	defer net.close(peer)
	if !associate_ring_socket(t, ring) do return

	submit_nbio_recv(ring)
	if !testing.expect(t, ring.pending_recv != nil, "a recv should be in flight") do return

	ring_cancel_recv(ring)
	expect_ring_takes_no_bytes(t, ring, client, peer, "cancelled")
}

@(test)
test_ring_posts_no_recv_after_its_recv_is_cancelled :: proc(t: ^testing.T) {
	loop_err := nbio.acquire_thread_event_loop()
	if !testing.expectf(t, loop_err == nil, "No event loop: %v", loop_err) do return
	defer nbio.release_thread_event_loop()

	ring := make_test_ring(4, 4096)
	defer destroy_connection_ring(ring)
	client, peer, connected := connect_ring_socket(t, ring)
	if !connected do return
	defer net.close(client)
	defer net.close(peer)
	if !associate_ring_socket(t, ring) do return

	submit_nbio_recv(ring)
	ring_cancel_recv(ring)
	submit_nbio_recv(ring)

	posted := ring.pending_recv != nil
	ring_cancel_recv(ring)
	testing.expect(
		t,
		!posted,
		"A ring whose recv was cancelled should post no further recv",
	)
}

connect_ring_socket :: proc(
	t: ^testing.T,
	ring: ^Connection_Ring,
) -> (
	client: net.TCP_Socket,
	peer: net.TCP_Socket,
	ok: bool,
) {
	listener, listen_err := net.listen_tcp(
		{address = net.IP4_Loopback, port = 0},
	)
	if !testing.expectf(t, listen_err == nil, "Listen failed: %v", listen_err) do return
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	dial_err: net.Network_Error
	client, dial_err = net.dial_tcp(endpoint)
	if !testing.expectf(t, dial_err == nil, "Dial failed: %v", dial_err) do return
	accept_err: net.Accept_Error
	peer, _, accept_err = net.accept_tcp(listener)
	if !testing.expectf(
		t,
		accept_err == nil,
		"Accept failed: %v",
		accept_err,
	) {
		net.close(client)
		return
	}
	ring.tcp_socket = client
	return client, peer, true
}

associate_ring_socket :: proc(t: ^testing.T, ring: ^Connection_Ring) -> bool {
	err := nbio.associate_socket(ring.tcp_socket)
	return testing.expectf(t, err == nil, "Associate failed: %v", err)
}

expect_ring_takes_no_bytes :: proc(
	t: ^testing.T,
	ring: ^Connection_Ring,
	client: net.TCP_Socket,
	peer: net.TCP_Socket,
	what: string,
) {
	testing.expectf(
		t,
		ring.pending_recv == nil,
		"%s: the cancelled recv's callback should have run",
		what,
	)
	payload := [?]u8{1, 2, 3, 4, 5, 6, 7, 8}
	_, send_err := net.send_tcp(peer, payload[:])
	testing.expectf(t, send_err == nil, "Send failed: %v", send_err)

	blocking_err := net.set_blocking(client, true)
	if !testing.expectf(t, blocking_err == nil, "set_blocking failed: %v", blocking_err) do return
	timeout_err := net.set_option(
		client,
		.Receive_Timeout,
		RECV_CANCEL_TIMEOUT,
	)
	if !testing.expectf(t, timeout_err == nil, "set_option failed: %v", timeout_err) do return
	received: [len(payload)]u8
	got: int
	for got < len(payload) {
		n, recv_err := net.recv_tcp(client, received[got:])
		if !testing.expectf(t, recv_err == nil && n > 0, "%s: the client never received the peer's bytes: %v", what, recv_err) do return
		got += n
	}
	tick_err := nbio.tick(TICK_IDLE_TIMEOUT)
	testing.expectf(t, tick_err == nil, "%s: tick failed: %v", what, tick_err)

	testing.expectf(
		t,
		ring.recv_write_pos == 0,
		"%s: a handed-off ring should take no bytes",
		what,
	)
	for b in ring.recv_buffer[:len(payload)] {
		if !testing.expectf(t, b == 0, "%s: recv_buffer was written", what) do break
	}
}

@(test)
test_parked_ring_takes_no_bytes_with_a_recv_in_flight :: proc(t: ^testing.T) {
	loop_err := nbio.acquire_thread_event_loop()
	if !testing.expectf(t, loop_err == nil, "No event loop: %v", loop_err) do return
	defer nbio.release_thread_event_loop()

	ring := make_test_ring(4, 4096)
	defer destroy_connection_ring(ring)
	client, peer, connected := connect_ring_socket(t, ring)
	if !connected do return
	defer net.close(client)
	defer net.close(peer)
	if !associate_ring_socket(t, ring) do return

	ring.io_owner = 1
	ring.park_half_closed = true
	sync.atomic_store(&ring.recv_closed, u32(1))
	sync.atomic_store(&ring.park_state, Ring_Park_State.Park_Fenced)
	submit_nbio_recv(ring)
	if !testing.expect(t, ring.pending_recv != nil, "a recv should be in flight") do return

	io_service_parking_ring(nil, ring, .Park_Fenced)

	testing.expect(
		t,
		sync.atomic_load(&ring.park_state) == .Park_Acked,
		"the ring should be acked as parked",
	)
	expect_ring_takes_no_bytes(t, ring, client, peer, "parked")
}

@(test)
test_exiting_io_loop_hands_off_rings_with_recvs_in_flight :: proc(
	t: ^testing.T,
) {
	loop_err := nbio.acquire_thread_event_loop()
	if !testing.expectf(t, loop_err == nil, "No event loop: %v", loop_err) do return
	defer nbio.release_thread_event_loop()

	pool := make_connection_pool(8, pool_test_config)
	defer free(pool)
	primary := make_connection_ring(pool_test_config)
	defer destroy_connection_ring(primary)
	owned := make_connection_ring(pool_test_config)
	defer destroy_connection_ring(owned)
	primary.pool = pool
	owned.pool = pool
	atomic_store_ring_ptr(&pool.rings[0], primary)
	sync.atomic_store(&pool.ring_count, u32(1))
	testing.expect(t, pool_add_ring(pool, owned), "add the owned ring")

	conn_pid := PID(1)
	primary_client, primary_peer, primary_connected := connect_ring_socket(
		t,
		primary,
	)
	if !primary_connected do return
	defer net.close(primary_client)
	defer net.close(primary_peer)
	owned_client, owned_peer, owned_connected := connect_ring_socket(t, owned)
	if !owned_connected do return
	defer net.close(owned_client)
	defer net.close(owned_peer)
	if !associate_ring_socket(t, owned) do return

	owned.state = .Ready
	sync.atomic_store(&owned.io_owner, u64(conn_pid))
	submit_nbio_recv(owned)
	if !testing.expect(t, owned.pending_recv != nil, "a recv should be in flight") do return

	sync.atomic_store(&primary.io_stop, 1)
	ctx := IO_Context {
		ring      = primary,
		conn_pid  = conn_pid,
		allocator = context.allocator,
		logger    = context.logger,
	}
	nbio_io_loop(&ctx)

	testing.expect(
		t,
		sync.atomic_load(&owned.io_owner) == 0,
		"the owned ring should be released",
	)
	expect_ring_takes_no_bytes(
		t,
		primary,
		primary_client,
		primary_peer,
		"exited primary",
	)
	expect_ring_takes_no_bytes(
		t,
		owned,
		owned_client,
		owned_peer,
		"released pool ring",
	)
}
