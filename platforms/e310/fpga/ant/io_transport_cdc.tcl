# SPDX-License-Identifier: AGPL-3.0-only
# l_clk is the physical RX clock. Queue, reply executor and DAC take all
# run on this net; CPU-side transports cross through the following mailboxes.
set transport_root {.*/sle_io_transport/inst/}
set transport_sync {
  time_window/(snap_req_sync|snap_ack_sync)
  events/(launch_sync|launch_return|elapsed_sync|format_sync)
  epoch_sync quiet_sync retained_sync retained_sched_sync resident_sync switch_stop_sync erase_sync erase_return bidir_sync quar_sync_src
  bound_rate_req_sync_src bound_rate_ack_sync_cpu owner_ready_sync owner_fault_sync retire_sync retire_return
  ft2_format_sync health_sync stop_req_sync stop_ack_sync
  switch_mailbox/(req_sync|ack_sync|close_sync|grant_sync)
  rx_owner/(request_sync_src|ack_sync_cpu) tx_owner/(request_sync|ack_sync)
  timed_phy[./]reservation/(request_sync_src|cancel_sync_src|install_ack_sync_src|done_sync_cpu|install_sync_cpu|gate_sync_cpu|gate_ack_sync_src)
  transmitter/(mode_sync|permit_sync|lmac_mode_sync|arm_sync|stop_sync|fire_sync|done_sync|rx_ready_sync|tx_idle_sync|fire_retired_sync|fence_req_sync|fence_ack_sync)
  transmitter/bridge/(stop_sync_d|arm_sync_d|flush_sync_d|stop_ack_sync_s|flush_ack_sync_s|terminal_sync_s|probe_req_sync_d|probe_ack_sync_s)
}
set stages [pl_io_cells [format {%s(%s)_reg\[0\]$} $transport_root [join $transport_sync |]] transport_sync_inputs]
set hold_meta [pl_io_cells [format {%stx_owner/hold_meta_reg\[[01]\]$} $transport_root] transport_bank_levels]
set_false_path -to [get_pins -of_objects [concat $stages $hold_meta] -filter {REF_PIN_NAME == D}]
# Require a single launch FF wired directly to the first synchronizer.
# A new LUT in front of the synchronizer must fail the build.
set instant_root [format {%stimed_phy[./]reservation/} $transport_root]
if {[llength [get_cells -quiet -hier -regexp [format {%srequest_sync_src_reg\[0\]$} $instant_root]]]} {
  foreach {source receiver} {
    block_src block_sync_cpu
    fence_src transmitter/tx_fence_sync
    clear_request_cpu clear_sync_src
    stop_latched_cpu stop_sync_src
  } {
    set root_re [expr {[string match transmitter/* $receiver] ? $transport_root : $instant_root}]
    set from [pl_io_cells [format {%s%s_reg$} $instant_root $source] "instant_${source}"]
    set to [pl_io_cells [format {%s%s_reg\[0\]$} $root_re $receiver] "instant_${receiver}"]
    set q [get_pins -of_objects $from -filter {REF_PIN_NAME == Q}]
    set d [get_pins -of_objects $to -filter {REF_PIN_NAME == D}]
    set drivers [get_pins -leaf -of_objects [get_nets -segments -of_objects $d] -filter {DIRECTION == OUT}]
    if {[llength $q] != 1 || [llength $d] != 1 || $drivers ne $q} {
      error "Expected a direct registered instant crossing $source -> $receiver"
    }
    set_max_delay -datapath_only 10.000 -from $from -to $d
  }
  foreach {field width} {apply 64 config 5 result 2} {
    set launch_suffix [expr {$field eq "result" ? "src" : "cpu"}]
    set capture_suffix [expr {$field eq "result" ? "cpu" : "src"}]
    set launch [pl_io_cells [format {%s%s_%s_reg\[[0-9]+\]$} $instant_root $field $launch_suffix] instant_launch]
    set capture [pl_io_cells [format {%s%s_%s_reg\[[0-9]+\]$} $instant_root $field $capture_suffix] instant_capture]
    set capture_d [get_pins -of_objects $capture -filter {REF_PIN_NAME == D}]
    if {[llength $launch] != $width || [llength $capture_d] != $width} {
      error "Incomplete instant $field mailbox"
    }
    set_max_delay -datapath_only 10.000 -from $launch -to $capture_d
  }
}
set fastlock_root [format {%stimed_fastlock[./]reservation/} $transport_root]
if {[llength [get_cells -quiet -hier -regexp [format {%srequest_sync_src_reg\[0\]$} $fastlock_root]]]} {
  set fl_sync [pl_io_cells [format {%s(request_sync_src|cancel_sync_src|stop_sync_src|done_sync_cpu|owned_sync_cpu|select_sync_cpu)_reg\[0\]$} $fastlock_root] fastlock_sync]
  if {[llength $fl_sync] != 6} {error "Incomplete Fastlock synchronizers"}
  set_false_path -to [get_pins -of_objects $fl_sync -filter {REF_PIN_NAME == D}]
  foreach {field width} {start 64 ready_at 64 slot 3} {
    set launch [pl_io_cells [format {%s%s_cpu_reg(\[[0-9]+\])*$} $fastlock_root $field] fastlock_launch]
    set capture [pl_io_cells [format {%s%s_src_reg(\[[0-9]+\])*$} $fastlock_root $field] fastlock_capture]
    if {[llength $launch] != $width || [llength $capture] != $width} {error "Incomplete Fastlock $field mailbox"}
    set_max_delay -datapath_only 10.000 -from $launch -to [get_pins -of_objects $capture -filter {REF_PIN_NAME == D}]
  }
  set result_launch [pl_io_cells [format {%sresult_src_reg\[[0-9]+\]$} $fastlock_root] fastlock_result]
  set result_capture [pl_io_cells [format {%sresult_cpu_reg\[[0-9]+\]$} $fastlock_root] fastlock_receipt]
  set_max_delay -datapath_only 10.000 -from $result_launch -to [get_pins -of_objects $result_capture -filter {REF_PIN_NAME == D}]
}
# Constant-shifting reset release chains. Only their asynchronous assertion
# pins are excepted; recovery at every consumer of their Q stays timed.
set releases [pl_io_cells {(.*/sle_io_transport/inst/(switch_mailbox/exec_release|transmitter/bridge/drst_sync)|.*/sle_phy_dac_boundary.*/held_word/release_sync)_reg\[[01]\]$} transport_reset_release]
if {[llength $releases] != 6} {error "Expected three two-stage transport reset releases"}
set_false_path -to [get_pins -of_objects $releases -filter {REF_PIN_NAME == CLR}]

# Receiver-local captures are mandatory. Bound the held payload only to the
# D pins clocked by its synchronized handshake. All downstream logic is local.
foreach {name width from_expr to_expr} {
  switch_reply_timing 32 {reply_timing_cpu} {reply_timing_src}
  switch_cancel 1 {switch_mailbox/cancelled_exec} {switch_mailbox/cancelled}
  time_absolute 64 {time_window/snap_now} {time_window/snap_now_cpu}
  time_snapshot 0 {time_window/snap_(epoch|base|relative|flags|drops)} {time_window/snap_(epoch|base|relative|flags|drops)_cpu}
  launch_timestamp 32 {events/prepare_source} {events/prepared_at}
  final_snapshot 0 {(events/(final_(valid|take|obs|len|gen|link|link_bits|link_seq|ack|ack_tag|secure|plain_duplicate|counters)|selected_reply_id)|transmitter/(first_take32|last_take32))} {events/(final_(valid|take|obs|len|gen|link|link_bits|link_seq|ack|ack_tag|secure|plain_duplicate|counters|first_take|last_take)|selected_reply_id)_cpu}
  event_epoch 16 {event_epoch} {reply_epoch_src}
  event_base 32 {event_base} {event_base_src}
  reply_event 0 {(win_open|win_last|target_time|pre|event_options|primary_bank|lookahead)} {reply_(win_lo|win_hi|comp|pre|options|primary|lookahead)_src}
} {
  set from_pattern [format {%s%s_reg(\[[0-9]+\])*$} $transport_root $from_expr]
  set to_pattern [format {%s%s_reg(\[[0-9]+\])*$} $transport_root $to_expr]
  if {$width != 0 &&
      ([llength [pl_io_cells $from_pattern "${name}_source"]] != $width ||
       [llength [pl_io_cells $to_pattern "${name}_capture"]] != $width)} {
    error "Transport held bundle $name requires $width bits per side"
  }
  set launch [pl_io_cells $from_pattern "${name}_source" 1]
  set capture [pl_io_cells $to_pattern "${name}_capture" 1]
  set capture_d [get_pins -of_objects $capture -filter {REF_PIN_NAME == D}]
  if {[llength $capture_d] != [llength $capture]} {
    error "Incomplete transport held-bundle D pins: $name"
  }
  set_max_delay -datapath_only 10.000 -from $launch -to $capture_d
}

# The pinned asynchronous FIFO has 7 address bits plus its wrap bit.
foreach dir {waddr raddr} {
  foreach stage {0 1 2} {
    set transport_gray($stage) [pl_io_cells [format {%stransmitter/bridge/fifo/.*i_%s_sync_gray/cdc_sync_stage%d_reg\[[0-9]+\]$} $transport_root $dir $stage] transport_fifo_gray]
    if {[llength $transport_gray($stage)] != 8} {error "Incomplete $dir Gray pointer at stage $stage"}
  }
  set_property ASYNC_REG TRUE [concat $transport_gray(1) $transport_gray(2)]
  set_max_delay -datapath_only 10.000 -from $transport_gray(0) -to $transport_gray(1)
  set_bus_skew 10.000 -from $transport_gray(0) -to $transport_gray(1)
}

# Select protocol-held launch words, then constrain only their sequential
# consumers on the opposite clock. Optimized constant fields have no path.
# Include CE and RAM write-data endpoints for the result ring.
foreach {clock fields} {
  rx_clk {
    bound_rate_cpu event_end rx_seed retire_mask erase_target snap_initial banks/bank_tag keep_window
    switch_mailbox/hold rx_owner/(bundle_cpu|command_clear_cpu|command_upgrade_cpu|bidirectional_hold)
    tx_owner/bundle_cpu origin_relative target_time
    transmitter/arm_tag
    transmitter/bridge/(epoch_hold_s|id_hold_s|expected_hold_s|gate_hold_s|gate_time_hold_s|frame_hold_s)
  }
  clk_fpga_0 {
    retire_failed events/launch_source stop_snapshot_src
    rx_owner/success_src tx_owner/answer_(failed|sn|nesn)
    reply_executor/(fire_time32|fire_bank|fire_flip|fire_tag|done_tag|done_code)
    transmitter/bridge/(sink_epoch|sink_job_id|sink_samples|sink_last_consumed|sink_code|first_time_d)
  }
} {
  foreach field $fields {
    set launch [get_cells -quiet -hier -include_replicated_objects -regexp [format {%s%s_reg(\[[0-9]+\])*$} $transport_root $field]]
    if {![llength $launch]} {continue}
    set targets {}
    foreach pin [all_fanout -flat -endpoints_only -from [get_pins -of_objects $launch -filter {DIRECTION == OUT}]] {
      set captured [get_cells -quiet -of_objects $pin]
      if {![llength $captured]} {continue}
      set cp [get_pins -quiet -of_objects $captured -filter {IS_CLOCK == 1}]
      if {[llength $cp] && [lsort -unique [get_clocks -quiet -of_objects $cp]] eq $clock} {
        lappend targets $pin
      }
    }
    # Held handshake words rely on set_max_delay -datapath_only 10.000 across the
    # 2-FF toggle fence; only Gray FIFO pointers retain set_bus_skew above.
    if {[llength $targets]} {
      set_max_delay -datapath_only 10.000 -from $launch -to $targets
    }
  }
}
