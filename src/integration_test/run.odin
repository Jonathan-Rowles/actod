package integration

import _ "../../encryption"
import "../actod"
import "../pkgs/threads_act"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "network/shared"

running_test_binary :: proc() -> string {
	path, err := os.get_executable_path(context.temp_allocator)
	fmt.assertf(err == nil, "cannot find the running test binary: %v", err)
	return path
}

Test_Entry :: struct {
	name:                  string,
	test_proc:             proc(t: ^testing.T),
	node_name:             string,
	is_networked:          bool,
	worker_count:          int,
	hot_reload_dev:        bool,
	hot_reload_watch_path: string,
	enable_encryption:     bool,
	expects_error_logs:    bool,
	expects_panic:         string,
	sim_mode:              bool,
	expected_stderr:       string,
}

ALL_TESTS :: []Test_Entry {
	// Core actor tests
	{
		name = "test_on_wake_interrupts_foreign_wait",
		test_proc = test_on_wake_interrupts_foreign_wait,
	},
	{
		name = "test_pooled_actor_with_on_idle_fails_to_spawn",
		test_proc = test_pooled_actor_with_on_idle_fails_to_spawn,
		expects_error_logs = true,
	},
	{
		name = "test_same_type_name_in_two_packages",
		test_proc = test_same_type_name_in_two_packages,
	},
	{
		name = "test_request_reply_pattern",
		test_proc = test_request_reply_pattern,
	},
	{name = "test_ask_reply_roundtrip", test_proc = test_ask_reply_roundtrip},
	{
		name = "test_ask_timeout_and_late_reply",
		test_proc = test_ask_timeout_and_late_reply,
	},
	{name = "test_pipeline_pattern", test_proc = test_pipeline_pattern},
	{name = "test_broadcast_pattern", test_proc = test_broadcast_pattern},
	{
		name = "test_concurrent_actor_operations",
		test_proc = test_concurrent_actor_operations,
		worker_count = ALL_CORES_WORKERS,
	},
	{
		name = "test_observer_memory_flat_across_collection_ticks",
		test_proc = test_observer_memory_flat_across_collection_ticks,
	},
	{
		name = "test_actor_traffic_memory_flat_while_observer_never_collects",
		test_proc = test_actor_traffic_memory_flat_while_observer_never_collects,
	},
	{
		name = "test_stress_message_throughput",
		test_proc = test_stress_message_throughput,
		worker_count = ALL_CORES_WORKERS,
	},
	{
		name = "test_worker_contention",
		test_proc = test_worker_contention,
		worker_count = 2,
	},
	{
		name = "test_sim_observer_broadcast_leaves_a_quarter_of_its_stack_spare",
		test_proc = test_sim_observer_broadcast_leaves_a_quarter_of_its_stack_spare,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_pump_basic",
		test_proc = test_sim_pump_basic,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_virtual_timer",
		test_proc = test_sim_virtual_timer,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_timer_registry_keeps_no_memory_in_an_actor_slot",
		test_proc = test_sim_timer_registry_keeps_no_memory_in_an_actor_slot,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_node_clock_steps_to_each_due_timer",
		test_proc = test_sim_node_clock_steps_to_each_due_timer,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_node_clock_refuses_a_backward_set",
		test_proc = test_sim_node_clock_refuses_a_backward_set,
		sim_mode = true,
		worker_count = 2,
		expects_error_logs = true,
	},
	{
		name = "test_sim_node_clock_refuses_a_first_set_after_a_timer_is_armed",
		test_proc = test_sim_node_clock_refuses_a_first_set_after_a_timer_is_armed,
		sim_mode = true,
		worker_count = 2,
		expects_error_logs = true,
	},
	{
		name = "test_sim_yield_holding_a_temp_guard_fails_the_run",
		test_proc = test_sim_yield_holding_a_temp_guard_fails_the_run,
		sim_mode = true,
		worker_count = 2,
		expects_error_logs = true,
		expects_panic = SIM_GUARDED_YIELD_PANIC,
	},
	{
		name = "test_sim_yield_with_its_temp_guard_ignored_in_a_coroutine_runs_on",
		test_proc = test_sim_yield_with_its_temp_guard_ignored_in_a_coroutine_runs_on,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_sender_parked_on_another_workers_full_mailbox_holds_no_reclaim_pin",
		test_proc = test_sim_sender_parked_on_another_workers_full_mailbox_holds_no_reclaim_pin,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_seeded_determinism",
		test_proc = test_sim_seeded_determinism,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_two_nodes",
		test_proc = test_sim_two_nodes,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_pin_held_across_bind_protects_other_node",
		test_proc = test_sim_pin_held_across_bind_protects_other_node,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_virtual_transport",
		test_proc = test_sim_virtual_transport,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_mesh_basic",
		test_proc = test_sim_mesh_basic,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_connection_reconnects_with_its_arena_exhausted",
		test_proc = test_sim_connection_reconnects_with_its_arena_exhausted,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_that_dials_itself_stops_redialing",
		test_proc = test_sim_a_node_that_dials_itself_stops_redialing,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_peer_with_no_listen_port_is_not_dialled_and_is_answered_when_it_dials_again",
		test_proc = test_sim_a_peer_with_no_listen_port_is_not_dialled_and_is_answered_when_it_dials_again,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_an_outgoing_holding_no_socket_is_replaced_by_the_peer_dialling_in_from_a_lower_port",
		test_proc = test_sim_an_outgoing_holding_no_socket_is_replaced_by_the_peer_dialling_in_from_a_lower_port,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_an_outgoing_to_a_node_registered_again_with_no_listen_port_keeps_its_last_address",
		test_proc = test_sim_an_outgoing_to_a_node_registered_again_with_no_listen_port_keeps_its_last_address,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_two_way_dial_keeps_the_higher_port_node_outgoing_and_closes_its_incoming",
		test_proc = test_sim_a_two_way_dial_keeps_the_higher_port_node_outgoing_and_closes_its_incoming,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_send_to_a_peer_with_no_listen_port_waits_while_its_new_session_comes_up",
		test_proc = test_sim_a_send_to_a_peer_with_no_listen_port_waits_while_its_new_session_comes_up,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_reconnects_leave_the_connection_arena_where_it_was",
		test_proc = test_sim_reconnects_leave_the_connection_arena_where_it_was,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_ask_to_reaches_an_actor_by_name_on_another_node_and_the_reply_carries_its_token",
		test_proc = test_sim_ask_to_reaches_an_actor_by_name_on_another_node_and_the_reply_carries_its_token,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_inbound_filter_judges_every_control_and_lifecycle_frame",
		test_proc = test_sim_inbound_filter_judges_every_control_and_lifecycle_frame,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_reply_to_ask_to_from_a_node_that_was_not_asked_is_dropped",
		test_proc = test_sim_a_reply_to_ask_to_from_a_node_that_was_not_asked_is_dropped,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_link_peer_cannot_forge_a_reply_to_a_pending_ask",
		test_proc = test_sim_link_peer_cannot_forge_a_reply_to_a_pending_ask,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_mesh_determinism",
		test_proc = test_sim_mesh_determinism,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_mesh_partition_heal",
		test_proc = test_sim_mesh_partition_heal,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_mesh_crash_restart",
		test_proc = test_sim_mesh_crash_restart,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_mesh_remote_spawn_supervision",
		test_proc = test_sim_mesh_remote_spawn_supervision,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_mesh_discovery",
		test_proc = test_sim_mesh_discovery,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_node_registered_while_peer_ring_buffers_reaches_peer",
		test_proc = test_sim_node_registered_while_peer_ring_buffers_reaches_peer,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_mesh_pool_scale_up",
		test_proc = test_sim_mesh_pool_scale_up,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_regression_stale_gossip_after_restart",
		test_proc = test_sim_regression_stale_gossip_after_restart,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_regression_relay_heals_lost_broadcast",
		test_proc = test_sim_regression_relay_heals_lost_broadcast,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_regression_relay_cannot_resurrect",
		test_proc = test_sim_regression_relay_cannot_resurrect,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_regression_pool_peer_crash",
		test_proc = test_sim_regression_pool_peer_crash,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_regression_idle_pool_ring_parks",
		test_proc = test_sim_regression_idle_pool_ring_parks,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_regression_publish_during_scale_down",
		test_proc = test_sim_regression_publish_during_scale_down,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_unregister_node_clears_its_subscriptions_and_ring",
		test_proc = test_sim_unregister_node_clears_its_subscriptions_and_ring,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_unregister_node_while_it_redials_clears_the_ring_left_for_a_replacement",
		test_proc = test_sim_unregister_node_while_it_redials_clears_the_ring_left_for_a_replacement,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_unregister_node_with_no_connection_clears_the_ring_left_for_a_replacement",
		test_proc = test_sim_unregister_node_with_no_connection_clears_the_ring_left_for_a_replacement,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_unregister_node_with_no_connection_ends_its_lifecycle_stream_and_tells_the_other_stream_peers_its_actors_ended",
		test_proc = test_sim_unregister_node_with_no_connection_ends_its_lifecycle_stream_and_tells_the_other_stream_peers_its_actors_ended,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_handshake_between_unregister_node_s_check_and_its_close_keeps_the_fresh_link",
		test_proc = test_sim_a_handshake_between_unregister_node_s_check_and_its_close_keeps_the_fresh_link,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_handshake_while_unregister_node_closes_waits_for_the_close_and_keeps_its_link",
		test_proc = test_sim_a_handshake_while_unregister_node_closes_waits_for_the_close_and_keeps_its_link,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_dial_spawned_across_a_whole_unregister_node_is_not_left_holding_the_node",
		test_proc = test_sim_a_dial_spawned_across_a_whole_unregister_node_is_not_left_holding_the_node,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_dial_made_while_unregister_node_waits_for_its_claim_is_closed_too",
		test_proc = test_sim_a_dial_made_while_unregister_node_waits_for_its_claim_is_closed_too,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_connection_stopped_before_it_reads_the_close_request_still_closes_the_node",
		test_proc = test_sim_a_connection_stopped_before_it_reads_the_close_request_still_closes_the_node,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_an_accepted_close_closes_the_node_once_in_the_connection_that_read_it",
		test_proc = test_sim_an_accepted_close_closes_the_node_once_in_the_connection_that_read_it,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_refused_close_tells_the_other_peers_once",
		test_proc = test_sim_a_refused_close_tells_the_other_peers_once,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_connection_that_stops_after_unregister_node_timed_out_closes_the_node",
		test_proc = test_sim_a_connection_that_stops_after_unregister_node_timed_out_closes_the_node,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_registered_again_after_unregister_node_timed_out_stays_registered_when_the_connection_stops",
		test_proc = test_sim_a_node_registered_again_after_unregister_node_timed_out_stays_registered_when_the_connection_stops,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_registered_again_while_unregister_node_closes_it_stays_registered",
		test_proc = test_sim_a_node_registered_again_while_unregister_node_closes_it_stays_registered,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_registered_again_while_its_stopping_connection_closes_it_stays_registered",
		test_proc = test_sim_a_node_registered_again_while_its_stopping_connection_closes_it_stays_registered,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_registered_again_before_its_connection_reads_the_close_keeps_its_link",
		test_proc = test_sim_a_node_registered_again_before_its_connection_reads_the_close_keeps_its_link,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_registered_again_while_its_connection_acts_on_the_close_stays_registered",
		test_proc = test_sim_a_node_registered_again_while_its_connection_acts_on_the_close_stays_registered,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_dial_made_while_unregister_node_closes_does_not_take_the_slot",
		test_proc = test_sim_a_dial_made_while_unregister_node_closes_does_not_take_the_slot,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_dial_that_finds_the_slot_closing_after_it_spawned_returns_no_connection",
		test_proc = test_sim_a_dial_that_finds_the_slot_closing_after_it_spawned_returns_no_connection,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_second_unregister_node_during_the_close_leaves_the_close_to_the_first",
		test_proc = test_sim_a_second_unregister_node_during_the_close_leaves_the_close_to_the_first,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_goodbye_clears_the_node_subscriptions_and_ring",
		test_proc = test_sim_a_goodbye_clears_the_node_subscriptions_and_ring,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_lost_link_keeps_what_was_staged_for_the_reconnect",
		test_proc = test_sim_a_lost_link_keeps_what_was_staged_for_the_reconnect,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_an_unregistered_node_is_not_found_and_a_send_by_name_to_it_fails",
		test_proc = test_sim_an_unregistered_node_is_not_found_and_a_send_by_name_to_it_fails,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_timed_out_is_not_redialled_once_the_partition_heals",
		test_proc = test_sim_a_node_timed_out_is_not_redialled_once_the_partition_heals,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_gone_by_goodbye_gets_its_old_id_when_it_connects_again",
		test_proc = test_sim_a_node_gone_by_goodbye_gets_its_old_id_when_it_connects_again,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_an_unregistered_node_registered_again_gets_its_old_id",
		test_proc = test_sim_an_unregistered_node_registered_again_gets_its_old_id,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_an_unregistered_node_leaves_no_ring_for_a_replacement",
		test_proc = test_sim_an_unregistered_node_leaves_no_ring_for_a_replacement,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_timed_out_is_reached_again_when_the_lower_port_dials_the_higher",
		test_proc = test_sim_a_node_timed_out_is_reached_again_when_the_lower_port_dials_the_higher,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_unregister_node_whose_connection_refuses_the_close_still_closes_the_node",
		test_proc = test_sim_unregister_node_whose_connection_refuses_the_close_still_closes_the_node,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_unregister_node_whose_connection_does_not_stop_leaves_the_node_as_it_was",
		test_proc = test_sim_unregister_node_whose_connection_does_not_stop_leaves_the_node_as_it_was,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_goodbye_to_a_connection_no_longer_the_node_s_leaves_the_node_found",
		test_proc = test_sim_a_goodbye_to_a_connection_no_longer_the_node_s_leaves_the_node_found,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_unregistered_while_another_connection_takes_it_over_is_left_found",
		test_proc = test_sim_a_node_unregistered_while_another_connection_takes_it_over_is_left_found,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_a_node_marked_gone_while_its_dial_takes_over_is_found_once_the_dial_holds_it",
		test_proc = test_sim_a_node_marked_gone_while_its_dial_takes_over_is_found_once_the_dial_holds_it,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_vopr",
		test_proc = test_sim_vopr,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_scale_up_race",
		test_proc = test_sim_scale_up_race,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_reclaim_churn_under_termination",
		test_proc = test_reclaim_churn_under_termination,
		worker_count = 4,
	},
	{
		name = "test_a_send_to_a_real_full_mailbox_names_the_message_type",
		test_proc = test_a_send_to_a_real_full_mailbox_names_the_message_type,
		expects_error_logs = true,
	},
	{
		name = "test_system_mailbox_full_returns_error",
		test_proc = test_system_mailbox_full_returns_error,
		worker_count = 2,
		expects_error_logs = true,
	},
	{
		name = "test_all_actors_run_when_woken_at_once",
		test_proc = test_all_actors_run_when_woken_at_once,
		worker_count = READY_QUEUE_TEST_WORKERS,
	},
	{
		name = "test_slab_slots_return_after_termination",
		test_proc = test_slab_slots_return_after_termination,
		worker_count = 4,
	},
	{
		name = "test_slab_spills_for_oversized_actor",
		test_proc = test_slab_spills_for_oversized_actor,
		worker_count = 2,
	},
	{
		name = "test_slab_neighbours_survive_arena_exhaustion",
		test_proc = test_slab_neighbours_survive_arena_exhaustion,
		worker_count = 2,
	},
	{
		name = "test_slab_release_purges_all_the_arena_handed_out",
		test_proc = test_slab_release_purges_all_the_arena_handed_out,
		worker_count = 2,
	},
	{
		name = "test_mailbox_overflow_preserves_send_order",
		test_proc = test_mailbox_overflow_preserves_send_order,
		worker_count = 2,
		expects_error_logs = true,
	},
	{
		name = "test_timer_tick_to_a_full_mailbox_arrives_once_after_the_hold",
		test_proc = test_timer_tick_to_a_full_mailbox_arrives_once_after_the_hold,
	},
	{
		name = "test_timer_tick_to_a_full_mailbox_is_not_sent_after_a_cancel",
		test_proc = test_timer_tick_to_a_full_mailbox_is_not_sent_after_a_cancel,
	},
	{
		name = "test_timer_wakes_its_owner_outside_the_registry_lock",
		test_proc = test_timer_wakes_its_owner_outside_the_registry_lock,
	},
	{
		name = "test_spawn_sized_mailbox",
		test_proc = test_spawn_sized_mailbox,
		worker_count = 2,
	},
	{
		name = "test_supervisor_survives_many_child_terminations",
		test_proc = test_supervisor_survives_many_child_terminations,
		worker_count = 2,
	},
	{
		name = "test_blocked_supervisor_past_old_retry_window",
		test_proc = test_blocked_supervisor_past_old_retry_window,
		worker_count = 4,
		expects_error_logs = true,
	},
	{
		name = "test_one_for_all_restart_of_two_crashed_children_does_not_wait_out_the_limit",
		test_proc = test_one_for_all_restart_of_two_crashed_children_does_not_wait_out_the_limit,
		worker_count = 4,
	},

	// Supervisor hierarchy tests
	{
		name = "test_children_restart_by_their_own_policy",
		test_proc = test_children_restart_by_their_own_policy,
	},
	{
		name = "test_temporary_direct_child_leaves_permanent_supervisor",
		test_proc = test_temporary_direct_child_leaves_permanent_supervisor,
	},
	{name = "test_node_child_restarts", test_proc = test_node_child_restarts},
	{
		name = "test_node_table_returns_to_its_size_after_its_children_end",
		test_proc = test_node_table_returns_to_its_size_after_its_children_end,
	},
	{
		name = "test_node_child_max_restarts_shuts_down_node",
		test_proc = test_node_child_max_restarts_shuts_down_node,
		expects_error_logs = true,
	},
	{
		name = "test_blocking_child_stops_on_signal",
		test_proc = test_blocking_child_stops_on_signal,
	},
	{
		name = "test_blocking_child_signal_interrupts_foreign_wait",
		test_proc = test_blocking_child_signal_interrupts_foreign_wait,
	},
	{
		name = "test_blocking_child_is_live_at_its_last_touch",
		test_proc = test_blocking_child_is_live_at_its_last_touch,
	},
	{
		name = "test_next_node_does_not_inherit_blocking_child",
		test_proc = test_next_node_does_not_inherit_blocking_child,
	},
	{
		name = "test_blocking_child_stops_on_escalation",
		test_proc = test_blocking_child_stops_on_escalation,
		expects_error_logs = true,
	},
	{
		name = "test_blocking_child_panic_leaves_node_failed",
		test_proc = test_blocking_child_panic_leaves_node_failed,
		expects_error_logs = true,
	},
	{
		name = "test_blocking_child_clean_close_leaves_node_healthy",
		test_proc = test_blocking_child_clean_close_leaves_node_healthy,
	},
	{
		name = "test_blocking_child_sigterm_leaves_node_healthy",
		test_proc = test_blocking_child_sigterm_leaves_node_healthy,
	},
	{
		name = "test_timer_actor_panic_fails_node",
		test_proc = test_timer_actor_panic_fails_node,
		expects_error_logs = true,
	},
	{
		name = "test_timer_actor_terminate_fails_node",
		test_proc = test_timer_actor_terminate_fails_node,
		expects_error_logs = true,
	},
	{
		name = "test_dedicated_thread_stopped_in_init_is_joined",
		test_proc = test_dedicated_thread_stopped_in_init_is_joined,
	},
	{
		name = "test_init_death_does_not_wedge_name_dedicated",
		test_proc = test_init_death_does_not_wedge_name_dedicated,
		expects_error_logs = true,
	},
	{
		name = "test_init_death_does_not_wedge_name_pooled",
		test_proc = test_init_death_does_not_wedge_name_pooled,
		expects_error_logs = true,
	},
	{
		name = "test_network_payload_reaches_an_actor_still_in_init",
		test_proc = test_network_payload_reaches_an_actor_still_in_init,
	},
	{
		name = "test_remove_child_then_restart_all",
		test_proc = test_remove_child_then_restart_all,
	},
	{
		name = "test_declared_child_spawning_a_helper_restarts_one_for_one",
		test_proc = test_declared_child_spawning_a_helper_restarts_one_for_one,
	},
	{
		name = "test_declared_child_spawning_a_helper_restarts_rest_for_one",
		test_proc = test_declared_child_spawning_a_helper_restarts_rest_for_one,
	},
	{
		name = "test_supervisor_child_table_through_a_mixed_life",
		test_proc = test_supervisor_child_table_through_a_mixed_life,
	},
	{
		name = "test_restart_returning_own_pid_keeps_later_sibling",
		test_proc = test_restart_returning_own_pid_keeps_later_sibling,
		expects_error_logs = true,
	},
	{
		name = "test_restart_returning_own_pid_as_last_child",
		test_proc = test_restart_returning_own_pid_as_last_child,
		expects_error_logs = true,
	},
	{
		name = "test_restart_returning_earlier_sibling_pid",
		test_proc = test_restart_returning_earlier_sibling_pid,
		expects_error_logs = true,
	},
	{
		name = "test_permanent_direct_child_is_pruned_under_every_strategy",
		test_proc = test_permanent_direct_child_is_pruned_under_every_strategy,
	},
	{
		name = "test_one_for_all_prunes_direct_siblings",
		test_proc = test_one_for_all_prunes_direct_siblings,
	},
	{
		name = "test_rest_for_one_prunes_direct_siblings_in_range",
		test_proc = test_rest_for_one_prunes_direct_siblings_in_range,
	},
	{
		name = "test_shut_down_children_leave_the_table_and_stay_down",
		test_proc = test_shut_down_children_leave_the_table_and_stay_down,
	},
	{
		name = "test_spawn_from_another_actor_registers_through_the_owner",
		test_proc = test_spawn_from_another_actor_registers_through_the_owner,
	},
	{
		name = "test_child_spawned_on_a_foreign_thread_restarts_by_its_own_policy",
		test_proc = test_child_spawned_on_a_foreign_thread_restarts_by_its_own_policy,
	},
	{
		name = "test_foreign_child_dying_before_the_drain_is_registered_first",
		test_proc = test_foreign_child_dying_before_the_drain_is_registered_first,
	},
	{
		name = "test_spawn_signal_wakes_a_parked_parent",
		test_proc = test_spawn_signal_wakes_a_parked_parent,
	},
	{
		name = "test_spawn_signal_pushed_while_the_parent_runs_is_not_stranded",
		test_proc = test_spawn_signal_pushed_while_the_parent_runs_is_not_stranded,
	},
	{
		name = "test_foreign_spawn_into_a_crashing_parent_is_registered_then_terminated",
		test_proc = test_foreign_spawn_into_a_crashing_parent_is_registered_then_terminated,
		expects_error_logs = true,
	},
	{
		name = "test_remove_child_right_after_a_foreign_spawn_finds_the_child",
		test_proc = test_remove_child_right_after_a_foreign_spawn_finds_the_child,
	},
	{
		name = "test_foreign_spawn_after_the_parent_terminated_its_children_is_reaped",
		test_proc = test_foreign_spawn_after_the_parent_terminated_its_children_is_reaped,
	},
	{
		name = "test_concurrent_foreign_spawns_register_each_child_once",
		test_proc = test_concurrent_foreign_spawns_register_each_child_once,
	},
	{
		name = "test_sim_foreign_spawn_registers_on_the_parents_drain",
		test_proc = test_sim_foreign_spawn_registers_on_the_parents_drain,
		sim_mode = true,
		worker_count = 2,
	},
	{name = "test_string_handling", test_proc = test_string_handling},
	{name = "test_byte_slice_handling", test_proc = test_byte_slice_handling},
	{
		name = "test_union_message_handling",
		test_proc = test_union_message_handling,
	},

	// Behaviour registry tests
	{name = "test_spawn_by_name", test_proc = test_spawn_by_name},

	// Pub/Sub tests
	{name = "test_pubsub_broadcast", test_proc = test_pubsub_broadcast},
	{name = "test_pubsub_auto_cleanup", test_proc = test_pubsub_auto_cleanup},

	// Topic pub/sub tests
	{name = "test_topic_publish", test_proc = test_topic_publish},
	{name = "test_topic_auto_cleanup", test_proc = test_topic_auto_cleanup},
	{name = "test_topic_unsubscribe", test_proc = test_topic_unsubscribe},
	{
		name = "test_topic_subscribers_listed_before_and_after_termination",
		test_proc = test_topic_subscribers_listed_before_and_after_termination,
	},
	{
		name = "test_topic_churn_keeps_subscribers_dense",
		test_proc = test_topic_churn_keeps_subscribers_dense,
		worker_count = TOPIC_CHURN_WORKERS,
	},

	// Timer tests
	{name = "test_timer_repeating", test_proc = test_timer_repeating},
	{name = "test_timer_one_shot", test_proc = test_timer_one_shot},
	{name = "test_timer_cancel", test_proc = test_timer_cancel},
	{name = "test_timer_multiple", test_proc = test_timer_multiple},
	{
		name = "test_timer_cleanup_on_termination",
		test_proc = test_timer_cleanup_on_termination,
	},
	{
		name = "test_timers_fire_on_a_second_node_in_one_process",
		test_proc = test_timers_fire_on_a_second_node_in_one_process,
	},
	{
		name = "test_timer_duplicate_id_keeps_timer_thread_firing",
		test_proc = test_timer_duplicate_id_keeps_timer_thread_firing,
		expects_error_logs = true,
	},

	// Panic recovery tests
	{
		name = "test_actor_panic_recovery",
		test_proc = test_actor_panic_recovery,
		expects_error_logs = true,
	},
	{
		name = "test_spawner_started_flag_not_written_after_return",
		test_proc = test_spawner_started_flag_not_written_after_return,
		expects_error_logs = true,
	},
	{
		name = "test_spawner_does_not_read_header_after_init_panic",
		test_proc = test_spawner_does_not_read_header_after_init_panic,
		expects_error_logs = true,
	},
	{
		name = "test_actor_panic_supervisor_restart",
		test_proc = test_actor_panic_supervisor_restart,
		expects_error_logs = true,
	},
	{
		name = "test_actor_panic_in_init",
		test_proc = test_actor_panic_in_init,
		expects_error_logs = true,
	},
	{
		name = "test_crash_runs_terminate_and_reaps_children",
		test_proc = test_crash_runs_terminate_and_reaps_children,
		expects_error_logs = true,
	},
	{
		name = "test_panic_in_terminate_runs_teardown_once",
		test_proc = test_panic_in_terminate_runs_teardown_once,
		expects_error_logs = true,
	},

	// Slower tests
	{
		name = "test_restart_limit_within_window",
		test_proc = test_restart_limit_within_window,
		expects_error_logs = true,
	},
	{
		name = "test_restart_limit_window_reset",
		test_proc = test_restart_limit_window_reset,
	},

	// Distributed tests
	{
		name = "test_distributed_wrong_password_rejected",
		test_proc = test_distributed_wrong_password_rejected,
		node_name = "TestNode1",
		is_networked = true,
		expects_error_logs = true,
	},
	{
		name = "test_distributed_network_message_routing",
		test_proc = test_distributed_network_message_routing,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_distributed_concurrent_network_messages",
		test_proc = test_distributed_concurrent_network_messages,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_connection_reconnection",
		test_proc = test_connection_reconnection,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_lifecycle_broadcast",
		test_proc = test_lifecycle_broadcast,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_registry_exchange",
		test_proc = test_registry_exchange,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_encrypted_distributed_burst",
		test_proc = test_encrypted_distributed_burst,
		node_name = "TestNode1",
		is_networked = true,
		enable_encryption = true,
	},
	{
		name = "test_pool_peer_ring_reports_its_close_once",
		test_proc = test_pool_peer_ring_reports_its_close_once,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_encryption_mismatch_rejected",
		test_proc = test_encryption_mismatch_rejected,
		node_name = "TestNode1",
		is_networked = true,
	},
	// Cross-node supervision tests
	{
		name = "test_remote_one_for_one_restart",
		test_proc = test_remote_one_for_one_restart,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_remote_rest_for_one_restart",
		test_proc = test_remote_rest_for_one_restart,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_remote_declared_child_restart",
		test_proc = test_remote_declared_child_restart,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_remote_child_keeps_its_name_across_restarts",
		test_proc = test_remote_child_keeps_its_name_across_restarts,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_remote_child_of_the_node_restarts",
		test_proc = test_remote_child_of_the_node_restarts,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_peer_cannot_send_local_only_message_types",
		test_proc = test_peer_cannot_send_local_only_message_types,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_local_only_frames_refused_by_the_inbound_filter_still_log_a_warning",
		test_proc = test_local_only_frames_refused_by_the_inbound_filter_still_log_a_warning,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_peer_cannot_address_system_control_messages",
		test_proc = test_peer_cannot_address_system_control_messages,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_remote_spawn_invalid_func_name",
		test_proc = test_remote_spawn_invalid_func_name,
		node_name = "TestNode1",
		is_networked = true,
		expects_error_logs = true,
	},
	{
		name = "test_remote_spawn_timeout",
		test_proc = test_remote_spawn_timeout,
		node_name = "TestNode1",
		is_networked = true,
		expects_error_logs = true,
	},
	// Mesh discovery test (3-node topology A↔B↔C)
	{
		name = "test_mesh_discovery",
		test_proc = test_mesh_discovery,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_distributed_pubsub_broadcast",
		test_proc = test_distributed_pubsub_broadcast,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_distributed_union_messages",
		test_proc = test_distributed_union_messages,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_distributed_byte_slice_messages",
		test_proc = test_distributed_byte_slice_messages,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_remote_spawn_parent_link",
		test_proc = test_remote_spawn_parent_link,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_pubsub_subscribe_before_connect",
		test_proc = test_pubsub_subscribe_before_connect,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_frame_tap_duplicate_actor_stopped",
		test_proc = test_frame_tap_duplicate_actor_stopped,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_frame_tap_drops_outbound_user_message",
		test_proc = test_frame_tap_drops_outbound_user_message,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_frame_tap_partition_heals",
		test_proc = test_frame_tap_partition_heals,
		node_name = "TestNode1",
		is_networked = true,
	},
	{
		name = "test_node_shutdown_under_load",
		test_proc = test_node_shutdown_under_load,
		worker_count = ALL_CORES_WORKERS,
		expects_error_logs = true,
	},
	{
		name = "test_shutdown_waits_for_pinned_sender",
		test_proc = test_shutdown_waits_for_pinned_sender,
	},
	{
		name = "test_payload_send_holds_reclaim_pin_across_target_reuse",
		test_proc = test_payload_send_holds_reclaim_pin_across_target_reuse,
	},
	{
		name = "test_actor_origin_holds_reclaim_pin_across_target_reuse",
		test_proc = test_actor_origin_holds_reclaim_pin_across_target_reuse,
	},
	{
		name = "test_get_actor_name_never_reads_a_torn_rename",
		test_proc = test_get_actor_name_never_reads_a_torn_rename,
	},
	{
		name = "test_blocked_cross_worker_sender_releases_reclaim_slot",
		test_proc = test_blocked_cross_worker_sender_releases_reclaim_slot,
		worker_count = 2,
	},
	{
		name = "test_shutdown_waits_for_stuck_actor",
		test_proc = test_shutdown_waits_for_stuck_actor,
	},
	{
		name = "test_a_registered_actor_whose_spawn_fails_is_retired_not_freed_while_a_reader_is_pinned",
		test_proc = test_a_registered_actor_whose_spawn_fails_is_retired_not_freed_while_a_reader_is_pinned,
		expects_error_logs = true,
	},
	{
		name = "test_an_idle_node_frees_a_terminated_actor_once_its_last_pin_drops",
		test_proc = test_an_idle_node_frees_a_terminated_actor_once_its_last_pin_drops,
	},
	{
		name = "test_an_idle_node_frees_a_failed_spawn_once_its_last_pin_drops",
		test_proc = test_an_idle_node_frees_a_failed_spawn_once_its_last_pin_drops,
		expects_error_logs = true,
	},
	{
		name = "test_clear_terminated_stats_drops_the_terminated_actor_from_the_next_snapshot",
		test_proc = test_clear_terminated_stats_drops_the_terminated_actor_from_the_next_snapshot,
	},
	{
		name = "test_clear_terminated_stats_without_an_observer_fails_without_logging",
		test_proc = test_clear_terminated_stats_without_an_observer_fails_without_logging,
	},
	{
		name = "test_request_shutdown_stops_a_blocking_child_and_leaves_sends_working",
		test_proc = test_request_shutdown_stops_a_blocking_child_and_leaves_sends_working,
	},
	{
		name = "test_request_shutdown_wakes_a_parked_blocking_child",
		test_proc = test_request_shutdown_wakes_a_parked_blocking_child,
	},
	{
		name = "test_request_shutdown_releases_await_signal",
		test_proc = test_request_shutdown_releases_await_signal,
	},
	{
		name = "test_sim_node_incarnation_is_false_until_the_handshake_and_non_zero_after",
		test_proc = test_sim_node_incarnation_is_false_until_the_handshake_and_non_zero_after,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_node_incarnation_survives_a_goodbye_that_hides_the_node",
		test_proc = test_sim_node_incarnation_survives_a_goodbye_that_hides_the_node,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_node_incarnation_follows_the_peers_node_not_its_link",
		test_proc = test_sim_node_incarnation_follows_the_peers_node_not_its_link,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_is_node_subscribed_follows_the_peer_that_subscribed_to_the_type",
		test_proc = test_sim_is_node_subscribed_follows_the_peer_that_subscribed_to_the_type,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_sim_link_info_counts_the_rings_of_a_link",
		test_proc = test_sim_link_info_counts_the_rings_of_a_link,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_runtime_memory_gives_each_range_its_own_owner",
		test_proc = test_runtime_memory_gives_each_range_its_own_owner,
	},
	{
		name = "test_list_actors_reports_where_each_actor_runs_and_what_it_holds",
		test_proc = test_list_actors_reports_where_each_actor_runs_and_what_it_holds,
	},
	{
		name = "test_list_actors_gives_an_actor_without_a_slab_slot_its_own_arena",
		test_proc = test_list_actors_gives_an_actor_without_a_slab_slot_its_own_arena,
	},
	{
		name = "test_list_actors_reads_a_pooled_actor_before_it_is_placed_as_having_no_worker",
		test_proc = test_list_actors_reads_a_pooled_actor_before_it_is_placed_as_having_no_worker,
	},
	{
		name = "test_list_actors_reads_the_blocking_child_as_having_no_worker_and_no_thread",
		test_proc = test_list_actors_reads_the_blocking_child_as_having_no_worker_and_no_thread,
	},
	{
		name = "test_list_actors_reads_a_dedicated_actor_before_its_thread_runs",
		test_proc = test_list_actors_reads_a_dedicated_actor_before_its_thread_runs,
	},
	{
		name = "test_list_actors_holds_an_actor_that_stops_while_it_is_copied",
		test_proc = test_list_actors_holds_an_actor_that_stops_while_it_is_copied,
	},
	{
		name = "test_get_worker_threads_gives_each_worker_the_thread_its_handlers_run_on",
		test_proc = test_get_worker_threads_gives_each_worker_the_thread_its_handlers_run_on,
	},
	{
		name = "test_sim_get_worker_threads_writes_zero_for_a_worker_with_no_thread",
		test_proc = test_sim_get_worker_threads_writes_zero_for_a_worker_with_no_thread,
		sim_mode = true,
		worker_count = 2,
	},
	{
		name = "test_reclaim_pin_survives_node_restart",
		test_proc = test_reclaim_pin_survives_node_restart,
	},
	{
		name = "test_a_listener_stopped_right_after_start_listening_ends",
		test_proc = test_a_listener_stopped_right_after_start_listening_ends,
	},
	{
		name = "test_shutdown_stops_the_listener_before_user_actors",
		test_proc = test_shutdown_stops_the_listener_before_user_actors,
		is_networked = true,
	},

	// Hot reload tests (Phase 1a)
	{name = "test_hot_reload_basic", test_proc = test_hot_reload_basic},
	{name = "test_rollback", test_proc = test_rollback},
	{
		name = "test_hot_reload_delivers_package_qualified_type",
		test_proc = test_hot_reload_delivers_package_qualified_type,
	},

	// Hot reload tests (Phase 1b, file watcher + dev workflow)
	{
		name = "test_file_watcher_detection",
		test_proc = test_file_watcher_detection,
	},
	{
		name = "test_hot_reload_under_load",
		test_proc = test_hot_reload_under_load,
		worker_count = ALL_CORES_WORKERS,
	},
	{
		name = "test_node_init_refuses_open_bind_with_no_password",
		test_proc = test_node_init_refuses_open_bind_with_no_password,
		expected_stderr = "Set auth_password in make_network_config",
	},
	{
		name = "test_node_init_refuses_open_plaintext_bind_by_default",
		test_proc = test_node_init_refuses_open_plaintext_bind_by_default,
		expected_stderr = "set trusted_network = true in make_network_config",
	},
	{
		name = "test_no_two_tests_share_a_port",
		test_proc = test_no_two_tests_share_a_port,
	},
	{
		name = "test_a_port_outside_the_tests_own_range_is_refused",
		test_proc = test_a_port_outside_the_tests_own_range_is_refused,
		expected_stderr = "is outside the test's own",
	},
}

