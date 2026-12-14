# SPDX-License-Identifier: AGPL-3.0-only
# Read-only routed/placed VCXO inventory shared by reports and the local probe.
# No constraints or netlist properties are changed here.
set ::pl_io_cpu_period_ns 10.000
set pl_io_cpu_period_file [file join [file dirname [info script]] cpu-period-ns.txt]
if {[file exists $pl_io_cpu_period_file]} {
  set pl_io_cpu_period_fd [open $pl_io_cpu_period_file r]
  set ::pl_io_cpu_period_ns [string trim [read $pl_io_cpu_period_fd]]
  close $pl_io_cpu_period_fd
  if {$::pl_io_cpu_period_ns ni {10.000 12.000}} {error "Unsupported bound FCLK0 period"}
}
proc pl_io_vcxo_board {{hook 0}} {
  global argv env
  # Implementation hooks run in a child Vivado with tool-owned argv. Only
  # board_stage/board_resume_impl export this identity, from the runner's checked -tclargs.
  if {$hook && [info exists env(SLE_PL_IO_BOARD)]} {
    set args [list $env(SLE_PL_IO_BOARD)]
  } else {set args $argv}
  if {[llength $args] == 0} {return e310}
  if {[llength $args] != 1 || [lindex $args 0] ne "e310"} {
    error "VCXO checks require board argument e310"
  }
  return [lindex $args 0]
}
proc pl_io_vcxo_expect {ok message} {
  if {!$ok} {
    incr ::pl_io_vcxo_errors
    puts "FAIL_VCXO_FACT $message"
  }
}
proc pl_io_vcxo_count {label objects expected} {
  set n [llength $objects]
  puts "VCXO_FACT $label count=$n expected=$expected objects={$objects}"
  pl_io_vcxo_expect [expr {$n == $expected}] "$label count=$n expected=$expected"
}
proc pl_io_vcxo_seq {pattern} {
  return [get_cells -quiet -hier -filter "NAME =~ $pattern && IS_SEQUENTIAL"]
}
proc pl_io_vcxo_bank {label pattern width clock {expected {}}} {
  set cells [pl_io_vcxo_seq $pattern]
  pl_io_vcxo_count $label $cells $width
  set bits {}
  foreach c $cells {
    if {[regexp {\[([0-9]+)\]$} $c -> bit]} {lappend bits $bit}
  }
  if {![llength $expected]} {
    for {set i 0} {$i < $width} {incr i} {lappend expected $i}
  }
  pl_io_vcxo_expect [expr {[lsort -integer $bits] eq $expected}] "$label exact bit set expected=$expected actual=$bits"
  if {[llength $cells]} {
    set clocks [lsort -unique [get_clocks -quiet -of_objects [get_pins -of_objects $cells -filter {REF_PIN_NAME == C}]]]
    puts "VCXO_FACT $label clocks={$clocks} expected=$clock"
    pl_io_vcxo_expect [expr {$clocks eq $clock}] "$label wrong clock $clocks"
  }
  return $cells
}
proc pl_io_vcxo_inventory {board} {
  set ::pl_io_vcxo_errors 0
  if {$board ne "e310"} {error "unknown VCXO board $board"}
  puts "VCXO_FACT board=$board phase=post_opt"
  pl_io_vcxo_count instance [get_cells -quiet -hier -filter {NAME =~ */axi_vcxo_ctrl/inst}] 1
  pl_io_vcxo_count cdc [get_cells -quiet -hier -filter {NAME =~ */axi_vcxo_ctrl/inst/i_pl_io_vcxo_cdc}] 1
  foreach {domain width srcclk dstclk} {i_config 19 clk_fpga_0 clk_200M i_status 17 clk_200M clk_fpga_0} {
    set base "*/axi_vcxo_ctrl/inst/i_pl_io_vcxo_cdc/$domain"
    pl_io_vcxo_bank $domain.source "$base/up_xfer_data_reg*" $width $srcclk
    pl_io_vcxo_bank $domain.destination "$base/d_data_cntrl_int_reg*" $width $dstclk
    foreach {chain count} {up_xfer_state* 3 d_xfer_toggle_m* 3 up_xfer_toggle 1 d_xfer_toggle 1} {
      pl_io_vcxo_count $domain.$chain [pl_io_vcxo_seq "$base/${chain}_reg*"] $count
    }
  }
  foreach {chain width clock} {sample_rst_sync 3 clk_200M plllck_axi_sync 2 clk_fpga_0 plllck_sample_sync 2 clk_200M axi_ready 3 clk_fpga_0 sample_ready 3 clk_200M sample_ready_axi 2 clk_fpga_0 axi_ready_sample 2 clk_200M} {
    pl_io_vcxo_bank $chain "*/i_pl_io_vcxo_cdc/${chain}_reg*" $width $clock
  }
  pl_io_vcxo_count cdc.async_reg [get_cells -quiet -hier -filter {NAME =~ */i_pl_io_vcxo_cdc/* && IS_SEQUENTIAL && ASYNC_REG == 1}] 29
  foreach name {refsmp_sync refsmp_history refclksmp_sync refclksmp_history} {
    pl_io_vcxo_bank $name "*/u_b205_ref_pll/${name}_reg*" 2 clk_200M
  }
  pl_io_vcxo_count refclk_div [pl_io_vcxo_seq "*/u_b205_ref_pll/refclk_div_reg"] 1
  foreach {clock period} [list vcxo_40m 25.000 clk_200M 5.000 clk_40M 25.000 clk_fpga_0 $::pl_io_cpu_period_ns] {
    set cs [get_clocks -quiet $clock]
    pl_io_vcxo_count clock.$clock $cs 1
    if {[llength $cs] == 1} {
      set actual [get_property PERIOD $cs]
      puts "VCXO_FACT clock.$clock period=$actual expected=$period"
      pl_io_vcxo_expect [expr {abs($actual-$period) <= 0.001}] "clock $clock wrong period $actual"
    }
  }
  set pll [get_cells -quiet -hier -filter {NAME =~ */axi_vcxo_ctrl/inst/clkgen && REF_NAME == PLLE2_ADV}]
  pl_io_vcxo_count pll $pll 1
  if {[llength $pll] == 1} {
    foreach {pin clock} {CLKIN1 vcxo_40m CLKOUT0 clk_200M CLKOUT1 clk_40M} {
      set p [get_pins -of_objects $pll -filter "REF_PIN_NAME == $pin"]
      set clocks [get_clocks -quiet -of_objects $p]
      puts "VCXO_FACT pll.$pin clocks={$clocks} expected=$clock"
      pl_io_vcxo_expect [expr {$clocks eq $clock}] "PLL $pin wrong clock $clocks"
    }
  }
  set spi [pl_io_vcxo_seq "*/u_ltc2630_spi/*"]
  puts "VCXO_FACT spi.sequential count=[llength $spi] expected=positive"
  pl_io_vcxo_expect [expr {[llength $spi] > 0}] "VCXO physical SPI sequential cone missing"
  # E310 uses C_S00_AXI_DATA_WIDTH=32 from
  # gateware/clocking/vcxo/prepared/src/axi_vcxo_ctrl_v1_0.v:14,88.
  # Frozen RTL: dependencies/sources/hdl-fixed-1978df29-v038/hdl-ant-derived/
  # library/axi_vcxo_ctrl/src/axi_vcxo_ctrl_v1_0_S00_AXI.v:106-107,244,417
  # (gateware/clocking/vcxo/manifest.json unchanged_required): ADDR_LSB=2,
  # OPT_MEM_ADDR_BITS=2; read/write decode [ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB]
  # retains address bits [4:2], not a zero-based three-bit bank.
  foreach name {axi_araddr axi_awaddr} {
    pl_io_vcxo_bank axi.$name "*/axi_vcxo_ctrl_v1_0_S00_AXI_inst/${name}_reg*" 3 clk_fpga_0 {2 3 4}
  }
  if {$::pl_io_vcxo_errors} {error "VCXO inventory board=$board failures=$::pl_io_vcxo_errors"}
  puts "PASS_VCXO_INVENTORY board=$board"
}

proc pl_io_vcxo_release_pins {pl_io_board} {
  set expected_release_count 44
  set release_pins [get_pins -of_objects [get_cells -hier -filter {NAME =~ */i_pl_io_vcxo_cdc/i_config/* || NAME =~ */i_pl_io_vcxo_cdc/i_status/*}] -filter {REF_PIN_NAME == CLR}]
  if {[llength $release_pins] != $expected_release_count} {error "VCXO destination release board=$pl_io_board requires exact $expected_release_count CLR pins; found [llength $release_pins]"}
  # Exact E310 destination list: 19 config + 17 status bits, four handshake
  # registers per domain. Compare names as well as count so a replacement CLR
  # cannot hide a missing endpoint. All endpoints must share one VCXO instance.
  set release_names {}
  set release_roots {}
  foreach pin $release_pins {
    if {![regexp {^(.*/axi_vcxo_ctrl/inst/i_pl_io_vcxo_cdc)/(i_(config|status)/.+/CLR)$} $pin -> instance name]} {
      error "Unexpected VCXO release endpoint: $pin"
    }
    lappend release_roots $instance
    lappend release_names $name
  }
  if {[llength [lsort -unique $release_roots]] != 1} {error "VCXO release endpoints require exactly one instance"}
  set root [lindex $release_roots 0]
  foreach {instance domain} {i_config sample i_status axi} {
    set pins [get_pins -of_objects [get_cells -hier -filter "NAME =~ $root/$instance/*"] -filter {REF_PIN_NAME == CLR}]
    set drivers [get_pins -leaf -of_objects [get_nets -segments -of_objects $pins] -filter {DIRECTION == OUT}]
    if {[lsort -unique $drivers] ne "$root/${domain}_d_rst_reg/Q"} {
      error "VCXO $instance destination reset must be driven by $domain reset Q: $drivers"
    }
  }
  set expected_release_names {}
  foreach {domain width} {i_config 19 i_status 17} {
    for {set bit 0} {$bit < $width} {incr bit} {
      lappend expected_release_names [format {%s/d_data_cntrl_int_reg[%d]/CLR} $domain $bit]
    }
    foreach name {d_xfer_toggle_reg d_xfer_toggle_m1_reg d_xfer_toggle_m2_reg d_xfer_toggle_m3_reg} {
      lappend expected_release_names $domain/$name/CLR
    }
  }
  set missing {}
  set unexpected {}
  foreach name $expected_release_names {
    if {[lsearch -exact $release_names $name] < 0} {lappend missing $name}
  }
  foreach name $release_names {
    if {[lsearch -exact $expected_release_names $name] < 0} {lappend unexpected $name}
  }
  if {[llength $missing] != 0 || [llength $unexpected] != 0} {
    error "VCXO release endpoint set mismatch board=$pl_io_board missing={$missing} unexpected={$unexpected}"
  }
  puts "VCXO_FACT release.CLR count=[llength $release_pins] expected=$expected_release_count missing={$missing} endpoints={$release_pins}"
  return $release_pins
}
