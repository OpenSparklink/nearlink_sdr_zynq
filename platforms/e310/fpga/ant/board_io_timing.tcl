# SPDX-License-Identifier: AGPL-3.0-only
# E310 external reference selection.
set_false_path -from [get_ports {CLKIN_10MHz PPS_IN}]
# ENSM pins are quasi-static in the deployed configuration (TDD disabled).
set_false_path -to [get_ports {enable txnrx}]

# LTC2630 serial timing. The 200 MHz SPI engine shifts at count 15 and
# samples at count 8 of the following cycle: 9 launch ticks for setup,
# then 7 ticks before the next data change. SYNC brackets the whole frame.
set spi_root {*/axi_vcxo_ctrl/inst/u_b205_ref_pll/u_ltc2630_spi}
if {[llength [get_cells -quiet -hier -filter {NAME =~ */axi_vcxo_ctrl/inst}]]} {
  set sclk_ff [get_cells -hier -filter "NAME =~ $spi_root/sclk_reg"]
  create_generated_clock -name vcxo_dac_sclk -divide_by 16 \
    -source [get_pins -of_objects $sclk_ff -filter {REF_PIN_NAME == C}] [get_ports CLK_40M_DAC_SCLK]
  set spi_ports [get_ports {CLK_40M_DAC_DIN CLK_40M_DAC_nSYNC}]
  set_output_delay -clock vcxo_dac_sclk -max 6.000 $spi_ports
  set_output_delay -clock vcxo_dac_sclk -min -6.000 $spi_ports
  set spi_source_clock [get_clocks -of_objects [get_pins -of_objects $sclk_ff -filter {REF_PIN_NAME == C}]]
  set_multicycle_path 9 -start -setup -from $spi_source_clock -to $spi_ports
  set_multicycle_path 15 -start -hold -from $spi_source_clock -to $spi_ports
}

# AD9361 Rev.F/G CMOS 1.8V datasheet (t_DDRX=0..1.5 ns, t_DDDV=0..1.0 ns,
# t_STX=1.0 ns, t_HTX=0.0 ns) + provisional +/-0.5 ns PCB skew budget.
# External delays refer to the pins on both DATA_CLK / FB_CLK edges.
# RX uses a +4.500 ns runtime centering budget modeling Linux ad9361_dig_tune
# over AD9361 reg 0x006 and VAR_LOAD IDELAYE2 (initial ADC_INIT_DELAY=21).
# Board readback of 0x006 and IDELAY tap values is pending.
# The pinned ADI ad_data_in instantiates IDDR with SAME_EDGE.
set rx_data [get_ports {rx_data_in[*]}]
set rx_frame [get_ports rx_frame_in]
set tx_ports [get_ports {tx_data_out[*] tx_frame_out}]
set tx_oddr [get_cells -hier -filter {NAME =~ */axi_ad9361/inst/i_dev_if/i_tx_clk/i_tx_data_oddr && REF_NAME == ODDR}]
# TX models a 3.600 ns on-chip FB_CLK delay via AD9361 reg 0x007
# (12 x 0.3 ns) tuned by ad9361_dig_tune. Board readback of 0x007 is pending.
create_generated_clock -name tx_clk_out -edges {1 2 3} -edge_shift {3.600 3.600 3.600} \
  -source [get_pins -of_objects $tx_oddr -filter {REF_PIN_NAME == C}] [get_ports tx_clk_out]
foreach edge {{} {-clock_fall -add_delay}} {
  set_input_delay -clock rx_clk {*}$edge -min 4.000 $rx_data
  set_input_delay -clock rx_clk {*}$edge -max 6.500 $rx_data
  set_input_delay -clock rx_clk {*}$edge -min 4.000 $rx_frame
  set_input_delay -clock rx_clk {*}$edge -max 6.000 $rx_frame
  set_output_delay -clock tx_clk_out {*}$edge -min -0.500 $tx_ports
  set_output_delay -clock tx_clk_out {*}$edge -max 1.500 $tx_ports
}

# CTRL_IN1..3 are level-coded Fastlock inputs, launched on rx_clk. Budget
# one DATA_CLK period for the GPIO mux and pad including the same provisional
# PCB skew as the data pins. The 16000-sample RF settling guard is separate.
set fastlock_pins [get_ports {gpio_ctl[1] gpio_ctl[2] gpio_ctl[3]}]
if {[llength $fastlock_pins] != 3} {error "Incomplete AD9361 Fastlock select bus"}
set_output_delay -clock rx_clk -max 0.500 $fastlock_pins
set_output_delay -clock rx_clk -min -0.500 $fastlock_pins
