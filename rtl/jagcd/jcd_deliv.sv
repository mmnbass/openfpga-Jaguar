// JAGCD-DELIV-RTL: Pocket disc delivery for Butch (Jaguar CD bitstream). Synthesizable, clk_sys.
// Image format v1 (tools/jagcd/jcd_image.py).
//
// Blocks in this file (B section 1.1 names):
//   [T] header/TOC loader: header (512 B) and core section (TOC records, extent records) are fetched by 0x0180 into
//       PSRAM die 1 at their file offsets, CRC-32 checked, then the TOC words are written to Butch exactly as the
//       reference does (toc_wr pulses TOC_GAP apart, 8 clk, toc_done).
//   [D] stream engine: Butch line address A -> extent (cached; walker over the PSRAM table) -> payload offset
//       P = base + (A - start) -> ring hit [lo, hi) -> four 16-bit PSRAM reads -> aud_in = {B4..B7, B0..B3}.
//       Not-observed extents and A beyond the disc read as zero lines without a fetch (reference FILL_BYTE).
//   [R] refill and ownership: one outstanding 0x0180 (parameters to jcd_req74 through jcd_req_cdc). Each request
//       carries a 4-bit TAG in bridge-address bits [27:24]; only writes with the current tag reach PSRAM. A chunk
//       is complete when the host reported OK AND every byte of it has been written to PSRAM; only then does hi
//       advance. A flush (seek/miss) marks the outstanding chunk stale: its writes are discarded and counted.
//   [P] PSRAM client arbiter: engine reads (line fetch, walker, loader) and a WQ-entry write queue in front of one
//       psram.sv port. Reads have priority unless the queue is nearly full. Overflow is detected and sticky.
//
// Hardware-dependent values are parameters (B section 4): chunk C = 2^C_LOG2, ring depth D = 2^D_LOG2 (die 0),
// LOW_MARK, KEEP (keep-behind), DONE_TIMEOUT. SWAP16 selects the byte order of a PSRAM halfword; 0 = byte 2w in
// [7:0], byte 2w+1 in [15:8], which is what data_loader produces from big-endian bridge words (UNVERIFIED on the
// disc path in hardware: B test T1).
//
// Bridge window (bits [27:0] of the 0x4xxxxxxx bridge address, byte units): [27:24] tag, [23] die (0 ring,
// 1 header/tables), [22:0] byte offset in the die (8 MiB). Ring writes land at P mod D.
`default_nettype none

module jcd_deliv #(
    parameter int C_LOG2       = 14,        // chunk 16 KiB
    parameter int D_LOG2       = 21,        // ring 2 MiB (<= 23)
    parameter int LOW_MARK     = 32768,     // bytes that must be buffered past a post-flush line before cd_valid
    parameter int KEEP         = 262144,    // bytes kept behind the read pointer (re-reads hit)
    parameter int TOC_GAP      = 4,         // clocks between TOC writes (reference toc_gap)
    parameter bit SWAP16       = 1'b0,
    parameter int DONE_TIMEOUT = 1 << 24,   // clocks after host OK for the chunk's last byte to be written
    parameter int WQ           = 4,         // write queue entries (power of 2, >= 2)
    // Tag reuse contract (U10): a 4-bit tag is reallocated only after at least REUSE_TICKS full ticks (2^TICK_LOG2
    // clocks each) in which it was neither outstanding nor carried by any write at this module's write input
    // (data_loader output). A tag is outstanding from its request until its completion is reported, and the issuer
    // reports a watchdog error only after the abandoned command has really finished, so "last activity" is the later
    // of the command's result and its last write, including after a reset or unmount of this module. Ownership is
    // exact for every write that reaches wr_en within REUSE_TICKS x 2^TICK_LOG2 clocks of its command's last
    // activity (default 250 x 2^14 clk = 38.5 ms). The bound is at THIS INPUT: when it is set from the HUL Q3
    // bridge-side measurement, add data_loader's worst-case backlog (FIFO depth x halfword serialisation) as margin.
    parameter int TICK_LOG2    = 14,
    parameter int REUSE_TICKS  = 250,       // 1..254
    parameter logic [15:0] SLOT_ID = 16'd1,
    // bridge window (address bits 31:28) of this module's data_loader; must be disjoint from every other bridge decode
    // of the core (review 42: 0x4 collides with the Pocket settings registers at 0x40000000-0x40000024)
    parameter logic [3:0]  BRIDGE_WINDOW = 4'h4
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        mount,               // pulse: the disc slot holds a file (start [T])
    input  wire        unmount,             // pulse: slot changed / no disc (cd_ex low, engine idle)

    // Butch (same contract as g4r_cd_file_source)
    input  wire [29:0] audbus_out,
    input  wire        aud_ce,
    output wire [63:0] aud_in,
    output wire        audwaitl,
    output wire        aud_busy,
    output wire        cd_valid,
    output reg  [9:0]  toc_addr = 10'd0,
    output reg  [15:0] toc_data = 16'd0,
    output reg         toc_wr   = 1'b0,
    output reg         toc_done = 1'b0,
    output wire        cd_ex,

    // request to the target-command issuer (clk_sys side of jcd_req_cdc)
    output reg         rq_valid = 1'b0,     // held until rq_ack
    input  wire        rq_ack,
    output reg  [15:0] rq_id = 16'd0,
    output reg  [31:0] rq_offset = 32'd0,
    output reg  [31:0] rq_baddr = 32'd0,
    output reg  [31:0] rq_len = 32'd0,
    input  wire        rq_busy,             // the issuer still owns a command (no new request until it completes)
    input  wire        cp_valid,            // pulse: command finished
    input  wire [2:0]  cp_err,

    // writes from data_loader (window 0x4, 16-bit, clk_sys)
    input  wire        wr_en,
    input  wire [27:0] wr_addr,
    input  wire [15:0] wr_data,

    // psram.sv port
    output reg         m_bank = 1'b0,
    output reg  [21:0] m_addr = 22'd0,
    output reg         m_wr = 1'b0,
    output reg  [15:0] m_wdata = 16'd0,
    output reg         m_rd = 1'b0,
    input  wire        m_busy,
    input  wire        m_ravail,
    input  wire [15:0] m_rdata,

    output wire [1023:0] stat               // counters and flags (see STAT layout at the end)
);
    localparam int C = 1 << C_LOG2;
    localparam int D = 1 << D_LOG2;
    localparam int WQB = (WQ <= 2) ? 1 : $clog2(WQ);
    // parameter guards (elaboration fails on an unsupported combination)
    generate
        if ((1 << WQB) != WQ) begin : bad_wq JCD_PARAM_ERROR_WQ_must_be_a_power_of_2_ge_2 u (); end
        if (D_LOG2 > 23 || C_LOG2 > D_LOG2 - 2) begin : bad_cd JCD_PARAM_ERROR_ring_or_chunk_size u (); end
        // a post-flush line is at most C-8 bytes past its aligned base and refill stops at D-KEEP buffered bytes,
        // so the low-mark gate can only open if LOW_MARK + C <= D - KEEP
        if (LOW_MARK + C > D - KEEP) begin : bad_lm JCD_PARAM_ERROR_LOW_MARK_plus_C_exceeds_D_minus_KEEP u (); end
        if (C_LOG2 < 3) begin : bad_c JCD_PARAM_ERROR_chunk_below_one_line u (); end
        if (DONE_TIMEOUT <= 0 || DONE_TIMEOUT >= (1 << 25)) begin : bad_to JCD_PARAM_ERROR_DONE_TIMEOUT_range u (); end
        if (REUSE_TICKS < 1 || REUSE_TICKS > 254 || TICK_LOG2 < 1 || TICK_LOG2 > 24) begin : bad_ru JCD_PARAM_ERROR_tag_reuse u (); end
    endgenerate

    // ------------------------------------------------------------------ CRC-32 (zlib), one byte per call
    function automatic [31:0] crc8(input [31:0] c, input [7:0] b);
        reg [31:0] x; integer i;
        x = c ^ {24'd0, b};
        for (i = 0; i < 8; i = i + 1) x = x[0] ? ((x >> 1) ^ 32'hEDB88320) : (x >> 1);
        crc8 = x;
    endfunction

    // ------------------------------------------------------------------ [P] arbiter: engine read port + write queue
    reg         e_rd_req = 1'b0;            // engine: one read at a time
    reg         e_rd_bank = 1'b0;
    reg  [21:0] e_rd_addr = 22'd0;
    reg         e_rd_done = 1'b0;           // pulse with e_rd_q
    reg  [15:0] e_rd_q = 16'd0;
    reg         rd_inflight = 1'b0;

    // AUTO RAM: asynchronous read, so never an M10K. ramstyle MLAB was tried (C1D re-map 49825262264): Quartus
    // then refuses the RAM (read-during-write, Info 276009) and builds it from registers (+84 ALMs), so no attribute
    reg  [43:0] wq [0:WQ-1];                // {tag[3:0], cnt, bank, addr[21:0], data[15:0]}; cnt = in-order coverage
    reg  [WQB:0]   wq_n = '0;
    reg  [WQB-1:0] wq_rp = '0, wq_wp = '0;
    reg         wq_push = 1'b0;
    reg  [43:0] wq_in = 44'd0;
    reg         wq_ovf = 1'b0;              // sticky
    reg         m_wr_done = 1'b0;           // pulse: one queued halfword was handed to psram.sv
    reg  [3:0]  m_wr_tag = 4'd0;            // ... and its tag
    reg         m_wr_cnt = 1'b0;            // ... and whether it extends the in-order coverage
    reg  [31:0] n_wq_drop = 32'd0;          // queued halfwords dropped at drain (owner changed while queued)
    reg  [31:0] n_wq_ovf = 32'd0;
    reg         m_issue_hold = 1'b0;        // psram.sv raises busy one clock after it accepts

    // flush/rdp handshake from [D] (declared here because [R] and the capture use them)
    reg         d_flush = 1'b0, d_rdp_set = 1'b0;
    reg  [31:0] d_flush_p = 0, d_rdp = 0;

    // ------------------------------------------------------------------ header fields
    reg  [31:0] h_magic, h_version, h_stride, h_toc_off, h_toc_n, h_ext_off, h_ext_n, h_core_crc, h_pay_off, h_pay_len,
                h_disc_bytes;
    reg         mounted = 1'b0, toc_busy = 1'b0, hdr_bad = 1'b0, core_bad = 1'b0;
    reg  [3:0]  load_fail = 4'd0;           // 1 magic, 2 version, 3 stride, 4 header CRC, 5 core CRC, 6 sizes, 7 cmd err

    // ------------------------------------------------------------------ ring / request state
    reg  [31:0] lo = 32'd0, hi = 32'd0, rdp = 32'd0;      // payload-relative byte offsets
    reg         out_v = 1'b0;               // a 0x0180 is outstanding
    reg         out_stale = 1'b0;           // ... and its data is discarded
    reg         out_hdr = 1'b0;             // ... and it is a loader request (die 1)
    reg  [3:0]  tag = 4'd0;                 // tag of the outstanding request
    reg  [31:0] out_p = 32'd0, out_len = 32'd0, out_cnt = 32'd0;   // chunk start (payload or die-1 offset), length, bytes written
    reg         out_ok = 1'b0;              // host reported OK
    reg  [24:0] out_to = 25'd0;
    reg         out_retry = 1'b0;           // the current chunk is a retry
    reg         req_err = 1'b0;             // a chunk failed twice or timed out: refill stops until the next flush
                                            // (the D engine then restarts at Butch's current position) or mount
    reg         req_err_seen = 1'b0;        // sticky until mount: req_err happened at least once
    reg  [31:0] n_err_restart = 32'd0;      // flushes that cleared req_err (restarts after a double failure)
    reg  [7:0]  tag_age [0:15];             // ticks since each tag was last outstanding or carried by a write
    reg  [TICK_LOG2-1:0] tick_cnt = '0;
    reg  [31:0] n_tag_wait = 32'd0;         // clocks an issue waited for its tag's reuse time
    // the next tag is free when its age shows REUSE_TICKS FULL ticks (the first increment after a reset of the age can
    // come one clock later, hence +1) and no write carrying it is present on this clock
    wire        tag_free = tag_age[tag + 4'd1] >= 8'(REUSE_TICKS + 1) && !(wr_en && wr_addr[27:24] == tag + 4'd1);
    initial for (int i = 0; i < 16; i++) tag_age[i] = 8'd0;
    reg         want_hdr_req = 1'b0;        // [T] asks for a loader request
    reg  [31:0] want_hdr_off = 32'd0, want_hdr_len = 32'd0;
    reg         gate = 1'b0;                // post-flush low-mark gate

    // counters
    reg [31:0] n_req = 0, n_ok = 0, n_err = 0, n_retry = 0, n_timeout = 0, n_stale_wr = 0, n_foreign_wr = 0,
               n_overrun = 0, n_flush = 0, n_stale_done = 0, n_hits = 0, n_zero = 0, n_walk = 0, n_uf_trig = 0,
               n_seek_trig = 0, n_uf_ev = 0, uf_cyc = 0, uf_max = 0, uf_cur = 0, occ_min = 32'hFFFFFFFF, n_refetch = 0;

    // write capture -> queue (ownership by tag)
    wire        w_die = wr_addr[23];
    wire [22:0] w_off = wr_addr[22:0];
`ifdef JCD_NEG_NO_OWNERSHIP
    // NEGATIVE CONTROL ONLY (bench): ownership disabled; any write while a request is outstanding goes to PSRAM
    // and counts toward the current request. Never define this in a build.
    wire        w_tag_ok = out_v && (w_die == out_hdr);
    wire [31:0] w_rel = 32'd0;
