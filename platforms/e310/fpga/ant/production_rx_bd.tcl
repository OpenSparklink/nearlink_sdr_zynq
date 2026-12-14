# SPDX-License-Identifier: AGPL-3.0-only
# Source-side PHY inputs, after preparation omits the vendor RX DMA allocation.
set pl_io_production_rx 1
foreach cell {axi_ad9361_adc_dma cpack} {
  if {[llength [get_bd_cells -quiet $cell]]} {error "Production RX retains $cell"}
}
if {[get_property CONFIG.PCW_USE_S_AXI_HP1 [get_bd_cells sys_ps7]] != 0} {
  error "Production RX must leave HP1 free for Transport"
}
ad_ip_instance sle_pl_io_rx_control sle_pl_io_rx_control
ad_connect axi_ad9361/l_clk sle_pl_io_rx_control/l_clk
ad_connect axi_ad9361/rst sle_pl_io_rx_control/raw_adc_reset
ad_connect rx_fir_decimator/data_out_0 sle_pl_io_rx_control/data_i
ad_connect rx_fir_decimator/data_out_1 sle_pl_io_rx_control/data_q
ad_connect rx_fir_decimator/valid_out_0 sle_pl_io_rx_control/valid_i
ad_connect rx_fir_decimator/valid_out_1 sle_pl_io_rx_control/valid_q
ad_connect GND axi_ad9361/adc_dovf
ad_ip_instance xlconcat pl_io_actual_mask [list NUM_PORTS 4]
ad_connect rx_fir_decimator/enable_out_0 pl_io_actual_mask/In0
ad_connect rx_fir_decimator/enable_out_1 pl_io_actual_mask/In1
ad_connect axi_ad9361/adc_enable_i1 pl_io_actual_mask/In2
ad_connect axi_ad9361/adc_enable_q1 pl_io_actual_mask/In3
ad_connect pl_io_actual_mask/dout sle_pl_io_rx_control/actual_enable_mask
ad_connect GND rx_fir_decimator/active
ad_connect GND sle_pl_io_rx_control/fir_active
ad_cpu_interconnect 0x43C10000 sle_pl_io_rx_control
set_property STEPS.OPT_DESIGN.TCL.PRE $ad_hdl_dir/pl_io-ant/board_cdc.tcl [get_runs impl_1]
save_bd_design