test_base_port: int

run_single_test :: proc(test_name: string) -> bool {
	_, in_subprocess := os.lookup_env(
		"ACTOD_TEST_SUBPROCESS",
		context.temp_allocator,
	)
	for entry, index in ALL_TESTS {
		if entry.name == test_name {
			if entry.expected_stderr != "" && !in_subprocess {
				result: Test_Result
				test_thread_proc(
					&Test_Thread_Context{entry = entry, result = &result},
				)
				return result.success
			}
			return run_test_entry(entry, index)
		}
	}

	fmt.eprintf("Unknown test: %s\n", test_name)
	return false
}

DEFAULT_TEST_WORKERS :: 4
ALL_CORES_WORKERS :: -1

resolve_worker_count :: proc(entry: Test_Entry) -> int {
	switch {
	case entry.worker_count == ALL_CORES_WORKERS:
		return 0
	case entry.worker_count > 0:
		return entry.worker_count
	case:
		return DEFAULT_TEST_WORKERS
	}
}

test_worker_weight :: proc(entry: Test_Entry) -> int {
	resolved := resolve_worker_count(entry)
	return threads_act.get_cpu_count() if resolved == 0 else resolved
}

run_test_entry :: proc(entry: Test_Entry, index: int) -> bool {
	if entry.expected_stderr != "" {
		entry.test_proc(&testing.T{})
		return false
	}

	current_test_index = index
	port := 0
	node_name := entry.node_name if entry.node_name != "" else entry.name

	if entry.is_networked {
		test_base_port = first_port_of_test(current_test_index)
		port = test_base_port
		shared.check_port_available(port)
	}

	network_config := actod.make_network_config(
		auth_password = "test_dist_password",
		port = port,
		enable_encryption = entry.enable_encryption,
		heartbeat_interval = 100 * time.Millisecond,
		heartbeat_timeout = scaled_timeout(300 * time.Millisecond),
		reconnect_initial_delay = 200 * time.Millisecond,
		reconnect_retry_delay = 300 * time.Millisecond,
	)

	node_opts := actod.make_node_config(
		network = network_config,
		actor_config = actod.make_actor_config(
			logging = actod.make_log_config(level = test_log_level()),
		),
		hot_reload_dev = entry.hot_reload_dev,
		hot_reload_watch_path = entry.hot_reload_watch_path,
	)
	node_opts.worker_count = resolve_worker_count(entry)
	node_opts.sim_mode = entry.sim_mode

	actod.node_init(name = node_name, opts = node_opts)

	wait_for_node()

	context.logger = actod.get_node_log_ctx()

	t := testing.T{}
	entry.test_proc(&t)
	failed := testing.failed(&t)
	if failed {
		fmt.eprintf(
			"Test %s: %d failed expectation(s)\n",
			entry.name,
			t.error_count,
		)
	}

	if actod.NODE.started {
		actod.shutdown_node()
	}

	leaked := actod.NODE.shutdown_leaked_actors
	if leaked > 0 {
		fmt.eprintf(
			"Test %s: %d actors were still registered when shutdown tore the registry down\n",
			entry.name,
			leaked,
		)
		return false
	}

	return !failed
}

