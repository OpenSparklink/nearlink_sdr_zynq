# SPDX-License-Identifier: AGPL-3.0-only
create_project sle_pl_io_rx_control . -force -part xc7z020clg400-2
add_files -norecurse [glob *.v]
set_property top sle_pl_io_rx_control [current_fileset]
ipx::package_project -root_dir . -vendor sle.org -library user -taxonomy /UserIP
set cc [ipx::current_core]
set_property name sle_pl_io_rx_control $cc
set_property version 1.0 $cc
ipx::remove_all_bus_interface $cc
foreach map [ipx::get_memory_maps -of_objects $cc] {
  ipx::remove_memory_map [get_property NAME $map] $cc
}
ipx::infer_bus_interfaces xilinx.com:interface:aximm_rtl:1.0 $cc
ipx::infer_bus_interface s_axi_aclk xilinx.com:signal:clock_rtl:1.0 $cc
ipx::infer_bus_interface s_axi_aresetn xilinx.com:signal:reset_rtl:1.0 $cc
ipx::infer_bus_interface l_clk xilinx.com:signal:clock_rtl:1.0 $cc
ipx::infer_bus_interface irq xilinx.com:signal:interrupt_rtl:1.0 $cc
set bus [ipx::get_bus_interfaces S_AXI -of_objects $cc]
if {[llength $bus] == 0} { set bus [ipx::get_bus_interfaces s_axi -of_objects $cc] }
if {[llength $bus] != 1} {error "control AXI interface not uniquely inferred"}
set busname [get_property NAME $bus]
set_property interface_mode slave $bus
# AXI inference may have created an automatic map; replace it before declaring
# the one reviewed register block, otherwise ad_cpu_interconnect maps two banks.
foreach map [ipx::get_memory_maps -of_objects $cc] {
  ipx::remove_memory_map [get_property NAME $map] $cc
}
ipx::add_memory_map s_axi $cc
set_property slave_memory_map_ref s_axi $bus
set ab [ipx::add_address_block registers [ipx::get_memory_maps s_axi -of_objects $cc]]
set_property range 4096 $ab
set_property width 32 $ab
ipx::associate_bus_interfaces -busif $busname -clock s_axi_aclk $cc
set clk [ipx::get_bus_interfaces s_axi_aclk -of_objects $cc]
set p [ipx::add_bus_parameter ASSOCIATED_RESET $clk]
set_property value s_axi_aresetn $p
set r [ipx::get_bus_interfaces s_axi_aresetn -of_objects $cc]
set p [ipx::add_bus_parameter POLARITY $r]
set_property value ACTIVE_LOW $p
ipx::infer_bus_interface raw_adc_reset xilinx.com:signal:reset_rtl:1.0 $cc
set r [ipx::get_bus_interfaces raw_adc_reset -of_objects $cc]
set p [ipx::add_bus_parameter POLARITY $r]
set_property value ACTIVE_HIGH $p
set lclk [ipx::get_bus_interfaces l_clk -of_objects $cc]
set p [ipx::add_bus_parameter ASSOCIATED_RESET $lclk]
set_property value raw_adc_reset $p
ipx::create_xgui_files $cc
ipx::update_checksums $cc
ipx::save_core $cc
