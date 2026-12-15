# SPDX-License-Identifier: AGPL-3.0-only
proc pl_io_package_axi {cc size label} {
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
  if {[llength $buses] != 1} {error "$label AXI interface not uniquely inferred"}
  set bus [lindex $buses 0]
  set busname [get_property NAME $bus]
  # Replace any inferred map so ad_cpu_interconnect sees one register bank.
  set_property interface_mode slave $bus
  foreach map [ipx::get_memory_maps -of_objects $cc] {
    ipx::remove_memory_map [get_property NAME $map] $cc
  }
  ipx::add_memory_map s_axi $cc
  set_property slave_memory_map_ref s_axi $bus
  set ab [ipx::add_address_block registers [ipx::get_memory_maps s_axi -of_objects $cc]]
  set_property range $size $ab
  set_property width 32 $ab
  return $busname
}