@(private)
subprocess_counter: u64

Test_Result :: struct {
	name:       string,
	success:    bool,
	exit_code:  int,
	logged_err: string,
}

Test_Thread_Context :: struct {
	entry:  Test_Entry,
	result: ^Test_Result,
}

TEST_TIMEOUT_SECONDS :: 30

Watchdog_Data :: struct {
	process: os.Process,
	exited:  sync.Sema,
	fired:   bool,
}

test_watchdog_proc :: proc(data: rawptr) {
	wd := cast(^Watchdog_Data)data
	deadline := scaled_timeout(TEST_TIMEOUT_SECONDS * time.Second)
	if sync.sema_wait_with_timeout(&wd.exited, deadline) do return
	sync.atomic_store_explicit(&wd.fired, true, .Release)
	_ = os.process_kill(wd.process)
}

run_test_in_subprocess :: proc(entry: Test_Entry) -> Test_Result {
	test_name := entry.name
	result := Test_Result {
		name    = test_name,
		success = false,
	}

	uid := sync.atomic_add(&subprocess_counter, 1)
	sys_tmp, _ := os.temp_directory(context.temp_allocator)
	stderr_path, _ := filepath.join(
		{sys_tmp, fmt.tprintf("actod_test_%d_%d_err", os.get_pid(), uid)},
		context.temp_allocator,
	)
	defer os.remove(stderr_path)

	stderr_f, stderr_open_err := os.open(
		stderr_path,
		os.O_WRONLY | os.O_CREATE | os.O_TRUNC | os.File_Flags{.Inheritable},
	)
	if stderr_open_err != nil {
		fmt.eprintf(
			"Failed to capture stderr for %s: %v\n",
			test_name,
			stderr_open_err,
		)
		return result
	}

	proc_desc := os.Process_Desc {
		command = []string{running_test_binary()},
		env     = make_test_env(
			[]string {
				fmt.tprintf("ACTOD_TEST_RUN=%s", test_name),
				"ACTOD_TEST_SUBPROCESS=1",
				fmt.tprintf(
					"%s=%d",
					SUITE_PORT_BLOCK_ENV,
					claimed_port_block(),
				),
			},
		),
		stdout  = os.stdout,
		stderr  = stderr_f,
	}

	process, err := os.process_start(proc_desc)
	os.close(stderr_f)
	if err != nil {
		fmt.eprintf(
			"Failed to start test process for %s: %v\n",
			test_name,
			err,
		)
		return result
	}

	watchdog_data := Watchdog_Data {
		process = process,
	}
	watchdog := thread.create_and_start_with_data(
		&watchdog_data,
		test_watchdog_proc,
	)

	state, wait_err := os.process_wait(process)

	sync.sema_post(&watchdog_data.exited)
	thread.join(watchdog)
	thread.destroy(watchdog)

	captured, read_err := os.read_entire_file(
		stderr_path,
		context.temp_allocator,
	)
	if read_err == nil && len(captured) > 0 && entry.expected_stderr == "" {
		os.write(os.stderr, captured)
		result.logged_err = first_logged_error(string(captured))
	}

	if watchdog_data.fired {
		result.exit_code = -1
		return result
	}

	if wait_err != nil {
		fmt.eprintf("Failed to wait for test %s: %v\n", test_name, wait_err)
		return result
	}

	result.exit_code = state.exit_code
	if entry.expects_panic != "" {
		result.success =
			state.exit_code != 0 &&
			strings.contains(string(captured), entry.expects_panic)
		return result
	}
	if entry.expected_stderr != "" {
		result.success =
			state.exit_code != 0 &&
			strings.contains(string(captured), entry.expected_stderr)
		if !result.success do os.write(os.stderr, captured)
		return result
	}
	result.success =
		state.exit_code == 0 &&
		(entry.expects_error_logs || result.logged_err == "")

	return result
}

