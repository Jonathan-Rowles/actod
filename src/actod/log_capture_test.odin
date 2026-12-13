package actod

import "core:log"
import "core:strings"

@(private)
Captured_Line :: struct {
	text:  string,
	level: log.Level,
}

@(private)
capture_line_proc :: proc(
	data: rawptr,
	level: log.Level,
	text: string,
	options: log.Options,
	location := #caller_location,
) {
	line := cast(^Captured_Line)data
	joined := strings.concatenate({line.text, text, "\n"})
	delete(line.text)
	line.text = joined
	line.level = level
}

@(private)
capture_line :: proc(line: ^Captured_Line) -> log.Logger {
	return log.Logger {
		procedure = capture_line_proc,
		data = line,
		lowest_level = .Debug,
	}
}
