# SPDX-License-Identifier: AGPL-3.0-only
# Read-only post-route evidence. Enumerate endpoints before requesting paths,
# avoiding a global max_paths limit hiding recovery/removal checks.
source [file join [file dirname [info script]] board_vcxo_checks.tcl]
set pl_io_board [pl_io_vcxo_board]
pl_io_vcxo_inventory $pl_io_board
set release_pins [pl_io_vcxo_release_pins $pl_io_board]
set expected_release_count [llength $release_pins]
set vf [open $root/reports/vcxo-release-endpoints.tsv w]
puts $vf "endpoint\tref_name\tclock\tmax_paths\tmin_paths"
foreach kind {max min} {
  set filename $root/reports/vcxo-release-every-clr-$kind.rpt
  set f [open $filename w]; puts $f "Exact destination CLR count=[llength $release_pins]"; close $f
}
foreach pin [lsort $release_pins] {
  set cell [get_cells -of_objects $pin]
  set counts {}
  foreach kind {max min} {
    set paths [get_timing_paths -to $pin -delay_type $kind -max_paths 1]
    lappend counts [llength $paths]
    set f [open $root/reports/vcxo-release-every-clr-$kind.rpt a]
    puts $f "ENDPOINT $pin paths=[llength $paths]"; close $f
    report_timing -to $pin -delay_type $kind -max_paths 1 -append -file $root/reports/vcxo-release-every-clr-$kind.rpt
  }
  puts $vf "$pin\t[get_property REF_NAME $cell]\t[get_clocks -of_objects [get_pins -of_objects $cell -filter {REF_PIN_NAME == C}]]\t[join $counts \t]"
}
close $vf

set f [open $root/reports/vcxo-ref-capture-placement.rpt w]
foreach name {refsmp_sync refsmp_history refclksmp_sync refclksmp_history} {
  set cells [get_cells -hier -filter "NAME =~ */u_b205_ref_pll/${name}_reg* && IS_SEQUENTIAL"]
  if {[llength $cells] != 2} {error "VCXO reference chain $name requires two physical flops"}
  foreach cell $cells {
    puts $f "$cell REF_NAME=[get_property REF_NAME $cell] ASYNC_REG=[get_property ASYNC_REG $cell] LOC=[get_property LOC $cell] BEL=[get_property BEL $cell]"
    puts $f [report_property -all -return_string $cell]
  }
}
close $f
set spi [get_cells -quiet -hier -filter {NAME =~ */u_ltc2630_spi/* && IS_SEQUENTIAL}]
# Never issue report_timing with an empty -to (it can broaden the query).
if {![llength $spi]} {error "missing E310 SPI endpoints"}
foreach kind {max min} {
  report_timing -from [get_clocks clk_200M] -to $spi -delay_type $kind -max_paths 100 -nworst 1 -file $root/reports/vcxo-spi-positive-$kind-paths.rpt
}
puts "PASS_PL_IO_REVIEW_REPORTS_WRITTEN board=$pl_io_board exact_vcxo_release=$expected_release_count"