first_logged_error :: proc(output: string) -> string {
	remaining := output
	for line in strings.split_lines_iterator(&remaining) {
		if strings.contains(line, "[ERROR]") ||
		   strings.contains(line, "[FATAL]") {
			return strings.trim_space(line)
		}
	}
	return ""
}

test_thread_proc :: proc(data: rawptr) {
	ctx := cast(^Test_Thread_Context)data
	ctx.result^ = run_test_in_subprocess(ctx.entry)
	if ctx.result.success {
		fmt.printf("  PASS: %s\n", ctx.result.name)
	} else if ctx.result.exit_code == 0 && ctx.result.logged_err != "" {
		fmt.printf(
			"  FAIL: %s (logged error: %s)\n",
			ctx.result.name,
			ctx.result.logged_err,
		)
	} else if ctx.result.exit_code == -1 {
		fmt.printf(
			"  TIMEOUT: %s (killed after %ds)\n",
			ctx.result.name,
			TEST_TIMEOUT_SECONDS * timeout_scale(),
		)
	} else {
		fmt.printf(
			"  FAIL: %s (exit code: %d)\n",
			ctx.result.name,
			ctx.result.exit_code,
		)
	}
}

run_tests_parallel :: proc(t: ^testing.T) {
	tests := ALL_TESTS

	results := make([]Test_Result, len(tests))
	defer delete(results)

	contexts := make([]Test_Thread_Context, len(tests))
	defer delete(contexts)

	threads := make([]^thread.Thread, len(tests))
	defer {
		for th in threads {
			if th != nil {
				thread.destroy(th)
			}
		}
		delete(threads)
	}

	suite_port_block = claim_port_block()

	worker_budget := max(threads_act.get_cpu_count(), 2)
	fmt.printf(
		"Running %d tests in parallel (worker budget %d)...\n",
		len(tests),
		worker_budget,
	)

	for batch_start := 0; batch_start < len(tests); {
		batch_end := batch_start
		batch_weight := 0
		for batch_end < len(tests) {
			weight := test_worker_weight(tests[batch_end])
			if batch_end > batch_start &&
			   batch_weight + weight > worker_budget {
				break
			}
			batch_weight += weight
			batch_end += 1
		}

		for i in batch_start ..< batch_end {
			contexts[i] = Test_Thread_Context {
				entry  = tests[i],
				result = &results[i],
			}
			threads[i] = thread.create_and_start_with_data(
				&contexts[i],
				test_thread_proc,
			)
		}

		for i in batch_start ..< batch_end {
			if threads[i] != nil {
				thread.join(threads[i])
			}
		}

		batch_start = batch_end
	}

	passed := 0
	failed := 0

	for result in results {
		if result.success {
			passed += 1
		} else {
			failed += 1
		}
	}

	fmt.printf("\nResults: %d passed, %d failed\n", passed, failed)

	if failed > 0 {
		testing.expect(t, false, fmt.tprintf("%d tests failed", failed))
	}
}

