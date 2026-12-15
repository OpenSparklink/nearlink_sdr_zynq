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
set pl_io_mode POSTROUTE
source $root/pl_io-ant/board_finish_impl.tcl
