# SPDX-License-Identifier: AGPL-3.0-only
ad_ip_instance sle_io_transport sle_io_transport
ad_ip_parameter sle_io_transport CONFIG.DMA_MASTER 1
if {[info exists transport_timed_fastlock] && $transport_timed_fastlock} {
  ad_ip_parameter sle_io_transport CONFIG.TIMED_FASTLOCK 1
  create_bd_port -dir O fastlock_select_owned
  create_bd_port -dir O -from 2 -to 0 fastlock_select_slot
  ad_connect sle_io_transport/fastlock_select_owned fastlock_select_owned
  ad_connect sle_io_transport/fastlock_select_slot fastlock_select_slot
}
foreach {param value} {
  RETAINED_IO_ONLY 1 OBJECT_ID_WIDTH 16 GROUP_AGGREGATE 1 BRAM_CONTEXT 1
  CHECK_DUPLICATE_IN_HW 0
  RX_RETAIN_SLOTS 1 RX_RESERVATIONS 1 RX_LMAC 1 TX_LMAC 1
  CONTEXT_COUNT 8 REPLY_ADMISSION 1
} { ad_ip_parameter sle_pl_io_rx_control CONFIG.$param $value }
ad_ip_parameter sle_io_transport CONFIG.RX_RESERVATIONS 1
if {[info exists transport_ft2_link] && $transport_ft2_link} {
  ad_ip_parameter sle_pl_io_rx_control CONFIG.FT2_LINK 1
  ad_ip_parameter sle_io_transport CONFIG.FT2_LINK 1
  ad_ip_parameter sle_io_transport CONFIG.TIMED_PHY_ENABLE 1
  if {[info exists transport_long_tx] && $transport_long_tx} {
    ad_ip_parameter sle_pl_io_rx_control CONFIG.LONG_TX 1
    ad_ip_parameter sle_io_transport CONFIG.LONG_TX 1
  }
}
if {[info exists transport_tail_pairs]} {
  ad_ip_parameter sle_io_transport CONFIG.SELF_MASK_TAIL_PAIRS $transport_tail_pairs
}
if {$transport_multirate_link} {
  ad_ip_parameter sle_io_transport CONFIG.MULTIRATE_LINK 1
  ad_ip_parameter sle_pl_io_rx_control CONFIG.MULTIRATE_LINK 1
}
# The transport uses MULTIRATE_RX for START/reconfiguration and timed PHY.
# Only the control instance exposes the optional unbound GFSK read window.
if {$transport_multirate_link || $transport_multirate_rx} {
  ad_ip_parameter sle_io_transport CONFIG.MULTIRATE_RX 1
}
if {$transport_multirate_rx} {
  ad_ip_parameter sle_pl_io_rx_control CONFIG.MULTIRATE_RX 1
}
ad_ip_parameter sle_io_transport CONFIG.SECURITY_DATAPATH 1
ad_ip_parameter sle_io_transport CONFIG.SYNTH_RO 1
ad_ip_parameter sle_pl_io_rx_control CONFIG.SECURITY 1
ad_ip_parameter sle_pl_io_rx_control CONFIG.SECURITY_COUNTERS 1
ad_ip_parameter sle_pl_io_rx_control CONFIG.SHARED_AES 1
foreach name {ccm_aes_request ccm_aes_reply} {
  ad_connect sle_pl_io_rx_control/$name sle_io_transport/$name
}
foreach name {sec_entropy_valid sec_entropy_word} {
  ad_connect GND sle_io_transport/$name
}
ad_connect VCC sle_io_transport/sec_entropy_error
ad_cpu_interconnect 0x43C40000 sle_io_transport
set_property CONFIG.PCW_USE_S_AXI_HP1 {1} [get_bd_cells sys_ps7]
set_property CONFIG.PCW_S_AXI_HP1_DATA_WIDTH {64} [get_bd_cells sys_ps7]
ad_connect sys_cpu_clk sys_ps7/S_AXI_HP1_ACLK
connect_bd_intf_net [get_bd_intf_pins sle_io_transport/M_AXI_DMA] [get_bd_intf_pins sys_ps7/S_AXI_HP1]
assign_bd_address -target_address_space /sle_io_transport/M_AXI_DMA [get_bd_addr_segs sys_ps7/S_AXI_HP1/HP1_DDR_LOWOCM] -force
ad_cpu_interrupt ps-13 mb-13 sle_io_transport/irq
ad_cpu_interrupt ps-12 mb-12 sle_pl_io_rx_control/irq
foreach {irq_pin index} {sle_io_transport/irq 13 sle_pl_io_rx_control/irq 12} {
  set irq_net [get_bd_nets -of_objects [get_bd_pins $irq_pin]]
  set ps_net [get_bd_nets -of_objects [get_bd_pins sys_concat_intc/In$index]]
  if {[llength $irq_net] != 1 || $irq_net ne $ps_net} {
    error "$irq_pin must drive sys_concat_intc/In$index"
  }
}
ad_connect axi_ad9361/l_clk sle_io_transport/l_clk
foreach pin {s_axi_aclk s_axi_aresetn l_clk} {
  set rx_net [get_bd_nets -of_objects [get_bd_pins sle_pl_io_rx_control/$pin]]
  set io_net [get_bd_nets -of_objects [get_bd_pins sle_io_transport/$pin]]
  if {[llength $rx_net] != 1 || $rx_net ne $io_net} {error "IO and RX must share $pin"}
}
foreach {rx io} {
  io_resetn_src source_resetn io_clock_fault_cpu clock_fault_cpu
  rx_absolute_now_src now_src rx_absolute_valid_src sample_valid_src
  rx_epoch_src epoch_src rx_epoch_valid_src epoch_valid_src rx_source_base_src base_src
  rx_now32_src now32_src rx_abs_now32_src abs_now32_src rx_base32_src base32_src
  rx_reservation_enable_src reservation_enable_src rx_now_valid_src rx_phy_ready_src
} { ad_connect sle_pl_io_rx_control/$rx sle_io_transport/$io }
foreach pin [get_bd_pins sle_io_transport/rx_*] {
  set name [get_property NAME $pin]
  if {$name eq "rx_phy_ready_src"} {continue}
  ad_connect sle_pl_io_rx_control/$name sle_io_transport/$name
}
ad_connect GND sle_io_transport/other_take
ad_connect GND sle_io_transport/tx_fence_src
foreach name {rx_diag_hold_src rx_publish_valid_src rx_publish_allow_src} {
  ad_connect GND sle_pl_io_rx_control/$name
}
foreach pin [get_bd_pins sle_io_transport/sec_tx_*] {
  set name [get_property NAME $pin]
  ad_connect sle_pl_io_rx_control/$name sle_io_transport/$name
}

