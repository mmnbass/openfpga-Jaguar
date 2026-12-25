// SPDX-License-Identifier: GPL-3.0-or-later
// JAGCD-CDEE: CD EEPROM backing store for the dedicated Jaguar CD bitstream.
//
// One 1024x16 M10K, the same RAM the cartridge core uses for its 93C46 save:
//   port A: the console's EEPROM model. With cd_en = 1 ONLY the CD-unit model (cd_eeprom_inst) drives it.
//   port B: the host (APF bridge) image load and unload.
// Contents are stored inverted, so M10K power-up zero reads back as FFFF (erased).
//
// Ownership (JAGCD-CDEE: one shared CD EEPROM image, separate from cartridge saves
// and Memory Track):
//   * cd_en = 1: the CD model owns port A. The cartridge model's writes are dropped and its reads see an
//     erased device (FFFF), so the cartridge model can neither change nor observe the CD EEPROM.
//     (Upstream jaguar.v holds the cartridge model's chip select high in CD mode; with a separate RAM
//     upstream it would read its own cartridge image. Here no cartridge save exists in CD mode.)
//   * cd_en = 0: the cartridge model owns port A (identical to the cartridge core).
// The CD model uses words 0..63 only (93C46 x16, autosize 0, hintw 1).
`default_nettype none

module jcd_cdee_store (
    input  wire        clk_sys,
    input  wire        cd_en,
    // cartridge 93C46 model
    input  wire [9:0]  cart_bram_addr,
    input  wire [15:0] cart_bram_data,
    input  wire        cart_bram_wr,
    output wire [15:0] cart_bram_q,
    // CD-unit 93C46 model
    input  wire [9:0]  cd_bram_addr,
    input  wire [15:0] cd_bram_data,
    input  wire        cd_bram_wr,
    output wire [15:0] cd_bram_q,
    // host image port (clk_sys)
    input  wire        save_wr,
    input  wire [9:0]  save_waddr,
    input  wire [15:0] save_wdata,
    input  wire [9:0]  save_raddr,
    output wire [15:0] save_rdata
);
    wire [9:0]  a_addr = cd_en ? cd_bram_addr : cart_bram_addr;
    wire [15:0] a_data = cd_en ? cd_bram_data : cart_bram_data;
    wire        a_wr   = cd_en ? cd_bram_wr   : cart_bram_wr;
    wire [15:0] q_a_n, q_b_n;

    assign cd_bram_q   = ~q_a_n;
    assign cart_bram_q = cd_en ? 16'hFFFF : ~q_a_n;
    assign save_rdata  = ~q_b_n;

altsyncram #(
    .operation_mode                     ( "BIDIR_DUAL_PORT" ),
    .width_a                            ( 16 ), .widthad_a ( 10 ), .numwords_a ( 1024 ),
    .width_b                            ( 16 ), .widthad_b ( 10 ), .numwords_b ( 1024 ),
    .width_byteena_a                    ( 1 ),  .width_byteena_b ( 1 ),
    .outdata_reg_a                      ( "UNREGISTERED" ),
    .outdata_reg_b                      ( "UNREGISTERED" ),
    .address_reg_b                      ( "CLOCK0" ),
    .indata_reg_b                       ( "CLOCK0" ),
    .wrcontrol_wraddress_reg_b          ( "CLOCK0" ),
    .clock_enable_input_a               ( "BYPASS" ), .clock_enable_input_b  ( "BYPASS" ),
    .clock_enable_output_a              ( "BYPASS" ), .clock_enable_output_b ( "BYPASS" ),
    .outdata_aclr_a                     ( "NONE" ),   .outdata_aclr_b        ( "NONE" ),
    .read_during_write_mode_port_a      ( "NEW_DATA_NO_NBE_READ" ),
    .read_during_write_mode_port_b      ( "NEW_DATA_NO_NBE_READ" ),
    .read_during_write_mode_mixed_ports ( "DONT_CARE" ),
    .power_up_uninitialized             ( "FALSE" ),
    .ram_block_type                     ( "M10K" ),
    .intended_device_family             ( "Cyclone V" ),
    .lpm_type                           ( "altsyncram" )
) ee_ram (
    .clock0     ( clk_sys ),
    .address_a  ( a_addr ),
    .data_a     ( ~a_data ),
    .wren_a     ( a_wr ),
    .q_a        ( q_a_n ),
    .address_b  ( save_wr ? save_waddr : save_raddr ),
    .data_b     ( ~save_wdata ),
    .wren_b     ( save_wr ),
    .q_b        ( q_b_n ),
    .aclr0 (1'b0), .aclr1 (1'b0), .addressstall_a (1'b0), .addressstall_b (1'b0),
    .byteena_a (1'b1), .byteena_b (1'b1), .clock1 (1'b1),
    .clocken0 (1'b1), .clocken1 (1'b1), .clocken2 (1'b1), .clocken3 (1'b1),
    .eccstatus ( ), .rden_a (1'b1), .rden_b (1'b1)
);
endmodule
`default_nettype wire
