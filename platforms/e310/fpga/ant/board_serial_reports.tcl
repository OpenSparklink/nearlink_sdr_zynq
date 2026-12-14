# SPDX-License-Identifier: AGPL-3.0-only
# Implementation-child hook. Vivado 2025.2 emits generate_parallel_reports
# even with runs.enableParallelReportGen=0. Execute that same report list
# synchronously to keep report workers within this host's memory budget.
set pl_io_minimal_reports [file exists [file join [file dirname [info script]] .. minimal-artifacts.tag]]
proc generate_parallel_reports {args} {
  global pl_io_minimal_reports
  if {[llength $args] != 2 || [lindex $args 0] ne "-reports"} {
    error "Unexpected generated report invocation: $args"
  }
  set reports [lindex $args 1]
  if {[string match *report_route_status* $reports]} {
    # Native runs save their routed DCP after reports; retain the real routed
    # design first so a report failure does not discard completed routing.
    write_checkpoint -force system_top_routed_early.dcp
  }
  puts "PL_IO_SERIAL_REPORTS count=[llength $reports]"
  foreach command $reports {
    if {$pl_io_minimal_reports && [lindex $command 0] ni {report_drc report_utilization report_route_status report_timing_summary}} {
      puts "PL_IO_MINIMAL_REPORT_OMITTED [lindex $command 0] user-selected scope"
      continue
    }
    puts "PL_IO_SERIAL_REPORT_BEGIN $command"
    uplevel #0 $command
    puts "PL_IO_SERIAL_REPORT_END [lindex $command 0]"
  }
}
puts "PL_IO_SERIAL_REPORT_HOOK installed in implementation child"
