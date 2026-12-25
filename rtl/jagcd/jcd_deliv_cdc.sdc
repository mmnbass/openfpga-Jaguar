# JAGCD-DELIV (Jaguar CD bitstream): bundled-data crossings of jcd_req74.
# Source this from target/pocket/core_constraints.sdc when jcd_deliv / jcd_req74 are instantiated in a core top.
# Not used by any build yet. Audit 39 (CDC settling, should-fix) requires it before any physical implementation.
#
# Why a net-delay bound and not set_max_delay: core_constraints.sdc puts clk_74a and the PLL clocks in asynchronous
# clock groups, which cut these paths like a false path and take precedence over set_max_delay. set_net_delay bounds
# the interconnect between the two registers and is checked by the fitter and report_net_delay independently of clock
# relationships (HYPOTHESIS until the first fit's report_net_delay lists these paths with the bound: check it there).
# The paths are direct register-to-register (no logic between), so the net delay is the data path.
#
# Required bounds (DERIVED from jcd_req74.sv):
#  * request (clk_sys -> clk_74a): rq_id/rq_offset/rq_baddr/rq_len are set with rq_valid at least one clk_sys edge
#    before the request toggle s_tog flips and stay stable until completion (rq_busy). The issuer samples them on the
#    clk_74a edge after the toggle has passed two synchroniser flops (a_rt), i.e. no earlier than about two clk_74a
#    periods (2 x 13.468 ns) after s_tog flipped, minus synchroniser resolution. Bound used: 13.0 ns (one clk_74a
#    period), leaving more than one period of margin for skew against s_tog and metastability resolution.
#  * completion (clk_74a -> clk_sys): a_err is written one clk_74a edge before the completion toggle a_ctog flips and
#    is sampled into cp_err when the toggle leaves the third synchroniser flop (s_ct), at least two clk_sys periods
#    later. Bound used: 9.0 ns (about one clk_sys period at 106.36 MHz).
# The hierarchy patterns assume one instance each; check that every collection is non-empty in the fit report
# (an empty collection silently constrains nothing).

set_net_delay -max 13.0 \
    -from [get_registers {*jcd_deliv:*|rq_id[*] *jcd_deliv:*|rq_offset[*] *jcd_deliv:*|rq_baddr[*] *jcd_deliv:*|rq_len[*]}] \
    -to   [get_registers {*jcd_req74:*|target_dataslot_id[*] *jcd_req74:*|target_dataslot_slotoffset[*] *jcd_req74:*|target_dataslot_bridgeaddr[*] *jcd_req74:*|target_dataslot_length[*]}]

set_net_delay -max 9.0 \
    -from [get_registers {*jcd_req74:*|a_err[*]}] \
    -to   [get_registers {*jcd_req74:*|cp_err[*]}]

# Synchroniser first stages: keep them short so the resolution time is not eaten by routing.
set_net_delay -max 5.0 -from [get_registers {*jcd_req74:*|s_tog}]  -to [get_registers {*jcd_req74:*|a_rt[0]}]
set_net_delay -max 5.0 -from [get_registers {*jcd_req74:*|a_ctog}] -to [get_registers {*jcd_req74:*|s_ct[0]}]
# Review 40 (E): the first-to-second-stage routes set the routing part of the metastability resolution budget
# (a_rt is a two-flop synchroniser into a_rt[1]; s_ct uses s_ct[1] and s_ct[2]). 3.0 ns is a budget choice
# (ASSUMPTION), not derived; check the fitter's synchroniser identification and MTBF report as well.
set_net_delay -max 3.0 -from [get_registers {*jcd_req74:*|a_rt[0]}] -to [get_registers {*jcd_req74:*|a_rt[1]}]
set_net_delay -max 3.0 -from [get_registers {*jcd_req74:*|s_ct[0]}] -to [get_registers {*jcd_req74:*|s_ct[1]}]
# After the first fit: report_net_delay must list every surviving bit pair of every line above with its bound (a
# non-empty combined collection can hide one missing bus; constant rq_id bits may legitimately disappear), and the
# paths must still be direct register-to-register (a fitted enable mux would change what the bound means).
