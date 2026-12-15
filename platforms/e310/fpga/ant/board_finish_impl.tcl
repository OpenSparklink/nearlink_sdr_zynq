# SPDX-License-Identifier: AGPL-3.0-only
write_checkpoint -force $root/reports/system-routed-early.dcp
set pl_io_reports_open_design 1
source $root/pl_io-ant/board_reports.tcl
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
file mkdir $root/projects/ant/ant.runs/impl_1
write_bitstream -force $root/projects/ant/ant.runs/impl_1/system_top.bit
set setup [get_property SLACK [get_timing_paths -setup -max_paths 1]]
set hold [get_property SLACK [get_timing_paths -hold -max_paths 1]]
puts "PL_IO_${pl_io_mode}_FINAL_SLACK setup=$setup hold=$hold"
if {$setup < 0 || $hold < 0} {error "PL_IO [string tolower $pl_io_mode] implementation timing gate failed"}
puts "PASS_PL_IO_${pl_io_mode}_IMPLEMENTATION no deployment claim"
exit 0
