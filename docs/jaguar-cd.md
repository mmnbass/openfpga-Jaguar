# Jaguar CD on the Analogue Pocket

Since v0.3.0 the Atari Jaguar core also plays **Jaguar CD** games. It is still one core: choose a `.j64` cartridge
image and the Pocket loads the cartridge hardware, choose a `.jcd` disc image and it loads the Jaguar CD hardware.
Nothing to switch, no second core to install.

This page covers the files you need, how to make a `.jcd` from your own disc image, Memory Track saves, where saves
are kept, and what is known not to work yet.

## 1. Files you supply

None of these are included in the release. They are copyrighted; use your own dumps.

| File | Where it goes | Needed for |
|---|---|---|
| Jaguar boot ROM | `Assets/jaguar/common/jagboot.rom` | everything (cartridge and CD) |
| Jaguar CD BIOS | `Assets/jaguar/common/jagcd_bios.j64` | CD games |
| Disc images | `Assets/jaguar/common/` (subfolders are fine), `.jcd` | CD games |
| Memory Track ROM (optional) | `Assets/jaguar/mmnbass.Jaguar/memory track.j64` | CD game saves on the Memory Track |

Files these were tested with:

| File | Size (bytes) | Checksum |
|---|---|---|
| `jagboot.rom` | 131,072 | SHA-256 `d3f8eb881e2560cdce00738c716b9ad679128cb827493c267594f26c1c0ac744` |
| `jagcd_bios.j64` | 262,144 | SHA-256 `646a0687a01dc6c1fffff508ca25c14b78d30bdfcfa958d4c3e20f6bf78e4f1b` |
| `memory track.j64` | 131,072 | SHA-1 `815d6e8beccc6720ffb8d349587a382409f30042`, CRC-32 `fdf37f47` |

Other dumps may work but have not been tested. The Memory Track ROM goes in the **core's own** asset folder
(`mmnbass.Jaguar`), not in `common`, and the name must be exactly `memory track.j64` (with the space).

`Assets/jaguar/common/jagcd_nocart.bin` **is** included in the release. It is a small blank image made by this
project (`tools/jagcd/make_nocart.py`, no Atari code in it). Leave it there: CD games without a Memory Track need it.

## 2. Making a `.jcd` disc image

The Pocket cannot read CUE/BIN sets directly, so each disc is converted once, on a computer, into a single `.jcd`
file. The converter is `tools/jagcd/jcd_image.py` in this repository (Python 3, no other packages needed).

You need a **Redump-style CUE/BIN** of the disc: one `.cue` file and one `.bin` per track, both sessions present.
The Jaguar CD checks a signature written across the disc's tracks before it boots a game, so the image has to be an
exact copy: an image with shifted or missing audio data can be refused by the CD BIOS even if it plays elsewhere.

```
python3 tools/jagcd/jcd_image.py build "Myst (USA).cue" myst.jcd
python3 tools/jagcd/jcd_image.py check "Myst (USA).cue" myst.jcd
```

`build` writes the image (about the size of the disc, up to roughly 700 MB) and a small `.manifest.txt` beside it,
and never overwrites an existing file. `check` re-reads every byte of the `.jcd` against the CUE/BIN set and reports
any difference. Copy the `.jcd` to `Assets/jaguar/common/`; the `.manifest.txt` is not needed on the card.

Images in other formats (DiscJuggler `.cdi`, for example) need converting to an exact Redump-layout CUE/BIN first.
No such converter is included, and a `.cdi` that has lost data the disc's signature covers will not boot.

## 3. Playing

Choose the `.jcd` in the Pocket's core menu. The Jaguar CD start-up animation plays, the BIOS checks the disc, and the
game starts. The gamepad works as for cartridge games (see the main README); the number pad layer, Core Settings
remaps and Dock keyboard have not yet been confirmed in CD games.

**Switching games with "Load Game"** (in the core menu):

| From | To | What happens |
|---|---|---|
| cartridge game | cartridge game | the new game loads |
| CD game | cartridge game | the new game loads |
| cartridge game | CD game | "Quit to switch": Quit the core, then choose the disc |
| CD game | another disc | "Quit to switch": Quit the core, then choose the disc |

In hardware testing, each switch (including a refused one) wrote the previous game's saves to their own files first,
and no other save file changed. Starting a disc from a running game needs a fresh start of the CD hardware, which the
Pocket does when you quit and choose the disc.

## 4. Saves

Three kinds of save exist, each in its own file:

| What | File | Used by |
|---|---|---|
| Cartridge saves | `Saves/jaguar/common/<game>.sav` | cartridge games, exactly as in earlier releases |
| CD unit EEPROM | `Saves/jaguar/mmnbass.Jaguar/JaguarCD.eeprom` (128 bytes) | the Jaguar CD BIOS |
| Memory Track | `Saves/jaguar/mmnbass.Jaguar/MemoryTrack.flash` (128 KB) | CD games that save to a Memory Track |

