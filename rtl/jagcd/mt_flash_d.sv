// SPDX-License-Identifier: GPL-2.0-or-later
// JAGCD-INFRA-RTL component (d): Memory Track flash behaviour, isolated research primitives.
// Used by the v0.3.0 Jaguar CD bitstream.
//
// Contract: the Memory Track flash command set (AMD-style unlock/program/erase sequences)
//
// Scope of this module:
//   * lane-B2 front end of the $800000 window (word cycles; flash byte n at window offset 4n, low byte of
//     the upper word; L4 B2-B6, B11-B13);
//   * both command sets (AMD Am29F010 $01/$20, Atmel AT29C010A $1F/$D5), one personality per power-up;
//   * status reads (DQ7/DQ6/DQ5/DQ3), identify, protected DUMMY cycles, Atmel tBLC load window and tWC;
//   * a single-outstanding memory-request port to component (c) (X3 rows 1/3) with RET per access, and a
//     device-event channel carrying PRET (successful flash-operation completion, with unit/address);
//   * optional X5 alternative: reset-edge quarantine of affected units (DAMAGE_TRACK, default 0).
//
// MOCK INTERFACE (to be replaced by the corrected X3 bank handoff, owned by (c)/(e)):
//   bh_req/bh_ack = "destination ready" handshake. The first live-array write of every modifying
//   operation waits for bh_ack (audit 13 item 2). cp_busy = the mocked copy engine is still working;
//   PRET is withheld while it is high. Nothing in this module selects or protects banks.
//
// Model choices (parameters) are labelled MODEL CHOICE; each is a point L4 leaves open.
`default_nettype none

module mt_flash_d #(
  parameter integer     TW                    = 27,
  parameter [0:0]       SDP_INIT              = 1'b1, // MODEL CHOICE: volatile SDP, power-up value (L4 S5)
  parameter [0:0]       AMD_1OVER0_FAIL       = 1'b1, // MODEL CHOICE (L4 req 19): 1 = DQ5 fail, 0 = success
  parameter [0:0]       AMD_FAIL_ACCEPTS_CMDS = 1'b0, // MODEL CHOICE (L4 req 22): 0 = only resets leave FAIL
  parameter [0:0]       AT_TWC_WRITE          = 1'b0, // MODEL CHOICE (L4 Q7): 0 = writes in tWC ignored,
                                                      //   1 = prefix decoding continues during tWC
  parameter [0:0]       AT_UNLD_CONST         = 1'b0, // MODEL CHOICE (L4 req 28): 0 = unloaded bytes keep
                                                      //   their previous value, 1 = written AT_UNLD_VAL
  parameter [7:0]       AT_UNLD_VAL           = 8'hFF,
  parameter [0:0]       DAMAGE_TRACK          = 1'b0, // X5 alternative policy (off by default)
  parameter [7:0]       FREE_VAL              = 8'hFF, // value on non-flash lanes (L4 req 7: free)
  parameter [0:0]       AMD_ONLY              = 1'b0   // PERSIST-INT RRES3 (C7, CD build): 1 = pers_sel ignored, AMD only.
                                                      //   0 (default) keeps both personalities (generic evidence base).
)(
  input  wire          clk,
  input  wire          rst,        // power-up / core reset (flash power cycle)
  input  wire          con_rst,    // synchronised console reset (level)
  input  wire          hold,       // snapshot boundary (PERSIST-INT A3): from the first clock with hold high, no state,
                                   // timer, event or bus-ack change; operations not complete stay incomplete. Level,
                                   // never released before power-up reset in the integrated design. Tie 0 elsewhere.
  input  wire          pers_sel,   // 0 = AMD, 1 = Atmel; latched at rst
  input  wire          inj_fail,   // test injection: next AMD operation fails with DQ5
  input  wire [TW-1:0] cfg_t_blc, cfg_t_wc, cfg_t_id, cfg_t_to, cfg_t_prog, cfg_t_erase,
  // console bus: word cycles inside the 512 KiB window; bus_a = window offset [18:1]; be = {UDS,LDS}
  input  wire          bus_cyc,
  input  wire          bus_we,
  input  wire [18:1]   bus_a,
  input  wire [1:0]    bus_be,
  input  wire [15:0]   bus_wd,
  output reg           bus_ack,
  output reg  [15:0]   bus_rd,
  // (c) request port (X3): accepted on mreq && mrdy; one access outstanding at most
  output reg           mreq,
  input  wire          mrdy,
  output reg  [3:0]    m_op,       // 0 = console read, 1..15 = operation id
  output reg  [1:0]    m_kind,     // 0 F_RD, 1 F_WR, 2 K_RD, 3 K_WR
  output reg  [1:0]    m_role,     // 0 LIVE, 1 SCRATCH (Atmel staging, 128 bytes)
  output reg  [15:0]   m_waddr,    // word address: flash byte faddr -> {faddr[16:1]}, byte = faddr[0]
  output reg  [1:0]    m_be,       // {even byte (bits 15:8), odd byte (7:0)}
  output reg  [15:0]   m_wdata,
  input  wire          ret,        // RET: physical access retired
  input  wire [3:0]    ret_op,
  input  wire [15:0]   ret_rdata,
  // MOCK destination-readiness handshake (see header)
  output reg           bh_req,
  output reg  [1:0]    bh_pk,
  output reg  [16:0]   bh_a,
  output reg  [7:0]    bh_m,
  input  wire          bh_ack,
  input  wire          cp_busy,
  // device-event channel, at most one event per clock
  output reg           ev_v,
  output reg  [2:0]    ev_k,       // see EV_* below
  output reg  [1:0]    ev_pk,      // 0 PROG, 1 ERASE, 2 PAGE
  output reg  [16:0]   ev_a,
  output reg  [7:0]    ev_m,
  output reg  [1:0]    ev_rsn,     // EV_END reason: 0 released (selection discarded), 1 DQ5 fail, 2 reset
  output reg           ev_resv,    // EV_START also reserves (no earlier EV_RESV for this operation)
  output reg           ev_arm,     // EV_READ: Atmel arming read (first different address after PRET)
  output reg           ev_excl,    // EV_READ: excluded read (terminating poll address after PRET)
  output reg  [3:0]    ev_id,
  // state and diagnostics
  output reg           pers,
  output reg           sdp,
  output reg  [127:0]  at_loaded,  // offsets loaded in the open/last Atmel page
  output reg  [7:0]    dmg_sec,    // DAMAGE_TRACK: quarantined AMD sectors
  output wire [7:0]    dmg_reg,    // DAMAGE_TRACK: regions with a quarantined unit
  output reg  [7:0]    rst_cmpl_m, // DAMAGE_TRACK: last reset edge, erase sectors completed / touched / untouched
  output reg  [7:0]    rst_tch_m,
  output reg  [7:0]    rst_unt_m,
  output reg  [15:0]   cnt_page_err,
  output reg  [15:0]   cnt_busy_wr,
  output reg  [15:0]   cnt_lane_ign,
  output reg           err_ret,
  output reg           err_ev_collide
);
  // ---------------------------------------------------------------- constants
  localparam [2:0] EV_RESV = 3'd1, EV_START = 3'd2, EV_MOD = 3'd3, EV_PRET = 3'd4,
                   EV_READ = 3'd5, EV_ARM = 3'd6, EV_DUMMY = 3'd0, EV_END = 3'd7;
  // EV_DUMMY uses k = 0 with ev_v = 1.
  localparam [1:0] PK_PROG = 2'd0, PK_ERASE = 2'd1, PK_PAGE = 2'd2;
  localparam [1:0] K_FRD = 2'd0, K_FWR = 2'd1, K_KRD = 2'd2, K_KWR = 2'd3;

  // AMD states
  localparam [4:0] A_READ = 5'd0,  A_U1 = 5'd1,   A_U2 = 5'd2,   A_AS = 5'd3,   A_ASU1 = 5'd4,
                   A_ASU2 = 5'd5,  A_PSET = 5'd6, A_PGM = 5'd7,  A_ESET = 5'd8, A_EU1 = 5'd9,
                   A_EU2 = 5'd10,  A_SETO = 5'd11, A_ERS = 5'd12, A_FAIL = 5'd13, A_FU1 = 5'd14,
                   A_FU2 = 5'd15;
  // Atmel states
  localparam [4:0] T_READ = 5'd16, T_P1 = 5'd17,  T_P2 = 5'd18,  T_S1 = 5'd19,  T_S2 = 5'd20,
                   T_S3 = 5'd21,   T_LARM = 5'd22, T_LOAD = 5'd23, T_PROG = 5'd24, T_DUMMY = 5'd25,
                   T_ID = 5'd26,   T_IP1 = 5'd27, T_IP2 = 5'd28, T_IDW = 5'd29, T_IDX = 5'd30;
  localparam [4:0] X_DRAIN = 5'd31; // DAMAGE_TRACK: interrupted operation draining its last access

  // ---------------------------------------------------------------- front end decode
  wire [16:0] faddr  = bus_a[18:2];
  wire        lane   = ~bus_a[1];
  wire        is5555 = (faddr[14:0] == 15'h5555);
  wire        is2AAA = (faddr[14:0] == 15'h2AAA);
  wire [7:0]  wd     = bus_wd[7:0];

  // ---------------------------------------------------------------- state
  reg  [4:0]    st;
  reg  [TW-1:0] tmr;
  reg           cyc_done, con_rst_q, tog;
  reg  [3:0]    op_id;
  // engine
  reg           acc_out;
  reg  [1:0]    acc_kind;
  reg           acc_con;            // outstanding access is a console read
  reg           rd_need, rd_wait, rd_orph;
  reg  [16:0]   rd_fa;
  reg  [2:0]    ph;
  reg           wr_seen, bh_done, abort;
  // AMD
  reg  [16:0]   pa;
  reg  [7:0]    pd, old;
  reg           fail_pend, fk_ers, fail_set;
  reg  [7:0]    emask;
  reg  [2:0]    fr;
  reg  [12:0]   fo;
  // Atmel
  reg  [9:0]    page;
  reg  [16:0]   last_a;
  reg  [7:0]    last_d;
  reg           ld_v;
  reg  [6:0]    ld_a;
  reg  [7:0]    ld_d;
  reg           sdp_clr;
  reg  [1:0]    pfx;
  reg           excl_v;
  reg  [16:0]   excl_a;
  reg  [6:0]    pi;
  reg  [7:0]    sbyte;
  reg           unprot;
  reg  [1023:0] dmg_pg;
  reg  [1:0]    drain_pk;
  reg           ftch;      // current erase sector has had a fill write issued

  // ---------------------------------------------------------------- read source (pre-edge state)
  reg        rs_array, rs_free;  // array read via (c) / non-busy-free FF (Atmel ID pauses)
  reg [7:0]  rs_val;             // status / identify value
  reg        rs_status;
  always @* begin
    rs_array = 1'b0; rs_free = 1'b0; rs_status = 1'b0; rs_val = 8'hFF;
    case (st)
      A_READ, A_U1, A_U2, A_PSET, A_ESET, A_EU1, A_EU2,
      T_READ, T_P1, T_P2, T_S1, T_S2, T_S3, T_LARM:     rs_array = 1'b1;
      A_AS, A_ASU1, A_ASU2:
        case (faddr[1:0])
          2'd0: rs_val = 8'h01; 2'd1: rs_val = 8'h20; 2'd2: rs_val = 8'h00; default: rs_val = 8'hFF;
        endcase
      A_PGM:  begin rs_status = 1'b1; rs_val = {~pd[7], tog, 6'b000000}; end
      A_SETO: begin rs_status = 1'b1; rs_val = {1'b0, tog, 6'b000000}; end
      A_ERS:  begin rs_status = 1'b1; rs_val = {1'b0, tog, 2'b00, 1'b1, 3'b000}; end
      A_FAIL, A_FU1, A_FU2:
              begin rs_status = 1'b1; rs_val = {fk_ers ? 1'b0 : ~pd[7], tog, 1'b1, 1'b0, fk_ers, 3'b000}; end
      T_LOAD, T_PROG, T_DUMMY:
              begin rs_status = 1'b1; rs_val = {~last_d[7], tog, 6'b000000}; end
      T_ID, T_IP1, T_IP2:
        case (faddr)
          17'd0: rs_val = 8'h1F; 17'd1: rs_val = 8'hD5; 17'd2: rs_val = 8'hFE; default: rs_val = 8'hFF;
        endcase
      T_IDW, T_IDX: rs_free = 1'b1;   // MODEL CHOICE: reads during the identify pauses return $FF
      default: begin rs_status = 1'b1; rs_val = {1'b0, tog, 6'b0}; end // X_DRAIN
    endcase
`ifdef MUT_SETO_STATUS
    if (st == A_SETO) begin rs_array = 1'b1; rs_status = 1'b0; end
