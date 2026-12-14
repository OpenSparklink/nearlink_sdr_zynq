# SPDX-License-Identifier: AGPL-3.0-only
# Run only from a disposable prepared tree.
set ::env(ADI_IGNORE_VERSION_CHECK) 1
set ::env(ADI_DISABLE_MESSAGE_SUPPRESION) 1
set ::env(ADI_MAX_OOC_JOBS) [expr {[info exists ::env(SLE_VIVADO_OOC_JOBS)] ? $::env(SLE_VIVADO_OOC_JOBS) : 1}]
set root [file normalize [file join [file dirname [info script]] ..]]
source $root/pl_io-ant/board_vcxo_checks.tcl
set ::env(SLE_PL_IO_BOARD) [pl_io_vcxo_board]
# Thread count comes from build-support/fpga/vivado_local.py.
set_param general.maxThreads [expr {[info exists ::env(SLE_VIVADO_THREADS)] ? $::env(SLE_VIVADO_THREADS) : 4}]
# Native route reports otherwise run concurrently and compete for memory.
# Keep every report enabled. board_serial_reports.tcl also serializes the
# generated implementation-child report list (required by Vivado 2025.2).
set_param runs.enableParallelReportGen 0
set ips {
  util_cdc util_cdc_ip.tcl
  util_axis_fifo util_axis_fifo_ip.tcl
  axi_ad9361 axi_ad9361_ip.tcl
}
if {[file exists $root/baseline-bd-only.tag]} {
  lappend ips axi_dmac axi_dmac_ip.tcl axi_tdd axi_tdd_ip.tcl \
    util_pack/util_cpack2 util_cpack2_ip.tcl util_pack/util_upack2 util_upack2_ip.tcl
}
foreach {dir script} $ips {
  cd $root/library/$dir
  if {[file exists $root/reused-ip-metadata.json]} {
    if {![file exists component.xml]} {error "missing declared reused metadata: $dir"}
    puts "PL_IO_PACKAGE_REUSED $dir"
  } else {
    source $script
    if {$dir eq "util_cdc"} {
      # Vivado 2025.2 packages the chosen sync_data top's hierarchy only.
      # util_cdc is a source library: consumers also need sync_event/sync_gray.
      foreach group [ipx::get_file_groups -of_objects [ipx::current_core] -filter {NAME =~ *synthesis* || NAME =~ *simulation*}] {
        foreach name {sync_bits.v sync_data.v sync_event.v sync_gray.v} {
          if {[llength [ipx::get_files $name -of_objects $group]] == 0} {
            set f [ipx::add_file $name $group]
            set_property type verilogSource $f
          }
        }
      }
      ipx::update_checksums [ipx::current_core]
      ipx::save_core [ipx::current_core]
    }
    puts "PL_IO_PACKAGE_COMPLETE $dir"
    close_project
  }
}
cd $root/library/axi_vcxo_ctrl
source $root/pl_io-ant/package_vcxo.tcl
puts "PL_IO_PACKAGE_COMPLETE axi_vcxo_ctrl"
close_project
# The IP packager follows the default (FT2 disabled) hierarchy. Include the
# selected optional RTL in both views before BD parameters activate it.
proc pl_io_package_ft2 {} {
  set sources [glob -nocomplain sle_phy_ft2_*.v sle_phy_polar_*.v]
  if {![llength $sources]} {return}
  set core [ipx::current_core]
  foreach group [ipx::get_file_groups -of_objects $core -filter {NAME =~ *synthesis* || NAME =~ *simulation*}] {
    foreach name $sources {
      if {![llength [ipx::get_files $name -of_objects $group]]} {
        set_property type verilogSource [ipx::add_file $name $group]
      }
    }
  }
  ipx::update_checksums $core
  ipx::save_core $core
}
if {[file exists $root/library/sle_pl_io_rx_control/sle_pl_io_rx_control.v]} {
  cd $root/library/sle_pl_io_rx_control
  source $root/pl_io-ant/package_control.tcl
  pl_io_package_ft2
  puts "PL_IO_PACKAGE_COMPLETE sle_pl_io_rx_control"
  close_project
}
if {[file exists $root/library/sle_io_transport/sle_io_transport.v]} {
  cd $root/library/sle_io_transport
  source $root/pl_io-ant/package_io_transport.tcl
  pl_io_package_ft2
  puts "PL_IO_PACKAGE_COMPLETE sle_io_transport"
  close_project
}
cd $root/projects/ant
if {[file exists $root/baseline-bd-only.tag]} {
  set failed [catch {
    source ../../scripts/adi_env.tcl
    source $ad_hdl_dir/projects/scripts/adi_project_xilinx.tcl
    source $ad_hdl_dir/projects/scripts/adi_board.tcl
    adi_project_create ant 0 {} "xc7z020clg400-2"
  } message options]
} else {
  set failed [catch {source system_project.tcl} message options]
}
if {$failed} {
  puts "PL_IO_PROJECT_ERROR $message"
  puts [dict get $options -errorinfo]
}
if {[llength [get_bd_designs -quiet]] != 0} {
  set f [open $root/cpu-address-map.tsv w]
  puts $f "segment\toffset\trange\ttarget"
  foreach seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces sys_ps7/Data]] {
    puts $f "$seg\t[get_property OFFSET $seg]\t[get_property RANGE $seg]\t[get_property TARGET_SEGMENT $seg]"
  }
  close $f
  set f [open $root/cpu-address-map-properties.rpt w]
  foreach seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces sys_ps7/Data]] {
    puts $f [report_property -all -return_string $seg]
  }
  close $f
  write_bd_tcl -force $root/generated-system-bd.tcl
  set f [open $root/ps-tx-ip-properties.tsv w]
  set pl_io_property_cells {sys_ps7 axi_ad9361_dac_dma tx_upack}
  if {[file exists $root/production-tx.tag]} {
    if {[llength [get_bd_cells -quiet {axi_ad9361_dac_dma tx_upack}]]} {
      error "Production TX retains a removed DMA/pack cell"
    }
    set pl_io_property_cells {sys_ps7}
  }
  foreach cell $pl_io_property_cells {
    foreach prop [lsort [list_property [get_bd_cells $cell]]] {
      if {[string match CONFIG.* $prop]} {puts $f "$cell\t$prop\t[get_property $prop [get_bd_cells $cell]]"}
    }
  }
  close $f
}
if {$failed} {
  # Top wait_on_runs can return after the first failed OOC child while other
  # children still write logs/checkpoints. Collect their completion first.
  foreach run [get_runs -quiet] {
    if {[string match *Running* [get_property STATUS $run]]} {
      catch {wait_on_runs $run} child_error
      puts "PL_IO_FAILED_RUN_CHILD_FINAL $run [get_property STATUS $run]"
    }
  }
  if {![file exists $root/baseline-bd-only.tag] && [string match {*Timing Constraints NOT met*} $message]} {
    if {[catch {source $root/pl_io-ant/board_reports.tcl} report_error]} {
      puts "TRANSPORT_ROUTED_REPORT_ERROR $report_error"
    }
  }
  if {[catch {source $root/pl_io-ant/board_failure_reports.tcl} failure]} {puts "PL_IO_FAILURE_REPORTS_ERROR $failure"}
  exit 1
}
if {[file exists $root/baseline-bd-only.tag]} {
  puts "PASS_PL_IO_BASELINE_BD_IP_GENERATION no synthesis or bitstream"
  exit 0
}
if {[file exists $root/minimal-artifacts.tag]} {
  source $root/pl_io-ant/board_minimal_reports.tcl
} else {
  source $root/pl_io-ant/board_reports.tcl
}
puts "PASS_PL_IO_PROJECT_COMPLETE"
exit 0
