# SPDX-License-Identifier: AGPL-3.0-only
# Resume a source-verified fully linked synthesis checkpoint in a fresh tree.
set root [pwd]
if {[file exists $root/vcxo-spi-physopt.tag]} {error "VCXO SPI physical replication has been retired"}
source $root/pl_io-ant/board_vcxo_checks.tcl
set ::env(SLE_PL_IO_BOARD) [pl_io_vcxo_board]
# Thread count comes from build-support/fpga/vivado_local.py.
set_param general.maxThreads [expr {[info exists ::env(SLE_VIVADO_THREADS)] ? $::env(SLE_VIVADO_THREADS) : 8}]
open_checkpoint $root/system-linked-synthesis-input.dcp
set blackboxes [get_cells -hier -filter {IS_BLACKBOX == 1}]
if {[llength $blackboxes] != 0} {error "Resume requires fully linked checkpoint, blackboxes=$blackboxes"}
puts "PL_IO_RESUME_FULLY_LINKED cells=[llength [get_cells -hier]] blackboxes=0"
source $root/pl_io-ant/board_cdc.tcl
array set pl_io_resume_args {OPT_DESIGN {} PLACE_DESIGN {} PHYS_OPT_DESIGN {} ROUTE_DESIGN {}}
if {[file exists $root/pl_io-ant/board_resume_directives.tcl]} {
  source $root/pl_io-ant/board_resume_directives.tcl
}
opt_design {*}$pl_io_resume_args(OPT_DESIGN)
if {[file exists $root/pl_io-ant/board_merge_control_sets.tcl]} {
  source $root/pl_io-ant/board_merge_control_sets.tcl
}
place_design {*}$pl_io_resume_args(PLACE_DESIGN)
if {[file exists $root/adc-fanout-opt.tag]} {error "ADC fanout physical replication has been retired"}
phys_opt_design {*}$pl_io_resume_args(PHYS_OPT_DESIGN)
route_design {*}$pl_io_resume_args(ROUTE_DESIGN)
# Preserve the completed physical implementation before optional long report
# formatting, so a report failure never requires resynthesis or rerouting.
file mkdir $root/reports
write_checkpoint -force $root/reports/system-routed-early.dcp
set pl_io_reports_open_design 1
source $root/pl_io-ant/board_reports.tcl
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
file mkdir $root/projects/ant/ant.runs/impl_1
write_bitstream -force $root/projects/ant/ant.runs/impl_1/system_top.bit
set setup [get_property SLACK [get_timing_paths -setup -max_paths 1]]
set hold [get_property SLACK [get_timing_paths -hold -max_paths 1]]
puts "PL_IO_RESUMED_FINAL_SLACK setup=$setup hold=$hold"
if {$setup < 0 || $hold < 0} {error "PL_IO resumed implementation timing gate failed"}
puts "PASS_PL_IO_RESUMED_IMPLEMENTATION no deployment claim"
exit 0