add_files -norecurse $ad_hdl_dir/library/sle_io_transport/sle_phy_dac_hold.v
add_files -norecurse $ad_hdl_dir/library/sle_io_transport/sle_phy_dac_boundary.v
create_bd_cell -type module -reference sle_phy_dac_boundary sle_phy_dac_boundary
ad_connect axi_ad9361/l_clk sle_phy_dac_boundary/dac_clk
ad_connect sys_cpu_resetn sle_phy_dac_boundary/resetn
ad_connect axi_ad9361/rst sle_phy_dac_boundary/raw_reset
ad_ip_instance xlconcat phy_tx_actual_mask [list NUM_PORTS 4]
foreach {signal index} {i0 0 q0 1 i1 2 q1 3} {
  ad_connect axi_ad9361/dac_enable_$signal phy_tx_actual_mask/In$index
}
ad_connect phy_tx_actual_mask/dout sle_phy_dac_boundary/enable_mask
ad_connect axi_ad9361/dac_valid_i0 sle_phy_dac_boundary/valid_i
ad_connect axi_ad9361/dac_valid_q0 sle_phy_dac_boundary/valid_q
ad_connect sle_phy_dac_boundary/tick sle_io_transport/dac_tick
ad_connect sle_phy_dac_boundary/profile_ok sle_io_transport/dac_profile_ok
ad_connect sle_io_transport/dac_i sle_phy_dac_boundary/stream_i
ad_connect sle_io_transport/dac_q sle_phy_dac_boundary/stream_q
ad_connect sle_io_transport/dac_take sle_phy_dac_boundary/stream_take
ad_connect sle_io_transport/dac_active sle_phy_dac_boundary/stream_active
ad_connect sle_io_transport/dac_expect_sample sle_phy_dac_boundary/stream_expect
ad_connect sle_phy_dac_boundary/dac_i axi_ad9361/dac_data_i0
ad_connect sle_phy_dac_boundary/dac_q axi_ad9361/dac_data_q0
ad_connect GND axi_ad9361/dac_data_i1
ad_connect GND axi_ad9361/dac_data_q1
ad_connect sle_phy_dac_boundary/underflow axi_ad9361/dac_dunf
source $ad_hdl_dir/pl_io-ant/production_tx_bd.tcl
foreach cell {axi_ad9361_adc_dma axi_ad9361_dac_dma cpack upack axi_hp1_interconnect} {
  if {[llength [get_bd_cells -quiet $cell]]} {error "Transport retains $cell"}
}
set dma_pin [get_bd_intf_pins sle_io_transport/M_AXI_DMA]
set hp1_pin [get_bd_intf_pins sys_ps7/S_AXI_HP1]
set dma_net [get_bd_intf_nets -of_objects $dma_pin]
if {[llength $dma_net] != 1 || $dma_net ne [get_bd_intf_nets -of_objects $hp1_pin] ||
    [lsort [get_bd_intf_pins -of_objects $dma_net]] ne [lsort [concat $dma_pin $hp1_pin]] ||
    [llength [get_bd_intf_ports -quiet -of_objects $dma_net]]} {
  error "Transport DMA must connect directly and exclusively to HP1"
}
set hp1_clk [get_bd_nets -of_objects [get_bd_pins sys_ps7/S_AXI_HP1_ACLK]]
set dma_clk [get_bd_nets -of_objects [get_bd_pins sle_io_transport/s_axi_aclk]]
if {[llength $hp1_clk] != 1 || $hp1_clk ne $dma_clk || $hp1_clk ne [get_bd_nets sys_cpu_clk]} {
  error "Transport DMA and HP1 must share sys_cpu_clk"
}
validate_bd_design
save_bd_design
