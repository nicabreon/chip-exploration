## Pins of the Nexys Video Rev. A used by rtl/board/board_top.v.
## Pin numbers and I/O standards from Digilent's Nexys-Video-Master.xdc
## (github.com/Digilent/digilent-xdc, MIT licence), downloaded 2026-12-16,
## sha256 2debf0afb537c0a9f8f2c1569aa99e0366629a354f2fbdf369bd5142670086cc.

## 100 MHz oscillator
set_property -dict { PACKAGE_PIN R4  IOSTANDARD LVCMOS33 } [get_ports { clk100 }];
create_clock -add -name sys_clk_pin -period 10.00 -waveform {0 5} [get_ports clk100];

## CPU RESET button (active low) and the centre button
set_property -dict { PACKAGE_PIN G4  IOSTANDARD LVCMOS15 } [get_ports { cpu_resetn }];
set_property -dict { PACKAGE_PIN B22 IOSTANDARD LVCMOS12 } [get_ports { btnc }];

## LEDs
set_property -dict { PACKAGE_PIN T14 IOSTANDARD LVCMOS25 } [get_ports { led[0] }];
set_property -dict { PACKAGE_PIN T15 IOSTANDARD LVCMOS25 } [get_ports { led[1] }];
set_property -dict { PACKAGE_PIN T16 IOSTANDARD LVCMOS25 } [get_ports { led[2] }];
set_property -dict { PACKAGE_PIN U16 IOSTANDARD LVCMOS25 } [get_ports { led[3] }];
set_property -dict { PACKAGE_PIN V15 IOSTANDARD LVCMOS25 } [get_ports { led[4] }];
set_property -dict { PACKAGE_PIN W16 IOSTANDARD LVCMOS25 } [get_ports { led[5] }];
set_property -dict { PACKAGE_PIN W15 IOSTANDARD LVCMOS25 } [get_ports { led[6] }];
set_property -dict { PACKAGE_PIN Y13 IOSTANDARD LVCMOS25 } [get_ports { led[7] }];

## USB-UART: the FPGA's transmit pin (the bridge's receive line)
set_property -dict { PACKAGE_PIN AA19 IOSTANDARD LVCMOS33 } [get_ports { uart_rx_out }];

## Buttons are asynchronous (synchronised in the design); LEDs and the UART
## are slow outputs with no timing relation to the board.
set_false_path -from [get_ports { cpu_resetn btnc }]
set_false_path -to [get_ports { led[*] uart_rx_out }]

## Configuration
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property CFGBVS VCCO [current_design]
