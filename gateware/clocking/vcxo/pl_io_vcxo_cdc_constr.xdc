# SPDX-License-Identifier: AGPL-3.0-only
# Exact VCXO scope: never import the generic ADI bundle false paths here.
proc pl_io_vcxo_cells {pattern count} {
    set cs [get_cells -hier -filter "NAME =~ $pattern && IS_SEQUENTIAL"]
    if {[llength $cs] != $count} {error "VCXO CDC cardinality $pattern: expected $count got [llength $cs]"}
    return $cs
}
proc pl_io_vcxo_bit {pattern bit} {
    set found {}
    foreach c [get_cells -hier -filter "NAME =~ $pattern && IS_SEQUENTIAL"] {
        if {[regexp [format {\[%d\]$} $bit] [get_property NAME $c]]} {lappend found $c}
    }
    if {[llength $found] != 1} {error "VCXO CDC bit $pattern/$bit ambiguous"}
    return $found
}
foreach {inst width} {i_config 19 i_status 17} {
    set p "*i_pl_io_vcxo_cdc/$inst"
    foreach {chain count} {up_xfer_state* 3 d_xfer_toggle_m* 3} {
        set cs [pl_io_vcxo_cells "$p/${chain}_reg*" $count]
        set_property ASYNC_REG TRUE $cs
        set_property SHREG_EXTRACT NO $cs
    }
    set req [pl_io_vcxo_cells "$p/up_xfer_toggle_reg" 1]
    set req1 [pl_io_vcxo_cells "$p/d_xfer_toggle_m1_reg" 1]
    set ack [pl_io_vcxo_cells "$p/d_xfer_toggle_reg" 1]
    set ack1 [pl_io_vcxo_cells "$p/up_xfer_state_m1_reg" 1]
    set_false_path -from $req -to $req1
    set_false_path -from $ack -to $ack1
    set src [pl_io_vcxo_cells "$p/up_xfer_data_reg*" $width]
    set dst [pl_io_vcxo_cells "$p/d_data_cntrl_int_reg*" $width]
    set dclk [get_clocks -of_objects [get_pins -of_objects [lindex $dst 0] -filter {REF_PIN_NAME == C}]]
    if {[llength $dclk] != 1} {error "VCXO CDC destination clock ambiguous: $p"}
    set bound [get_property PERIOD $dclk]
    set_max_delay -datapath_only $bound -from $src -to $dst
    set_bus_skew $bound -from $src -to $dst
}
set base "*i_pl_io_vcxo_cdc"
foreach {chain count} {plllck_axi_sync 2 plllck_sample_sync 2 axi_ready 3 sample_ready 3 sample_ready_axi 2 axi_ready_sample 2} {
    set cs [pl_io_vcxo_cells "$base/${chain}_reg*" $count]
    set_property ASYNC_REG TRUE $cs
    set_property SHREG_EXTRACT NO $cs
    set clr [get_pins -of_objects $cs -filter {REF_PIN_NAME == CLR}]
    if {[llength $clr] != $count} {error "VCXO ready async reset pins missing: $chain"}
}
set cs [pl_io_vcxo_cells "$base/sample_rst_sync_reg*" 3]
set_property ASYNC_REG TRUE $cs
set_property SHREG_EXTRACT NO $cs
set pre [get_pins -of_objects $cs -filter {REF_PIN_NAME == PRE}]
if {[llength $pre] != 3} {error "VCXO sample reset synchronizer preset pins missing"}
set_false_path -to $pre
set_false_path -from [pl_io_vcxo_bit "$base/sample_ready_reg*" 2] -to [pl_io_vcxo_bit "$base/sample_ready_axi_reg*" 0]
set_false_path -from [pl_io_vcxo_bit "$base/axi_ready_reg*" 2] -to [pl_io_vcxo_bit "$base/axi_ready_sample_reg*" 0]
# Mark only true first-two-stage synchronizers, not the later edge history.
foreach chain {refsmp_sync refclksmp_sync} {
    set cs [pl_io_vcxo_cells "*u_b205_ref_pll/${chain}_reg*" 2]
    set_property ASYNC_REG TRUE $cs
    set_property SHREG_EXTRACT NO $cs
}
# The selected external reference alone is asynchronous to clk_200M.
# 40M refclk_div remains timed against its related PLL-generated 200M clock.
set ref1 [pl_io_vcxo_bit "*u_b205_ref_pll/refsmp_sync_reg*" 0]
set_false_path -to [get_pins -of_objects $ref1 -filter {REF_PIN_NAME == D}]
