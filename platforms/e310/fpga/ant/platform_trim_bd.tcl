# SPDX-License-Identifier: AGPL-3.0-only
# Run after the RX control and before connecting Transport.
# MODE_1R1T remains 0: the kernel tune and runtime profile read all four banks.
# No register, clock, reset fence or timing exception is added to a live path.
proc pl_io_trim_net {pin_name pin_names {port_names {}}} {
  set pin [get_bd_pins -quiet $pin_name]
  if {[llength $pin] != 1} {error "Platform trim requires pin $pin_name"}
  set net [get_bd_nets -quiet -of_objects $pin]
  if {[llength $net] != 1} {error "Platform trim requires one net at $pin_name"}
  set pins [get_bd_pins -quiet $pin_names]
  set ports {}
  if {[llength $port_names]} {set ports [get_bd_ports -quiet $port_names]}
  if {[llength $pins] != [llength $pin_names] || [llength $ports] != [llength $port_names] ||
      [lsort [get_bd_pins -quiet -of_objects $net]] ne [lsort $pins] ||
      [lsort [get_bd_ports -quiet -of_objects $net]] ne [lsort $ports]} {
    error "Platform trim endpoint set changed at $pin_name; review all consumers"
  }
  return $net
}
proc pl_io_trim_unconnected {pin_name} {
  set pin [get_bd_pins -quiet $pin_name]
  if {[llength $pin] != 1} {error "Platform trim requires pin $pin_name"}
  set nets [get_bd_nets -quiet -of_objects $pin]
  if {[llength $nets]} {pl_io_trim_net $pin_name [list $pin_name]}
}

# Prove the precondition, including the independent profile-monitor input.
set pl_io_trim_ground [get_bd_pins GND_1/dout]
if {[get_property CONFIG.CONST_VAL [get_bd_cells GND_1]] != 0} {
  error "Platform trim requires the existing ground constant"
}
foreach pin_name {rx_fir_decimator/active sle_pl_io_rx_control/fir_active} {
  if {[get_bd_nets -of_objects [get_bd_pins $pin_name]] ne
      [get_bd_nets -of_objects $pl_io_trim_ground]} {
    error "Platform trim requires fixed FIR bypass: $pin_name"
  }
}
if {[get_property CONFIG.MODE_1R1T [get_bd_cells axi_ad9361]] != 0} {
  error "Platform trim must retain the four software-visible AD9361 channels"
}

# Fixed ad_bus_mux uses combinational assigns. sync_bits starts at zero and
# samples only GND, so bypass is selected from configuration onward. Enumerate
# every current consumer before deleting the hierarchy; fail on extra loads.
set pl_io_trim_rx_routes {
  data 0 i0 {sle_pl_io_rx_control/data_i}
  data 1 q0 {sle_pl_io_rx_control/data_q}
  valid 0 i0 {sle_pl_io_rx_control/valid_i}
  valid 1 q0 {sle_pl_io_rx_control/valid_q}
  enable 0 i0 {pl_io_actual_mask/In0}
  enable 1 q0 {pl_io_actual_mask/In1}
}
set pl_io_trim_masters 4
if {[info exists pl_io_production_tx] && $pl_io_production_tx} {
  incr pl_io_trim_masters -1
}
foreach {kind index lane sinks} $pl_io_trim_rx_routes {
  set old rx_fir_decimator/${kind}_out_$index
  pl_io_trim_net $old [linsert $sinks 0 $old]
  set input rx_fir_decimator/${kind}_in_$index
  pl_io_trim_net $input [list $input axi_ad9361/adc_${kind}_$lane]
}
# decim_slice's output was disconnected by control integration. Its only input
# is the ADC GPIO readback bank; remove this unused sink, not the register bank.
pl_io_trim_unconnected decim_slice/Dout
pl_io_trim_net decim_slice/Din {axi_ad9361/up_adc_gpio_out decim_slice/Din}

# Keep the frozen wrapper port list and the idle TDD output level.
connect_bd_net $pl_io_trim_ground [get_bd_ports txdata_o]
if {[llength [get_bd_cells -quiet {axi_tdd_0 logic_inv}]] ||
    [llength [get_bd_nets -quiet -of_objects [get_bd_ports tdd_ext_sync]]]} {
  error "Platform trim retained external TDD logic"
}
if {[get_property CONFIG.NUM_MI [get_bd_cells axi_cpu_interconnect]] != $pl_io_trim_masters} {
  error "Platform trim requires exactly $pl_io_trim_masters allocated AXI ports before Transport"
}

foreach {kind index lane sinks} $pl_io_trim_rx_routes {
  set old rx_fir_decimator/${kind}_out_$index
  set net [get_bd_nets -of_objects [get_bd_pins $old]]
  foreach sink $sinks {
    disconnect_bd_net $net [get_bd_pins $sink]
    ad_connect axi_ad9361/adc_${kind}_$lane $sink
  }
  delete_bd_objs $net
}
delete_bd_objs [get_bd_cells {rx_fir_decimator decim_slice}]
if {[llength [get_bd_cells -quiet {rx_fir_decimator decim_slice}]]} {
  error "Platform trim left a removed RX FIR cell"
}
# Keep tdd_ext_sync and txdata_o ports for the E310 top.
validate_bd_design
save_bd_design
puts "PASS_PL_IO_PLATFORM_TRIM rx_fir=removed external_tdd=removed mode_1r1t=0 live_pipeline_delta=0"
