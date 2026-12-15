# SPDX-License-Identifier: AGPL-3.0-only
create_project sle_pl_io_rx_control . -force -part xc7z020clg400-2
add_files -norecurse [glob *.v]
set_property top sle_pl_io_rx_control [current_fileset]
ipx::package_project -root_dir . -vendor sle.org -library user -taxonomy /UserIP
set cc [ipx::current_core]
set_property name sle_pl_io_rx_control $cc
set_property version 1.0 $cc
source [file join [file dirname [info script]] package_axi.tcl]
set busname [pl_io_package_axi $cc 4096 "control"]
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