* **Memory Track** is the Jaguar CD's save cartridge: it plugs into the cartridge port on top of the CD unit. All CD
  games share the one `MemoryTrack.flash`, just as all discs shared one Memory Track on a console. Games that use it
  show it in their own menus (in Myst, for example, press Select during play).
* Memory Track needs your own Memory Track ROM (section 1). **Without it, CD games still play normally**, but they see
  no Memory Track and cannot save to one. `MemoryTrack.flash` is still created, blank, and kept unchanged.
* The first CD launch creates `JaguarCD.eeprom` and `MemoryTrack.flash` (blank flash, like a new cartridge).
* The Pocket writes these files when you **quit the core or switch the Pocket off**. Removing the SD card or a dead
  battery during play loses that session's changes.
* By design, CD games do not create or change a cartridge `.sav`, and cartridge games do not touch the CD files;
  hardware testing (Battle Morph, Myst, Dragon's Lair, Tempest 2000, Rayman) found no exceptions.
* The files are in the core's own folder (`mmnbass.Jaguar`), so you can back them up or copy them between cards.

## 5. Known limitations

These are the limits as of v0.3.0. Please report anything else you find.

* **Picture position.** Many CD games show slightly off-centre, usually a few pixels to the left (World Tour Racing
  and BrainDead 13 most visibly); cartridge games are affected too. The likely cause is known (the picture is
  positioned from each game's own display window rather than from the video sync). A correction has been tested on
  hardware in a cartridge build and is planned for a later release, together with the CD version.
* **Memory Track manager screen.** A real Jaguar CD can open a Memory Track manager at start-up. Holding Select at
  start-up did not open it in testing, and it is not known yet whether it can be reached. Saving and loading from
  inside games works.
* **Load Game** cannot start a CD game from a cartridge game or change disc; Quit first (section 3). A later
  release may lift this.
* **Myst** once stayed on a black screen when several buttons were pressed together to skip the Cyan logo at
  start-up; restarting and skipping with one button worked. Not yet investigated.
* **Myst** returned to its library when a save was loaded, rather than to the saved position. This may be how Myst
  behaves; it has not been confirmed either way.
* **Memory Track behaviour** follows the documented flash-memory commands the Memory Track uses, and has been tested
  with Myst and Battle Morph only. Games that use it differently could still find problems.
* **Hardware testing.** All testing was on one Analogue Pocket. The CD hardware design does not meet every one of
  the FPGA tool's timing checks (some memory-chip interface, memory controller, audio and Memory Track paths fall
  short on paper), so another Pocket, or the same one in a much hotter or colder room, could behave differently. If
  you see graphics corruption, crackling audio or a game that stops loading, please report it with your
  firmware version. The cartridge hardware is v0.2.0's, unchanged.
* **No save states, Memories, sleep or Analogizer** for CD or cartridge games yet.

## 6. Tested games

On the v0.3.0 CD hardware design (the exact bitstream in the release): **Battle Morph, Myst and Dragon's Lair**,
with persistence testing (Memory Track and CD EEPROM, across Quit and power-off) on Battle Morph and Myst, and
switching between cartridge and CD games.

On an earlier test build of the CD hardware (before Memory Track support was added), these titles started and
played: Baldies, Battle Morph, Blue Lightning, BrainDead 13, Dragon's Lair,
Highlander, Hover Strike, Iron Soldier 2, Myst, Myst (demo), Primal Rage, Space Ace, Vid Grid and World Tour Racing.
Those were short play tests, not full playthroughs.

## 7. For developers

* Two bitstreams, one core: `bitstream.rbf_r` (cartridge, revision `projects/jaguar_pocket.qsf`) and `cd.rbf_r`
  (CD, revision `projects/jaguar_cd.qsf`, file lists `target/pocket/cd_core.qip` and `rtl/jagcd/jagcd.qip`).
* The Chip32 loader `loader.bin` (source `tools/jagcd/loader.asm`) picks the bitstream from the file extension and
  loads the right slots for each. `tools/jagcd/c32asm.py <chip32.vm.arch> loader.asm loader.bin` rebuilds it
  byte for byte; `chip32.vm.arch` comes from Analogue's open-fpga bass-chip32 repository.
* `rtl/jagcd/`: the CD console top, Butch (CD controller) seek variant, disc delivery from the Pocket's SD card,
  CD EEPROM and Memory Track modules. `jaguar_mt.v` is upstream `jaguar.v` with two added outputs for the Memory
  Track write hook.
* `tools/package.sh <jaguar_pocket.rbf> <jaguar_cd.rbf> <version>` builds the release zip.
