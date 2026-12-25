// Chip32 loader for the unified Jaguar core: one core, two bitstreams, chosen from the browsed file's extension.
//   .jcd  -> core 1 = Jaguar CD bitstream. The cartridge window gets EITHER the user's Memory Track ROM (slot 7, if
//            the file exists) OR the generated no-cartridge image (slot 8, tools/jagcd/make_nocart.py), never both.
//            * ROM present: the CD BIOS finds a Memory Track in the cartridge port, as on a console.
//            * ROM absent: the no-cartridge image hides stale cartridge memory from an earlier cartridge session.
//              The CD bitstream marks a Memory Track present on any cartridge-window write, so its Memory Track
//              overlay is loaded but never armed (arming needs a flash write in $800000-$87FFFF, which only the
//              Memory Track driver performs, and that driver only comes from the ROM). Its flash size is still
//              published, so MemoryTrack.flash is ALWAYS loaded first (missing file = erased flash) and the exit
//              write is a byte-for-byte round trip.
//            CD EEPROM (slot 5) and Memory Track (slot 6) are always loaded in CD mode; the cartridge Save slot (10)
//            never is, and the CD bitstream publishes no size for it, so CD sessions cannot write a .sav.
//   other -> core 0 = cartridge bitstream: cartridge, Jaguar BIOS, save. Slots 5 and 6 are neither loaded nor
//            published by the cartridge bitstream, so the Pocket writes no CD file.
// data.json positions are fixed by the CD bitstream: CD EEPROM = position 3 (data table entry 7), Memory Track =
// position 4 (entry 9, id 6); the disc is the browsed slot id 4 (read with target command 0x0180); cartridge Save =
// position 2 (entry 5). In-core Load Game: cartridge -> cartridge and CD -> cartridge reload normally (r13 = mode
// of the running session, kept across reloads, zero at launch); cartridge -> CD and CD -> CD are refused (Quit). Assemble with Analogue's bass and chip32.vm.arch (open-fpga), or any
// assembler for that table; the packaged loader.bin is this file assembled.

// Messages: one short line. The Pocket shows "Chip32: " + the first line only, and clips past about 21-28 characters.
architecture chip32.vm
output "loader.bin", create

constant rambuf = 0x1b00            // scratch: last 1 KiB of the 8 KiB Chip32 memory

constant game_slot = 4              // data.json position 0 (browsed file); the CD bitstream's disc slot
constant bios_slot = 2              // jagboot.rom
constant save_slot = 10             // cartridge .sav (position 2; cartridge mode only)
constant cdee_slot = 5              // JaguarCD.eeprom (position 3; CD mode only)
constant mt_slot = 6                // MemoryTrack.flash (position 4; CD mode only)
constant cdbios_slot = 3            // jagcd_bios.j64 (CD mode only)
constant nocart_slot = 8            // jagcd_nocart.bin (CD mode, no Memory Track ROM)
constant mtrom_slot = 7             // memory track.j64 (user-supplied, optional)

constant core_cart = 0
constant core_cd = 1

// R13 = mode loaded by an earlier run in this launch (Chip32 zeroes R1-R15 when the core is launched and keeps them
// across in-core reloads): 0 = none (fresh launch), 1 = cartridge, 2 = CD. Set only after a successful load.
constant mode_cart = 1
constant mode_cd = 2
constant save_addr = 0x30000000     // cartridge EEPROM window (cartridge bitstream, Save slot address)
constant save_erase = 0xFF000200    // XFILL: 0x200 32-bit words (the 2,048-byte window) of 0xFF = erased EEPROM

constant host_init = 0x4002

// Error vector (0x0)
jp error_handler

// Init vector (0x2): only the game slot selects (cold boot passes position 0's id = 4)
cmp r0,#game_slot
jp z,select
exit 0

select:
ld r1,#game_slot
ld r2,#rambuf
getext r1,r2
ld r1,#ext_jcd_uc
test r1,r2
jp z,cd_mode
ld r1,#ext_jcd_lc
test r1,r2
jp z,cd_mode

cart_mode:
ld r0,#core_cart
core r0
ld r1,#save_addr                    // erase the EEPROM window: a game without a .sav must not inherit the
ld r2,#save_erase                   // previous game's EEPROM on an in-core reload (no FPGA reset then)
xfill r1,r2
ld r1,#game_slot
ld r14,#msg_cart
loadf r1
jp nz,print_error_and_exit
ld r1,#bios_slot
ld r14,#msg_bios
loadf r1
jp nz,print_error_and_exit
ld r1,#save_slot
loadf r1                            // a missing save is not an error
ld r13,#mode_cart
jp start

cd_mode:
cmp r13,#mode_cart                  // in-core reload from a cartridge: refused (see cd_from_cart)
jp z,cd_from_cart
ld r14,#msg_quit_disc
cmp r13,#mode_cd                    // in-core reload from a CD: refused. The CD bitstream's disc-read issuer and
jp z,print_error_and_exit           // bridge command FSM have no reset; a read abandoned by the reload blocks the next disc.
ld r1,#cdbios_slot
ld r14,#msg_cdbios
queryslot r1
jp nz,print_error_and_exit
ld r1,#nocart_slot
ld r14,#msg_nocart
queryslot r1
jp nz,print_error_and_exit
ld r0,#core_cd
core r0
ld r1,#mtrom_slot                   // cartridge window first, before anything else is loaded
queryslot r1
jp z,cd_mtrom
ld r1,#nocart_slot
ld r14,#msg_nocart
loadf r1
jp nz,print_error_and_exit
jp cd_rest
cd_mtrom:
ld r1,#mtrom_slot
ld r14,#msg_mtrom
loadf r1
jp nz,print_error_and_exit
cd_rest:
ld r1,#mt_slot
loadf r1                            // missing file: the core's erased flash is kept
ld r1,#cdee_slot
loadf r1                            // missing file: the CD BIOS initialises the EEPROM
ld r1,#bios_slot
ld r14,#msg_bios
loadf r1
jp nz,print_error_and_exit
ld r1,#cdbios_slot
ld r14,#msg_cdbios
loadf r1
jp nz,print_error_and_exit
ld r13,#mode_cd

start:
ld r0,#host_init
host r0,r0
exit 0

cd_from_cart:                       // Pocket OS 2.7 does not answer the CD bitstream's ready-to-run command (0x0140)
ld r0,#core_cd                      // after a soft-reboot bitstream change, so its disc reads never start. Swap to
core r0                             // the CD bitstream anyway: it publishes no cartridge save size, so the Pocket
                                    // cannot write the cartridge EEPROM under the disc's name at Quit.
ld r1,#cdee_slot                    // The CD bitstream always publishes the CD EEPROM size (128): load the file so
loadf r1                            // the write-back at Quit returns it unchanged (else it would be blanked).
ld r14,#msg_quit_cd                 // (missing file: the write-back creates an erased one, as a first CD launch does)
jp print_error_and_exit

error_handler:
ld r14,#msg_error

print_error_and_exit:
printf r14
exit 1

ext_jcd_uc:
db "JCD",0
ext_jcd_lc:
db "jcd",0
msg_error:
db "Loader error",0
msg_cart:
db "Cannot load game",0
msg_bios:
db "No jagboot.rom",0
msg_cdbios:
db "No jagcd_bios.j64",0
msg_nocart:
db "No jagcd_nocart.bin",0
msg_mtrom:
db "Bad Memory Track ROM",0
msg_quit_cd:
db "Quit to switch",0
msg_quit_cart:
db "Quit to switch",0
msg_quit_disc:
db "Quit to switch",0
