# SPDX-License-Identifier: AGPL-3.0-only
# Check the production DAC boundary before validating the Transport BD.
if {![info exists pl_io_production_rx] || !$pl_io_production_rx} {
  error "Production TX requires production RX"
}
if {[llength [get_bd_cells -quiet axi_ad9361_dac_dma]] ||
    [get_property CONFIG.PCW_USE_S_AXI_HP2 [get_bd_cells sys_ps7]] != 0} {
  error "Production TX retains DMA or HP2"
}
if {[llength [get_bd_cells -quiet {tx_fir_interpolator tx_upack interp_slice logic_or logic_or_1}]]} {
  error "Production TX retains a legacy interpolation or packing cell"
}
proc phy_tx_dac_net {source sinks} {
  set pin [get_bd_pins $source]
  if {[llength $pin] != 1} {error "Production TX missing pin $source"}
  set nets [get_bd_nets -quiet -of_objects $pin]
  if {![llength $nets] && ![llength $sinks]} {return}
  set names [linsert $sinks 0 $source]
  set pins [get_bd_pins $names]
  if {[llength $nets] != 1 || [llength $pins] != [llength $names] ||
      [llength [get_bd_ports -quiet -of_objects $nets]] ||
      [lsort [get_bd_pins -quiet -of_objects $nets]] ne [lsort $pins]} {
    error "Production TX unexpected DAC consumer at $source"
  }
}
foreach {source sink} {
  sle_phy_dac_boundary/dac_i axi_ad9361/dac_data_i0
  sle_phy_dac_boundary/dac_q axi_ad9361/dac_data_q0
  sle_phy_dac_boundary/underflow axi_ad9361/dac_dunf
} {phy_tx_dac_net $source [list $sink]}
puts "PASS_PL_IO_PRODUCTION_TX dma=removed pack=removed fir=removed live_pipeline_delta=0"
