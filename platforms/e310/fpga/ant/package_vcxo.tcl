# SPDX-License-Identifier: AGPL-3.0-only
# Package the disposable ant VCXO HDL, including any hash-verified increment.
create_project axi_vcxo_ctrl . -force -part xc7z020clg400-2
add_files -norecurse [glob src/*.v]
set_property top axi_vcxo_ctrl [current_fileset]
ipx::package_project -root_dir . -vendor user.org -library user -taxonomy /UserIP
set cc [ipx::current_core]
set_property name axi_vcxo_ctrl $cc
set_property version 1.0 $cc
ipx::infer_bus_interfaces xilinx.com:interface:aximm_rtl:1.0 $cc
ipx::infer_bus_interface s00_axi_aclk xilinx.com:signal:clock_rtl:1.0 $cc
ipx::infer_bus_interface s00_axi_aresetn xilinx.com:signal:reset_rtl:1.0 $cc
set clk [ipx::get_bus_interfaces s00_axi_aclk -of_objects $cc]
set p [ipx::add_bus_parameter ASSOCIATED_BUSIF $clk]
set_property value s00_axi $p
set p [ipx::add_bus_parameter ASSOCIATED_RESET $clk]
set_property value s00_axi_aresetn $p
set r [ipx::get_bus_interfaces s00_axi_aresetn -of_objects $cc]
set p [ipx::add_bus_parameter POLARITY $r]
set_property value ACTIVE_LOW $p
ipx::create_xgui_files $cc
ipx::update_checksums $cc
ipx::save_core $cc
