# SPDX-License-Identifier: AGPL-3.0-only
# Install the selected report scope in the implementation child even when
# the optional post-place ADC replication hook is absent.
if {[file exists [file join [file dirname [info script]] .. minimal-artifacts.tag]]} {
  source [file join [file dirname [info script]] board_serial_reports.tcl]
}
# SECURE previously reached bitgen before LUTLP-1 rejected its owner handshake.
# Check the fully linked synthesized design before paying for placement/route.
if {[file exists [file join [file dirname [info script]] .. secure-security-enabled.tag]]} {
  set pl_io_loop_report [file join [file dirname [info script]] .. reports]
  file mkdir $pl_io_loop_report
  report_drc -checks {LUTLP-1} -file [file join $pl_io_loop_report loops-preopt.rpt]
  if {[llength [get_drc_violations -quiet LUTLP-1*]]} {
    error "SECURE synthesized owner/SEC design contains a combinatorial loop"
  }
}
source [file join [file dirname [info script]] control_cdc.tcl]
source [file join [file dirname [info script]] io_transport_cdc.tcl]

if {[llength [get_cells -quiet -hier -filter {NAME =~ */axi_ad9361_adc_dma* || NAME =~ */cpack/*}]]} {
  error "Production RX still contains capture cells"
}
if {[llength [get_cells -quiet -hier -filter {NAME =~ */axi_ad9361_dac_dma* || NAME =~ */tx_fir_interpolator* || NAME =~ */tx_upack*}]]} {
  error "Production TX still contains legacy DMA/pack/FIR cells"
}
if {[file exists [file join [file dirname [info script]] vcxo_cdc.xdc]]} {
  source [file join [file dirname [info script]] board_vcxo_checks.tcl]
  set pl_io_board [pl_io_vcxo_board 1]
  puts "PL_IO_VCXO_PREOPT board=$pl_io_board config=19/19 status=17/17"
  # Keep the frozen XDC and these pre-opt checks exact; never reload on a DCP
  # after opt_design. Routed checks live in board_vcxo_checks.tcl.
  source [file join [file dirname [info script]] vcxo_cdc.xdc]
  foreach {inst width source_clock destination_clock period} [list i_config 19 clk_fpga_0 clk_200M 5.000 i_status 17 clk_200M clk_fpga_0 $::pl_io_cpu_period_ns] {
    foreach {role pattern expected_clock} [list source "*i_pl_io_vcxo_cdc/$inst/up_xfer_data_reg*" $source_clock destination "*i_pl_io_vcxo_cdc/$inst/d_data_cntrl_int_reg*" $destination_clock] {
      set cells [get_cells -hier -filter "NAME =~ $pattern && IS_SEQUENTIAL"]
      if {[llength $cells] != $width} {error "VCXO bundle $inst $role requires exactly $width bits"}
      set clocks [lsort -unique [get_clocks -of_objects [get_pins -of_objects $cells -filter {REF_PIN_NAME == C}]]]
      if {$clocks ne $expected_clock} {error "VCXO bundle $inst $role wrong clocks: $clocks != $expected_clock"}
      puts "PL_IO_VCXO_BUNDLE $inst role=$role count=[llength $cells] clocks=$clocks cells=$cells"
    }
    if {abs([get_property PERIOD [get_clocks $destination_clock]] - $period) > 0.001} {
      error "VCXO bundle $inst destination period changed from $period"
    }
    puts "PL_IO_VCXO_BUNDLE_BOUND $inst width=$width max_delay_ns=$period bus_skew_ns=$period"
  }
}
if {[llength [get_clocks -quiet rx_clk]]} {
  source [file join [file dirname [info script]] board_io_timing.tcl]
}
