# SPDX-License-Identifier: AGPL-3.0-only
# One bounded optimization of a copied routed DCP. Its clocks and constraints
# are retained: do not source board_cdc or reopen the input after optimization.
set root [pwd]
# Thread count comes from build-support/fpga/vivado_local.py.
set_param general.maxThreads [expr {[info exists ::env(SLE_VIVADO_THREADS)] ? $::env(SLE_VIVADO_THREADS) : 8}]
open_checkpoint $root/system-routed-input.dcp
if {[llength [get_cells -hier -filter {IS_BLACKBOX == 1}]] != 0} {
  error "Postroute optimization requires a fully linked design"
}
file mkdir $root/reports
report_route_status -file $root/reports/route-status-before.rpt
phys_opt_design -directive AggressiveExplore
report_route_status -file $root/reports/route-status-after.rpt
write_checkpoint -force $root/reports/system-routed-early.dcp
set pl_io_reports_open_design 1
source $root/pl_io-ant/board_reports.tcl
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
file mkdir $root/projects/ant/ant.runs/impl_1
write_bitstream -force $root/projects/ant/ant.runs/impl_1/system_top.bit
set setup [get_property SLACK [get_timing_paths -setup -max_paths 1]]
set hold [get_property SLACK [get_timing_paths -hold -max_paths 1]]
puts "PL_IO_POSTROUTE_FINAL_SLACK setup=$setup hold=$hold"
if {$setup < 0 || $hold < 0} {error "PL_IO postroute implementation timing gate failed"}
puts "PASS_PL_IO_POSTROUTE_IMPLEMENTATION no deployment claim"
exit 0
