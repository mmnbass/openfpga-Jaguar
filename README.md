# Atari Jaguar for Analogue Pocket

[![Support on Ko-fi](https://img.shields.io/badge/Ko--fi-support%20this%20project-FF5E5B?logo=ko-fi&logoColor=white)](https://ko-fi.com/mmnbass)

An openFPGA core that runs **Atari Jaguar cartridge games and Jaguar CD games**
on the Analogue Pocket, ported from [Jaguar_MiSTer](https://github.com/MiSTer-devel/Jaguar_MiSTer).

**New in v0.3.0: Jaguar CD.** Choose a `.jcd` disc image and the core switches
to the Jaguar CD hardware by itself; choose a `.j64` and it is the cartridge
console you already know. Memory Track saves are supported with your own
Memory Track ROM. See the **[Jaguar CD setup guide](docs/jaguar-cd.md)** for the files
you need and how to make a `.jcd`.

The Jaguar's custom chips, Tom and Jerry, are recreated in FPGA logic from
Atari's original chip netlists, rather than emulated in software.

## What works

* Cartridge games: tested titles boot and run (see Known limitations for
  audio).
* **Jaguar CD games** (v0.3.0): retail discs pass the real CD BIOS's own disc
  authentication and play, streamed from the SD card, with CD audio and
  full-motion video. Memory Track saves, shared by all CD games, and the CD
  unit's EEPROM persist between sessions. One core: the cartridge or CD
  hardware is chosen from the file type.
* Saves: games that save to the cartridge EEPROM (Rayman's save slots, for
  example) persist between sessions.
* Full controller support, including the 12-key number pad (see Controls).
* **Dock USB keyboard** as player 1, alongside the gamepad, with the full
  number pad on the number row or numpad (see Dock USB keyboard).
* Dock output.

## Installation

1. Copy the `Cores`, `Platforms` and `Assets` folders from the release zip
   to the root of your Pocket's SD card.
2. **Supply the Jaguar boot ROM yourself.** It is copyrighted and not
   included. Place it at `Assets/jaguar/common/jagboot.rom`.

   The core supports both the K and M BIOS revisions, as Jaguar_MiSTer does.
3. Put your cartridge images in `Assets/jaguar/common/` or a subfolder.
   Use **`.j64`** images (full cartridge dumps including the 8 KB header).
4. On the Pocket: openFPGA → Atari Jaguar → choose a game.
5. For Jaguar CD, also add the CD BIOS and your `.jcd` disc images, and
   optionally your Memory Track ROM: see the
   [Jaguar CD setup guide](docs/jaguar-cd.md).

**Upgrading from v0.2.0 or earlier:** copy the new release over the old one.
Nothing moves: cartridge images, `jagboot.rom`, cartridge saves
(`Saves/jaguar/common/`) and Core Settings stay where they are and work as
before. The cartridge hardware is v0.2.0's, unchanged.

The Jaguar logo screen pauses for several seconds while the BIOS checks the
cartridge. That is normal.

**Changing games.** "Load Game" in the core menu changes cartridge games, as
before, and also takes you from a CD game back to a cartridge game. **To start
a CD game from a cartridge game, or to change disc, Quit the core first** and
choose the disc from the list; Load Game shows "Quit to switch" in those cases.
In hardware testing, each switch (including a refused one) wrote the previous
game's save to that game's own file first, and no other save file changed.

## Controls

The gamepad controls below apply to cartridge and CD games; CD games were
played with the gamepad, including Option. The number pad layer, the Core
Settings remaps and the Dock USB keyboard were tested with cartridge games
only; they are not yet confirmed in CD games.

| Pocket | Jaguar |
|---|---|
| D-pad | D-pad |
| A / B / Y | A / B / C |
| Start | Pause |
| Select (tap) | Option |
| X | Keypad 0 (changeable) |
| L / R | Keypad * / # (changeable) |

**Number pad: hold Select.** While Select is held, the buttons become the
Jaguar keypad, laid out like the real one:

```
   Y = 1      Up = 2      X = 3
 Left = 4   Start = 5   Right = 6
   B = 7    Down = 8      A = 9
   L = *    L+R = 0       R = #
```

Tapping Select on its own (pressing nothing else) still sends Option.

### Dock USB keyboard

Tested with cartridge games; not yet tested with CD games.

Plug a USB keyboard into the Analogue Dock. It controls **player 1**,
together with the player 1 gamepad: both work at the same time.

| Keyboard | Jaguar |
|---|---|
| Arrow keys | D-pad |
| Z / X / C | A / B / C |
| Enter (main or numpad) | Pause |
| Tab | Option |
| 0–9 (number row or numpad) | Keypad 0–9 |
| `-` or numpad `*` | Keypad * |
| `=` or numpad `+` | Keypad # |

* Up to six keys can be held at once, so keypad combinations work.
* Pressing opposite directions together (Left+Right or Up+Down) counts as
  neither, as on a real Jaguar d-pad, which can't press both. This applies to
  every player 1 input, keyboard and gamepad, and to one direction on each.
* The keyboard can be plugged in or unplugged during a game. Unplugging
  releases any keys it was holding. The Pocket can also leave and rejoin the
  Dock mid-game.
* The key layout is fixed. The L, R and X Core Settings apply to the gamepad
  only.

### Core Settings

Tested with cartridge games; not yet confirmed in CD games.

| Setting | Choices | Default |
|---|---|---|
| L Button | Keypad *, #, 0–9 | * |
| R Button | Keypad *, #, 0–9 | # |
| X Button | Keypad *, #, 0–9, None | 0 |
| Keypad Modifier | Select (hold), Off | Select |

Examples: in **Doom**, set L = 4 and R = 6 to cycle weapons with the
shoulder buttons. In **Alien vs Predator**, set R = 9 for one-press motion
tracker. Setting X to None stops Rayman's music toggle (keypad 0) being
pressed by accident. Keypad Modifier = Off makes Select a plain, instant
Option button. Remapped buttons still work through the Select layer as well.

## Compatibility

### Cartridge games

Tested on hardware (mostly on earlier releases; v0.2.0, whose cartridge
hardware v0.3.0 uses unchanged, was tested mainly with Atari Karts, Rayman and
Tempest 2000):

* Alien vs Predator
* Atari Karts
* Cannon Fodder
* Cybermorph
* Doom, and Doom II (unofficial 2011 port)
* Iron Soldier
* Missile Command 3D
* NBA Jam Tournament Edition
* Raiden
* Rayman (saves work)
* Tempest 2000
* Wolfenstein 3D
* Zool 2

### Jaguar CD games

On the v0.3.0 CD hardware (the exact bitstream in the release), with
persistence testing (Memory Track and CD EEPROM) on Battle Morph and Myst:

* Battle Morph
* Dragon's Lair
* Myst

On earlier development builds of the CD hardware, short play tests (not full
playthroughs) also started and played: Baldies, Blue Lightning, BrainDead 13,
Highlander, Hover Strike, Iron Soldier 2, Myst (demo), Primal Rage, Space Ace,
Vid Grid and World Tour Racing.

More compatibility reports are very welcome!

## Known limitations

* **Picture position.** In many games, cartridge and CD, the picture sits
  slightly left of centre (around 10–15 pixels on the Pocket screen in the
  games measured). A correction has been tested on hardware in a cartridge
  build and is planned for a later release, together with the CD version.
* **Jaguar CD:** starting a CD game or changing disc needs Quit (see
  Installation); the Memory Track manager screen could not be opened at start-up (saving
  and loading inside games works); tested on one Pocket; the CD hardware does not
  meet every FPGA timing check. Details in
  the [Jaguar CD setup guide](docs/jaguar-cd.md#5-known-limitations).
* **No save states, Memories or sleep.** Not yet supported.
* **Memory bandwidth.** The Jaguar reads memory 64 bits at a time; the Pocket
  has a single 16-bit SDRAM, the setup MiSTer documents as the hardest case.
  A self-tuning cache follows each game's busiest memory and removes the
  slowdowns seen in testing, but a scene that hammers an unusually large
  amount of memory could still slow briefly.
* The boot ROM, CD BIOS, disc images and Memory Track ROM must be supplied by
  the user.
* **Audio:** v0.2.0 fixes the Atari Karts music and addresses games starting
  without sound after the Pocket has been off. Both were tested mainly with
  Atari Karts; please report any game that still starts silent.
* **Dock keyboard:** one keyboard, as player 1 only. Tested with one keyboard
  and one gamepad on the Dock; setups with more controllers are untested.
* **Headerless `.rom` dumps** (8 KB shorter than the cartridge, missing its
  header) are not supported yet. Use the `.j64` version of the game.

## Support

This core is free and open source, and always will be. If you enjoy it and would like to support its development, you can do so on [Ko-fi](https://ko-fi.com/mmnbass). Donations are entirely optional; bug reports and hardware test results are just as welcome.

## Credits

* **Torlus (Gregory Estrade)**: the original Jaguar FPGA core, Tom and Jerry
  converted from Atari's netlists.
* **ElectronAsh, Kitrinx, GreyRogue**: the MiSTer port, Jaguar_MiSTer.
* **Sorgelig**: the MiSTer framework and SDRAM controller.
* **Nuked (nukeykt)**: the 68000 model.
* **agg23 (Adam Gastineau)**: openFPGA support modules (data loading,
  saves, audio).
* **Spiritualized1997**: the Atari Jaguar platform artwork, from the
  Spiritualized1997 openFPGA Platform Pack.
* **mmnbass (Michael Merida-Nicolich)**: the Pocket port, including the
  Pocket-specific memory and performance work (the self-tuning cache and
  SDRAM handling), Jaguar CD integration, disc streaming from the SD card, and
  Memory Track and CD EEPROM persistence.

## License

GPL-2.0-or-later, inherited from Jaguar_MiSTer (see [LICENSE](LICENSE)).
Pocket modules by agg23 are MIT. Analogue's openFPGA framework files are
used under Analogue's license. The Jaguar BIOS and games are not included.

Atari and Jaguar are trademarks of their respective owners. This project is
not affiliated with or endorsed by Atari.

## For developers

Design notes are in [docs/](docs/).
Builds run on GitHub Actions (`.github/workflows/m2-fit.yml`, Quartus 21.1);
the fitter seed and extra Verilog macros are workflow inputs.
Simulation runs locally with Verilator (`sim/run-all.sh`, `sim/run-boot-tb.sh`).

### Building release v0.3.0

v0.3.0 has two bitstreams. The cartridge bitstream (`bitstream.rbf_r`) is
v0.2.0's, byte for byte (build below). The Jaguar CD bitstream (`cd.rbf_r`)
is revision `jaguar_cd`, fitter **seed 1**, with its defines in
`projects/jaguar_cd.qsf`:

```bash
gh workflow run m2-fit.yml -f revision=jaguar_cd -f seed=1
```

Package both with `tools/package.sh jaguar_pocket.rbf jaguar_cd.rbf 0.3.0`.
See the [Jaguar CD setup guide](docs/jaguar-cd.md#7-for-developers).

### Building release v0.2.0

Release v0.2.0 is built from this source with fitter **seed 1** and two macros on:

```bash
gh workflow run m2-fit.yml -f revision=jaguar_pocket -f seed=1 \
    -f defines="POCKET_JERRY_WDATA_V3 POCKET_DRAMINIT"
```

`defines` takes macro names only: the workflow appends
`set_global_assignment -name SEED 1` and one
`set_global_assignment -name VERILOG_MACRO "<name>=1"` line per macro to
`projects/jaguar_pocket.qsf` before compiling. For a local Quartus build, append
the same three lines. The macros are not set in the `.qsf` itself, so a build
with the default inputs gives a core without the v0.2.0 audio fixes.

The release's `bitstream.rbf_r` is the bit-reversed `jaguar_pocket.rbf`
(`tools/reverse-rbf.py`; `tools/package.sh` does this when packaging).
Release v0.1.3 was built with seed 10 and no macros.

### Build switches

Verilog macros, off unless set at build time:

| Macro | Effect |
|---|---|
| `POCKET_JERRY_WDATA_V3` | Jerry write-data fix (Atari Karts music). **On in release v0.2.0** |
| `POCKET_DRAMINIT` | Clears the first 2 KB of Jaguar DRAM before the console starts (cold-start audio). **On in release v0.2.0**; cannot be combined with `POCKET_DIAG`, `POCKET_FIXED_CACHE` or `POCKET_SRAM_CACHE` (the build stops) |
| `POCKET_DIAG` | On-screen diagnostic overlay (status squares, memory-traffic bars) |
| `POCKET_FIXED_CACHE` | Upstream's fixed-region caches instead of the self-tuning cache |
| `POCKET_SRAM_CACHE` | Experimental external-SRAM cache (shelved: glitches on hardware) |
| `POCKET_STALL_ONTIME` | Experimental shorter memory stall (fails on hardware) |
| `POCKET_NO_CART_WAIT` | Upstream's cartridge-read timing |
