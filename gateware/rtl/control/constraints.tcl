# SPDX-License-Identifier: AGPL-3.0-only
# Source after synthesis, before implementation. Mailbox payloads are held for
# the entire request/ACK round trip. The 10 ns datapath limit bounds every payload bit
# within the round trip, including at the 83.333 MHz CPU setting.
# Do not declare clocks globally asynchronous: that hides other unsafe paths.
proc pl_io_cells {pattern label {include_replicas 0}} {
  if {$include_replicas} {
    set found [get_cells -hier -regexp -include_replicated_objects $pattern]
  } else {
    set found [get_cells -hier -regexp $pattern]
  }
  if {[llength $found] == 0} { error "PL_IO CDC required cells missing: $label" }
  return $found
}
set pl_io_req0 [pl_io_cells {.*req_sync_src_reg\[0\]$} request_sync0]
set pl_io_ack0 [pl_io_cells {.*ack_sync_cpu_reg\[0\]$} ack_sync0]
set pl_io_sync [pl_io_cells {.*(req_sync_src|ack_sync_cpu|reset_sync_src|reset_sync_cpu)_reg\[[01]\]$} synchronizers]
set_property ASYNC_REG TRUE $pl_io_sync
# PS reset assertion/deassertion is asynchronous to l_clk. Recovery at the
# two reset synchronizer CLR inputs is intentionally not phase constrained;
# metastability on release is contained by this ASYNC_REG two-stage chain.
# Exception endpoints are EXACTLY these two CLR pins, never all source resets.
# Stage2 Q -> downstream source-reset recovery remains normally timed.
set pl_io_src_reset_sync [pl_io_cells {.*reset_sync_src_reg\[[01]\]$} source_reset_sync]
if {[llength $pl_io_src_reset_sync] != 2} {
  error "PL_IO reset CDC expected exactly two source reset synchronizer cells"
}
set pl_io_src_reset_clr [get_pins -of_objects $pl_io_src_reset_sync -filter {REF_PIN_NAME == CLR}]
if {[llength $pl_io_src_reset_clr] != 2} {
  error "PL_IO reset CDC expected exactly two asynchronous source-sync CLR pins"
}
# Resolve the real linked PS-reset driver, avoiding a hierarchy-wide exception.
set pl_io_ps_reset_nets [get_nets -segments -of_objects $pl_io_src_reset_clr]
set pl_io_ps_reset_immediate [get_pins -leaf -of_objects $pl_io_ps_reset_nets -filter {DIRECTION == OUT}]
# Synthesis may name the shared reset inverter after a control register. Trace
# its combinational cone to the actual PS register, retaining the exact CLR
# endpoints and verifying the real originating hierarchy.
set pl_io_ps_reset_drivers [all_fanin -flat -startpoints_only -to $pl_io_src_reset_clr]
if {[llength $pl_io_ps_reset_drivers] < 1 || [llength $pl_io_ps_reset_drivers] > 2} {
  error "PL_IO reset CDC expected one or two linked PS-reset driver pins"
}
foreach pl_io_driver $pl_io_ps_reset_drivers {
  if {![regexp {(^|/)sys_rstgen/} $pl_io_driver]} {
    error "PL_IO source reset synchronizer is not driven by linked PS sys_rstgen: $pl_io_driver"
  }
}
puts "PL_IO_RESET_CDC source_cells=$pl_io_src_reset_sync immediate=$pl_io_ps_reset_immediate roots=$pl_io_ps_reset_drivers async_clr_only=$pl_io_src_reset_clr"
set_false_path -from $pl_io_ps_reset_drivers -to $pl_io_src_reset_clr
# Only the first-stage metastability-catching data input is excepted.
set_false_path -to [get_pins -of_objects $pl_io_req0 -filter {REF_PIN_NAME == D}]
set_false_path -to [get_pins -of_objects $pl_io_ack0 -filter {REF_PIN_NAME == D}]

