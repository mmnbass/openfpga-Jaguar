# rtl/jagcd: Jaguar CD bitstream sources

These are the sources of the Jaguar CD bitstream (`cd.rbf_r`) in release v0.3.0, kept exactly as built apart from
comment wording. Build revision: `projects/jaguar_cd.qsf` (file lists `target/pocket/cd_core.qip` and `jagcd.qip`
here). The rest of the console (Tom, Jerry, the 68000, the SDRAM controller) is shared with the cartridge bitstream.

| File | What it is |
|---|---|
| `c1d_core_top.sv` | Pocket core top for CD: bridge, data slots, disc delivery chain, Memory Track and CD EEPROM windows |
| `c1d_jaguar_top.sv` | Console top for CD: the cartridge top with Butch (the CD controller) compiled in |
| `jaguar_mt.v` | Upstream `rtl/upstream/jaguar.v` plus two outputs for the Memory Track write hook |
| `butch_seek.v` | Butch, the Jaguar CD controller, as used here (CUE-addressed disc, seek timing) |
| `jcd_deliv.sv`, `jcd_req74.sv`, `jcd_deliv_cdc.sdc` | Streams disc sectors from the `.jcd` on the SD card (APF target command 0x0180) into PSRAM for Butch |
| `cd_data_loader.sv`, `cd_data_unloader.sv` | CD copies of the APF loader/unloader (MLAB FIFOs, 17-bit Memory Track addressing) |
| `jcd_cdee_store.sv`, `jcd_cdee_bridge.sv` | The CD unit's 128-byte EEPROM and its save-file window |
| `mt_flash_d.sv`, `mt_sram_e.sv`, `mt_cart_if.sv`, `mt_bridge.sv`, `mt_bridge_cdc.sdc` | Memory Track: flash command model, 128 KB store in the Pocket's SRAM, cartridge-port interface, save-file window |

Comments still carry the development project's labels (C1D, JAGCD-..., PERSIST-INT, RRES, CDEE); they refer to the
development history, not to anything needed to build.
