package actod

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"

PANIC_MESSAGE_BUF_SIZE :: 512

@(private)
diagnostic_logger :: proc(current: log.Logger) -> log.Logger {
	if current.procedure == nil ||
	   current.procedure == runtime.default_logger_proc {
		return NODE.logger
	}
	return current
}

@(private)
panic_at :: proc(
	loc: runtime.Source_Code_Location,
	format: string,
	args: ..any,
) -> ! {
	context.logger = diagnostic_logger(context.logger)
	message := fmt.tprintf(format, ..args)
	log.fatal(message, location = loc)
	panic(message, loc)
}

@(private)
config_origin :: proc(loc: runtime.Source_Code_Location) -> string {
	if loc.file_path == "" do return ""
	return fmt.tprintf(" (config built at %s:%d)", loc.file_path, loc.line)
}

when ODIN_TEST {
	actor_origin_looked_up_hook: proc(pid: PID)
}

@(private)
actor_origin :: proc(pid: PID) -> string {
	reclaim_pin()
	defer reclaim_unpin()

	actor_ptr, active := get(&NODE.actor_registry, pid)
	if !active || actor_ptr == nil do return fmt.tprintf("PID %v (no longer registered)", pid)

	when ODIN_TEST {if actor_origin_looked_up_hook != nil do actor_origin_looked_up_hook(pid)}

	actor := cast(^Actor)actor_ptr
	name := load_published_name(actor)
	if actor.spawn_loc.file_path == "" do return fmt.tprintf("'%s' (PID %v)", name, pid)
	return fmt.tprintf(
		"'%s' (PID %v, spawned at %s:%d)",
		name,
		pid,
		actor.spawn_loc.file_path,
		actor.spawn_loc.line,
	)
}

@(private)
Actor_File_Logger :: struct {
	file_logger: log.Logger,
	file_handle: ^os.File,
	ident_str:   string,
}

@(private)
Actor_Logger_Data :: struct {
	console_logger: log.Logger,
	console_data:   log.File_Console_Logger_Data,
	log_config:     Log_Config,
	name:           string,
	pid:            PID,
	is_node:        bool,
}

@(private, thread_local)
current_actor_context: ^Actor_Context
@(private, thread_local)
current_actor_file_logger: ^Actor_File_Logger

@(private)
actor_system_allocator: runtime.Allocator

get_system_allocator :: #force_inline proc() -> runtime.Allocator {
	if actor_system_allocator.procedure == nil do actor_system_allocator = runtime.heap_allocator()
	return actor_system_allocator
}

@(thread_local)
spawning_blocking_child: bool

@(thread_local)
spawning_node_actor: bool

@(private)
make_logger :: proc(config: Log_Config) -> log.Logger {
	actor_system_allocator = runtime.heap_allocator()
	when ODIN_TEST do actor_system_allocator = counted_system_allocator(actor_system_allocator)
	NODE.logger_data = new(Actor_Logger_Data, actor_system_allocator)

	NODE.logger_data.log_config = config
	NODE.logger_data.is_node = true

	NODE.logger_data.console_logger = log.create_console_logger(
		lowest = config.level,
		opt = config.console_opts,
		ident = NODE.name,
		allocator = actor_system_allocator,
	)

	if config.enable_file do os.make_directory(config.log_path)

	return log.Logger {
		procedure = actor_logger_proc,
		data = NODE.logger_data,
		lowest_level = config.level,
		options = config.console_opts,
	}
}

cleanup_logger_and_context :: proc() {
	if NODE.logger_data != nil {
		if NODE.logger_data.log_config.custom_flush != nil {
			NODE.logger_data.log_config.custom_flush()
		}
		log.destroy_console_logger(
			NODE.logger_data.console_logger,
			actor_system_allocator,
		)
		free(NODE.logger_data, actor_system_allocator)
		NODE.logger_data = nil
		NODE.logger = {}
	}

	if current_actor_context != nil {
		cleanup_actor_context(current_actor_context)
		current_actor_context = nil
	}
}

@(private)
actor_logger_proc :: proc(
	logger_data: rawptr,
	level: log.Level,
	text: string,
	options: log.Options,
	location := #caller_location,
) {
	data := cast(^Actor_Logger_Data)logger_data
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	final_text: string
	if data.is_node {
		final_text = fmt.tprintf(
			"[actod|%s] %s",
			NODE.config.network.port > 0 ? fmt.tprint(NODE.config.network.port) : "local",
			text,
		)
	} else {
		final_text = fmt.tprintf("[%s|%s] %s", data.name, data.pid, text)
	}

	data.console_logger.procedure(
		data.console_logger.data,
		level,
		final_text,
		options,
		location,
	)

	if current_actor_file_logger != nil &&
	   current_actor_file_logger.file_logger.procedure != nil {
		file_options := options - {.Terminal_Color}
		current_actor_file_logger.file_logger.procedure(
			current_actor_file_logger.file_logger.data,
			level,
			final_text,
			file_options,
			location,
		)
	}

	if data.log_config.custom_logger != nil {
		data.log_config.custom_logger(level, final_text, location)
	}
}