# The optional TRNG has eight intentional LUT1 loops. Only their first-stage
# sampler D pins are asynchronous to FCLK0; stage 1 and its consumers are timed.
set pl_io_trng [get_cells -quiet -hier -filter {REF_NAME == sle_sec_trng || ORIG_REF_NAME == sle_sec_trng}]
if {[llength $pl_io_trng]} {
  set ro_scope {(^|.*[./])trng/oscillator[./]}
  set ro_luts [get_cells -quiet -hier -regexp [format {%s.*[./]inverter$} $ro_scope] -filter {REF_NAME == LUT1}]
  set ro_first [get_cells -quiet -hier -regexp [format {%s.*[./]sync_ff0_reg$} $ro_scope]]
  set ro_sync [get_cells -quiet -hier -regexp [format {%s.*[./]sync_ff[01]_reg$} $ro_scope]]
  if {[llength $ro_luts] != 96 || [llength $ro_first] != 8 || [llength $ro_sync] != 16} {
    error "TRNG needs 96 ring inverters and eight two-stage samplers"
  }
  set ro_nets [get_nets -of_objects [get_pins -of_objects $ro_luts -filter {REF_PIN_NAME == O}]]
  set_property ALLOW_COMBINATORIAL_LOOPS TRUE $ro_nets
  set_property ASYNC_REG TRUE $ro_sync
  set_false_path -to [get_pins -of_objects $ro_first -filter {REF_PIN_NAME == D}]
  puts "PL_IO_TRNG_CDC inverters=[llength $ro_luts] synchronizer_registers=[llength $ro_sync] false_paths=[llength $ro_first]"
}

# E0149: implementation may replicate held-bundle registers. Preserve their
# origin association when Vivado replays these queries; exact RTL names alone
# omit cmd_command_src_reg[0]_rep* and lose BOTH existing 10ns constraints.
# Limit replica expansion to held bundles; synchronizer/reset cardinalities
# and their narrowly scoped exceptions above remain unchanged.
set pl_io_payload_cpu [pl_io_cells {.*mb_(epoch|flags|command|seq|phy_arg|phy_link|phy_init)_cpu_reg(\[[0-9]+\])?$} command_payload 1]
set pl_io_command_src [pl_io_cells {.*cmd_(epoch|flags|command|seq|phy_arg|phy_link|phy_init)_src_reg(\[[0-9]+\])?$} command_capture 1]
set pl_io_snapshot_src [pl_io_cells {.*(snapshot_src|phy_snapshot_src|result_src)_reg(\[[0-9]+\])?$} response_payload 1]
set pl_io_snapshot_cpu [pl_io_cells {.*(snapshot_cpu|phy_snapshot_cpu|ack_word_cpu)_reg(\[[0-9]+\])?$} response_capture 1]
set_max_delay -datapath_only 10.000 -from $pl_io_payload_cpu -to $pl_io_command_src
set_max_delay -datapath_only 10.000 -from $pl_io_snapshot_src -to $pl_io_snapshot_cpu

# The transport status and header share a dual-clock distributed RAM. The command
# ACK fences its last write before the CPU can accept a snapshot read.
set pl_io_snap_ram [get_cells -quiet -hier -regexp {.*transport_snap_ram_reg[^/]*/[^/]+$} -filter {IS_PRIMITIVE}]
if {[llength $pl_io_snap_ram]} {
  set pl_io_snap_targets {}
  foreach pin [all_fanout -flat -endpoints_only -from [get_pins -of_objects $pl_io_snap_ram -filter {DIRECTION == OUT}]] {
    set cp [get_pins -quiet -of_objects [get_cells -quiet -of_objects $pin] -filter {IS_CLOCK == 1}]
    if {[llength $cp] && [lsort -unique [get_clocks -quiet -of_objects $cp]] eq "clk_fpga_0"} {
      lappend pl_io_snap_targets $pin
    }
  }
  if {[llength $pl_io_snap_targets]} {
    set_max_delay -datapath_only 10.000 -from $pl_io_snap_ram -to $pl_io_snap_targets
  }
}

# RETAINED retained-slot commands reuse this SAME mailbox: mb_phy_arg_cpu carries
# {index,op} into cmd_phy_arg_src; mb_phy_init_cpu carries the 32-bit generation
# into cmd_phy_init_src. Above max-delay bounds cover both directions,
# including result_src -> ack_word_cpu and phy_snapshot_src -> phy_snapshot_cpu.
# The new rx_slot_ack/code_cpu consume only CPU-local captured registers. The
# indexed payload uses the existing dual-clock phy_payload_ram. Publication,
# held[], generations and oldest are l_clk-only outputs, NOT new CDC endpoints.
# Payload crosses through the indexed dual-clock RAM. Reservation, credits,
# observations and the queue's retirement status share l_clk on the board.
# Phase 3 extends IO TIME snapshot_src/snapshot_cpu by 16 bits for the
# coherent 0x0a8 capacity-drop sample. The same registered req/ack held-bundle
# transfer and the max-delay queries above cover those bits. Refresh
# with 0x080 and wait for 0x084 before reading. Reservation, class, event and
# observation ports are l_clk-local; phase 4 must install them before RX/ARM.

