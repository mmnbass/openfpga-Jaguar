// SPDX-License-Identifier: GPL-2.0-or-later
// JAGCD-CDEE: host access to the CD EEPROM image for the dedicated Jaguar CD bitstream.
//
// Replaces C1D's use of the cartridge save window 0x3 (data slot "Save", .sav). The CD EEPROM image has its
// own bridge window WIN, so a cartridge .sav routed to window 0x3 cannot reach it, and the CD bitstream no
// longer publishes a size for the cartridge save slot (datatable entry 5).
//
// Write-back: APF exit write-back of a nonvolatile slot
// (Quit and power-button power-off, MEASURED on the HUL probe). The core publishes the image size in the
// slot's datatable entry, as the cartridge core does, so the Pocket creates a missing file (KB-255). No 0x0188;
// no 0x0184. The instantiating top sets DT_PUBLISH = 1 and DT_ENTRY = 2 * (slot position in data.json) + 1.
// Image format: 64 x 16-bit words, big-endian bytes (as the cartridge .sav), 128 bytes.
`default_nettype none

module jcd_cdee_bridge #(
    parameter [3:0]  WIN        = 4'h6,     // free in C1D: 0x0..0x5 and 0x7..0xF8 users listed in c1d_core_top
    parameter [0:0]  DT_PUBLISH = 1'b0,     // publish the image size in the data table (set by the top)
    parameter [9:0]  DT_ENTRY   = 10'd11,   // 2 * slot position + 1 (set by the top)
    parameter [31:0] IMG_BYTES  = 32'd128
) (
    input  wire        clk_74a,
    input  wire        clk_sys,
    input  wire        bridge_wr,
    input  wire        bridge_rd,
    input  wire        bridge_endian_little,
    input  wire [31:0] bridge_addr,
    input  wire [31:0] bridge_wr_data,
    output wire        hit,                 // bridge_addr is in WIN (read-data select)
    output wire [31:0] bridge_rd_data,
    // to jcd_cdee_store port B (clk_sys)
    output wire        save_wr,
    output wire [9:0]  save_waddr,
    output wire [15:0] save_wdata,
    output wire [9:0]  save_raddr,
    input  wire [15:0] save_rdata,
    // data table
    output wire [9:0]  datatable_addr,
    output wire        datatable_wren,
    output wire [31:0] datatable_data
);
    assign hit = (bridge_addr[31:28] == WIN);

    wire [11:0] waddr_b, raddr_b;
    wire [15:0] wdata_le;
    wire        rd_en;

cd_data_loader #(                                 // RRES4: CD copy, FIFO in MLAB
    .ADDRESS_MASK_UPPER_4   ( WIN ),
    .ADDRESS_SIZE           ( 12 ),
    .OUTPUT_WORD_SIZE       ( 2 ),
    .FIFO_MLAB              ( 1 )
) ld (
    .clk_74a                ( clk_74a ),
    .clk_memory             ( clk_sys ),
    .bridge_wr              ( bridge_wr ),
    .bridge_endian_little   ( bridge_endian_little ),
    .bridge_addr            ( bridge_addr ),
    .bridge_wr_data         ( bridge_wr_data ),
    .write_en               ( save_wr ),
    .write_addr             ( waddr_b ),
    .write_data             ( wdata_le )
);
cd_data_unloader #(                               // RRES4: CD copy, FIFOs in MLAB
    .ADDRESS_MASK_UPPER_4   ( WIN ),
    .ADDRESS_SIZE           ( 12 ),
    .READ_MEM_CLOCK_DELAY   ( 4 ),
    .INPUT_WORD_SIZE        ( 2 ),
    .FIFO_MLAB              ( 1 )
) unld (
    .clk_74a                ( clk_74a ),
    .clk_memory             ( clk_sys ),
    .bridge_rd              ( bridge_rd ),
    .bridge_endian_little   ( bridge_endian_little ),
    .bridge_addr            ( bridge_addr ),
    .bridge_rd_data         ( bridge_rd_data ),
    .read_en                ( rd_en ),
    .read_addr              ( raddr_b ),
    .read_data              ( {save_rdata[7:0], save_rdata[15:8]} )
);
    // Same word addressing and byte swap as C1D/v0.2.0 (round trip exact, big-endian words in the file).
    assign save_waddr = waddr_b[10:1];
    assign save_wdata = {wdata_le[7:0], wdata_le[15:8]};
    assign save_raddr = raddr_b[10:1];

    assign datatable_addr = DT_ENTRY;
    assign datatable_wren = DT_PUBLISH;
    assign datatable_data = IMG_BYTES;
endmodule
`default_nettype wire