`else
    wire        w_tag_ok = out_v && !out_stale && !d_flush && wr_addr[27:24] == tag && (w_die == out_hdr);
    wire [31:0] w_rel = out_hdr ? ({9'd0, w_off} - out_p) : ({9'd0, w_off} - (out_p & (D - 1)));
`endif
    // completion needs address coverage, not a write count: a halfword is admitted only if it is the next expected
    // one (bridge writes arrive in address order, ASSUMPTION U9; a repeated or skipped word leaves a hole -> done
    // timeout -> retry)
    reg  [3:0]  w_tag_q = 4'd0;
    reg  [31:0] w_exp = 32'd0;
    reg  [31:0] n_ooo_wr = 32'd0;           // halfwords written but not counted (repeat or out of order)
`ifdef JCD_NEG_NO_OWNERSHIP
    wire        w_cnt = 1'b1;
`else
    wire        w_cnt = (w_rel == w_exp);
`endif
    always @(posedge clk) begin
        wq_push <= 1'b0;
        if (tag != w_tag_q) begin w_tag_q <= tag; w_exp <= 32'd0; if (wr_en) n_foreign_wr <= n_foreign_wr + 1; end   // ignored: counted
        else if (wr_en) begin
            // in-order admission: only the next expected halfword reaches PSRAM; a repeat (possibly with different
            // data) or a skip is dropped and counted, so covered bytes can never be overwritten within a request
            if (w_tag_ok && w_rel < out_len && w_cnt) begin
                wq_push <= 1'b1;
                wq_in   <= {tag, 1'b1, w_die, w_off[22:1], wr_data};
                w_exp   <= w_exp + 2;
            end else if (w_tag_ok && w_rel < out_len) n_ooo_wr <= n_ooo_wr + 1; else if (w_tag_ok) n_overrun <= n_overrun + 1;
            else if (out_v && wr_addr[27:24] == tag) n_stale_wr <= n_stale_wr + 1;    // flushed chunk's late data
            else n_foreign_wr <= n_foreign_wr + 1;                                     // wrong tag: late write of an older command
        end
    end

    // ------------------------------------------------------------------ [P] arbiter (after the ownership state it checks)
    // the outstanding request is being retired without publishing (error result or coverage timeout) on this edge
    wire retire_bad = out_v && ((cp_valid && cp_err != 3'd0) || (out_ok && out_to == 25'(DONE_TIMEOUT)));
    wire [43:0] wq_h = wq[wq_rp];
    wire wq_h_own = out_v && !out_stale && !d_flush && !unmount && !rst && !retire_bad && wq_h[43:40] == tag;   // ownership re-checked at drain, incl. invalidation on this edge
    wire wq_take = !m_busy && !m_issue_hold && !rd_inflight && wq_n != 0 && (!e_rd_req || wq_n >= WQ - 1 || !wq_h_own);
    wire rd_take = !m_busy && !m_issue_hold && !rd_inflight && !e_rd_done && e_rd_req && !wq_take;

    always @(posedge clk) begin
        m_wr <= 1'b0; m_rd <= 1'b0; e_rd_done <= 1'b0; m_wr_done <= 1'b0; m_issue_hold <= 1'b0;
        if (wq_take && !wq_h_own) n_wq_drop <= n_wq_drop + 1;
        else if (wq_take) begin
            m_bank <= wq_h[38]; m_addr <= wq_h[37:16]; m_wdata <= wq_h[15:0]; m_wr <= 1'b1;
            m_issue_hold <= 1'b1; m_wr_done <= 1'b1; m_wr_tag <= wq_h[43:40]; m_wr_cnt <= wq_h[39];
        end else if (rd_take) begin
            m_bank <= e_rd_bank; m_addr <= e_rd_addr; m_rd <= 1'b1; m_issue_hold <= 1'b1; rd_inflight <= 1'b1;
        end
        if (rd_inflight && m_ravail) begin rd_inflight <= 1'b0; e_rd_done <= 1'b1; e_rd_q <= m_rdata; end
        // queue pointers
        if (wq_push) begin
            if (wq_n == (WQB+1)'(WQ) && !wq_take) begin wq_ovf <= 1'b1; n_wq_ovf <= n_wq_ovf + 1; end
            else begin wq[wq_wp] <= wq_in; wq_wp <= wq_wp + 1'b1; end
        end
        if (wq_take) wq_rp <= wq_rp + 1'b1;
        wq_n <= wq_n + ((wq_push && !(wq_n == (WQB+1)'(WQ) && !wq_take)) ? (WQB+1)'(1) : '0) - (wq_take ? (WQB+1)'(1) : '0);
        if (rst) begin wq_n <= '0; wq_rp <= '0; wq_wp <= '0; rd_inflight <= 1'b0; wq_ovf <= 1'b0; end
    end

    // ------------------------------------------------------------------ request issue and completion
    wire        ring_space = (hi - rdp) + C <= D - KEEP;           // next chunk does not overwrite the keep-behind
    wire [31:0] rem = h_pay_len - hi;
    always @(posedge clk) begin
        if (rq_valid && rq_ack) rq_valid <= 1'b0;
        // old writes (from an abandoned command or a previous disc) must drain before tags can be reused safely
        tick_cnt <= tick_cnt + 1'b1;
        for (int i = 0; i < 16; i++) begin
            // owned while delivery holds it (out_v) AND while the request is still crossing or the bridge still has it
            // (rq_valid/rq_busy): reset and unmount clear out_v but not the physical command; tag is not reset
`ifdef JCD_NEG_RESET_FORGETS
            if ((out_v && tag == 4'(i)) || (wr_en && wr_addr[27:24] == 4'(i))) tag_age[i] <= 8'd0;