# Phase 4a-2c: coordinator exists only with RX_RESERVATIONS. Its registered
# request_cpu -> req_sync_src[0], close_pending -> end_req_sync_src[0], and
# ack_src -> ack_sync_cpu[0] use the first-stage-only exceptions above. The
# suffix match includes end_req_sync_src in both pl_io_req0 and pl_io_sync.
# mb_flags_cpu -> cmd_flags_src reuses the command bundle queries above.
# Executor conversion registers are held until the entire event drains, not
# merely until grant. The CPU-side +1 restores the half-open bound before
# either lower 32-bit window crosses directly into the source registers.
set pl_io_coord [get_cells -quiet -hier -filter {REF_NAME == sle_io_coordinator || ORIG_REF_NAME == sle_io_coordinator}]
if {[llength $pl_io_coord]} {
  pl_io_cells {.*coordinator/(end_)?req_sync_src_reg\[0\]$} coordinator_requests
  pl_io_cells {.*coordinator/ack_sync_cpu_reg\[0\]$} coordinator_ack
  foreach {bound launch} {open win_open close coordinator/window_close_cpu} {
    # The launch arithmetic can use a registered DSP or individual FD cells.
    set from [pl_io_cells [format {.*sle_io_transport/inst/%s_reg(\[[0-9]+\])?$} $launch] coordinator_window_${bound}_source 1]
    set to [pl_io_cells [format {.*coordinator/observation_window_%s_reg\[[0-9]+\]$} $bound] coordinator_window_${bound}_capture 1]
    set data [get_pins -of_objects $to -filter {REF_PIN_NAME == D}]
    if {[llength $data] != [llength $to]} {
      error "Coordinator window $bound capture missing D pins"
    }
    set_max_delay -datapath_only 10.000 -from $from -to $data
  }
  # Held one-bit result accompanies ACK; ready/failed capture it only after
  # both ACK synchronizer stages. It is not an independently synchronized bus.
  set pl_io_coord_result_src [pl_io_cells {.*coordinator/result_src_reg$} coordinator_result 1]
  set pl_io_coord_result_cpu [pl_io_cells {.*coordinator/(ready|failed)_cpu_reg$} coordinator_result_capture 1]
  set_max_delay -datapath_only 10.000 -from $pl_io_coord_result_src -to $pl_io_coord_result_cpu
  puts "PL_IO_COORDINATOR_CDC held_windows=64 held_flags=3 held_result=1 maxdelay_ns=10.000 skew_ns=10.000"
  # Phase 6 STOP FREEZE: stop/stopping -> coordinator/freeze_req_sync_src[0]
  # (request), coordinator/freeze_src -> frozen_ack_sync_cpu[0] (ACK) and the
  # registered level drain_src -> drained_ack_sync_cpu[0]. These names match
  # the req_sync_src/ack_sync_cpu first-stage queries above (ASYNC_REG and
  # D-pin false path only); stage 2 and every consumer stay timed. The one-bit
  # held stop_mb_flags_cpu -> stop_cmd_flags_src matches the command payload
  # max-delay/bus-skew query; it is captured only after both request stages.
  # freeze_src/keep_window_src reach the queue on the same l_clk: no crossing.
  pl_io_cells {.*coordinator/freeze_req_sync_src_reg\[0\]$} stop_freeze_request
  pl_io_cells {.*coordinator/(frozen|drained)_ack_sync_cpu_reg\[0\]$} stop_freeze_ack
  pl_io_cells {.*coordinator/stop_cmd_flags_src_reg$} stop_freeze_flags 1
  puts "PL_IO_STOP_CDC freeze_req=1 acks=2 held_flags=1"
}

