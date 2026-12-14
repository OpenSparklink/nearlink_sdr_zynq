# SPDX-License-Identifier: AGPL-3.0-only
file mkdir $root/reports
set pl_io_same_run_skew {}
if {[info exists pl_io_report_checkpoint]} {
  open_checkpoint $pl_io_report_checkpoint
} elseif {![info exists pl_io_reports_open_design]} {
  open_run impl_1
  # A completed named run already checked this exact routed design. No
  # constraints/netlist are changed by the read-only reports below. Procedural
  # checkpoint/ECO flows never enter this branch and still compute a new report.
  if {[get_property STATUS [get_runs impl_1]] eq "write_bitstream Complete!"} {
    set pl_io_same_run_skew [file join [get_property DIRECTORY [get_runs impl_1]] system_top_bus_skew_routed.rpt]
    if {![file isfile $pl_io_same_run_skew] || [file size $pl_io_same_run_skew] == 0} {
      error "Completed impl_1 lacks its required native bus-skew report"
    }
  }
}
set f [open $root/reports/pll-connectivity.rpt w]
foreach cell [get_cells -hier -filter {REF_NAME == PLLE2_ADV || REF_NAME == MMCME2_ADV}] {
  puts $f [report_property -all -return_string $cell]
  foreach pin [get_pins -of_objects $cell] {puts $f "$pin\t[get_nets -of_objects $pin]\t[get_clocks -quiet -of_objects $pin]"}
}
close $f
set f [open $root/reports/drc-rule-properties.rpt w]
puts $f [report_property -all -return_string [get_drc_checks REQP-1839]]
close $f
puts [help report_drc]
set f [open $root/reports/drc-parameters.rpt w]
foreach parameter [list_param] {
  if {[string match drc.* $parameter]} {puts $f "$parameter\t[get_param $parameter]"}
}
close $f
report_utilization -hierarchical -file $root/reports/utilization-route.rpt
report_utilization -hierarchical -hierarchical_depth 6 -file $root/reports/utilization-hier-deep.rpt
report_utilization -file $root/reports/utilization-device.rpt
report_route_status -file $root/reports/route-status.rpt
set slices [open $root/reports/slices-by-ip.tsv w]
puts $slices "instance\toccupied_slices"
foreach ip [get_cells -quiet -hier -filter {PARENT == i_system_wrapper/system_i}] {
  set leaves [get_cells -quiet -hier -filter "NAME =~ $ip/* && IS_PRIMITIVE"]
  if {![llength $leaves]} {continue}
  set sites [get_sites -quiet -of_objects $leaves -filter {SITE_TYPE =~ SLICE*}]
  puts $slices "$ip\t[llength [lsort -unique $sites]]"
}
close $slices
report_timing_summary -delay_type min_max -report_unconstrained -check_timing_verbose -file $root/reports/timing-route.rpt
report_design_analysis -congestion -complexity -min_congestion_level 3 -file $root/reports/congestion-complexity.rpt
report_design_analysis -timing -max_paths 50 -setup -file $root/reports/setup-path-analysis.rpt
report_control_sets -verbose -file $root/reports/control-sets.rpt
report_timing -delay_type max -sort_by group -max_paths 100 -nworst 1 -file $root/reports/setup-by-group.rpt
set f [open $root/reports/timing-gate.tsv w]
foreach kind {setup hold} {
  set path [get_timing_paths -$kind -max_paths 1]
  if {[llength $path] != 1} { error "no $kind timing path; cannot establish timing gate" }
  puts $f "$kind\t[get_property SLACK $path]"
}
close $f
report_timing -delay_type max -slack_lesser_than 0 -max_paths 300 -nworst 1 -file $root/reports/failing-setup-paths.rpt
report_timing -delay_type min -slack_lesser_than 0 -max_paths 300 -nworst 1 -file $root/reports/failing-hold-paths.rpt
foreach {label launch capture} {vcxo-internal clk_200M clk_200M vcxo-config clk_fpga_0 clk_200M vcxo-status clk_200M clk_fpga_0} {
  report_timing -from [get_clocks $launch] -to [get_clocks $capture] -delay_type max -slack_lesser_than 0 -max_paths 300 -nworst 1 -file $root/reports/failing-$label-paths.rpt
}
check_timing -verbose -file $root/reports/check-timing.rpt
set reset_clr [get_pins -of_objects [get_cells -hier -regexp {.*reset_sync_src_reg\[[01]\]$}] -filter {REF_PIN_NAME == CLR}]
if {[llength $reset_clr] != 2} {error "Reset-cone report requires exactly two CLR endpoints"}
set reset_roots [all_fanin -flat -startpoints_only -to $reset_clr]
set f [open $root/reports/pl_io-reset-cone.rpt w]
puts $f "exact_async_clr=$reset_clr timing_startpoints=$reset_roots"
foreach pin $reset_roots {
  set cell [get_cells -of_objects $pin]
  puts $f [report_property -all -return_string $cell]
  puts $f [report_property -all -return_string $pin]
  set q [get_pins -of_objects $cell -filter {REF_PIN_NAME == Q}]
  puts $f "origin_Q=$q nets=[get_nets -of_objects $q] leaf_endpoints=[all_fanout -flat -endpoints_only -from $q]"
}
close $f
report_timing -from [get_pins -of_objects [get_cells -hier -regexp {.*reset_sync_src_reg\[1\]$}] -filter {REF_PIN_NAME == Q}] -max_paths 20 -delay_type min_max -file $root/reports/pl_io-reset-release-consumer-paths.rpt
report_cdc -details -file $root/reports/cdc-route.rpt
report_drc -file $root/reports/drc-route.rpt
report_methodology -file $root/reports/methodology-route.rpt
report_clock_interaction -file $root/reports/clock-interaction.rpt
report_clocks -file $root/reports/clocks.rpt
report_exceptions -coverage -file $root/reports/exceptions.rpt
report_exceptions -ignored -file $root/reports/exceptions-ignored.rpt
report_exceptions -scope_override -file $root/reports/exceptions-scope-override.rpt
if {$pl_io_same_run_skew ne {}} {
  file copy -force $pl_io_same_run_skew $root/reports/bus-skew.rpt
  puts "PL_IO_BUS_SKEW_REUSED exact_completed_impl_1=$pl_io_same_run_skew"
} else {
  report_bus_skew -file $root/reports/bus-skew.rpt
}
if {[llength [get_cells -quiet -hier -regexp {.*axi_ad9361_adc_dma/.*}]]} {error "Production RX retains the RX DMA"}
report_io -file $root/reports/io.rpt
set f [open $root/reports/pll-connectivity.rpt w]
foreach cell [get_cells -hier -filter {REF_NAME == PLLE2_ADV || REF_NAME == MMCME2_ADV}] {
  puts $f [report_property -all -return_string $cell]
  foreach pin [get_pins -of_objects $cell] {
    puts $f "$pin\t[get_nets -of_objects $pin]\t[get_clocks -quiet -of_objects $pin]"
  }
}
close $f
set f [open $root/reports/pl_io-synchronizer-placement.rpt w]
foreach pattern {{.*(req_sync_src|ack_sync_cpu|reset_sync_src|reset_sync_cpu)_reg.*} {.*sync_rewind/.*i_sync_(in|out)/.*}} {
  set cells [get_cells -hier -regexp $pattern]
  puts $f "$pattern\t[llength $cells]"
  foreach cell $cells {
    puts $f "$cell\t[get_property ASYNC_REG $cell]\t[get_property LOC $cell]\t[get_property BEL $cell]"
    foreach pin [get_pins -of_objects $cell -filter {REF_PIN_NAME == C}] {puts $f "$pin\t[get_clocks -of_objects $pin]"}
  }
}
close $f
set f [open $root/reports/pl_io-mailbox-endpoints.rpt w]
foreach {label pattern} {
  command_cpu {.*mb_(epoch|flags|command|seq|phy_arg|phy_link|phy_init|iq_target)_cpu_reg(\[[0-9]+\])?$}
  command_src {.*cmd_(epoch|flags|command|seq|phy_arg|phy_link|phy_init|iq_target)_src_reg(\[[0-9]+\])?$}
  response_src {.*(snapshot_src|phy_snapshot_src|diag_snapshot_src|iq_snapshot_src|result_src)_reg(\[[0-9]+\])?$}
  response_cpu {.*(snapshot_cpu|phy_snapshot_cpu|diag_snapshot_cpu|iq_snapshot_cpu|ack_word_cpu)_reg(\[[0-9]+\])?$}
} {
  set cells [get_cells -hier -regexp -include_replicated_objects $pattern]
  puts $f "$label\t[llength $cells]"
  foreach cell $cells {puts $f "$cell\t[get_clocks -of_objects [get_pins -of_objects $cell -filter {REF_PIN_NAME == C}]]"}
}
close $f
# E0119 passive counter increment and snapshot capture must remain timed.
# Optional for older checkpoints; required/checked by the E0119 acceptance review.
set pl_io_observations [get_cells -quiet -hier -regexp {.*observation_(pairs|clocks|flags)_src_reg(\[[0-9]+\])?$}]
if {[llength $pl_io_observations] > 0} {
  set f [open $root/reports/pl_io-observation-endpoints.rpt w]
  puts $f "observation_registers=[llength $pl_io_observations]"
  foreach cell $pl_io_observations {
    puts $f "$cell\t[get_property REF_NAME $cell]\t[get_clocks -of_objects [get_pins -of_objects $cell -filter {REF_PIN_NAME == C}]]"
  }
  close $f
  set pl_io_observation_d [get_pins -of_objects $pl_io_observations -filter {REF_PIN_NAME == D}]
  report_timing -to $pl_io_observation_d -delay_type max -max_paths 1000 -nworst 1 -file $root/reports/pl_io-observation-setup.rpt
  report_timing -to $pl_io_observation_d -delay_type min -max_paths 1000 -nworst 1 -file $root/reports/pl_io-observation-hold.rpt
  set pl_io_snapshot [get_cells -hier -regexp {.*/snapshot_src_reg(\[[0-9]+\])?$}]
  report_timing -from $pl_io_observations -to $pl_io_snapshot -delay_type max -max_paths 200 -nworst 1 -file $root/reports/pl_io-observation-snapshot-setup.rpt
  report_timing -from $pl_io_observations -to $pl_io_snapshot -delay_type min -max_paths 200 -nworst 1 -file $root/reports/pl_io-observation-snapshot-hold.rpt
}
# RX sample phase and epoch-base registers.
# Enumerate D pins to avoid reporting CLR/CE or truncating endpoint coverage.
set pl_io_identity [get_cells -quiet -hier -regexp {.*(half_valid_src|pair_valid_src|anchored_base)_reg(\[[0-9]+\])?$}]
if {[llength $pl_io_identity] > 0} {
  set f [open $root/reports/pl_io-identity-endpoints.rpt w]
  puts $f "identity_registers=[llength $pl_io_identity]"
  foreach cell $pl_io_identity {
    puts $f "$cell\t[get_property REF_NAME $cell]\t[get_clocks -of_objects [get_pins -of_objects $cell -filter {REF_PIN_NAME == C}]]"
  }
  close $f
  set pl_io_identity_d [get_pins -of_objects $pl_io_identity -filter {REF_PIN_NAME == D}]
  report_timing -to $pl_io_identity_d -delay_type max -max_paths 2000 -nworst 1 -file $root/reports/pl_io-identity-setup.rpt
  report_timing -to $pl_io_identity_d -delay_type min -max_paths 2000 -nworst 1 -file $root/reports/pl_io-identity-hold.rpt
}
# report_bus_skew has no -from/-to filter; the full response-bundle constraint
# and its coverage are retained in bus-skew.rpt and system-effective.xdc.
source [file join [file dirname [info script]] board_health_reports.tcl]
source [file join [file dirname [info script]] board_phy_reports.tcl]
write_checkpoint -force $root/reports/system-routed.dcp
set vcxo_cdc [get_cells -quiet -hier -filter {NAME =~ */i_pl_io_vcxo_cdc}]
if {[llength $vcxo_cdc] != 0} {
  set f [open $root/reports/vcxo-cdc-placement.rpt w]
  foreach cell [get_cells -hier -filter {NAME =~ */i_pl_io_vcxo_cdc/* && IS_SEQUENTIAL}] {
    puts $f "$cell\t[get_property REF_NAME $cell]\t[get_property ASYNC_REG $cell]\t[get_property LOC $cell]\t[get_property BEL $cell]"
  }
  close $f
  foreach {label pattern} {config *i_pl_io_vcxo_cdc/i_config/up_xfer_data_reg* status *i_pl_io_vcxo_cdc/i_status/up_xfer_data_reg*} {
    set sources [get_cells -hier -filter "NAME =~ $pattern && IS_SEQUENTIAL"]
    report_timing -from $sources -max_paths 100 -delay_type max -file $root/reports/vcxo-$label-bundle-paths.rpt
  }
  set ready2 [get_cells -hier -filter {NAME =~ */i_pl_io_vcxo_cdc/* && ASYNC_REG == 1 && IS_SEQUENTIAL}]
  report_timing -from $ready2 -max_paths 100 -delay_type min_max -file $root/reports/vcxo-cdc-release-consumer-paths.rpt
}
write_verilog -force $root/reports/system-routed.v
write_xdc -force $root/reports/system-effective.xdc
set f [open $root/reports/run-status.tsv w]
foreach run [get_runs -quiet] { puts $f "$run\t[get_property STATUS $run]\t[get_property PROGRESS $run]" }
close $f
puts "PASS_PL_IO_REPORTS_WRITTEN"
if {[llength $vcxo_cdc] != 0} {source [file join [file dirname [info script]] board_review_reports.tcl]}
