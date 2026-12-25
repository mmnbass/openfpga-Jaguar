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
// position 2 (entry 5). Cold boot only. Assemble with Analogue's bass and chip32.vm.arch (open-fpga), or any
// assembler for that table; the packaged loader.bin is this file assembled.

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
jp start

cd_mode:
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

start:
ld r0,#host_init
host r0,r0
exit 0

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
db "Could not load the game",0
msg_bios:
db "Missing jagboot.rom",0
msg_cdbios:
db "CD: missing jagcd_bios.j64",0
msg_nocart:
db "CD: missing jagcd_nocart.bin",0
msg_mtrom:
db "CD: Memory Track ROM must be 131,072 bytes",0