# Health crossings are held single-bit requests, echoed acknowledgements or
# sticky flags. Never except stage2 or downstream source admission paths.
set pl_io_health_sync [pl_io_cells {.*(probe_req_sync_src|probe_ack_sync_cpu|clock_fault_sync_src|cadence_sync_cpu|anchor_sync_cpu|fault_sync_cpu)_reg\[[01]\]$} health_synchronizers]
if {[llength $pl_io_health_sync] != 12} {error "PL_IO health expected twelve synchronizer registers"}
set_property ASYNC_REG TRUE $pl_io_health_sync
set pl_io_health_sync0 [pl_io_cells {.*(probe_req_sync_src|probe_ack_sync_cpu|clock_fault_sync_src|cadence_sync_cpu|anchor_sync_cpu|fault_sync_cpu)_reg\[0\]$} health_sync0]
if {[llength $pl_io_health_sync0] != 6} {error "PL_IO health expected six first-stage registers"}
set_false_path -to [get_pins -of_objects $pl_io_health_sync0 -filter {REF_PIN_NAME == D}]

# FLUSH-success dearming consumes the same held result on ack_capture_cpu as
# ack_word_cpu. Qualify by result registers so CPU-local INIT/capture timing
# and every downstream health path remain ordinary timed paths.
set pl_io_result_src [pl_io_cells {.*sle_pl_io_rx_control/inst/result_src_reg(\[[0-9]+\])?$} health_held_result]
set pl_io_health_arm [pl_io_cells {.*sle_pl_io_rx_control/inst/health_armed_cpu_reg$} health_response_consumer]
if {[llength $pl_io_health_arm] != 1} {error "Health response consumer must be exactly one register"}
set pl_io_health_arm_pins [get_pins -of_objects $pl_io_health_arm -filter {REF_PIN_NAME == D || REF_PIN_NAME == CE}]
if {[llength $pl_io_health_arm_pins] < 1} {error "Health response consumer lacks D/CE pins"}
set_max_delay -datapath_only 10.000 -from $pl_io_result_src -to $pl_io_health_arm_pins
puts "PL_IO_HEALTH_HELD_RESULT sources=$pl_io_result_src targets=$pl_io_health_arm_pins maxdelay_ns=10.000 skew_ns=10.000"

proc pl_io_processing_cells {instance suffix label {replicas 0}} {
  set selected {}
  foreach c [get_cells -quiet -hier -filter "NAME =~ ${instance}/*"] {
    if {[regexp $suffix $c]} {lappend selected $c}
  }
  if {![llength $selected]} {error "Missing processing CDC $label in $instance"}
  if {$replicas} {return [get_cells -include_replicated_objects $selected]}
  return $selected
}
proc pl_io_processing_async_pin {cells pin label} {
  set pins [get_pins -of_objects $cells -filter "REF_PIN_NAME == $pin"]
  if {[llength $pins] != [llength $cells]} {error "Processing CDC $label missing $pin pins"}
  # EXACT enumerated reset/qualification endpoints, never all register CLRs.
  set_false_path -to $pins
}
proc pl_io_processing_held {from to} {
  set_max_delay -datapath_only 10.000 -from $from -to $to
  set_bus_skew 10.000 -from $from -to $to
}

foreach instance [get_cells -quiet -hier -filter {REF_NAME == sle_phy_rx_frame_queue || ORIG_REF_NAME == sle_phy_rx_frame_queue || REF_NAME == sle_sec_aes8_cdc || ORIG_REF_NAME == sle_sec_aes8_cdc}] {
  set local [get_cells -quiet -hier -regexp {.*local_reset[./]reset_sync_reg\[[01]\]$}]
  set cells {}
  foreach c $local {
    if {[string first "${instance}/" $c] != 0} {continue}
    set suffix [string range $c [expr {[string length $instance]+1}] end]
    if {[regexp {^local_reset[./]reset_sync_reg\[[01]\]$} $suffix]} {lappend cells $c}
  }
  if {![llength $cells]} {continue}
  if {[llength $cells] != 2} {error "Local reset requires two release registers: $instance"}
  set_property ASYNC_REG TRUE $cells
  pl_io_processing_async_pin $cells CLR "$instance/local_reset"
}

