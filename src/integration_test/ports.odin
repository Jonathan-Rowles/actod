package integration

import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "network/shared"

TEST_PORTS_FIRST :: 20480
TEST_PORTS_END :: 32768
SUITE_PORT_BLOCK :: 2048
TEST_PORT_WIDTH :: 4
SUITE_PORT_BLOCK_ENV :: "ACTOD_TEST_PORT_BLOCK"

@(private)
suite_port_block: int

@(private)
current_test_index: int

test_port_range :: proc() -> int {
	return first_port_of_test(current_test_index)
}

first_port_of_test :: proc(index: int) -> int {
	return claimed_port_block() + (index + 1) * TEST_PORT_WIDTH
}

test_port :: proc(offset: int, loc := #caller_location) -> int {
	fmt.assertf(
		offset >= 0 && offset < TEST_PORT_WIDTH,
		"test port %d is outside the test's own %d ports",
		offset,
		TEST_PORT_WIDTH,
		loc = loc,
	)
	return test_base_port + offset
}

claimed_port_block :: proc() -> int {
	if suite_port_block != 0 do return suite_port_block

	value, inherited := os.lookup_env(
		SUITE_PORT_BLOCK_ENV,
		context.temp_allocator,
	)
	if !inherited {
		suite_port_block = claim_port_block()
		return suite_port_block
	}

	block, parsed := strconv.parse_int(value)
	fmt.assertf(parsed, "%s is not a port: %q", SUITE_PORT_BLOCK_ENV, value)
	suite_port_block = block
	return suite_port_block
}

claim_port_block :: proc() -> int {
	used := (len(ALL_TESTS) + 1) * TEST_PORT_WIDTH
	fmt.assertf(
		used <= SUITE_PORT_BLOCK,
		"%d tests need %d ports, more than a suite's block of %d",
		len(ALL_TESTS),
		used,
		SUITE_PORT_BLOCK,
	)

	for block := TEST_PORTS_FIRST;
	    block < TEST_PORTS_END;
	    block += SUITE_PORT_BLOCK {
		claim, err := shared.listen_on_loopback(block)
		if err != nil do continue
		if ports_free(block + 1, block + used) do return block
		net.close(claim)
	}

	fmt.panicf(
		"No free block of %d ports from %d to %d",
		SUITE_PORT_BLOCK,
		TEST_PORTS_FIRST,
		TEST_PORTS_END,
	)
}

@(private = "file")
ports_free :: proc(from, to: int) -> bool {
	for port in from ..< to {
		sock, err := shared.listen_on_loopback(port)
		if err != nil do return false
		net.close(sock)
	}
	return true
}
