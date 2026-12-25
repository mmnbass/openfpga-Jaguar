// SPDX-License-Identifier: GPL-2.0-or-later
// JAGCD-PERSIST-INT component (e), minimal form: Memory Track flash array in the Pocket's async SRAM.
// Research RTL only (branch research/jagcd-persist). CD bitstream only; the cartridge bitstream is untouched.
//
// SRAM placement approved (128 KiB live + 128 KiB backup); disc PSRAM and streaming arbiter
// untouched; NF-PRET (persist the last completed flash state, never a partial operation, no rollback past a
// completed operation); unload selection between backup and live bytes must be explicit and verified.
//
// SRAM map (128K x 16, sram_a[16] = bank):  bank 0 = live array (flash byte n = word n>>1, even byte = [15:8]),
//                                            bank 1 = backup copy of the region of the operation in flight.
// Atmel page staging (role SCRATCH, 64 words) is held in internal registers, not in the SRAM.
//
// Snapshot rule (NF-PRET, D1, D2(a)):
//   * Component (d) raises bh_req before the FIRST live-array write of every modifying operation. This module
//     copies the operation's region (PROG: 1 word; PAGE: 64 words; ERASE: 8K words per selected sector) from
//     live to backup, records the region and sets bk_valid, then gives bh_ack. Until bh_ack the live array is
//     untouched by this operation, so no backup is needed before it.
//   * The region is released (bk_valid = 0) on the operation's end event: EV_PRET (successful completion) or
//     EV_END (DQ5 failure or a reset-terminated operation: the array then holds exactly what a native part
//     holds, so it is the completed state; restoring the backup would be a rollback).
//   * freeze (host 0x0080 for this slot) latches the selection {bk_valid, region} on the edge it is accepted,
//     then holds off every further (d) access. Grants already accepted retire first; frozen goes high only once
//     the port is idle. The unload then reads: backup if the latched selection covers the word, else live.
//     Events after the latch never change the selection, so the unloaded image is fixed for the whole unload
//     and equals the array as of the last end event before the latch.
//   * A freeze while the backup copy is still running cancels the copy: the operation has not written the
//     live array (bh_ack not given), so live is the last completed state.
//
// Terminal vs incomplete operations:
//   * TERMINAL: the operation has ended before the snapshot boundary, by successful completion (EV_PRET) or by a
//     terminal failure (EV_END: DQ5 timeout, e.g. an AMD 1-over-0 program that leaves old & new in the cell). Its
//     resulting emulated flash contents are kept, exactly as a native part keeps them; a terminal failure is NOT
//     rolled back to the pre-operation image.
//   * INCOMPLETE: the operation has not ended at the boundary. Its region is served from the pre-operation backup.
//   * The boundary is the first clk_sys edge with freeze high. Component (d) is held from that edge (its hold
//     input = freeze): no completion, failure, timer step or state transition can happen after it, so an
//     operation incomplete at the boundary stays incomplete. A (d) SRAM access accepted before the boundary may
//     still retire; it can only touch the in-flight operation's region, which the unload serves from the backup.
//     No new (d) access, copy step or host write is accepted after it. The rule does not depend on how long the
//     host waits between console reset and the unload.
//
// Power-up erase (review 2026-12-24, finding B1): after the power-up reset the live bank is filled with 0xFFFF
// (an erased part) before anything else may use the SRAM; init_done then rises. The integration holds APF's
// status_setup_done low until init_done, so a slot load (an existing file, or APF's 0xFF fill if it happens)
// always lands after the fill and is preserved, and a missing or short file can never expose SRAM power-up
// contents. The backup bank is not filled (it is only read inside a valid backup region).
//
// SRAM timing (AS6C2016-55, 3.3 V; datasheet values, independent of the 19 ns hardware margin of
//): read = address held RD_CLK clocks before the sample (tAA/tACE/tOE 55 ns); write =
// 1 clock address/data setup, WP_CLK clocks WE low (tWP 45 ns), 1 clock hold with WE high (tWR/tDH 0);
// TURN_CLK idle clocks after a read before the FPGA drives DQ (tOHZ/tHZ 20 ns). Defaults are for 106.36 MHz.
`default_nettype none

module mt_sram_e #(
  parameter integer RD_CLK   = 8,   // >= ceil((55 ns + board/IO) / Tclk): 8 x 9.40 ns = 75 ns
  parameter integer WP_CLK   = 6,   // >= ceil(45 ns / Tclk): 6 x 9.40 ns = 56 ns
  parameter integer TURN_CLK = 3,   // >= ceil(20 ns / Tclk) + 1
  parameter integer HFIFO_AW = 3,   // host write queue depth 2^HFIFO_AW
  parameter integer INIT_FILL = 1,  // 1: fill the live bank with 0xFFFF after power-up reset (0 only for a control)
  parameter integer SCRATCH_EN = 1  // PERSIST-INT RRES3 (C7): 0 = no Atmel staging memory (only with mt_flash_d AMD_ONLY=1,
                                    //   which never issues role SCRATCH). 1 (default) = generic AMD/Atmel build.
)(
  input  wire        clk,
  input  wire        rst,
  output reg         init_done,     // live bank erased after power-up reset
  // ---- component (d) memory port (X3 shape: accepted on mreq && mrdy, one outstanding, RET per access)
  input  wire        mreq,
  output wire        mrdy,
  input  wire [3:0]  m_op,
  input  wire [1:0]  m_kind,       // 0 F_RD, 1 F_WR, 2 K_RD, 3 K_WR
  input  wire [1:0]  m_role,       // 0 LIVE, 1 SCRATCH
  input  wire [15:0] m_waddr,
  input  wire [1:0]  m_be,         // {even byte [15:8], odd byte [7:0]}
  input  wire [15:0] m_wdata,
  output reg         ret,
  output reg  [3:0]  ret_op,
  output wire [15:0] ret_rdata,
  // ---- destination-readiness handshake (d) <-> copy engine
  input  wire        bh_req,
  input  wire [1:0]  bh_pk,        // 0 PROG, 1 ERASE, 2 PAGE
  input  wire [16:0] bh_a,
  input  wire [7:0]  bh_m,
  output reg         bh_ack,
  output wire        cp_busy,
  // ---- device events from (d)
  input  wire        ev_v,
  input  wire [2:0]  ev_k,
  // ---- host side (clk domain; CDC is in the bridge wrapper)
  input  wire        freeze,       // level, sticky in the wrapper: host 0x0080 for this slot
  output reg         frozen,       // selection latched and (d) port idle: unload may start, 0x0080 may be acked
  input  wire        h_wr,         // load: one 16-bit word, queued (the bridge cannot be back-pressured)
  input  wire [15:0] h_waddr,
  input  wire [15:0] h_wdata,
  input  wire        h_rd,         // unload: request one word (only while frozen)
  input  wire [15:0] h_raddr,
  output reg         h_rvld,       // pulse: h_rdata valid (variable latency; never a fixed delay, KB-026)
  output reg  [15:0] h_rdata,
  // ---- SRAM pins
  output reg  [16:0] sram_a = 17'd0,
  output reg  [15:0] sram_dq_o = 16'd0,
  output reg         sram_dq_oe = 1'b0,   // power-up: SRAM idle (initialisers kept by Quartus)
  input  wire [15:0] sram_dq_i,
  output reg         sram_oe_n = 1'b1,
  output reg         sram_we_n = 1'b1,
  output reg         sram_ub_n = 1'b1,
  output reg         sram_lb_n = 1'b1,
  // ---- diagnostics
  output reg         bk_valid,
  output reg  [1:0]  bk_pk,
  output reg         sel_valid,    // latched unload selection
  output reg  [15:0] n_unld_bk,    // unload words served from the backup bank
  output reg  [19:0] cp_clk_last,  // clocks of the last completed backup copy
  output reg         err_bk_overlap, // bh_req while a region is still held
  output reg         err_h_ovf,      // host write queue overflow (a load word was lost)
  output reg         err_h_rd_unfrozen,
  output reg  [16:0] n_ld_words
);
  localparam [2:0] EV_PRET = 3'd4, EV_END = 3'd7;
  localparam [1:0] PK_PROG = 2'd0, PK_ERASE = 2'd1, PK_PAGE = 2'd2;

  // ------------------------------------------------------------- region test
  function automatic in_rgn(input [15:0] w, input [1:0] pk, input [15:0] base, input [7:0] m);
    case (pk)
      PK_PROG:  in_rgn = (w == base);
      PK_PAGE:  in_rgn = (w[15:6] == base[15:6]);
`ifdef MUT_RGN_SECTOR_OFF
      PK_ERASE: in_rgn = m[w[15:13] + 3'd1];
`else
      PK_ERASE: in_rgn = m[w[15:13]];
`endif
      default:  in_rgn = 1'b0;
    endcase
  endfunction

  reg  [15:0] bk_base;  reg [7:0] bk_m;          // live region
  reg  [1:0]  sl_pk;    reg [15:0] sl_base; reg [7:0] sl_m;  // latched selection

  // ------------------------------------------------------------- scratch (Atmel staging)
  // PERSIST-INT RRES1 (2026-12-24): a separate memory block so Quartus infers an MLAB (fit 51632891262 built it from
  // 1,024 registers; M10K is 308/308). Same clock as before: the access is taken in S_IDLE and retired next clock.
  // Reads only on read accesses; a write's ret_rdata is not used by (d) (reads at ret only: lines with ret_rdata).
  // RRES3 (C7): the memory itself is generated only with SCRATCH_EN (block at the end of the module).
  reg  [15:0] scr_q; reg ret_scr; reg [15:0] ret_rdata_r;
  assign ret_rdata = (SCRATCH_EN != 0 && ret_scr) ? scr_q : ret_rdata_r;

  // ------------------------------------------------------------- host write queue
  reg  [15:0] hq_a [0:(1<<HFIFO_AW)-1];
  reg  [15:0] hq_d [0:(1<<HFIFO_AW)-1];
  reg  [HFIFO_AW:0] hq_w, hq_r;
  wire hq_empty = (hq_w == hq_r);
  wire hq_full  = (hq_w[HFIFO_AW] != hq_r[HFIFO_AW]) && (hq_w[HFIFO_AW-1:0] == hq_r[HFIFO_AW-1:0]);

  // ------------------------------------------------------------- SRAM sequencer
  localparam [2:0] S_IDLE = 3'd0, S_RD = 3'd1, S_WSU = 3'd2, S_WP = 3'd3, S_WH = 3'd4, S_TURN = 3'd5;
  reg [2:0]  ss;
  reg [4:0]  sc;            // clock counter inside a phase
  reg [2:0]  turn;          // remaining turnaround clocks before DQ may be driven
  // current access owner
  localparam [1:0] O_D = 2'd0, O_CP = 2'd1, O_H = 2'd2, O_I = 2'd3;
  reg [15:0] ini_w;         // next live word to erase
  reg [1:0]  own;
  reg        cur_wr;
  // (d) access in flight
  reg        d_out;         // accepted, not yet retired
  reg [3:0]  d_op; reg [1:0] d_be; reg [15:0] d_wd; reg [15:0] d_wa; reg d_live; reg d_wr;
  // copy engine
  reg        cp_run, cp_ph;  // cp_ph 0 = read live, 1 = write backup
  reg [15:0] cp_w, cp_last; reg [7:0] cp_m; reg [15:0] cp_d; reg [19:0] cp_clk;
  reg        h_pend; reg [15:0] h_pa;

  assign cp_busy = cp_run;
  // (d) is accepted only when nothing else owns the port, the copy is not running, and not frozen/freezing.
  assign mrdy = init_done && !d_out && !cp_run && !freeze && !frozen && (ss == S_IDLE) && hq_empty && !h_pend;

  // next erase-copy word: skip unselected sectors
  function automatic [16:0] next_cp(input [15:0] w, input [7:0] m); // {valid, word}
    reg [2:0] s; integer i; reg found;
    begin
      next_cp = 17'd0; found = 1'b0;
      if (w[12:0] != 13'h1FFF) next_cp = {1'b1, w + 16'd1};
      else for (i = 0; i < 8; i = i + 1)
        if (!found && i > w[15:13] && m[i]) begin found = 1'b1; s = i[2:0]; next_cp = {1'b1, s, 13'd0}; end
    end
  endfunction
  function automatic [15:0] first_cp(input [1:0] pk, input [16:0] a, input [7:0] m);
    integer i; reg found;
    begin
      first_cp = 16'd0; found = 1'b0;
      case (pk)
        PK_PROG:  first_cp = a[16:1];
        PK_PAGE:  first_cp = {a[16:7], 6'd0};
        default:  for (i = 0; i < 8; i = i + 1) if (!found && m[i]) begin found = 1'b1; first_cp = {i[2:0], 13'd0}; end
      endcase
    end
  endfunction

  wire [16:0] cp_nx = next_cp(cp_w, cp_m);   // (Quartus: no bit-select on a function call)
  // start helpers (blocking temps)
  reg        go; reg go_wr; reg [16:0] go_a; reg [15:0] go_d; reg [1:0] go_be; reg [1:0] go_own;

  always @(posedge clk) begin
    if (rst) begin
      ss <= S_IDLE; sc <= 0; turn <= 0; own <= O_D; cur_wr <= 0;
      d_out <= 0; d_op <= 0; d_be <= 0; d_wd <= 0; d_wa <= 0; d_live <= 0; d_wr <= 0;
      cp_run <= 0; cp_ph <= 0; cp_w <= 0; cp_last <= 0; cp_m <= 0; cp_d <= 0; cp_clk <= 0;
      h_pend <= 0; h_pa <= 0; hq_w <= 0; hq_r <= 0; ini_w <= 0; init_done <= (INIT_FILL == 0);
      ret <= 0; ret_op <= 0; ret_rdata_r <= 0; ret_scr <= 0; bh_ack <= 0; frozen <= 0; h_rvld <= 0; h_rdata <= 0;
      sram_a <= 0; sram_dq_o <= 0; sram_dq_oe <= 0; sram_oe_n <= 1; sram_we_n <= 1; sram_ub_n <= 1; sram_lb_n <= 1;
      bk_valid <= 0; bk_pk <= 0; bk_base <= 0; bk_m <= 0; sel_valid <= 0; sl_pk <= 0; sl_base <= 0; sl_m <= 0;
      n_unld_bk <= 0; cp_clk_last <= 0; err_bk_overlap <= 0; err_h_ovf <= 0; err_h_rd_unfrozen <= 0; n_ld_words <= 0;
    end else begin
      ret <= 1'b0; bh_ack <= 1'b0; h_rvld <= 1'b0;
      go = 1'b0; go_wr = 1'b0; go_a = 17'd0; go_d = 16'd0; go_be = 2'b11; go_own = O_D;

      // ---------------------------------------------------- host write queue (load)
      if (h_wr) begin
        if (hq_full) err_h_ovf <= 1'b1;
        else begin hq_a[hq_w[HFIFO_AW-1:0]] <= h_waddr; hq_d[hq_w[HFIFO_AW-1:0]] <= h_wdata; hq_w <= hq_w + 1'b1; end
      end
      if (h_rd) begin
        if (!frozen) begin err_h_rd_unfrozen <= 1'b1; h_rvld <= 1'b1; h_rdata <= 16'hFFFF; end // never hang
        else begin h_pend <= 1'b1; h_pa <= h_raddr; end
      end

      // ---------------------------------------------------- end events release the region
      if (ev_v && (ev_k == EV_PRET || ev_k == EV_END)
`ifdef MUT_KEEP_ON_END
          && ev_k == EV_PRET
`endif
         ) bk_valid <= 1'b0;

      // ---------------------------------------------------- freeze: latch selection, then wait for idle port
      if (freeze && !frozen && !sel_valid) begin
        sel_valid <= 1'b1;
`ifdef MUT_NO_LATCH
        sl_pk <= bk_pk; sl_base <= bk_base; sl_m <= 8'd0;
`else
        sl_pk <= bk_pk; sl_base <= bk_base; sl_m <= bk_m;
`endif
        // bk_valid read pre-edge: a release event on this same edge is applied (the operation has ended)
        if (!bk_valid || (ev_v && (ev_k == EV_PRET || ev_k == EV_END))) sl_pk <= 2'd3; // 3 = nothing selected
        cp_run <= 1'b0;   // cancel an unfinished copy (live untouched by the operation)
      end
      if (freeze && sel_valid && !frozen && !d_out && ss == S_IDLE && hq_empty && init_done) frozen <= 1'b1;

      // ---------------------------------------------------- (d) acceptance
      if (mreq && mrdy) begin
        d_out <= 1'b1; d_op <= m_op; d_be <= m_be; d_wd <= m_wdata; d_wa <= m_waddr;
        d_live <= (m_role == 2'd0); d_wr <= (m_kind == 2'd1 || m_kind == 2'd3);
      end

      // ---------------------------------------------------- copy start on bh_req
      if (bh_req && !bh_ack && !cp_run && !d_out && !freeze && !frozen && ss == S_IDLE && !(mreq && mrdy) && init_done
          && cp_clk == 0) begin
        if (bk_valid) err_bk_overlap <= 1'b1;
        cp_run <= 1'b1; cp_ph <= 1'b0; cp_m <= bh_m; cp_w <= first_cp(bh_pk, bh_a, bh_m); cp_clk <= 20'd1;
        bk_pk <= bh_pk; bk_base <= first_cp(bh_pk, bh_a, bh_m); bk_m <= bh_m; bk_valid <= 1'b0;
`ifdef MUT_ACK_EARLY
        bk_valid <= 1'b1; bh_ack <= 1'b1;   // negative control: region claimed before the backup exists
`endif
      end else if (cp_run) cp_clk <= cp_clk + 1'b1;
      if (!bh_req) cp_clk <= 20'd0;

      // ---------------------------------------------------- SRAM sequencer
      if (turn != 0) turn <= turn - 1'b1;
      case (ss)
        S_IDLE: begin
          sram_oe_n <= 1'b1; sram_we_n <= 1'b1; sram_dq_oe <= 1'b0; sram_ub_n <= 1'b1; sram_lb_n <= 1'b1;
          // priority: power-up erase > (d) access in flight > copy > host write queue > host read
          if (!init_done) begin
            go = 1'b1; go_wr = 1'b1; go_a = {1'b0, ini_w}; go_d = 16'hFFFF; go_be = 2'b11; go_own = O_I;
          end else if (d_out && !ret) begin
            if (!d_live) begin
              // scratch (memory block below), retire next clock
              ret <= 1'b1; ret_op <= d_op; ret_scr <= 1'b1; d_out <= 1'b0;
            end else begin go = 1'b1; go_wr = d_wr; go_a = {1'b0, d_wa}; go_d = d_wd; go_be = d_be; go_own = O_D; end
          end else if (cp_run && !freeze) begin
            go = 1'b1; go_wr = cp_ph; go_a = {cp_ph, cp_w}; go_d = cp_d; go_be = 2'b11; go_own = O_CP;
          end else if (!hq_empty) begin
            go = 1'b1; go_wr = 1'b1; go_a = {1'b0, hq_a[hq_r[HFIFO_AW-1:0]]}; go_d = hq_d[hq_r[HFIFO_AW-1:0]];
            go_be = 2'b11; go_own = O_H; hq_r <= hq_r + 1'b1; n_ld_words <= n_ld_words + 1'b1;
          end else if (h_pend && frozen) begin
            go = 1'b1; go_wr = 1'b0; go_own = O_H;
`ifdef MUT_UNLD_LIVE
            go_a = {1'b0, h_pa};
`else
            go_a = {(sl_pk != 2'd3) && in_rgn(h_pa, sl_pk, sl_base, sl_m), h_pa};
`endif
          end
          if (go && go_wr && turn != 0) go = 1'b0;   // bus turnaround after a read
          if (go) begin
            own <= go_own; cur_wr <= go_wr; sram_a <= go_a; sc <= 5'd0;
            sram_ub_n <= go_wr ? ~go_be[1] : 1'b0; sram_lb_n <= go_wr ? ~go_be[0] : 1'b0;
            if (go_wr) begin ss <= S_WSU; sram_dq_o <= go_d; sram_dq_oe <= 1'b1; end
            else begin ss <= S_RD; sram_oe_n <= 1'b0; end
          end
        end
        S_RD: begin
          sc <= sc + 1'b1;
          if (sc == RD_CLK - 1) begin
            // sample at the end of RD_CLK clocks of stable address/OE
            sram_oe_n <= 1'b1; ss <= S_IDLE; turn <= TURN_CLK[2:0];
            case (own)
              O_D:  begin ret <= 1'b1; ret_op <= d_op; ret_rdata_r <= sram_dq_i; ret_scr <= 1'b0; d_out <= 1'b0; end
              O_CP: begin cp_d <= sram_dq_i; cp_ph <= 1'b1; end
              default: begin
                h_rvld <= 1'b1; h_rdata <= sram_dq_i; h_pend <= 1'b0;
                if (sram_a[16]) n_unld_bk <= n_unld_bk + 1'b1;
              end
            endcase
          end
        end
        S_WSU: begin sram_we_n <= 1'b0; ss <= S_WP; sc <= 5'd0; end
        S_WP:  begin
          sc <= sc + 1'b1;
          if (sc == WP_CLK - 1) begin sram_we_n <= 1'b1; ss <= S_WH; end
        end
        default: begin // S_WH: address and data held one clock with WE high, then release
          sram_dq_oe <= 1'b0; sram_ub_n <= 1'b1; sram_lb_n <= 1'b1; ss <= S_IDLE;
          case (own)
            O_D:  begin ret <= 1'b1; ret_op <= d_op; ret_rdata_r <= 16'd0; ret_scr <= 1'b0; d_out <= 1'b0; end
            O_CP: if (cp_run && !freeze) begin
              // backup word written: advance or finish (a freeze cancels the copy: no bk_valid, no bh_ack)
              cp_ph <= 1'b0;
              if (bk_pk != PK_ERASE) begin
                if (bk_pk == PK_PROG || cp_w[5:0] == 6'd63) begin
                  cp_run <= 1'b0; bk_valid <= 1'b1; bh_ack <= 1'b1; cp_clk_last <= cp_clk;
                end else cp_w <= cp_w + 1'b1;
              end else begin
                if (cp_nx == 17'd0) begin
                  cp_run <= 1'b0; bk_valid <= 1'b1; bh_ack <= 1'b1; cp_clk_last <= cp_clk;
                end else cp_w <= cp_nx[15:0];
              end
            end
            O_I: begin if (ini_w == 16'hFFFF) init_done <= 1'b1; ini_w <= ini_w + 1'b1; end
            default: ;
          endcase
        end
      endcase
      if (freeze && cp_run) begin cp_run <= 1'b0; end
    end
  end
  // scratch memory: same condition as the S_IDLE scratch branch above (all terms registered)
  wire scr_acc = !rst && ss == S_IDLE && init_done && d_out && !ret && !d_live;
  generate if (SCRATCH_EN != 0) begin : g_scr
    (* ramstyle = "MLAB, no_rw_check" *) reg [15:0] scr [0:63];
    always @(posedge clk) begin
      if (scr_acc && d_wr && d_be[1]) scr[d_wa[5:0]][15:8] <= d_wd[15:8];
      if (scr_acc && d_wr && d_be[0]) scr[d_wa[5:0]][7:0]  <= d_wd[7:0];
      if (scr_acc && !d_wr) scr_q <= scr[d_wa[5:0]];
    end
  end else begin : g_noscr
    always @(posedge clk) scr_q <= 16'd0;
  end endgenerate
endmodule
`default_nettype wire