# SECURE held SECURITY incarnation and serialized TX job/byte mailboxes. Only
# toggle synchronizer stage 0 is excepted. Payloads have 10ns datapath
# bounds and remain immutable until their matching acknowledgement.
set pl_io_sec_bridge [get_cells -quiet -hier -filter {REF_NAME == sle_io_sec_tx || ORIG_REF_NAME == sle_io_sec_tx}]
if {[llength $pl_io_sec_bridge]} {
  set sec_sync [pl_io_cells {.*sec_tx_binding[./]binding/(job_sync|job_ack_sync|accepted_sync|io_sync|io_ack_sync)_reg\[[01]\]$} sec_toggle_sync]
  set_property ASYNC_REG TRUE $sec_sync
  set sec_first [pl_io_cells {.*sec_tx_binding[./]binding/(job_sync|job_ack_sync|accepted_sync|io_sync|io_ack_sync)_reg\[0\]$} sec_toggle_first]
  set_false_path -to [get_pins -of_objects $sec_first -filter {REF_PIN_NAME == D}]
  set sec_owner_re {.*(rx_owner_binding[./]binding|sle_io_transport/inst/rx_owner)/}
  # Transport's direct Key Vault commit bypasses the legacy command wrapper.
  set sec_installer_re {.*sle_io_transport/inst/keys[./]direct[./]lifecycle/}
  set sec_direct [format {%s(direct_security[./])?secret_valid_cpu_reg(_rep.*)?$} $sec_owner_re]
  set sec_data [format {%s(rx_key|rx_iv|initial_rx_counter|initial_tx_counter|rx_direction|tx_direction|security_ref)_reg(\[[0-9]+\])?$} $sec_installer_re]
  set sec_scope {.*sle_io_transport/inst/keys[./](session|epoch|profile_gen)_reg\[[0-9]+\]$}
  set incarnation [concat [pl_io_cells $sec_direct sec_direct_valid 1] [pl_io_cells $sec_data sec_installed_data 1] \
      [get_cells -quiet -hier -regexp -include_replicated_objects $sec_scope]]
  set incarnation_capture [pl_io_cells [format {%ssecurity_src_reg\[[0-9]+\]$} $sec_owner_re] sec_incarnation_capture 1]
  set_max_delay -datapath_only 10.000 -from $incarnation -to $incarnation_capture
  # The cleartext counter seed follows the same held owner request.
  set plain_seed [pl_io_cells [format {%splain_seed_hold_reg\[[0-9]+\]$} $sec_owner_re] sec_plain_seed 1]
  if {[llength $plain_seed]} {
    set_max_delay -datapath_only 10.000 -from $plain_seed -to $incarnation_capture
  }
  foreach {name from_expr to_expr} {
    job {.*sec_tx_binding[./]binding/job_bundle_cpu_reg\[[0-9]+\]$} {.*sec_tx_binding[./]binding/(frame_src|security_src|generation_src|length_src)_reg\[[0-9]+\]$}
    byte_request {.*sec_tx_binding[./]binding/io_bundle_cpu_reg\[[0-9]+\]$} {.*sec_tx_binding[./]binding/io_bundle_src_reg\[[0-9]+\]$}
    job_answer {.*sec_tx_binding[./]binding/answer_(failed|sn|nesn)_reg$} {.*sec_tx_binding[./]binding/(failed_cpu|sn_cpu|nesn_cpu|last_success_cpu)_reg$}
    byte_answer {.*sec_tx_binding[./]binding/answer_(byte|io_failed)_reg(\[[0-9]+\])?$} {.*sec_tx_binding[./]binding/(read_data_cpu|failed_cpu|last_success_cpu)_reg(\[[0-9]+\])?$}
  } {
    set from [pl_io_cells $from_expr sec_${name}_source 1]
    set to [pl_io_cells $to_expr sec_${name}_capture 1]
    set_max_delay -datapath_only 10.000 -from $from -to $to
  }
  set upgrade_inputs [concat $incarnation [pl_io_cells [format {%sbundle_cpu_reg\[[0-9]+\]$} $sec_owner_re] sec_upgrade_inputs 1]]
  set upgrade_check [pl_io_cells {.*(rx_owner_binding[./]binding|sle_io_transport/inst/rx_owner)/upgrade_allowed_src_reg$} sec_upgrade_check 1]
  set_max_delay -datapath_only 10.000 -from $upgrade_inputs -to $upgrade_check
  set snapshot_sync [pl_io_cells {.*snapshot_scrub_cpu_reg\[[01]\]$} sec_snapshot_scrub_sync]
  set_property ASYNC_REG TRUE $snapshot_sync
  set_false_path -to [get_pins -of_objects [pl_io_cells {.*snapshot_scrub_cpu_reg\[0\]$} sec_snapshot_scrub_first] -filter {REF_PIN_NAME == D}]
}

