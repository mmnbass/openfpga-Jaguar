# PERSIST-INT (review 2026-12-24, finding F1): bundled-data crossings of mt_bridge (Memory Track unload and freeze).
# Same method as research/jagcd/c1d/jcd_deliv_cdc.sdc: clk_74a and the PLL clocks are asynchronous clock groups, so
# set_max_delay would be cut; set_net_delay bounds the interconnect of these direct register-to-register paths and
# is checked by the fitter and report_net_delay (verify every collection is non-empty in the fit report).
#
# Required bounds (DERIVED from mt_bridge.sv):
#  * unload request (clk_74a -> clk_sys): rk is written on the same clk_74a edge that flips rq_t. clk_sys samples
#    rk (into rk_s and h_raddr) when the toggle leaves the second synchroniser flop (rq_s[2] != rq_s[1]), i.e. at
#    least two clk_sys periods (2 x 9.40 ns) after rq_t flipped, minus resolution. Bound: 9.0 ns (one clk_sys period).
#  * unload answer (clk_sys -> clk_74a): hold[15:0] is written on the clk_sys edge that flips ak_t (hold[31:16] one
#    SRAM read earlier); clk_74a copies hold into bridge_rd_data when the toggle leaves ak_s[1], at least two clk_74a
#    periods (2 x 13.47 ns) later. Bound: 13.0 ns (one clk_74a period).
#  * synchroniser first stages (rq_t, ak_t, fz_74, frozen): 5.0 ns; first-to-second stage 3.0 ns (budget choice,
#    as in jcd_deliv_cdc.sdc).
set_net_delay -max 9.0  -from [get_registers {*mt_bridge:*|rk[*]}] \
                        -to   [get_registers {*mt_bridge:*|rk_s[*] *mt_bridge:*|h_raddr[*]}]
set_net_delay -max 13.0 -from [get_registers {*mt_bridge:*|hold[*]}] \
                        -to   [get_registers {*mt_bridge:*|bridge_rd_data[*]}]
set_net_delay -max 5.0 -from [get_registers {*mt_bridge:*|rq_t}]  -to [get_registers {*mt_bridge:*|rq_s[0]}]
set_net_delay -max 5.0 -from [get_registers {*mt_bridge:*|ak_t}]  -to [get_registers {*mt_bridge:*|ak_s[0]}]
set_net_delay -max 5.0 -from [get_registers {*mt_bridge:*|fz_74}] -to [get_registers {*mt_bridge:*|fz_s[0]}]
set_net_delay -max 5.0 -from [get_registers {*mt_sram_e:*|frozen}] -to [get_registers {*mt_bridge:*|fd_74[0]}]
set_net_delay -max 3.0 -from [get_registers {*mt_bridge:*|rq_s[0]}] -to [get_registers {*mt_bridge:*|rq_s[1]}]
set_net_delay -max 3.0 -from [get_registers {*mt_bridge:*|ak_s[0]}] -to [get_registers {*mt_bridge:*|ak_s[1]}]
set_net_delay -max 3.0 -from [get_registers {*mt_bridge:*|fz_s[0]}] -to [get_registers {*mt_bridge:*|fz_s[1]}]
set_net_delay -max 3.0 -from [get_registers {*mt_bridge:*|fd_74[0]}] -to [get_registers {*mt_bridge:*|fd_74[1]}]
# Not covered here (inherited, template components): the loader dcfifo inside data_loader and synch_3 instances
# (mt_init_done, mt_present, as sdram_ready). Their collections are reported by tools/c1d-fitcheck.tcl.