`endif
`ifdef MUT_LOAD_ARRAY
    if (st == T_LOAD) begin rs_array = 1'b1; rs_status = 1'b0; end
`endif
  end

  // AMD erase progress classification (DAMAGE_TRACK reset edge)
  reg [7:0] er_cmpl, er_tch, er_unt;
  integer k;
  always @* begin
    for (k = 0; k < 8; k = k + 1) begin
      er_cmpl[k] = emask[k] && ((k < fr) || ph == 3'd5);
`ifdef MUT_DMG_ALLTOUCHED
      er_tch[k]  = emask[k];
`else
      er_tch[k]  = emask[k] && (k == fr) && ph == 3'd1 && ftch;
`endif
      er_unt[k]  = emask[k] && !er_cmpl[k] && !er_tch[k];
    end
  end

  genvar g;
  generate for (g = 0; g < 8; g = g + 1) begin : g_dr
    assign dmg_reg[g] = DAMAGE_TRACK ? (dmg_sec[g] | (|dmg_pg[g*128 +: 128])) : 1'b0;
  end endgenerate

  wire acc_busy = mreq | acc_out;
  // Erase engine sector selection (JAGCD-INFRA-D-DIAG): unselected sectors are skipped in the same clock,
  // so the next fill request stays within Y7's RET + 2 and completion follows the last retirement directly.
  reg [2:0] er_first, er_next; reg er_next_v;
  integer q;
  always @* begin
    er_first = 3'd0; er_next = 3'd0; er_next_v = 1'b0;
    for (q = 7; q >= 0; q = q - 1) begin
      if (emask[q]) er_first = q[2:0];
      if (emask[q] && q > fr) begin er_next = q[2:0]; er_next_v = 1'b1; end
    end