@(private)
setup_actor_context :: proc(
	pid: PID,
	name: string,
	config: Log_Config = NODE.config.actor_config.logging,
	actor_allocator: mem.Allocator,
	preallocated: ^Actor_Context = nil,
) -> (
	log.Logger,
	^Actor_Context,
) {
	actor_ctx := preallocated
	if actor_ctx == nil do actor_ctx = new(Actor_Context, actor_allocator)
	actor_ctx.pid = pid
	actor_ctx.name = name

	actor_ctx.subscriptions = make([dynamic]Subscription, actor_allocator)
	actor_ctx.topic_subscriptions = make(
		[dynamic]Topic_Subscription,
		actor_allocator,
	)
	actor_ctx.used_timers = false
	actor_ctx.pending_asks = make(map[u64]Pending_Ask, actor_allocator)
	actor_ctx.timer_asks = make(map[u32]u64, actor_allocator)
	actor_ctx.stats.messages_received = 0
	actor_ctx.stats.messages_sent = 0
	actor_ctx.stats.received = Traffic_Recorder {
		allocator = actor_allocator,
	}
	actor_ctx.stats.sent = Traffic_Recorder {
		allocator = actor_allocator,
	}
	actor_ctx.stats.received_from = nil
	actor_ctx.stats.sent_to = nil
	actor_ctx.stats.start_time = now()
	actor_ctx.stats.max_mailbox_size = 0

	current_actor_context = actor_ctx

	if config.enable_file {
		os.make_directory(config.log_path)
		file_logger := new(Actor_File_Logger, actor_allocator)
		file_logger.file_handle = nil

		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		filename := strings.concatenate(
			[]string{config.log_path, "/", name, "-", fmt.tprint(pid), ".log"},
			context.temp_allocator,
		)

		handle, err := os.open(
			filename,
			os.O_CREATE | os.O_WRONLY | os.O_APPEND,
			os.perm_number(0o666),
		)

		if err == os.ERROR_NONE {
			file_logger.file_handle = handle

			if name == NODE.name || pid == NODE.pid {
				port_str :=
					NODE.config.network.port > 0 ? fmt.tprint(NODE.config.network.port) : "local"
				file_logger.ident_str = fmt.aprintf(
					"[actod|%s]",
					port_str,
					allocator = actor_allocator,
				)
			} else {
				file_logger.ident_str = fmt.aprintf(
					"[%s|%s]",
					name,
					pid,
					allocator = actor_allocator,
				)
			}

			file_logger.file_logger = log.create_file_logger(
				handle,
				config.level,
				config.file_opts,
				file_logger.ident_str,
				actor_allocator,
			)

			current_actor_file_logger = file_logger

			header := fmt.tprintf(
				"\n\n=== Actor Log Started: %s (PID: %v) ===\n\n",
				name,
				pid,
			)
			os.write_string(handle, header)
		} else {
			fmt.eprintln(
				"Failed to create log file for actor:",
				name,
				"Error:",
				err,
			)
			current_actor_file_logger = nil
		}
	}

	actor_log_data := &actor_ctx.logger_data
	actor_log_data.console_data = log.File_Console_Logger_Data {
		ident = NODE.name,
	}
	actor_log_data.console_logger = log.Logger {
		log.console_logger_proc,
		&actor_log_data.console_data,
		config.level,
		config.console_opts,
	}
	actor_log_data.log_config = config
	actor_log_data.name = actor_ctx.name
	actor_log_data.pid = pid
	actor_log_data.is_node = (name == NODE.name || pid == NODE.pid)

	return log.Logger {
			procedure = actor_logger_proc,
			data = actor_log_data,
			lowest_level = config.level,
			options = config.console_opts,
		},
		actor_ctx
}

@(private)
cleanup_actor_context :: proc(actor_ctx: ^Actor_Context) {
	if current_actor_context != actor_ctx do return

	if context.logger.data != nil {
		logger_data := cast(^Actor_Logger_Data)context.logger.data
		if logger_data.log_config.custom_flush != nil do logger_data.log_config.custom_flush()
	}

	if current_actor_file_logger != nil {
		if current_actor_file_logger.file_handle != nil {
			footer := fmt.tprintf("\n=== Actor Log Ended ===\n")
			os.write_string(current_actor_file_logger.file_handle, footer)
			os.flush(current_actor_file_logger.file_handle)
			os.close(current_actor_file_logger.file_handle)
		}
	}

	current_actor_context = nil
	current_actor_file_logger = nil
}

is_log_level_enabled :: proc(level: log.Level) -> bool {
	return context.logger.lowest_level <= level
}

set_log_level :: proc(level: log.Level) {
	if NODE.logger_data != nil {
		NODE.logger_data.console_logger.lowest_level = level
		NODE.logger_data.log_config.level = level
	}
	context.logger.lowest_level = level
}

get_current_log_config :: proc() -> Log_Config {
	if NODE.logger_data != nil do return NODE.logger_data.log_config
	return NODE.config.actor_config.logging
}