`else
            if (((out_v || rq_valid || rq_busy) && tag == 4'(i)) || (wr_en && wr_addr[27:24] == 4'(i))) tag_age[i] <= 8'd0;
`endif
            else if (tick_cnt == '1 && tag_age[i] != 8'hFF) tag_age[i] <= tag_age[i] + 1'b1;
        end
        if (!out_v && !rq_valid && !rq_busy && !tag_free
            && (want_hdr_req || (mounted && !req_err && hi < h_pay_len && ring_space))) n_tag_wait <= n_tag_wait + 1;
        if (m_wr_done && m_wr_cnt && out_v && !out_stale && m_wr_tag == tag) out_cnt <= out_cnt + 2;   // bytes of THIS request now in PSRAM
        if (out_v && out_ok && out_to != 25'h1FFFFFF) out_to <= out_to + 1'b1;
        // issue
        if (!out_v && !rq_valid && !rq_busy && tag_free) begin
            if (want_hdr_req) begin
                want_hdr_req <= 1'b0;
                tag <= tag + 1'b1; out_v <= 1'b1; out_stale <= 1'b0; out_hdr <= 1'b1; out_ok <= 1'b0; out_cnt <= 0; out_to <= 0;
                out_p <= want_hdr_off; out_len <= want_hdr_len;
                rq_valid <= 1'b1; rq_id <= SLOT_ID; rq_offset <= want_hdr_off; rq_len <= want_hdr_len;
                rq_baddr <= {BRIDGE_WINDOW, tag + 4'd1, 1'b1, want_hdr_off[22:0]};
                n_req <= n_req + 1;
            end else if (mounted && !req_err && !d_flush && hi < h_pay_len && ring_space) begin
                tag <= tag + 1'b1; out_v <= 1'b1; out_stale <= 1'b0; out_hdr <= 1'b0; out_ok <= 1'b0; out_cnt <= 0; out_to <= 0;
                out_p <= hi; out_len <= (rem < C) ? rem : C;
                if (hi + C > lo + D) lo <= hi + C - D;                  // positions about to be overwritten leave the ring
                rq_valid <= 1'b1; rq_id <= SLOT_ID; rq_offset <= h_pay_off + hi; rq_len <= (rem < C) ? rem : C;
                rq_baddr <= {BRIDGE_WINDOW, tag + 4'd1, 1'b0, hi[22:0] & 23'(D - 1)};
                n_req <= n_req + 1;
            end
        end
        // completion
        if (out_v && cp_valid) begin
            if (cp_err != 0) begin
                n_err <= n_err + 1;
                if (out_stale) begin out_v <= 1'b0; out_retry <= 1'b0; n_stale_done <= n_stale_done + 1; end
                else if (!out_retry) begin out_v <= 1'b0; out_retry <= 1'b1; n_retry <= n_retry + 1;
                    if (out_hdr) begin want_hdr_req <= 1'b1; want_hdr_off <= out_p; want_hdr_len <= out_len; end end
                else begin out_v <= 1'b0; req_err <= 1'b1; out_retry <= 1'b0; end
            end else out_ok <= 1'b1;
        end
        if (out_v && out_stale && (out_ok || (cp_valid && cp_err == 0))) begin out_v <= 1'b0; out_retry <= 1'b0; n_stale_done <= n_stale_done + 1; end
        else if (out_v && out_ok && out_cnt == out_len) begin
            out_v <= 1'b0; out_retry <= 1'b0; n_ok <= n_ok + 1;
            if (!out_hdr) hi <= out_p + out_len;
        end else if (out_v && out_ok && out_to == 25'(DONE_TIMEOUT)) begin
            n_timeout <= n_timeout + 1; out_v <= 1'b0;
            if (!out_retry) begin out_retry <= 1'b1; n_retry <= n_retry + 1;
                if (out_hdr) begin want_hdr_req <= 1'b1; want_hdr_off <= out_p; want_hdr_len <= out_len; end end
            else begin req_err <= 1'b1; out_retry <= 1'b0; end
        end
        // [T] and [D] requests (set below via these regs)
        if (t_req) begin want_hdr_req <= 1'b1; want_hdr_off <= t_req_off; want_hdr_len <= t_req_len; end
        if (d_flush) begin
            lo <= d_flush_p; hi <= d_flush_p; n_flush <= n_flush + 1;
            if (out_v && !out_hdr) out_stale <= 1'b1;
            out_retry <= 1'b0;
            if (req_err) begin req_err <= 1'b0; n_err_restart <= n_err_restart + 1; end   // new position: new attempt
        end
        if (req_err) req_err_seen <= 1'b1;
        if (d_rdp_set) rdp <= d_rdp;
        if (mount) begin lo <= 0; hi <= 0; rdp <= 0; req_err <= 1'b0; req_err_seen <= 1'b0; end
        if (rst || unmount) begin
            out_v <= 1'b0; out_stale <= 1'b0; rq_valid <= 1'b0; req_err <= 1'b0; req_err_seen <= 1'b0; lo <= 0;
            hi <= 0; rdp <= 0; out_retry <= 1'b0;
            if (rst) begin                                              // after reset every tag waits its full reuse time
                for (int i = 0; i < 16; i++) tag_age[i] <= 8'd0;
                tick_cnt <= '0;
            end
            want_hdr_req <= 1'b0;
        end
    end

    // ------------------------------------------------------------------ [T] loader
    localparam int T_IDLE = 0, T_HREQ = 1, T_HWAIT = 2, T_HRD = 3, T_CREQ = 4, T_CWAIT = 5, T_CRD = 6, T_TOCRD = 7,
                   T_TOCW = 8, T_TAIL = 9, T_DONE = 10, T_FAIL = 11;
    reg  [3:0]  ts = T_IDLE;
    reg         t_req = 1'b0;
    reg  [31:0] t_req_off = 0, t_req_len = 0;
    reg  [31:0] t_crc = 32'hFFFFFFFF;
    reg  [31:0] t_w = 0;                   // assembling a 32-bit big-endian word
    reg  [15:0] t_i = 0, t_n = 0;          // halfword index / count
    reg  [7:0]  t_cnt = 0;
    reg         t_rd_pend = 1'b0;
    wire [7:0]  t_b0 = SWAP16 ? e_rd_q[15:8] : e_rd_q[7:0];    // byte 2w
    wire [7:0]  t_b1 = SWAP16 ? e_rd_q[7:0]  : e_rd_q[15:8];   // byte 2w+1
    wire [31:0] t_wnext = (t_i[0] == 1'b0) ? {t_b0, t_b1, 16'd0} : {t_w[31:16], t_b0, t_b1};

    // engine read port is shared by [T] (while loading) and [D] (when mounted)
    reg         d_rd_req = 1'b0, t_rd_req = 1'b0;
    reg         d_rd_bank = 1'b0;
    reg  [21:0] d_rd_addr = 0, t_rd_addr = 0;
    always @(*) begin
        e_rd_req  = mounted ? d_rd_req : t_rd_req;
        e_rd_bank = mounted ? d_rd_bank : 1'b1;
        e_rd_addr = mounted ? d_rd_addr : t_rd_addr;
    end

    always @(posedge clk) begin
        t_req <= 1'b0; toc_wr <= 1'b0; toc_done <= 1'b0;
        if (e_rd_done && !mounted) t_rd_req <= 1'b0;
        case (ts)
            T_IDLE: if (mount) begin ts <= T_HREQ; hdr_bad <= 1'b0; core_bad <= 1'b0; load_fail <= 0; toc_busy <= 1'b1; end
            T_HREQ: begin t_req <= 1'b1; t_req_off <= 0; t_req_len <= 512; ts <= T_HWAIT; t_cnt <= 0; end
            T_HWAIT: begin
                if (t_cnt != 8'hFF) t_cnt <= t_cnt + 1'b1;            // let the request leave first
                if (req_err) begin load_fail <= 7; ts <= T_FAIL; end
                else if (t_cnt > 4 && !out_v && !want_hdr_req && !t_req) begin
                    ts <= T_HRD; t_i <= 0; t_n <= 256; t_crc <= 32'hFFFFFFFF; t_rd_pend <= 1'b0;
                end
            end
            T_HRD, T_CRD: begin
                if (!t_rd_pend && t_i < t_n) begin
                    t_rd_req <= 1'b1; t_rd_pend <= 1'b1;
                    t_rd_addr <= (ts == T_HRD) ? {6'd0, t_i} : (h_toc_off[22:1] + {6'd0, t_i});
                end
                if (e_rd_done && t_rd_pend) begin
                    t_rd_pend <= 1'b0; t_i <= t_i + 1'b1; t_w <= t_wnext;
                    // header word 16 (bytes 64..67) is the header CRC: zero in the CRC input
                    if (ts == T_HRD && (t_i == 32 || t_i == 33)) t_crc <= crc8(crc8(t_crc, 8'd0), 8'd0);
                    else t_crc <= crc8(crc8(t_crc, t_b0), t_b1);
                    if (ts == T_HRD && t_i[0]) case (t_i[15:1])
                        0: h_magic <= t_wnext;      1: h_version <= t_wnext;   2: h_stride <= t_wnext;
                        6: h_toc_off <= t_wnext;    7: h_toc_n <= t_wnext;     8: h_ext_off <= t_wnext;
                        9: h_ext_n <= t_wnext;      10: h_core_crc <= t_wnext; 11: h_pay_off <= t_wnext;
                        12: h_pay_len <= t_wnext;   13: h_disc_bytes <= t_wnext;
                        default: ;
                    endcase
                end
                if (!t_rd_pend && t_i == t_n && t_n != 0) begin
                    if (ts == T_HRD) begin
                        // stored header CRC is header word 16; re-read it below by comparison in T_CREQ
                        ts <= T_CREQ;
                    end else begin
                        if ((t_crc ^ 32'hFFFFFFFF) != h_core_crc) begin core_bad <= 1'b1; load_fail <= 5; ts <= T_FAIL; end
                        else begin ts <= T_TOCRD; t_i <= 0; t_n <= 16'(h_toc_n << 1); end
                    end
                end
            end
            T_CREQ: begin
                if (h_magic != 32'h4A434449) begin load_fail <= 1; ts <= T_FAIL; end
                else if (h_version != 1) begin load_fail <= 2; ts <= T_FAIL; end
                else if (h_stride != 2352) begin load_fail <= 3; ts <= T_FAIL; end
                else if ((t_crc ^ 32'hFFFFFFFF) != hdr_crc_s) begin hdr_bad <= 1'b1; load_fail <= 4; ts <= T_FAIL; end
                else if (h_toc_off != 512 || h_ext_off != h_toc_off + (h_toc_n << 2) || h_toc_n == 0 || h_ext_n == 0
                         || h_toc_n > 32'h3FFF || h_ext_n > 32'h0FFF
                         || h_ext_off + (h_ext_n << 4) > 32'h1_0000 || h_pay_len == 0) begin load_fail <= 6; ts <= T_FAIL; end   // header+tables <= 64 KiB
                else begin
                    t_req <= 1'b1; t_req_off <= h_toc_off; t_req_len <= (h_toc_n << 2) + (h_ext_n << 4);
                    ts <= T_CWAIT; t_cnt <= 0;
                end
            end
            T_CWAIT: begin
                if (t_cnt != 8'hFF) t_cnt <= t_cnt + 1'b1;
                if (req_err) begin load_fail <= 7; ts <= T_FAIL; end
                else if (t_cnt > 4 && !out_v && !want_hdr_req && !t_req) begin
                    ts <= T_CRD; t_i <= 0; t_n <= 16'((h_toc_n << 1) + (h_ext_n << 3)); t_crc <= 32'hFFFFFFFF; t_rd_pend <= 1'b0;
                end
            end
            T_TOCRD: begin                                                 // read one TOC record (2 halfwords)
                if (!t_rd_pend && t_i < t_n && t_cnt == 0) begin
                    t_rd_req <= 1'b1; t_rd_pend <= 1'b1; t_rd_addr <= h_toc_off[22:1] + {6'd0, t_i};
                end
                if (e_rd_done && t_rd_pend) begin
                    t_rd_pend <= 1'b0; t_i <= t_i + 1'b1; t_w <= t_wnext;
                    if (t_i[0]) begin ts <= T_TOCW; end
                end
                if (t_cnt != 0) t_cnt <= t_cnt - 1'b1;
                if (!t_rd_pend && t_i == t_n && t_cnt == 0) begin ts <= T_TAIL; t_cnt <= 8; end
            end
            T_TOCW: begin
                toc_addr <= t_w[25:16]; toc_data <= t_w[15:0]; toc_wr <= 1'b1;
                t_cnt <= 8'(TOC_GAP + 1); ts <= T_TOCRD;
            end
            T_TAIL: begin
                if (t_cnt != 0) t_cnt <= t_cnt - 1'b1;
                else begin toc_done <= 1'b1; ts <= T_DONE; end
            end
            T_DONE: begin mounted <= 1'b1; toc_busy <= 1'b0; end
            T_FAIL: begin toc_busy <= 1'b0; end
            default: ts <= T_IDLE;
        endcase
        if (rst || unmount) begin ts <= T_IDLE; mounted <= 1'b0; toc_busy <= 1'b0; t_rd_req <= 1'b0; t_req <= 1'b0; end
    end
    // the stored header CRC (header word 16) is captured separately (the field is zero in the CRC input)
    reg [31:0] hdr_crc_s = 0;
    always @(posedge clk) if (ts == T_HRD && e_rd_done && t_rd_pend && t_i == 33) hdr_crc_s <= t_wnext;

    // ------------------------------------------------------------------ [D] engine
    localparam int D_IDLE = 0, D_LOOK = 1, D_WALK = 2, D_WRD = 3, D_MAP = 4, D_WAIT = 5, D_FETCH = 6;
    reg  [2:0]  ds = D_IDLE;
    reg  [29:0] L_addr = 30'h3FFFFFFF;      // line held in L_data
    reg  [63:0] L_data = 64'd0;
    reg         L_ok = 1'b0;
    reg  [29:0] A = 30'd0;                  // line being looked up
    reg  [31:0] P = 32'd0;
    reg         P_first = 1'b0;             // first line after a flush: low-mark gate applies
    // current extent
    reg  [31:0] x_start = 0, x_end = 0, x_base = 0, x_kind = 0;
    reg  [15:0] x_idx = 0;
    reg         x_v = 1'b0;
    reg  [2:0]  x_k = 0;                    // halfword within the record being read
    reg  [127:0] x_rec = 0;
    reg  [1:0]  f_k = 0;
    reg  [63:0] f_bytes = 0;                // B0..B7 in [63:56]..[7:0]
    reg         d_pend = 1'b0;
    reg  [29:0] rq_line = 30'h3FFFFFFF;    // last line Butch requested
    reg         rq_has = 1'b0, rq_served = 1'b0, rq_gated = 1'b0;
    reg         mounted_q = 1'b0;

    wire [29:0] want = {audbus_out[29:3], 3'b000};
    wire [31:0] wantx = {2'b00, want};
    wire        line_now = L_ok && L_addr == want;
    assign      cd_valid = mounted && line_now;
    assign      aud_in   = {L_data[31:0], L_data[63:32]};          // {B4..B7, B0..B3}
    assign      cd_ex    = mounted;

    reg  [29:0] old_addr = 30'h112233;
    reg         old_ce = 1'b1, waitl_latch = 1'b1;
    wire        rd_trig = aud_ce && ((audbus_out != old_addr) || !old_ce);
    assign      audwaitl = waitl_latch;
    assign      aud_busy = aud_ce || toc_busy;
    always @(posedge clk) begin
        old_addr <= audbus_out; old_ce <= aud_ce;
        if (!mounted)                       waitl_latch <= 1'b1;
        else if (rd_trig)                   waitl_latch <= cd_valid;
        else if (!waitl_latch && cd_valid)  waitl_latch <= 1'b1;
        if (rst) begin old_addr <= 30'h112233; old_ce <= 1'b1; waitl_latch <= 1'b1; end
    end

    wire [31:0] occ = hi - rdp;
    wire        in_ring = (P >= lo) && (P + 8 <= hi);
    wire        nextchunk = (P >= lo) && (P < hi + C) && !req_err;   // served by the current or the next request at hi
    wire        gate_ok = !P_first || (hi >= P + LOW_MARK) || (hi == h_pay_len);
    wire [21:0] ring_w  = 22'((P & (D - 1)) >> 1);
    wire [7:0]  f_b0 = SWAP16 ? e_rd_q[15:8] : e_rd_q[7:0];
    wire [7:0]  f_b1 = SWAP16 ? e_rd_q[7:0]  : e_rd_q[15:8];

    always @(posedge clk) begin
        d_flush <= 1'b0; d_rdp_set <= 1'b0;
        if (e_rd_done && mounted) d_rd_req <= 1'b0;
        mounted_q <= mounted;
        if (mounted && !mounted_q) P_first <= 1'b1;            // the first line after insertion is gated like a seek
        // Butch-side accounting
        // Butch consumes a line at its next line point, which is when it presents the next address (F3). A request
        // that never saw cd_valid before Butch moved to another line was answered with zeros by Butch (F4):
        // n_uf_trig (streaming) or n_seek_trig (first line after a flush, still gated).
        if (mounted && rd_trig && want != rq_line) begin
            if (rq_has && !rq_served) begin if (rq_gated) n_seek_trig <= n_seek_trig + 1; else n_uf_trig <= n_uf_trig + 1; end
            rq_line <= want; rq_has <= 1'b1; rq_served <= cd_valid; rq_gated <= 1'b0;
        end else if (cd_valid) rq_served <= 1'b1;
        if (P_first && A == rq_line) rq_gated <= 1'b1;
        if (mounted && ds == D_WAIT && !P_first && !in_ring) begin
            uf_cyc <= uf_cyc + 1; uf_cur <= uf_cur + 1; if (uf_cur + 1 > uf_max) uf_max <= uf_cur + 1;
        end else uf_cur <= 0;
        if (mounted && occ < occ_min && !P_first && x_kind == 1) occ_min <= occ;
        case (ds)
            D_IDLE: if (mounted && !(L_ok && L_addr == want)) begin
                A <= want; L_ok <= 1'b0; ds <= D_LOOK;
            end
            D_LOOK: begin
                if (want != A) ds <= D_IDLE;                                         // Butch moved on: restart
                else if ({2'b00, A} >= h_disc_bytes) begin L_addr <= A; L_data <= 0; L_ok <= 1'b1; n_zero <= n_zero + 1; ds <= D_IDLE; end
                else if (x_v && {2'b00, A} >= x_start && {2'b00, A} < x_end) ds <= D_MAP;
                else begin
                    // walk: first use (or a backward move) restarts at 0, else continue forward
                    if (!x_v || {2'b00, A} < x_start) x_idx <= 0; else x_idx <= x_idx + 1'b1;
                    x_k <= 0; ds <= D_WRD; n_walk <= n_walk + 1; x_v <= 1'b0;
                end
            end
            D_WRD: begin                                                             // read 8 halfwords of extent x_idx
                if (!d_pend) begin d_rd_req <= 1'b1; d_pend <= 1'b1; d_rd_bank <= 1'b1;
                    d_rd_addr <= h_ext_off[22:1] + {x_idx, 3'b000} + {19'd0, x_k}; end
                if (e_rd_done && d_pend) begin
                    d_pend <= 1'b0; x_k <= x_k + 1'b1;
                    x_rec <= {x_rec[111:0], f_b0, f_b1};
                    if (x_k == 7) ds <= D_WALK;
                end
            end
            D_WALK: begin
                x_start <= x_rec[127:96]; x_end <= x_rec[95:64]; x_base <= x_rec[63:32]; x_kind <= x_rec[31:0];
                if ({2'b00, A} >= x_rec[127:96] && {2'b00, A} < x_rec[95:64]) begin x_v <= 1'b1; ds <= D_LOOK; end
                else if ({16'd0, x_idx} + 1 >= h_ext_n) begin                        // not in the table: zeros
                    L_addr <= A; L_data <= 0; L_ok <= 1'b1; n_zero <= n_zero + 1; ds <= D_IDLE;
                end else begin x_idx <= x_idx + 1'b1; x_k <= 0; ds <= D_WRD; end
            end
            D_MAP: begin
                if (x_kind != 1) begin L_addr <= A; L_data <= 0; L_ok <= 1'b1; n_zero <= n_zero + 1; ds <= D_IDLE; end
                else begin
                    P <= x_base + ({2'b00, A} - x_start);
                    ds <= D_WAIT;
                end
            end
            D_WAIT: begin
                if (want != A) begin ds <= D_IDLE; end                               // seek away while waiting
                else if (in_ring && gate_ok) begin
                    if (P_first) P_first <= 1'b0;
                    f_k <= 0; ds <= D_FETCH; d_rdp <= P; d_rdp_set <= 1'b1; n_hits <= n_hits + 1;
                end else if ((req_err || (!in_ring && !nextchunk)) && !d_flush) begin  // seek, miss, or restart after a double failure: flush
                    d_flush <= 1'b1; d_flush_p <= P & ~(C - 1); P_first <= 1'b1; d_rdp <= P & ~(C - 1); d_rdp_set <= 1'b1;
                end else if (!in_ring && P > rdp && !d_rdp_set) begin                // waiting ahead of hi: refill may use the space
                    d_rdp <= P & ~32'd7; d_rdp_set <= 1'b1;
                end
            end
            D_FETCH: begin
                if (!d_pend) begin d_rd_req <= 1'b1; d_pend <= 1'b1; d_rd_bank <= 1'b0; d_rd_addr <= ring_w + {20'd0, f_k}; end
                if (e_rd_done && d_pend) begin
                    d_pend <= 1'b0; f_k <= f_k + 1'b1;
                    f_bytes <= {f_bytes[47:0], f_b0, f_b1};
                    if (f_k == 3) begin
                        // the line may have left the ring during the four reads (a refill launched meanwhile): re-check
                        if (in_ring) begin L_addr <= A; L_data <= {f_bytes[47:0], f_b0, f_b1}; L_ok <= 1'b1; ds <= D_IDLE; end
                        else begin ds <= D_WAIT; n_refetch <= n_refetch + 1; end
                    end
                end
            end
            default: ds <= D_IDLE;
        endcase
        if (P_first && ds == D_WAIT && !in_ring) gate <= 1'b1; else if (!P_first) gate <= 1'b0;
        if (mounted && ds == D_WAIT && !P_first && !in_ring && (uf_cur == 0)) n_uf_ev <= n_uf_ev + 1;
        if (rst || unmount || !mounted) begin
            ds <= D_IDLE; L_ok <= 1'b0; x_v <= 1'b0; d_rd_req <= 1'b0; d_pend <= 1'b0; P_first <= 1'b0; gate <= 1'b0;
        end
    end

    // ------------------------------------------------------------------ STAT: word i = stat[32i +: 32]
    //   0 mounted, 1 n_req, 2 n_ok, 3 n_err, 4 n_retry, 5 n_timeout, 6 n_stale_wr, 7 n_foreign_wr, 8 n_overrun, 9 n_stale_done, 10 n_flush, 11 n_hits, 12 n_zero, 13 n_walk, 14 n_seek_trig, 15 n_uf_trig, 16 n_uf_ev, 17 uf_cyc, 18 uf_max, 19 occ_min, 20 n_wq_ovf, 21 {27'd0, req_err_seen, hdr_bad, core_bad, req_err, wq_ovf}, 22 load_fail, 23 ts, 24 hi, 25 lo, 26 rdp, 27 n_err_restart,
    //   28 n_ooo_wr, 29 n_wq_drop, 30 n_tag_wait, 31 n_refetch
    assign stat = {n_refetch, n_tag_wait, n_wq_drop, n_ooo_wr, n_err_restart,
        rdp, lo, hi, 32'(ts), 32'(load_fail), {27'd0, req_err_seen, hdr_bad, core_bad, req_err, wq_ovf}, n_wq_ovf, occ_min, uf_max, uf_cyc, n_uf_ev, n_uf_trig, n_seek_trig, n_walk, n_zero, n_hits, n_flush, n_stale_done, n_overrun, n_foreign_wr, n_stale_wr, n_timeout, n_retry, n_err, n_ok, n_req, 32'(mounted)
    };
endmodule

`default_nettype wire