`ifdef MUT_ERS_STEP
    // Negative control: the pre-fix behaviour (start at sector 0, step one sector index per clock).
    er_first = 3'd0; er_next = fr + 3'd1; er_next_v = (fr != 3'd7);
`endif
  end
  wire tmr_ge_blc = (tmr >= cfg_t_blc);
  wire crst_e = con_rst & ~con_rst_q;

  // blocking temporaries (combinational within the clocked block)
  reg        e_resv, e_start, e_mod, e_pret, e_read, e_arm, e_dummy, e_end;
  reg [1:0]  e_pk, e_rsn;
  reg [16:0] e_a;
  reg [7:0]  e_m;
  reg        e_resvf, e_armf, e_exclf;
  reg        tclr, thold, ack_n;
  reg [15:0] rd_n;
  reg        issue_op;
  reg [7:0]  rbyte;
  reg [4:0]  nst;
  reg        held_wr;
  integer    nev;

  always @(posedge clk) begin
    e_resv = 0; e_start = 0; e_mod = 0; e_pret = 0; e_read = 0; e_arm = 0; e_dummy = 0; e_end = 0;
    e_pk = 0; e_rsn = 0; e_a = 0; e_m = 0; e_resvf = 0; e_armf = 0; e_exclf = 0;
    tclr = 0; thold = 0; ack_n = 0; rd_n = {FREE_VAL, FREE_VAL}; issue_op = 0; held_wr = 0;
    nst = st;

    if (rst) begin
      st <= (pers_sel && !AMD_ONLY) ? T_READ : A_READ; pers <= pers_sel && !AMD_ONLY; sdp <= SDP_INIT;
      tmr <= 0; cyc_done <= 0; con_rst_q <= 0; tog <= 0; op_id <= 4'd1;
      acc_out <= 0; acc_kind <= 0; acc_con <= 0; rd_need <= 0; rd_wait <= 0; rd_orph <= 0; rd_fa <= 0;
      ph <= 0; wr_seen <= 0; bh_done <= 0; abort <= 0;
      pa <= 0; pd <= 0; old <= 0; fail_pend <= 0; fk_ers <= 0; fail_set <= 0; emask <= 0; fr <= 0; fo <= 0;
      page <= 0; last_a <= 0; last_d <= 0; ld_v <= 0; ld_a <= 0; ld_d <= 0; sdp_clr <= 0; pfx <= 0;
      excl_v <= 0; excl_a <= 0; pi <= 0; ftch <= 0; sbyte <= 0; unprot <= 0; drain_pk <= 0;
      at_loaded <= 0; dmg_sec <= 0; dmg_pg <= 0; rst_cmpl_m <= 0; rst_tch_m <= 0; rst_unt_m <= 0;
      bus_ack <= 0; bus_rd <= 0; mreq <= 0; m_op <= 0; m_kind <= 0; m_role <= 0; m_waddr <= 0; m_be <= 0;
      m_wdata <= 0; bh_req <= 0; bh_pk <= 0; bh_a <= 0; bh_m <= 0;
      ev_v <= 0; ev_k <= 0; ev_pk <= 0; ev_a <= 0; ev_m <= 0; ev_rsn <= 0; ev_resv <= 0; ev_arm <= 0;
      ev_excl <= 0; ev_id <= 0;
      cnt_page_err <= 0; cnt_busy_wr <= 0; cnt_lane_ign <= 0; err_ret <= 0; err_ev_collide <= 0;