@(test)
run_integration_tests :: proc(t: ^testing.T) {
	if test_name, ok := os.lookup_env(
		"ACTOD_TEST_RUN",
		context.temp_allocator,
	); ok {
		success := run_single_test(test_name)
		if success {
			os.exit(0)
		} else {
			os.exit(1)
		}
	}

	if node_cmd, ok := os.lookup_env(
		"ACTOD_TEST_NODE",
		context.temp_allocator,
	); ok {
		start_parent_monitor()
		run_node_role(node_cmd)
		os.exit(0)
	}

	run_tests_parallel(t)
}

@(init)
register_integration_messages :: proc "contextless" () {
	actod.register_message_type(Integration_Test_Message)
	actod.register_message_type(u64)
	actod.register_message_type(string)
	actod.register_message_type(int)
	actod.register_message_type(Reclaim_Tick)
	actod.register_message_type(Leak_Supervisor_Cmd)
	actod.register_message_type(Pipeline_Message)
	actod.register_message_type(Broadcast_Message)
	actod.register_message_type(Target_Actors_Message)
	actod.register_message_type(String_Test_Message)
	actod.register_message_type(Complex_String_Message)
	actod.register_message_type(Enumerated_String_Message)
	actod.register_message_type(Mixed_Message)
	actod.register_message_type(Byte_Slice_Test_Message)
	actod.register_message_type(Complex_Byte_Slice_Message)
	actod.register_message_type(Mixed_Byte_Slice_Message)
	actod.register_message_type(Union_Test_Message)
	actod.register_message_type(Union_Ack)
	actod.register_message_type(Pubsub_Price_Update)
	actod.register_message_type(Topic_Price_Update)
	actod.register_message_type(struct {
			msg_id:  u64,
			content: shared.Network_Test_Request,
		})
}
