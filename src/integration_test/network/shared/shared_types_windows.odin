#+build windows
package shared

import "core:fmt"
import "core:os"

print_port_holder :: proc(port: int) {
	query_desc := os.Process_Desc {
		command = []string {
			"powershell",
			"-Command",
			fmt.tprintf(
				"Get-NetTCPConnection -LocalPort %d -ErrorAction SilentlyContinue | Select-Object LocalPort, State, OwningProcess",
				port,
			),
		},
		stdout  = os.stderr,
		stderr  = os.stderr,
	}
	query_proc, query_err := os.process_start(query_desc)
	if query_err == nil {
		_, _ = os.process_wait(query_proc)
	}
}
