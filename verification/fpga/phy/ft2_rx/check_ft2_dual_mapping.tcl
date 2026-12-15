# SPDX-License-Identifier: AGPL-3.0-only
# Vivado batch: -source check_ft2_dual_mapping.tcl -tclargs <routed.dcp>
# Alternatively, source this script without arguments in an open routed design.
# This mapping contract is specific to the E310 dual-path FT2 RX frontend.
if {$argc == 1} {
    open_checkpoint [lindex $argv 0]
} elseif {$argc != 0 || [current_design -quiet] eq ""} {
    error "Supply a routed checkpoint or open the routed design first"
}
if {![report_route_status -boolean_check ROUTED_FULLY]} {
    error "The design is not fully routed"
}
# IP packaging prefixes REF_NAME and can uniquify it. ORIG_REF_NAME identifies
# the RTL module. Use full NAME filters for its descendants after synthesis.
set front [get_cells -quiet -hier -filter {IS_PRIMITIVE == 0 && (ORIG_REF_NAME == sle_phy_ft2_symbol_rx || REF_NAME == sle_phy_ft2_symbol_rx)}]
if {[llength $front] != 1} {error "Expected one FT2 frontend, found: $front"}
puts "FT2_FRONT $front"

# The two independently addressed histories must each own block RAM. Checking
# both scopes also avoids accidentally counting the small block_iq workspace.
foreach bank {confirmation_history replay_history} {
    set scope $front/acquire/$bank
    set ram [get_cells -quiet -hier -filter "IS_PRIMITIVE && NAME =~ $scope/* && REF_NAME =~ RAM*"]
    set blocks 0
    set other 0
    foreach cell $ram {
        set type [get_property REF_NAME $cell]
        if {$type in {RAMB18E1 RAMB36E1}} {
            incr blocks
            set output_reg [get_property DOA_REG $cell]
            puts "FT2_HISTORY $bank $cell $type [get_property LOC $cell] [get_property RAM_MODE $cell] DOA_REG=$output_reg"
            if {$bank eq "confirmation_history" && $output_reg != 1} {
                error "Expected a registered confirmation history output on $cell"
            }
        } else {
            incr other
        }
    }
    if {!$blocks || $other} {
        error "$bank requires dedicated RAMB18E1/RAMB36E1 storage: block=$blocks other_ram=$other"
    }
}

set dsp [get_cells -quiet -hier -filter "IS_PRIMITIVE && NAME =~ $front/* && REF_NAME == DSP48E1"]
set multipliers {}
foreach cell $dsp {
    set relative [string range $cell [expr {[string length $front] + 1}] end]
    set mode [get_property USE_MULT $cell]
    puts "FT2_DSP $relative DSP48E1 [get_property LOC $cell] $mode"
    if {$mode eq "MULTIPLY"} {lappend multipliers $relative}
}

# Count physical multipliers, including multipliers fused with an adder.
# Four banks of four cover live differential search on both inputs, the
# confirmation microsequence and the selected packet-body demodulator.
foreach {operation pattern expected} {
    raw_acquisition      {^raw/}                                          4
    filtered_acquisition {^acquire/scoring/(ii|qq|iq|qi|dr|di)(_reg)?(__[0-9]+)?$} 4
    confirmation         {^acquire/confirm/confirmation_mult\[[0-3]\]\.multiplier/}   4
    packet_body          {^carrier/}                                      4
} {
    set count [llength [lsearch -all -regexp $multipliers $pattern]]
    puts "FT2_MULT $operation $count"
    if {$count != $expected} {error "$operation has $count multipliers, expected $expected"}
}
# The channel FIR retains its independently synthesized tap arithmetic.
set filter_dsp [get_cells -quiet -hier -filter "IS_PRIMITIVE && NAME =~ $front/acquire/filter/* && REF_NAME == DSP48E1"]
if {[llength $dsp] - [llength $filter_dsp] != 16} {
    error "Unexpected DSP48E1 outside the four shared/search multiplier groups: $dsp"
}

# Report the current filter, scoring matrix and small 32x32 workspace mapping.
# LUT primitives and placed LUT sites are different units (dual-output LUTs).
foreach {label scope leaf_pattern} {
    filter                 acquire/filter {.*}
    differential_reference .              {^diff_ref\[[0-9]+\]\.ref_[ri]_reg\[[0-9]+\]$}
    vote_groups            acquire/scoring {^group\[[0-9]+\]\.sum}
    vote_reduction         acquire/scoring {^score(_reg|\[)}
    block_iq               acquire/confirm {^block_iq_reg(_0_31_[0-9]+_[0-9]+(__[0-9]+)?)?$}
    raw_i_history          raw            {^im_history.*_srl}
    raw_r_history          raw            {^re_history.*_srl}
    weak_i_history         acquire/scoring {^rail_i.*_srl}
    weak_r_history         acquire/scoring {^rail_r.*_srl}
} {
    set parent [expr {$scope eq "." ? $front : "$front/$scope"}]
    set cells [get_cells -quiet -hier -filter "IS_PRIMITIVE && PARENT == $parent"]
    set counts {}
    foreach cell $cells type [get_property REF_NAME $cells] {
        if {[regexp $leaf_pattern [file tail $cell]]} {dict incr counts $type}
    }
    puts "FT2_MAPPING $label $counts"
    if {[string match *history $label]} {
        if {![dict size $counts]} {error "No SRL mapped for $label"}
        foreach type [dict keys $counts] {
            if {$type ni {SRL16E SRLC32E}} {error "$label has unexpected primitive $type"}
        }
    }
}
puts "FT2_DUAL_MAPPING PASS"
