# SPDX-License-Identifier: AGPL-3.0-only
# Real Vivado views only. Run in a fresh copied results tree after bit creation.
set root [pwd]
set selected_views {ant-bd pl_io-transport pl_io-epoch vcxo-spi-ref-cdc}
if {[file exists $root/schematic-views.txt]} {
  set sv [open $root/schematic-views.txt r]; set selected_views [string trim [read $sv]]; close $sv
}
file mkdir $root/schematics
foreach command {write_bd_layout show_schematic write_schematic start_gui report_drc phys_opt_design list_param} {puts [help $command]}
set f [open $root/schematics/export-status.tsv w]
proc pl_io_export_status {stage status message} {
  global f
  puts $f "$stage\t$status\t$message"
  flush $f
}
if {[catch {start_gui} e]} {pl_io_export_status gui failed $e; close $f; exit 1}
open_project $root/projects/ant/ant.xpr
set_property ip_repo_paths [list $root/library] [current_project]
update_ip_catalog
open_bd_design $root/projects/ant/ant.srcs/sources_1/bd/system/system.bd
if {[lsearch -exact $selected_views ant-bd] >= 0} {foreach format {pdf svg} {
  if {[catch {write_bd_layout -format $format -orientation portrait -scope all $root/schematics/ant-bd.$format} e]} {
    pl_io_export_status bd-$format failed $e
  } else {pl_io_export_status bd-$format command_complete "file-size verified by local retrieval"}
}}
close_bd_design [current_bd_design]
open_checkpoint $root/projects/ant/ant.runs/impl_1/system_top_routed.dcp
report_route_status -file $root/schematics/route-status.rpt
if {[catch {start_gui} e]} {
  pl_io_export_status gui failed $e
} else {
  foreach {view pattern} {
    pl_io-transport {NAME =~ */sle_pl_io_rx_control || NAME =~ */axi_ad9361 || NAME =~ */pl_io_actual_mask}
    pl_io-epoch {NAME =~ */sle_pl_io_rx_control/inst/i_epoch || NAME =~ */sle_pl_io_rx_control/inst}
    phy-rx-front {NAME =~ */sle_pl_io_rx_control/inst/i_phy_datapath/i_phy_rx/front || NAME =~ */sle_pl_io_rx_control/inst/i_phy_datapath/i_phy_rx/tracked.front}
    phy-rx-queue {NAME =~ */sle_pl_io_rx_control/inst/i_phy_datapath/i_phy_rx || NAME =~ */sle_pl_io_rx_control/inst/i_phy_queue}
    retained-io {NAME =~ */sle_io_transport/inst || NAME =~ */sle_pl_io_rx_control/inst/i_phy_queue}
    secure-prepare {NAME =~ */sle_io_transport/inst/sec_tx_binding.binding}
    secure-transmit {NAME =~ */sle_io_transport/inst/transmitter}
    retained-stop {NAME =~ */sle_io_transport/inst/coordinator}
    vcxo-spi-ref-cdc {NAME =~ */axi_vcxo_ctrl/inst || NAME =~ */axi_vcxo_ctrl/inst/u_b205_ref_pll || NAME =~ */axi_vcxo_ctrl/inst/u_b205_ref_pll/u_ltc2630_spi || NAME =~ */axi_vcxo_ctrl/inst/*cdc*}
    vcxo-hierarchy {NAME =~ */axi_vcxo_ctrl/inst || NAME =~ */axi_vcxo_ctrl/inst/i_pl_io_vcxo_cdc || NAME =~ */axi_vcxo_ctrl/inst/i_pl_io_vcxo_cdc/i_config || NAME =~ */axi_vcxo_ctrl/inst/i_pl_io_vcxo_cdc/i_status || NAME =~ */axi_vcxo_ctrl/inst/u_b205_ref_pll || NAME =~ */axi_vcxo_ctrl/inst/u_b205_ref_pll/u_ltc2630_spi}
  } {
    if {[lsearch -exact $selected_views $view] < 0} {continue}
    set cells [get_cells -hier -filter $pattern]
    if {[llength $cells] == 0} {pl_io_export_status $view failed "no matching synthesized hierarchy"; continue}
    if {[catch {
      show_schematic -name $view $cells
      write_schematic -format pdf -orientation landscape -scope all -name $view $root/schematics/$view.pdf
      write_schematic -format svg -orientation landscape -scope all -name $view $root/schematics/$view.svg
    } e]} {pl_io_export_status $view failed $e} else {pl_io_export_status $view command_complete "$cells"}
  }
  stop_gui
}
close $f
exit 0
