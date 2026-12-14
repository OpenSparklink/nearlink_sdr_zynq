# SPDX-License-Identifier: AGPL-3.0-only
# E0122: enumerate health crossings and each ordinary data/control endpoint.
# Keep missing paths explicit; constant D pins on CE-based sticky registers
# must not be reported as a passing timing path.
set health_sync_pattern {.*(probe_req_sync_src|probe_ack_sync_cpu|clock_fault_sync_src|cadence_sync_cpu|anchor_sync_cpu|fault_sync_cpu)_reg\[[01]\]$}
set health_sync [get_cells -quiet -hier -regexp $health_sync_pattern]
if {[llength $health_sync] == 0} {
  puts "PL_IO_HEALTH_REPORT absent_in_this_checkpoint"
} else {
  if {[llength $health_sync] != 12} {error "Health report requires twelve synchronizer registers"}
  set f [open $root/reports/pl_io-health-synchronizers.tsv w]
  puts $f "cell\tasync_reg\tlocation\tbel\tclock\tfirst_stage"
  set health_first {}
  foreach cell [lsort $health_sync] {
    set first [regexp {_reg\[0\]$} $cell]
    if {$first} {lappend health_first $cell}
    puts $f "$cell\t[get_property ASYNC_REG $cell]\t[get_property LOC $cell]\t[get_property BEL $cell]\t[get_clocks -of_objects [get_pins -of_objects $cell -filter {REF_PIN_NAME == C}]]\t$first"
  }
  close $f
  if {[llength $health_first] != 6} {error "Health report requires six first stages"}
  set health_state [get_cells -quiet -hier -regexp {.*(health_armed_cpu|probe_(req_cpu|pending_cpu|age_cpu|ack_src|echo_cpu)|(source_)?clock_timeout_cpu|cadence_(phase_src|fault_src)|anchor_(age_src|timeout_src)|source_fault_sticky_src)_reg(\[[0-9]+\])?$}]
  if {[llength $health_state] == 0} {error "Health state registers missing"}
  set health_timed $health_state
  foreach cell $health_sync {
    if {[lsearch -exact $health_first $cell] < 0} {lappend health_timed $cell}
  }
  set f [open $root/reports/pl_io-health-endpoints.tsv w]
  puts $f "pin\tclock\tmax_paths\tmax_slack\tmin_paths\tmin_slack"
  foreach kind {max min} {
    set ff [open $root/reports/pl_io-health-$kind.rpt w]
    puts $ff "Ordinary health cells=[llength $health_timed]; first synchronizer D pins excluded"
    close $ff
  }
  foreach cell [lsort -unique $health_timed] {
    foreach pin [get_pins -of_objects $cell -filter {REF_PIN_NAME == D || REF_PIN_NAME == CE}] {
      set fields {}
      foreach kind {max min} {
        set paths [get_timing_paths -quiet -to $pin -delay_type $kind -max_paths 1]
        set slack no_path
        if {[llength $paths] == 1} {set slack [get_property SLACK $paths]}
        lappend fields [llength $paths] $slack
        set ff [open $root/reports/pl_io-health-$kind.rpt a]
        puts $ff "ENDPOINT $pin paths=[llength $paths] slack=$slack"
        close $ff
        if {[llength $paths]} {
          report_timing -to $pin -delay_type $kind -max_paths 1 -append -file $root/reports/pl_io-health-$kind.rpt
        }
      }
      puts $f "$pin\t[get_clocks -of_objects [get_pins -of_objects $cell -filter {REF_PIN_NAME == C}]]\t[join $fields \t]"
    }
  }
  close $f
  puts "PL_IO_HEALTH_REPORT synchronizers=12 first_stages=6 ordinary_cells=[llength $health_timed]"
}

if {[llength $health_sync] != 0} {
  set result_cells [get_cells -hier -regexp {.*sle_pl_io_rx_control/inst/result_src_reg(\[[0-9]+\])?$}]
  set arm_cell [get_cells -hier -regexp {.*sle_pl_io_rx_control/inst/health_armed_cpu_reg$}]
  if {[llength $result_cells] == 0 || [llength $arm_cell] != 1} {error "Health held result report inventory mismatch"}
  set arm_pins [get_pins -of_objects $arm_cell -filter {REF_PIN_NAME == D || REF_PIN_NAME == CE}]
  set paths [get_timing_paths -quiet -from $result_cells -to $arm_pins -max_paths 32 -nworst 8 -delay_type max]
  if {[llength $paths] == 0} {error "Health held result path missing"}
  report_timing -from $result_cells -to $arm_pins -max_paths 32 -nworst 8 -delay_type max -file $root/reports/pl_io-health-held-result.rpt
  report_timing -from [get_clocks clk_fpga_0] -to $arm_pins -delay_type min_max -max_paths 20 -file $root/reports/pl_io-health-arm-local.rpt
  report_timing -from $arm_cell -delay_type min_max -max_paths 20 -file $root/reports/pl_io-health-arm-consumers.rpt
  set f [open $root/reports/pl_io-health-held-result.tsv w]
  puts $f "source\tdestination\tmax_slack\tconstraint"
  foreach path $paths {
    puts $f "[get_property STARTPOINT_PIN $path]\t[get_property ENDPOINT_PIN $path]\t[get_property SLACK $path]\t[get_property REQUIREMENT $path]"
    if {[get_property SLACK $path] < 0} {error "Health held result maxdelay failed"}
  }
  close $f
}
