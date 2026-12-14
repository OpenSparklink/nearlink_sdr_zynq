# SPDX-License-Identifier: AGPL-3.0-only
# Best-effort evidence on a failed run; never produces a completion marker.
file mkdir $root/failure-reports
set f [open $root/failure-reports/run-properties.rpt w]
foreach run [get_runs -quiet] { puts $f [report_property -all -return_string $run] }
close $f
foreach run {synth_1 impl_1} {
  if {![catch {open_run $run} err]} {
    foreach {name command} {
      timing {report_timing_summary -delay_type min_max -report_unconstrained -check_timing_verbose}
      cdc {report_cdc -details}
      drc {report_drc}
      utilization {report_utilization -hierarchical}
      clocks {report_clocks}
      check-timing {check_timing -verbose}
      exceptions {report_exceptions -coverage}
      exceptions-ignored {report_exceptions -ignored}
      bus-skew {report_bus_skew}
    } {
      if {[file exists $root/minimal-artifacts.tag] && $name in {cdc bus-skew}} {continue}
      if {[catch {{*}$command -file $root/failure-reports/$run-$name.rpt} e]} {
        set f [open $root/failure-reports/errors.log a]; puts $f "$run/$name: $e"; close $f
      }
    }
  } else {
    set f [open $root/failure-reports/errors.log a]; puts $f "$run open: $err"; close $f
  }
}
