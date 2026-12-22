package integration

import "core:testing"

test_no_two_tests_share_a_port :: proc(t: ^testing.T) {
	owners := make(map[int]string, context.temp_allocator)
	for entry, index in ALL_TESTS {
		for offset in 0 ..< TEST_PORT_WIDTH {
			port := first_port_of_test(index) + offset
			owner, taken := owners[port]
			expectf(
				t,
				!taken,
				"%s and %s both own port %d",
				owner,
				entry.name,
				port,
			)
			owners[port] = entry.name
		}
	}
}

test_a_port_outside_the_tests_own_range_is_refused :: proc(t: ^testing.T) {
	test_port(TEST_PORT_WIDTH)
}