`ifdef MUT_NO_HOLD
    end else if (1'b0) begin
`else
    end else if (hold) begin
`endif
      // A3: the engine is held at the snapshot boundary. Events already registered before the boundary are visible
      // on the boundary edge (the latch counts them); none is produced afterwards.
      ev_v <= 1'b0; bus_ack <= 1'b0;
    end else begin
      con_rst_q <= con_rst;
      if (!bus_cyc) cyc_done <= 1'b0;

      // ======================================================= access acceptance / retirement
      if (mreq && mrdy) begin
        mreq <= 1'b0; acc_out <= 1'b1;
        if ((m_kind == K_FWR || m_kind == K_KWR) && m_role == 2'd0 && !wr_seen) begin
          wr_seen <= 1'b1; e_mod = 1; e_a = (st == A_ERS) ? 17'd0 : (pers ? {page, 7'd0} : pa);
          e_pk = (st == A_ERS) ? PK_ERASE : (pers ? PK_PAGE : PK_PROG); e_m = emask;
        end
      end
      if (ret) begin
        acc_out <= 1'b0;
        if (ret_op != m_op || !acc_out) err_ret <= 1'b1;
      end

      // ======================================================= console reset edge: held cycle
      if (crst_e && bus_cyc && !cyc_done && !bus_ack) begin
        // Held cycle completes on the sampling edge (X5). A write is discarded. A read returns the
        // device output where one is defined, data that has just arrived, and $FF only when the
        // array data is still outstanding (audit 13 item 1; the CPU discards it).
        ack_n = 1'b1;
        if (!bus_we) begin
          if (!lane) rd_n = {FREE_VAL, FREE_VAL};
          else if (rs_array) begin
            if (rd_wait && ret && acc_con && !rd_orph)
              rd_n = {FREE_VAL, rd_fa[0] ? ret_rdata[7:0] : ret_rdata[15:8]};
            else begin
              rd_n = {FREE_VAL, 8'hFF};
`ifndef MUT_HELD_NODISCARD
              if (rd_wait && !(ret && acc_con)) rd_orph <= 1'b1;
