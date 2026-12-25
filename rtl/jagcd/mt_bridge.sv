// SPDX-License-Identifier: GPL-3.0-or-later
// JAGCD-PERSIST-INT: host side of the Memory Track slot (window WIN, 131,072 bytes) for mt_sram_e.
// Research RTL only. CD bitstream only.
//
// Load (boot):   template data_loader, 16-bit words, paced at WR_PACE clk_sys clocks per word so the SRAM
//                write queue in mt_sram_e cannot overflow (the bridge has no back-pressure;).
// Freeze:        host 0x0080 for slot MT_ID sets a sticky freeze (clk_74a), synchronised to clk_sys. The
//                0x0080 acknowledgement (dataslot_requestread_ack) for that slot is withheld until mt_sram_e
//                reports frozen (selection latched, flash port idle). Other slots are acknowledged at once.
// Unload:        not the template data_unloader (fixed read delay, KB-026). Each bridge read latches its address
//                (KB-008: the word is returned by the NEXT transaction), requests two SRAM words through a toggle
//                handshake and registers the 32-bit answer in clk_74a when both have arrived. n_late counts
//                reads that arrived before the previous answer was registered (diagnostic; must stay 0).
// Byte order:    file byte n = flash byte n. SRAM word w = {byte 2w, byte 2w+1}. With bridge_endian_little = 0
//                bridge data [31:24] is the lowest file byte (template data_loader convention), both ways.
`default_nettype none

module mt_bridge #(
  parameter [3:0]  WIN     = 4'h7,
  parameter [15:0] MT_ID   = 16'd6,
  parameter integer WR_PACE = 16
)(
  input  wire        clk_74a,
  input  wire        clk_sys,
  input  wire        rst_sys,
  input  wire        bridge_wr,
  input  wire        bridge_rd,
  input  wire        bridge_endian_little,
  input  wire [31:0] bridge_addr,
  input  wire [31:0] bridge_wr_data,
  output wire        hit,
  output reg  [31:0] bridge_rd_data,
  input  wire        dataslot_requestread,
  input  wire [15:0] dataslot_requestread_id,
  output wire        mt_rr_ack,          // use for dataslot_requestread_ack when id == MT_ID
  output wire        rr_is_mt,
  // clk_sys side, to mt_sram_e
  output wire        freeze,
  input  wire        frozen,
  output wire        h_wr,
  output wire [15:0] h_waddr,
  output wire [15:0] h_wdata,
  output reg         h_rd,
  output reg  [15:0] h_raddr,
  input  wire        h_rvld,
  input  wire [15:0] h_rdata,
  // diagnostics (clk_74a)
  output reg  [15:0] n_late,
  output reg  [15:0] n_rd
);
  assign hit = (bridge_addr[31:28] == WIN);
  assign rr_is_mt = (dataslot_requestread_id == MT_ID);

  // ------------------------------------------------------------------ load
  // RRES4 (CD only): CD copy of the loader with a 17-bit FIFO address (131,072-byte slot) and the FIFO in
  // MLAB. The range check moved before the FIFO: cd_data_loader flags any address with bits 27:17 set at the push
  // and never raises write_en for it, so out-of-range writes are still dropped and cannot alias (was: la[27:17]==0).
  wire [16:0] la; wire [15:0] ld_le; wire ld_en;
  cd_data_loader #(
    .ADDRESS_MASK_UPPER_4  ( WIN ),
    .ADDRESS_SIZE          ( 17 ),
    .WRITE_MEM_CLOCK_DELAY ( WR_PACE ),
    .OUTPUT_WORD_SIZE      ( 2 ),
    .FIFO_MLAB             ( 1 ),
    .FIFO_ADDR_BITS        ( 17 )
  ) ld (
    .clk_74a               ( clk_74a ),
    .clk_memory            ( clk_sys ),
    .bridge_wr             ( bridge_wr ),
    .bridge_endian_little  ( bridge_endian_little ),
    .bridge_addr           ( bridge_addr ),
    .bridge_wr_data        ( bridge_wr_data ),
    .write_en              ( ld_en ),
    .write_addr            ( la ),
    .write_data            ( ld_le )
  );
  // data_loader emits a little-endian word (low byte = lower address); store big-endian.
  assign h_wr    = ld_en;   // RRES4: range check inside cd_data_loader (FIFO_ADDR_BITS = 17)
  assign h_waddr = la[16:1];
  assign h_wdata = {ld_le[7:0], ld_le[15:8]};

  // ------------------------------------------------------------------ freeze (clk_74a -> clk_sys) and ack
  reg fz_74 = 1'b0;
  always @(posedge clk_74a) if (dataslot_requestread && rr_is_mt) fz_74 <= 1'b1;
  reg [2:0] fz_s = 3'd0;
  always @(posedge clk_sys) fz_s <= {fz_s[1:0], fz_74};
  assign freeze = fz_s[2];
  reg [2:0] fd_74 = 3'd0;
  always @(posedge clk_74a) fd_74 <= {fd_74[1:0], frozen};
  assign mt_rr_ack = fd_74[2];

  // ------------------------------------------------------------------ unload
  reg        prd = 1'b0, rq_t = 1'b0, busy = 1'b0;
  reg [14:0] rk = 15'd0;               // 32-bit word index
  reg [2:0]  ak_s = 3'd0;              // ack toggle sync
  reg [31:0] hold;                     // clk_sys, stable while busy is low on the 74a side
  reg        ak_t = 1'b0;
  wire       rd_e = bridge_rd && !prd && hit;
  always @(posedge clk_74a) begin
    prd <= bridge_rd;
    ak_s <= {ak_s[1:0], ak_t};
    if (rd_e) begin
      if (busy) n_late <= n_late + 1'b1;
      n_rd <= n_rd + 1'b1;
      rk <= bridge_addr[16:2]; rq_t <= ~rq_t; busy <= 1'b1;
    end else if (busy && (ak_s[2] != ak_s[1])) begin
      busy <= 1'b0;
      bridge_rd_data <= bridge_endian_little ? {hold[7:0], hold[15:8], hold[23:16], hold[31:24]} : hold;
    end
  end
  initial begin n_late = 0; n_rd = 0; bridge_rd_data = 0; end

  reg [2:0]  rq_s = 3'd0;
  reg [14:0] rk_s;
  reg [1:0]  ph = 2'd0;
  always @(posedge clk_sys) begin
    rq_s <= {rq_s[1:0], rq_t};
    h_rd <= 1'b0;
    if (rst_sys) begin ph <= 2'd0; end
    else case (ph)
      2'd0: if (rq_s[2] != rq_s[1]) begin rk_s <= rk; h_rd <= 1'b1; h_raddr <= {rk, 1'b0}; ph <= 2'd1; end
      2'd1: if (h_rvld) begin hold[31:16] <= h_rdata; h_rd <= 1'b1; h_raddr <= {rk_s, 1'b1}; ph <= 2'd2; end
      default: if (h_rvld) begin hold[15:0] <= h_rdata; ak_t <= ~ak_t; ph <= 2'd0; end
    endcase
  end
endmodule
`default_nettype wire