# SECURE AES8 computation/scratch scrub use FCLK0; CCM/LMAC use the owner clock.
# The source holds command_bundle/clear/preserve through ACK, and the fast
# domain holds answer_bundle until the next command. No broad clock exception.
set pl_io_aes_cdc [get_cells -quiet -hier -filter {REF_NAME == sle_sec_aes8_cdc || ORIG_REF_NAME == sle_sec_aes8_cdc}]
if {[llength $pl_io_aes_cdc]} {
  set aes_cdc_re {.*fast_serial_core[./]core/}
  foreach signal {ack_sync request_sync_fast} {
    set cells [pl_io_cells [format {%s%s_reg\[[01]\]$} $aes_cdc_re $signal] aes_${signal}]
    if {[llength $cells] != 2} {error "AES CDC $signal must have two stages"}
    set_property ASYNC_REG TRUE $cells
    set first [pl_io_cells [format {%s%s_reg\[0\]$} $aes_cdc_re $signal] aes_${signal}_first]
    set_false_path -to [get_pins -of_objects $first -filter {REF_PIN_NAME == D}]
  }
  set resets [pl_io_cells [format {%sreset_sync_fast_reg\[[01]\]$} $aes_cdc_re] aes_reset]
  if {[llength $resets] != 2} {error "AES fast reset requires two stages"}
  set_property ASYNC_REG TRUE $resets
  set_false_path -to [get_pins -of_objects $resets -filter {REF_PIN_NAME == CLR}]
  set aes_owner_clock rx_clk
  # The CCM key and mailbox block are held through ACK. The fast answer stays
  # held until the next request. Bound only the local mailbox captures.
  set mailbox [get_property NAME [lindex $pl_io_aes_cdc 0]]
  if {![regsub {(^|/)fast_serial_core[./]core$} $mailbox {} owner]} {error "AES mailbox parent missing: $mailbox"}
  set key_pattern [expr {$owner eq "" ? "key_reg_reg*" : "$owner/key_reg_reg*"}]
  set key_cells [get_cells -quiet -hier -include_replicated_objects -filter "NAME =~ $key_pattern"]
  if {![llength $key_cells]} {error "AES mailbox has no held CCM key: $mailbox"}
  set request_sources {}
  set request_captures {}
  foreach {name source_pattern capture_pattern source_clock destination_clock} [list \
    arguments {command_bundle_reg\[[0-9]+\]$} {(arguments_fast|key_fast)_reg\[[0-9]+\]$} $aes_owner_clock clk_fpga_0 \
    answer {answer_bundle_reg\[[0-9]+\]$} {answer_local_reg\[[0-9]+\]$} clk_fpga_0 $aes_owner_clock \
    preserve {command_preserve_reg$} {preserve_fast_reg$} $aes_owner_clock clk_fpga_0 \
    command_clear {command_clear_reg$} {clear_fast_reg$} $aes_owner_clock clk_fpga_0] {
    set from [pl_io_cells ${aes_cdc_re}${source_pattern} aes_${name}_source 1]
    if {$name eq "arguments"} {set from [concat $from $key_cells]}
    set clocks [lsort -unique [get_clocks -of_objects [get_pins -of_objects $from -filter {REF_PIN_NAME == C}]]]
    if {$clocks ne $source_clock} {error "AES $name has unexpected source clocks: $clocks != $source_clock"}
    set receivers [pl_io_cells ${aes_cdc_re}${capture_pattern} aes_${name}_capture 1]
    set clocks [lsort -unique [get_clocks -of_objects [get_pins -of_objects $receivers -filter {REF_PIN_NAME == C}]]]
    if {$clocks ne $destination_clock} {error "AES $name has unexpected receiver clocks: $clocks != $destination_clock"}
    set captures [get_pins -of_objects $receivers -filter {REF_PIN_NAME == D}]
    if {[llength $captures] != [llength $receivers]} {error "AES $name has incomplete capture pins"}
    set_max_delay -datapath_only 10.000 -from $from -to $captures
    if {$name eq "answer"} {
      set_bus_skew 10.000 -from $from -to $captures
    } else {
      lappend request_sources {*}$from
      lappend request_captures {*}$captures
    }
  }
  # The key, block and held control flags travel together on the request.
  set_bus_skew 10.000 -from $request_sources -to [lsort -unique $request_captures]
  puts "PL_IO_AES8_CDC request=2 ack=2 reset=2 held_bundles=4 skew_bundles=2 maxdelay_ns=10.000 skew_ns=10.000"
}
