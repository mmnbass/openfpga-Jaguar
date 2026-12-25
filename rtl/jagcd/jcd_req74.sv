// JAGCD-DELIV-RTL: 0x0180 issuer in the clk_74a domain plus its clock crossing.
// clk_sys side: jcd_deliv holds rq_valid with stable parameters until rq_ack (a request toggle crosses with a 2-flop
// synchroniser; the parameters are sampled in clk_74a only after the toggle is seen, while they are held stable).
// clk_74a side: one command at a time through core_bridge_cmd's target interface: target_dataslot_read is raised
// (edge-triggered there), the issuer waits for target_dataslot_done to fall (command started: DATASLOTOP clears it)
// and rise again (finished), then returns target_dataslot_err with a completion toggle to clk_sys.
// Watchdog: after CMD_TIMEOUT clk_74a cycles without completion the command is marked failed (err = 7, counted at
// once in n_cmd_timeout for the overlay). The bridge cannot cancel a command (B section 1.4), so the issuer then
// DRAINS: it waits until the bridge has really finished the abandoned command (done seen low, then high) and only
// then returns the completion (err 7) to clk_sys. The request therefore stays outstanding, and its tag stays owned,
// until the bridge is done with it. A command that never finishes leaves the issuer (and delivery) waiting; that is
// visible through n_cmd_timeout. A request toggle arriving meanwhile is kept (compared with a_seen).
// Ownership across the crossing: rq_busy (= s_busy) is high from acceptance until the completion toggle returns;
// jcd_deliv issues nothing while it is high, so the parameters are stable from the request toggle until the issuer
// has sampled them, and every completion belongs to the one accepted request.
// Integration constraint (not in this file): rq_id/rq_offset/rq_baddr/rq_len (clk_sys -> clk_74a) and a_err
// (clk_74a -> clk_sys) are bundled with the toggles; they need a max-delay constraint below the synchroniser
// latency (two destination clocks), e.g. set_max_delay -datapath_only.
`default_nettype none

module jcd_req74 #(
    parameter int CMD_TIMEOUT = 32'd148500000      // 2 s at 74.25 MHz. MUST exceed the worst-case 0x0180 duration for one
                                                    // chunk (HUL Q1 lat_max), or every attempt is watchdogged and delivery livelocks
) (
    input  wire        clk_sys,
    input  wire        clk_74a,
    // clk_sys side
    input  wire        rq_valid,
    output reg         rq_ack = 1'b0,
    input  wire [15:0] rq_id,
    input  wire [31:0] rq_offset,
    input  wire [31:0] rq_baddr,
    input  wire [31:0] rq_len,
    output wire        rq_busy,
    output reg         cp_valid = 1'b0,
    output reg  [2:0]  cp_err = 3'd0,
    // clk_74a side (to core_bridge_cmd)
    output reg         target_dataslot_read = 1'b0,
    output reg  [15:0] target_dataslot_id = 16'd0,
    output reg  [31:0] target_dataslot_slotoffset = 32'd0,
    output reg  [31:0] target_dataslot_bridgeaddr = 32'd0,
    output reg  [31:0] target_dataslot_length = 32'd0,
    input  wire        target_dataslot_ack,
    input  wire        target_dataslot_done,
    input  wire [2:0]  target_dataslot_err,
    output reg  [31:0] n_cmd_timeout = 32'd0,       // clk_74a domain, for the overlay
    output reg  [31:0] lat_max = 32'd0               // clk_74a cycles, longest command
);
    // ---- clk_sys: request toggle out, completion toggle in
    reg        s_tog = 1'b0, s_busy = 1'b0;
    reg [2:0]  s_ct = 3'd0;                          // completion toggle synchroniser
    reg [2:0]  s_err_q = 3'd0;
    reg        a_ctog = 1'b0;
    reg [2:0]  a_err = 3'd0;
    assign rq_busy = s_busy;
    always @(posedge clk_sys) begin
        rq_ack <= 1'b0; cp_valid <= 1'b0;
        s_ct <= {s_ct[1:0], a_ctog};
        if (rq_valid && !s_busy && !rq_ack) begin s_tog <= ~s_tog; s_busy <= 1'b1; rq_ack <= 1'b1; end
        if (s_ct[2] != s_ct[1]) begin cp_valid <= 1'b1; cp_err <= a_err; s_busy <= 1'b0; end   // a_err stable since before the toggle
    end

    // ---- clk_74a: issue
    reg [1:0]  a_rt = 2'd0;
    reg        a_seen = 1'b0;                        // last request toggle value taken
    reg [2:0]  st = 3'd0;
    reg [31:0] a_cnt = 32'd0;
    reg        a_started = 1'b0;                     // the bridge cleared done for the current command
    always @(posedge clk_74a) begin
        a_rt <= {a_rt[0], s_tog};
        case (st)
            3'd0: if (a_rt[1] != a_seen) begin
                a_seen <= a_rt[1];
                target_dataslot_id <= rq_id; target_dataslot_slotoffset <= rq_offset;
                target_dataslot_bridgeaddr <= rq_baddr; target_dataslot_length <= rq_len;
                st <= 3'd1;
            end
            3'd1: begin target_dataslot_read <= 1'b1; a_cnt <= 0; a_started <= 1'b0; st <= 3'd2; end
            3'd2: begin                                   // wait for the command to start (done cleared)
                a_cnt <= a_cnt + 1;
                if (!target_dataslot_done) begin target_dataslot_read <= 1'b0; a_started <= 1'b1; st <= 3'd3; end
                else if (a_cnt == CMD_TIMEOUT) begin target_dataslot_read <= 1'b0; a_err <= 3'd7; st <= 3'd6; n_cmd_timeout <= n_cmd_timeout + 1; end
            end
            3'd3: begin                                   // wait for the result
                a_cnt <= a_cnt + 1;
                if (target_dataslot_done) begin a_err <= target_dataslot_err; st <= 3'd4; if (a_cnt > lat_max) lat_max <= a_cnt; end
                else if (a_cnt == CMD_TIMEOUT) begin a_err <= 3'd7; st <= 3'd6; n_cmd_timeout <= n_cmd_timeout + 1; end
            end
            3'd4: begin a_ctog <= ~a_ctog; st <= 3'd0; end
            3'd6: begin                                       // drain: the abandoned command still owns the bridge
                if (!a_started) begin if (!target_dataslot_done) a_started <= 1'b1; end   // queued: wait for it to start
                else if (target_dataslot_done) st <= 3'd4;                              // ... and to finish; then report err 7
            end
            default: st <= 3'd0;
        endcase
    end
endmodule

`default_nettype wire
