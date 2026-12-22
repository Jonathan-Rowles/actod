#+build linux, darwin, freebsd, openbsd, netbsd
package shared

import "core:fmt"
import "core:os"

print_port_holder :: proc(port: int) {
	lsof_desc := os.Process_Desc {
		command = []string{"lsof", "-nP", fmt.tprintf("-iTCP:%d", port)},
		stdout  = os.stderr,
		stderr  = os.stderr,
	}
	lsof_proc, lsof_err := os.process_start(lsof_desc)
	if lsof_err == nil {
		_, _ = os.process_wait(lsof_proc)
	}
}
