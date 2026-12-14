# SPDX-License-Identifier: AGPL-3.0-only
# Invoke only inside the disposable library/sle_io_transport directory.
create_project sle_io_transport . -force -part xc7z020clg400-2
set_property ip_repo_paths [file normalize ..] [current_project]
update_ip_catalog
add_files -norecurse [lsearch -all -inline -not -regexp [glob *.v] {^sle_phy_dac_(boundary|hold)\.v$}]
add_files -norecurse [glob *.mem]
set_property top sle_io_transport [current_fileset]
ipx::package_project -root_dir . -vendor sle.org -library user -taxonomy /UserIP
set cc [ipx::current_core]
set_property name sle_io_transport $cc
set_property version 1.0 $cc
# Reuse the original FIFO source library and its CDC source dependency.
# The pinned Vivado util_cdc package has no gray XDC: our linked constraints
# must explicitly bound/mark the new FIFO synchronizers before implementation.
foreach group [ipx::get_file_groups -of_objects $cc] {
  ipx::add_subcore analog.com:user:util_axis_fifo:1.0 $group
}
ipx::remove_all_bus_interface $cc
foreach map [ipx::get_memory_maps -of_objects $cc] {
  ipx::remove_memory_map [get_property NAME $map] $cc
}
ipx::infer_bus_interfaces xilinx.com:interface:aximm_rtl:1.0 $cc
ipx::infer_bus_interface s_axi_aclk xilinx.com:signal:clock_rtl:1.0 $cc
ipx::infer_bus_interface s_axi_aresetn xilinx.com:signal:reset_rtl:1.0 $cc
ipx::infer_bus_interface l_clk xilinx.com:signal:clock_rtl:1.0 $cc
ipx::infer_bus_interface irq xilinx.com:signal:interrupt_rtl:1.0 $cc
set buses [ipx::get_bus_interfaces S_AXI -of_objects $cc]
if {[llength $buses] == 0} {set buses [ipx::get_bus_interfaces s_axi -of_objects $cc]}
if {[llength $buses] != 1} {error "PHY TX AXI interface not uniquely inferred"}
set bus [lindex $buses 0]
set busname [get_property NAME $bus]
set_property interface_mode slave $bus
foreach map [ipx::get_memory_maps -of_objects $cc] {
  ipx::remove_memory_map [get_property NAME $map] $cc
}
ipx::add_memory_map s_axi $cc
set_property slave_memory_map_ref s_axi $bus
set ab [ipx::add_address_block registers [ipx::get_memory_maps s_axi -of_objects $cc]]
set_property range 16384 $ab
set_property width 32 $ab
set dma_bus [ipx::get_bus_interfaces M_AXI_DMA -of_objects $cc]
if {[llength $dma_bus] == 0} {set dma_bus [ipx::get_bus_interfaces m_axi_dma -of_objects $cc]}
if {[llength $dma_bus] == 0} {
  set dma_ports [get_property NAME [ipx::get_ports m_axi_dma_* -of_objects $cc]]
  ipx::infer_bus_interface $dma_ports xilinx.com:interface:aximm_rtl:1.0 $cc
  set dma_bus [ipx::get_bus_interfaces M_AXI_DMA -of_objects $cc]
  if {[llength $dma_bus] == 0} {
    set dma_bus [ipx::get_bus_interfaces m_axi_dma -of_objects $cc]
  }
}
if {[llength $dma_bus] != 1} {error "Transport DMA AXI interface not uniquely inferred"}
set_property name M_AXI_DMA $dma_bus
set_property interface_mode master $dma_bus
foreach {name value} {PROTOCOL AXI3 DATA_WIDTH 64 ID_WIDTH 1 ADDR_WIDTH 32} {
  set p [ipx::get_bus_parameters $name -of_objects $dma_bus]
  if {[llength $p] == 0} {set p [ipx::add_bus_parameter $name $dma_bus]}
  set_property value $value $p
  if {[get_property VALUE $p] ne $value} {error "Unexpected Transport DMA $name"}
}
set dma_space [ipx::get_address_spaces M_AXI_DMA -of_objects $cc]
if {[llength $dma_space] == 0} {set dma_space [ipx::add_address_space M_AXI_DMA $cc]}
set_property master_address_space_ref M_AXI_DMA $dma_bus
set_property range 4294967296 $dma_space
set_property width 64 $dma_space
set clk [ipx::get_bus_interfaces s_axi_aclk -of_objects $cc]
set cp [ipx::get_bus_parameters ASSOCIATED_BUSIF -of_objects $clk]
if {[llength $cp] == 0} {set cp [ipx::add_bus_parameter ASSOCIATED_BUSIF $clk]}
set_property value ${busname}:M_AXI_DMA $cp
set cp [ipx::get_bus_parameters ASSOCIATED_RESET -of_objects $clk]
if {[llength $cp] == 0} {set cp [ipx::add_bus_parameter ASSOCIATED_RESET $clk]}
set_property value s_axi_aresetn $cp
set rp [ipx::add_bus_parameter POLARITY [ipx::get_bus_interfaces s_axi_aresetn -of_objects $cc]]
set_property value ACTIVE_LOW $rp
ipx::create_xgui_files $cc
ipx::update_checksums $cc
ipx::save_core $cc