`endif
            end
            rd_need <= 1'b0; if (ret && acc_con) rd_wait <= 1'b0;
          end else if (rs_free) rd_n = {FREE_VAL, 8'hFF};
`ifdef MUT_HELD_FF_STATUS
          else begin rd_n = {FREE_VAL, 8'hFF}; if (rs_status) tog <= ~tog; end
`else
          else begin rd_n = {FREE_VAL, rs_val}; if (rs_status) tog <= ~tog; end
`endif
        end
      end

      // ======================================================= DAMAGE_TRACK reset edge (X5 alternative)
      if (DAMAGE_TRACK && crst_e) begin
        // Units captured and quarantined on the edge itself; no further mutation grants (audit 13 item 4).
        case (st)
          A_PGM: begin
`ifndef MUT_DMG_LATE
            if (wr_seen || (ph == 3'd4)) dmg_sec[pa[16:14]] <= 1'b1;
`endif
            drain_pk <= PK_PROG; nst = X_DRAIN; abort <= 1'b1;
          end
          A_ERS: begin
            dmg_sec <= dmg_sec | er_tch;
            rst_cmpl_m <= er_cmpl; rst_tch_m <= er_tch; rst_unt_m <= er_unt;
`ifdef MUT_DMG_GRANT
            drain_pk <= PK_ERASE;
`else
            drain_pk <= PK_ERASE; nst = X_DRAIN; abort <= 1'b1;
`endif
          end
          A_SETO: begin e_end = 1; e_rsn = 2'd0; e_pk = PK_ERASE; e_m = emask; nst = A_READ; end
          T_LOAD: begin e_end = 1; e_rsn = 2'd0; e_pk = PK_PAGE; e_a = {page, 7'd0};
                        ld_v <= 1'b0; nst = X_DRAIN; drain_pk <= PK_PAGE; abort <= 1'b1; end
          T_PROG: begin
            if (wr_seen) dmg_pg[page] <= 1'b1;
            drain_pk <= PK_PAGE; nst = X_DRAIN; abort <= 1'b1;
          end
          default: nst = pers ? T_READ : A_READ;
        endcase
        if (st == A_PGM || st == A_ERS || st == T_PROG) begin
          e_end = 1; e_rsn = 2'd2; e_pk = (st == A_PGM) ? PK_PROG : (st == A_ERS) ? PK_ERASE : PK_PAGE;
          e_a = (st == T_PROG) ? {page, 7'd0} : pa; e_m = (st == A_ERS) ? (er_tch | er_cmpl) : 8'd0;
        end
        bh_req <= 1'b0; sdp_clr <= 1'b0;
      end

      // ======================================================= bus front end
      if (!crst_e && bus_cyc && !cyc_done && !bus_ack && !con_rst) begin
        if (!bus_we) begin
          if (!lane) ack_n = 1'b1;
          else if (rs_array) begin
            if (!rd_need && !rd_wait) begin rd_need <= 1'b1; rd_fa <= faddr; end
          end else if (rs_free) begin ack_n = 1'b1; rd_n = {FREE_VAL, 8'hFF}; end
          else begin ack_n = 1'b1; rd_n = {FREE_VAL, rs_val}; if (rs_status) tog <= ~tog; end
`ifdef MUT_RAMBOARD
          if (rs_array && faddr == 17'h2AAA && excl_a == 17'h1FFFF) begin ack_n = 1'b1; rd_need <= 1'b0; rd_n = 16'h0055; end
`endif
        end else if (!((lane
`ifdef MUT_LANE
                        || 1'b1
`endif
                       ) && bus_be[0])) begin
          ack_n = 1'b1; cnt_lane_ign <= cnt_lane_ign + 1'b1;
        end else begin
          ack_n = 1'b1;
`ifdef MUT_RAMBOARD
          if (faddr == 17'h2AAA && wd == 8'h55) excl_a <= 17'h1FFFF;
`endif
          if (!pers) begin
            // ------------------------------------------------ AMD write
            case (st)
              A_READ:  if (wd == 8'hF0) e_arm = 1; else if (is5555 && wd == 8'hAA) nst = A_U1;
              A_U1:    nst = (is2AAA && wd == 8'h55) ? A_U2 : A_READ;
              A_U2: begin
                nst = A_READ;
                if (is5555) case (wd)
                  8'h90: nst = A_AS;
                  8'hA0: nst = A_PSET;
                  8'h80: nst = A_ESET;
                  8'hF0: e_arm = 1;
                  default: ;
                endcase
              end
              A_AS:    if (wd == 8'hF0) begin nst = A_READ; e_arm = 1; end
                       else if (is5555 && wd == 8'hAA) nst = A_ASU1;
              A_ASU1:  nst = (is2AAA && wd == 8'h55) ? A_ASU2 : A_AS;
              A_ASU2:  if (is5555 && wd == 8'hF0) begin nst = A_READ; e_arm = 1; end else nst = A_AS;
              A_PSET: begin
                // Program: reservation and device START on the same edge (one event, ev_resv = 1).
                nst = A_PGM; pa <= faddr; pd <= wd; fail_pend <= inj_fail; fk_ers <= 1'b0;
                ph <= 3'd0; wr_seen <= 1'b0; bh_done <= 1'b0; tclr = 1; excl_v <= 1'b0;
                op_id <= (op_id == 4'd15) ? 4'd1 : op_id + 1'b1;
                e_start = 1; e_resvf = 1; e_pk = PK_PROG; e_a = faddr;
              end
              A_ESET:  nst = (is5555 && wd == 8'hAA) ? A_EU1 : A_READ;
              A_EU1:   nst = (is2AAA && wd == 8'h55) ? A_EU2 : A_READ;
              A_EU2: begin
                nst = A_READ;
                if (wd == 8'h30) begin
                  // Sector erase: provisional reservation; START at time-out expiry.
                  nst = A_SETO; emask <= 8'd1 << faddr[16:14]; tclr = 1; excl_v <= 1'b0;
                  op_id <= (op_id == 4'd15) ? 4'd1 : op_id + 1'b1;
                  e_resv = 1; e_pk = PK_ERASE; e_m = 8'd1 << faddr[16:14];
                end else if (is5555 && wd == 8'h10) begin
                  // Chip erase: reservation and START on the same edge.
                  nst = A_ERS; emask <= 8'hFF; tclr = 1; excl_v <= 1'b0; fail_pend <= inj_fail; fk_ers <= 1'b1;
                  ph <= 3'd0; wr_seen <= 1'b0; bh_done <= 1'b0; fr <= 0; fo <= 0;
                  op_id <= (op_id == 4'd15) ? 4'd1 : op_id + 1'b1;
                  e_start = 1; e_resvf = 1; e_pk = PK_ERASE; e_m = 8'hFF;
                end
              end
              A_SETO: begin
                if (wd == 8'h30) begin
                  emask <= emask | (8'd1 << faddr[16:14]); tclr = 1;
                  e_resv = 1; e_pk = PK_ERASE; e_m = emask | (8'd1 << faddr[16:14]);
                end else begin
                  // Selection discarded: the provisional reservation is released (audit 13 item 2).
`ifdef MUT_NOREL
                  nst = A_READ;
`else
                  nst = A_READ; e_end = 1; e_rsn = 2'd0; e_pk = PK_ERASE; e_m = emask;
`endif
                end
              end
              A_PGM, A_ERS: cnt_busy_wr <= cnt_busy_wr + 1'b1; // ignored while busy (L4 req 16)
              A_FAIL, A_FU1, A_FU2: begin
                if (AMD_FAIL_ACCEPTS_CMDS) begin
                  if (wd == 8'hF0) begin nst = A_READ; e_arm = 1; end
                  else if (is5555 && wd == 8'hAA) nst = A_U1;
                  else nst = A_READ;
                end else case (st)
                  A_FAIL: if (wd == 8'hF0) begin nst = A_READ; e_arm = 1; end
                          else if (is5555 && wd == 8'hAA) nst = A_FU1;
                  A_FU1:  nst = (is2AAA && wd == 8'h55) ? A_FU2 : A_FAIL;
                  default: if (is5555 && wd == 8'hF0) begin nst = A_READ; e_arm = 1; end else nst = A_FAIL;
                endcase
              end
              default: ;
            endcase
          end else begin
            // ------------------------------------------------ Atmel write
            case (st)
              T_READ: begin
                if (is5555 && wd == 8'hAA) begin nst = T_P1; tclr = 1; end
                else if (sdp
`ifdef MUT_NOSDP
                         && 1'b0
`endif
                        ) begin nst = T_DUMMY; last_d <= wd; tclr = 1;
`ifdef MUT_DUMMY_MOD
                  e_resv = 1; e_pk = PK_PAGE;
`else
                  e_dummy = 1;
`endif
                end
                else begin // unprotected load
                  nst = T_LOAD; page <= faddr[16:7]; at_loaded <= 128'd1 << faddr[6:0];
                  last_a <= faddr; last_d <= wd; ld_v <= 1'b1; ld_a <= faddr[6:0]; ld_d <= wd;
                  tclr = 1; wr_seen <= 1'b0; bh_done <= 1'b0; unprot <= 1'b1; excl_v <= 1'b0;
                  op_id <= (op_id == 4'd15) ? 4'd1 : op_id + 1'b1;
                  e_resv = 1; e_pk = PK_PAGE; e_a = {faddr[16:7], 7'd0};
                end
              end
              T_P1, T_P2, T_S1, T_S2, T_S3: begin
                if ((st == T_P1 && is2AAA && wd == 8'h55) || (st == T_S2 && is2AAA && wd == 8'h55)) begin
                  nst = (st == T_P1) ? T_P2 : T_S3; tclr = 1;
                end else if (st == T_P2 && is5555 && wd == 8'hA0) begin nst = T_LARM; tclr = 1; unprot <= 1'b0; end
                else if (st == T_P2 && is5555 && wd == 8'h90) begin nst = T_IDW; tclr = 1; end
                else if (st == T_P2 && is5555 && wd == 8'hF0) begin nst = T_READ; end
                else if (st == T_P2 && is5555 && wd == 8'h80) begin nst = T_S1; tclr = 1; end
                else if (st == T_S1 && is5555 && wd == 8'hAA) begin nst = T_S2; tclr = 1; end
                else if (st == T_S3 && is5555 && wd == 8'h20) begin nst = T_LARM; tclr = 1; sdp_clr <= 1'b1; unprot <= 1'b0; end
                else if (sdp) begin nst = T_DUMMY; last_d <= wd; tclr = 1; e_dummy = 1; sdp_clr <= 1'b0; end
                else begin // MODEL CHOICE: broken prefix with SDP off -> the breaking write opens an unprotected load
                  nst = T_LOAD; page <= faddr[16:7]; at_loaded <= 128'd1 << faddr[6:0];
                  last_a <= faddr; last_d <= wd; ld_v <= 1'b1; ld_a <= faddr[6:0]; ld_d <= wd;
                  tclr = 1; wr_seen <= 1'b0; bh_done <= 1'b0; unprot <= 1'b1; sdp_clr <= 1'b0; excl_v <= 1'b0;
                  op_id <= (op_id == 4'd15) ? 4'd1 : op_id + 1'b1;
                  e_resv = 1; e_pk = PK_PAGE; e_a = {faddr[16:7], 7'd0};
                end
              end
              T_LARM: begin
                nst = T_LOAD; page <= faddr[16:7]; at_loaded <= 128'd1 << faddr[6:0];
                last_a <= faddr; last_d <= wd; ld_v <= 1'b1; ld_a <= faddr[6:0]; ld_d <= wd;
                tclr = 1; wr_seen <= 1'b0; bh_done <= 1'b0; excl_v <= 1'b0;
                op_id <= (op_id == 4'd15) ? 4'd1 : op_id + 1'b1;
                e_resv = 1; e_pk = PK_PAGE; e_a = {faddr[16:7], 7'd0};
              end
              T_LOAD: begin
                if (faddr[16:7] == page
`ifdef MUT_WRONGPAGE
                    || 1'b1
`endif
                   ) begin
                  if (ld_v) begin ack_n = 1'b0; held_wr = 1'b1; end // staging slot busy: hold the cycle
                  else begin
                    at_loaded[faddr[6:0]] <= 1'b1; last_a <= faddr; last_d <= wd;
                    ld_v <= 1'b1; ld_a <= faddr[6:0]; ld_d <= wd; tclr = 1;
                  end
                end else cnt_page_err <= cnt_page_err + 1'b1; // MODEL CHOICE: ignored, counted
              end
              T_PROG, T_DUMMY: begin
                cnt_busy_wr <= cnt_busy_wr + 1'b1;
                if (AT_TWC_WRITE) case (pfx)
                  2'd0: pfx <= (is5555 && wd == 8'hAA) ? 2'd1 : 2'd0;
                  2'd1: pfx <= (is2AAA && wd == 8'h55) ? 2'd2 : 2'd0;
                  2'd2: pfx <= (is5555 && wd == 8'hA0) ? 2'd3 : 2'd0;
                  default: ;
                endcase
              end
              T_ID:  if (is5555 && wd == 8'hAA) nst = T_IP1;
              T_IP1: nst = (is2AAA && wd == 8'h55) ? T_IP2 : T_ID;
              T_IP2: if (is5555 && wd == 8'hF0) begin nst = T_IDX; tclr = 1; end else nst = T_ID;
              default: ; // T_IDW / T_IDX: ignored
            endcase
          end
        end
      end
      if (held_wr) thold = 1;

      // ======================================================= timers and autonomous transitions
      case (st)
        A_SETO: if (!tclr && tmr >= cfg_t_to && nst == A_SETO) begin
          // Device START for sector erase (time-out expiry).
          nst = A_ERS; tclr = 1; fail_pend <= inj_fail; fk_ers <= 1'b1; ph <= 3'd0; wr_seen <= 1'b0;
          bh_done <= 1'b0; fr <= 0; fo <= 0;
          e_start = 1; e_pk = PK_ERASE; e_m = emask;
        end
        T_P1, T_P2, T_S1, T_S2, T_S3, T_LARM:
          if (!tclr && tmr_ge_blc && nst == st) begin nst = T_READ; sdp_clr <= 1'b0; end // prefix timeout
        T_LOAD: if (!tclr && !thold && nst == T_LOAD &&
`ifdef MUT_SHORTBLC
                    (tmr >= 200)
`else
                    tmr_ge_blc
`endif
                   ) begin
          // Window closed: device START (page program), mutation gated on destination readiness.
          nst = T_PROG; tclr = 1; ph <= 3'd0; pi <= 0;
          e_start = 1; e_pk = PK_PAGE; e_a = {page, 7'd0};
        end
        T_DUMMY: if (tmr >= cfg_t_wc) begin
          nst = T_READ; tclr = 1;
          if (AT_TWC_WRITE) begin nst = (pfx == 2'd3) ? T_LARM : (pfx == 2'd2) ? T_P2 : (pfx == 2'd1) ? T_P1 : T_READ; unprot <= 1'b0; end
          pfx <= 0;
        end
        T_IDW: if (tmr >= cfg_t_id) nst = T_ID;
        T_IDX: if (tmr >= cfg_t_id) nst = T_READ;
        default: ;
      endcase

      // ======================================================= operation engines
      // Console array read (priority below operation accesses; never concurrent in practice).
      if ((!abort || st == X_DRAIN) && !(DAMAGE_TRACK && crst_e)) begin
        case (st)
          // ------------------------------------------- AMD byte program
          A_PGM: case (ph)
            3'd0: if (!bh_req && !bh_done) begin bh_req <= 1'b1; bh_pk <= PK_PROG; bh_a <= pa; bh_m <= 8'd1 << pa[16:14]; end
                  else if (bh_req && bh_ack) begin bh_req <= 1'b0; bh_done <= 1'b1; ph <= fail_pend ? 3'd5 : 3'd1; end
            3'd1: if (!acc_busy) begin
                    issue_op = 1; mreq <= 1'b1; m_op <= op_id; m_kind <= K_FRD; m_role <= 0;
                    m_waddr <= pa[16:1]; m_be <= pa[0] ? 2'b01 : 2'b10; m_wdata <= 0; acc_con <= 0; ph <= 3'd2;
                  end
            3'd2: if (ret) begin old <= pa[0] ? ret_rdata[7:0] : ret_rdata[15:8]; ph <= 3'd3; end
            3'd3: if (!acc_busy) begin
                    issue_op = 1; mreq <= 1'b1; m_op <= op_id; m_kind <= K_FWR; m_role <= 0;
                    m_waddr <= pa[16:1]; m_be <= pa[0] ? 2'b01 : 2'b10;
`ifdef MUT_NOAND
                    m_wdata <= {pd, pd};
`else
                    m_wdata <= {old & pd, old & pd};
`endif
                    acc_con <= 0; ph <= 3'd4;
                    fail_set <= AMD_1OVER0_FAIL && ((old & pd) != pd);
                  end
            3'd4: if (ret) ph <= 3'd5;
`ifdef MUT_PRET_EARLY
            default: if (!mreq && tmr >= cfg_t_prog && !cp_busy) begin
`else
            default: if (!acc_busy && tmr >= cfg_t_prog && !cp_busy) begin
`endif
                  if (fail_pend || fail_set
`ifdef MUT_PRET_ONFAIL
                      && 1'b0
`endif
                     ) begin nst = A_FAIL; e_end = 1; e_rsn = 2'd1; e_pk = PK_PROG; e_a = pa; end
                  else begin nst = A_READ; e_pret = 1; e_pk = PK_PROG; e_a = pa; end
                  fail_set <= 1'b0; fail_pend <= 1'b0;
                end
          endcase
          // ------------------------------------------- AMD erase (sector mask or chip)
          A_ERS: case (ph)
`ifdef MUT_NOGATE
            3'd0: begin bh_req <= 1'b0; bh_done <= 1'b1; ph <= fail_pend ? 3'd5 : 3'd1; fr <= er_first; end
`else
            3'd0: if (!bh_req && !bh_done) begin bh_req <= 1'b1; bh_pk <= PK_ERASE; bh_a <= 17'd0; bh_m <= emask; end
                  else if (bh_req && bh_ack) begin bh_req <= 1'b0; bh_done <= 1'b1; ph <= fail_pend ? 3'd5 : 3'd1; fr <= er_first; end
`endif
            3'd1: if (!acc_busy) begin
                    if (!emask[fr]) begin if (fr == 3'd7) ph <= 3'd5; else fr <= fr + 1'b1; end
                    else begin
                      issue_op = 1; mreq <= 1'b1; m_op <= op_id; m_kind <= K_KWR; m_role <= 0;
                      m_waddr <= {fr, fo}; m_be <= 2'b11; m_wdata <= 16'hFFFF; acc_con <= 0;
`ifdef MUT_SHORTFILL
                      if (fo == 13'd8190) begin fo <= 0; if (er_next_v) fr <= er_next; else ph <= 3'd5; end else
`endif
                      if (fo == 13'h1FFF) begin fo <= 0; ftch <= 1'b0; if (er_next_v) fr <= er_next; else ph <= 3'd5; end
                      else begin fo <= fo + 1'b1; ftch <= 1'b1; end
                    end
                  end
            default: if (!acc_busy && tmr >= cfg_t_erase && !cp_busy) begin
                  if (fail_pend) begin nst = A_FAIL; e_end = 1; e_rsn = 2'd1; e_pk = PK_ERASE; e_m = emask; end
                  else begin nst = A_READ; e_pret = 1; e_pk = PK_ERASE; e_m = emask; end
                  fail_pend <= 1'b0; fr <= 3'd0;
                end
          endcase
          // ------------------------------------------- Atmel page program from staging
          T_PROG: case (ph)
            3'd0: if (!bh_req && !bh_done) begin bh_req <= 1'b1; bh_pk <= PK_PAGE; bh_a <= {page, 7'd0}; bh_m <= 8'd1 << page[9:7]; end
                  else if (bh_req && bh_ack) begin bh_req <= 1'b0; bh_done <= 1'b1; ph <= 3'd1; end
            3'd1: if (!acc_busy && !ld_v) begin
  `ifdef MUT_NOLOADMASK
                  if (1'b1) begin
`else
                  if (at_loaded[pi]) begin
`endif
                      issue_op = 1; mreq <= 1'b1; m_op <= op_id; m_kind <= K_KRD; m_role <= 2'd1;
                      m_waddr <= {10'd0, pi[6:1]}; m_be <= pi[0] ? 2'b01 : 2'b10; m_wdata <= 0; acc_con <= 0;
                      ph <= 3'd2;
                    end else if (AT_UNLD_CONST
`ifdef MUT_UNLD_FF
                                 || 1'b1
`endif
                                ) begin sbyte <= AT_UNLD_VAL; ph <= 3'd3; end
                    else ph <= 3'd4;
                  end
            3'd2: if (ret) begin sbyte <= pi[0] ? ret_rdata[7:0] : ret_rdata[15:8]; ph <= 3'd3; end
            3'd3: if (!acc_busy) begin
                    issue_op = 1; mreq <= 1'b1; m_op <= op_id; m_kind <= K_KWR; m_role <= 2'd0;
                    m_waddr <= {page, pi[6:1]}; m_be <= pi[0] ? 2'b01 : 2'b10; m_wdata <= {sbyte, sbyte};
                    acc_con <= 0; ph <= 3'd4;
                  end
            3'd4: if (!acc_busy) begin if (pi == 7'd127) ph <= 3'd5; else begin pi <= pi + 1'b1; ph <= 3'd1; end end
            default: if (!acc_busy && tmr >= cfg_t_wc && !cp_busy) begin
                  nst = T_READ; e_pret = 1; e_pk = PK_PAGE; e_a = {page, 7'd0};
                  if (!unprot) sdp <= ~sdp_clr; // SDP takes effect at the end of the program cycle
                  sdp_clr <= 1'b0; excl_v <= 1'b1; excl_a <= last_a;
                  if (DAMAGE_TRACK && (&at_loaded)) dmg_pg[page] <= 1'b0;
                  if (AT_TWC_WRITE) begin nst = (pfx == 2'd3) ? T_LARM : (pfx == 2'd2) ? T_P2 : (pfx == 2'd1) ? T_P1 : T_READ; tclr = 1; unprot <= 1'b0; end
                  pfx <= 0;
                end
          endcase
          X_DRAIN: if (!acc_busy) begin
`ifdef MUT_DMG_LATE
                  if (drain_pk == PK_PROG) dmg_sec[pa[16:14]] <= 1'b1;
`endif
                  nst = pers ? T_READ : A_READ; abort <= 1'b0; fail_pend <= 1'b0; fail_set <= 1'b0; fr <= 0; fo <= 0;
                end
          default: ;
        endcase
      end

      // Atmel staging write (loads), before the page program reads staging.
      if (pers && ld_v && !issue_op && !acc_busy && !abort && !(DAMAGE_TRACK && crst_e) && (st == T_LOAD || st == T_PROG)) begin
        issue_op = 1; ld_v <= 1'b0; mreq <= 1'b1; m_op <= op_id; m_kind <= K_FWR; m_role <= 2'd1;
        m_waddr <= {10'd0, ld_a[6:1]}; m_be <= ld_a[0] ? 2'b01 : 2'b10; m_wdata <= {ld_d, ld_d}; acc_con <= 0;
      end
      // Console array read.
      if (rd_need && !issue_op && !acc_busy && !crst_e) begin
        rd_need <= 1'b0; rd_wait <= 1'b1; mreq <= 1'b1; m_op <= 4'd0; m_kind <= K_FRD; m_role <= 0;
        m_waddr <= rd_fa[16:1]; m_be <= rd_fa[0] ? 2'b01 : 2'b10; m_wdata <= 0; acc_con <= 1'b1;
      end
      if (ret && acc_con && rd_wait && !(crst_e && bus_cyc && !cyc_done && !bus_ack)) begin
        rd_wait <= 1'b0;
        if (rd_orph) rd_orph <= 1'b0; // late response of a reset-completed read: consumed, discarded
        else begin
          rbyte = rd_fa[0] ? ret_rdata[7:0] : ret_rdata[15:8];
          ack_n = 1'b1; rd_n = {FREE_VAL, rbyte};
          e_read = 1; e_a = rd_fa;
          if (excl_v
`ifdef MUT_NOEXCL
              && 1'b0
`endif
             ) begin
            if (rd_fa == excl_a) e_exclf = 1; else begin e_armf = 1; excl_v <= 1'b0; end
          end
        end
      end

      // ======================================================= commit
      if (DAMAGE_TRACK && e_pret && e_pk == PK_ERASE) dmg_sec <= dmg_sec & ~emask;
      if (e_pret && e_pk == PK_ERASE) emask <= emask; // retained for event/diagnostics
      st <= nst;
      if (tclr) tmr <= 0;
      else if (tmr != {TW{1'b1}}) tmr <= tmr + 1'b1; // a held load blocks closure (T_LOAD) without freezing
      if (ack_n) begin bus_ack <= 1'b1; bus_rd <= rd_n; cyc_done <= 1'b1; end
      else bus_ack <= 1'b0;

      nev = e_resv + e_start + e_mod + e_pret + e_read + e_arm + e_dummy + e_end;
      if (nev > 1) err_ev_collide <= 1'b1;
      ev_v <= (nev != 0); ev_pk <= e_pk; ev_a <= e_a; ev_m <= e_m; ev_rsn <= e_rsn; ev_resv <= e_resvf;
      ev_arm <= e_armf; ev_excl <= e_exclf;
      ev_id <= (e_resv || e_start) && (e_resvf || e_resv) && st != A_SETO ?
               ((op_id == 4'd15) ? 4'd1 : op_id + 1'b1) : op_id;
      ev_k <= e_resv ? EV_RESV : e_start ? EV_START : e_mod ? EV_MOD : e_pret ? EV_PRET :
              e_read ? EV_READ : e_arm ? EV_ARM : e_end ? EV_END : EV_DUMMY;
    end
  end
endmodule
`default_nettype wire
