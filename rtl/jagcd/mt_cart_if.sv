// SPDX-License-Identifier: GPL-3.0-or-later
// JAGCD-PERSIST-INT S3/S4: console cartridge-bus side of the Memory Track (CD bitstream only).
// the three cartridge-bus changes are approved for the CD bitstream; the cartridge
// bitstream and its save paths are unchanged (this module is instantiated only by research/jagcd/c1d).
//
// Window $800000-$87FFFF. Flash byte n = lane B2 (bits 23..16) of the 32-bit cycle at $800000 + 4n (L4 B2-B6).
//   S4 write hook: a write is a cartridge-CE cycle with the bits-23..16 write enable (Butch's ewe2l = xwel[2])
//     low, inside the window, at a 4n address. One strobe per bus cycle. As on a flash part, the data is taken
//     at the END of the write enable (the last clk_sys sample while it is low), not at its start.
//   S4 read mux: after arming, a cartridge read trigger inside the window is answered by mt_flash_d; its byte
//     replaces cart_q[23:16]. The select is registered at the trigger (address decode), not on the data.
//   S3 wait: mt_wait is registered, set on the clock after the read trigger (the same clock ch2_rd_busy rises
//     for the parallel ROM read) and cleared on the clock after the flash front end acknowledges.
//   Arming (INFRA-D O2): the overlay is armed by the first lane-B2 write in the window after console reset and
//     disarmed by console reset. Before arming the window reads the MT ROM through the unchanged cart path (S2).
//   mt_present = 0 (no MT ROM loaded): the window is plain cartridge space; nothing here acts.
`default_nettype none

module mt_cart_if (
  input  wire        clk,            // clk_sys
  input  wire        con_rst,        // console reset (level)
  input  wire        mt_present,
  // console cartridge bus (jaguar.v)
  input  wire [23:0] abus,
  input  wire        cart_ce_n,
  input  wire        ewe2l,          // write enable, bits 23..16 (active low)
  input  wire [7:0]  wd23_16,        // data bus bits 23..16 during the write
  input  wire        cart_rd_trig,   // c1d_jaguar_top: start of a cartridge ROM read
  // mt_flash_d front end
  output reg         bus_cyc,
  output reg         bus_we,
  output reg  [18:1] bus_a,
  output reg  [1:0]  bus_be,
  output reg  [15:0] bus_wd,
  input  wire        bus_ack,
  input  wire [15:0] bus_rd,
  // to the cart read path
  output reg         mt_rd_sel,      // cart_q[23:16] <= mt_q
  output reg  [7:0]  mt_q,
  output reg         mt_wait,        // ORed into cart_xwaitl (active high here)
  // diagnostics
  output reg         armed,
  output reg  [15:0] n_wr,
  output reg  [15:0] n_rd,
  output reg  [7:0]  n_wr_drop       // a write arrived while the previous one was not yet acknowledged
);
  wire in_win = (abus[23:19] == 5'b10000) && (abus[1] == 1'b0);
  wire wet    = !cart_ce_n && !ewe2l && in_win;
  reg         wet_q = 1'b0;
  reg  [18:1] wa_q;
  reg  [7:0]  wd_q;
  reg         wr_pend = 1'b0;   // a captured write waiting for the front end
  reg  [18:1] wp_a; reg [7:0] wp_d;
  reg         rd_pend = 1'b0;
  reg  [18:1] rp_a;
  wire        wet_end = wet_q && (!wet || abus[18:1] != wa_q);

  initial begin
    bus_cyc = 0; bus_we = 0; bus_a = 0; bus_be = 0; bus_wd = 0; mt_rd_sel = 0; mt_q = 8'hFF; mt_wait = 0;
    armed = 0; n_wr = 0; n_rd = 0; n_wr_drop = 0;
  end

  always @(posedge clk) begin
    if (con_rst || !mt_present) begin
      wet_q <= 1'b0; wr_pend <= 1'b0; rd_pend <= 1'b0; armed <= 1'b0; mt_rd_sel <= 1'b0; mt_wait <= 1'b0;
      if (!bus_cyc || bus_ack) begin bus_cyc <= 1'b0; bus_we <= 1'b0; end
    end else begin
      // ---------------------------------------------------------- write capture (data at the end of WE)
      wet_q <= wet;
`ifdef MUT_WD_FIRST
      if (wet && !wet_q) begin wa_q <= abus[18:1]; wd_q <= wd23_16; end   // negative control: data at the start of WE
`else
      if (wet) begin wa_q <= abus[18:1]; wd_q <= wd23_16; end
`endif
      if (wet_end) begin
        if (wr_pend) n_wr_drop <= n_wr_drop + 1'b1;
        else begin wr_pend <= 1'b1; wp_a <= wa_q; wp_d <= wd_q; end
        armed <= 1'b1; n_wr <= n_wr + 1'b1;
      end
      // ---------------------------------------------------------- read trigger
      if (cart_rd_trig) begin
        mt_rd_sel <= armed && in_win;
        if (armed && in_win) begin rd_pend <= 1'b1; rp_a <= abus[18:1]; mt_wait <= 1'b1; n_rd <= n_rd + 1'b1; end
      end
      // ---------------------------------------------------------- front end: one cycle at a time, writes first
      if (bus_cyc) begin
        if (bus_ack) begin
          bus_cyc <= 1'b0;
          if (!bus_we) begin mt_q <= bus_rd[7:0]; mt_wait <= 1'b0; end
        end
      end else if (wr_pend) begin
        bus_cyc <= 1'b1; bus_we <= 1'b1; bus_a <= wp_a; bus_be <= 2'b01; bus_wd <= {8'h00, wp_d}; wr_pend <= 1'b0;
      end else if (rd_pend) begin
        bus_cyc <= 1'b1; bus_we <= 1'b0; bus_a <= rp_a; bus_be <= 2'b11; bus_wd <= 16'h0000; rd_pend <= 1'b0;
      end
    end
  end
endmodule
`default_nettype wire
