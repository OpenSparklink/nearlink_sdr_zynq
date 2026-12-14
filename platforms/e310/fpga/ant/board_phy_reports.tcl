# SPDX-License-Identifier: AGPL-3.0-only
# Reports only; does not alter clocks, exceptions, placement or routing.
set phy_core [get_cells -quiet -hier -filter {NAME =~ */i_phy_rx}]
if {[llength $phy_core] == 0} {
  puts "PHY_FRAME_REPORT_NOT_PRESENT old checkpoint"
  return
}
if {[llength $phy_core] != 1} {error "Expected exactly one passive PHY RX core"}
report_utilization -cells $phy_core -hierarchical -file $root/reports/phy-rx-utilization.rpt
set queue [get_cells -hier -filter {NAME =~ */sle_pl_io_rx_control/inst/i_phy_queue}]
report_utilization -cells $queue -hierarchical -file $root/reports/phy-queue-utilization.rpt
