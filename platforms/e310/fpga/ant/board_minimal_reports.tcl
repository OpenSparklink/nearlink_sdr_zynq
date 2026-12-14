# SPDX-License-Identifier: AGPL-3.0-only
# User-selected minimum artifact set. This does not qualify CDC or bus skew.
file mkdir $root/reports
if {[info exists pl_io_report_checkpoint]} {
  open_checkpoint $pl_io_report_checkpoint
} else {
  open_run impl_1
}
report_timing_summary -delay_type min_max -max_paths 1 -report_unconstrained -file $root/reports/timing-route.rpt
report_utilization -file $root/reports/utilization-route.rpt
report_route_status -file $root/reports/route-status.rpt
report_drc -file $root/reports/drc-route.rpt
set f [open $root/reports/timing-gate.tsv w]
foreach kind {setup hold} {
  set path [get_timing_paths -$kind -max_paths 1]
  if {[llength $path] != 1} {error "No $kind timing path"}
  set slack [get_property SLACK $path]
  puts $f "$kind\t$slack"
  if {$slack < 0} {error "Minimal artifact candidate failed $kind timing: $slack"}
}
close $f
set f [open $root/reports/scope.txt w]
puts $f "Minimal artifacts: setup/hold summary, utilization, route status, DRC and bitstream."
puts $f "Full CDC, bus-skew report, extended paths and schematics NOT evaluated."
puts $f "No deployment or RF qualification. Constraints were not relaxed."
close $f
puts "PASS_PL_IO_MINIMAL_REPORTS no full CDC/bus-skew qualification"
