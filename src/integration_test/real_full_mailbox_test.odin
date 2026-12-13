package integration

import "../actod"
import "core:log"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

Mailbox_Fill :: struct {
	n: int,
}

Real_Full_Data :: struct {
	entered: ^sync.Sema,
	release: ^sync.Sema,
}

Real_Full_Behaviour :: actod.Actor_Behaviour(Real_Full_Data) {
	handle_message = real_full_handle_message,
}

real_full_handle_message :: proc(
	data: ^Real_Full_Data,
	from: actod.PID,
	msg: any,
) {
	fill, is_fill := msg.(Mailbox_Fill)
	if !is_fill || fill.n != 0 do return
	sync.sema_post(data.entered)
	sync.sema_wait_with_timeout(data.release, 30 * time.Second)
}

Failed_Send_Tap :: struct {
	previous: log.Logger,
	line:     string,
	level:    log.Level,
}

failed_send_tap_proc :: proc(
	data: rawptr,
	level: log.Level,
	text: string,
	options: log.Options,
	location := #caller_location,
) {
	tap := cast(^Failed_Send_Tap)data
	if tap.line == "" && strings.contains(text, "send of ") {
		tap.line = strings.clone(text)
		tap.level = level
	}
	if tap.previous.procedure != nil {
		tap.previous.procedure(
			tap.previous.data,
			level,
			text,
			options,
			location,
		)
	}
}

test_a_send_to_a_real_full_mailbox_names_the_message_type :: proc(
	t: ^testing.T,
) {
	reset_test_state()

	entered, release: sync.Sema
	pid, spawned := actod.spawn(
		"real-full-mailbox-receiver",
		Real_Full_Data{entered = &entered, release = &release},
		Real_Full_Behaviour,
		actod.make_actor_config(use_dedicated_os_thread = true),
	)
	if !expect(t, spawned, "Failed to spawn the receiver") do return

	expect(
		t,
		actod.send_message(pid, Mailbox_Fill{n = 0}) == .OK,
		"Failed to send the message that holds the handler",
	)
	expect(
		t,
		sync.sema_wait_with_timeout(&entered, 5 * time.Second),
		"the receiver never entered its handler",
	)

	tap := Failed_Send_Tap {
		previous = context.logger,
	}
	defer delete(tap.line)
	context.logger = log.Logger {
		procedure    = failed_send_tap_proc,
		data         = &tap,
		lowest_level = .Debug,
		options      = tap.previous.options,
	}

	backlogged := false
	for n in 1 ..= actod.DEFAULT_MAIL_BOX_SIZE + 8 {
		if actod.send_message(pid, Mailbox_Fill{n = n}) ==
		   .RECEIVER_BACKLOGGED {
			backlogged = true
			break
		}
	}
	context.logger = tap.previous
	sync.sema_post(&release)

	expect(t, backlogged, "a full mailbox must return RECEIVER_BACKLOGGED")
	expect(
		t,
		strings.contains(tap.line, "Mailbox_Fill"),
		"the failed-send line must name the message type",
	)
	expect(
		t,
		strings.contains(tap.line, "made no progress"),
		"a receiver that drained nothing must not be called draining",
	)
	expect_value(t, tap.level, log.Level.Error)

	_ = actod.send_message(pid, actod.Terminate{reason = .NORMAL})
}
