# ez-x710-unlocker

Unlock third-party SFP+ modules on **Intel X710 / XL710** network cards (i40e driver) by clearing the
module-qualification bit in the card's NVM, with safety checks around every step.

This fork is named 'ez' to help distinguish it from other unlocking scripts and gives a nod to how 'easy' it is to use.
- It requires no technical input, it automatically finds the Intel NIC, and the relevant structure locations.
- It runs defensively backing up the NVM first, and checks each step to ensure everything (hopefully) goes smooth.
- It will immediately abort and give specific errors and warnings if something did not run as expected.

The two scripts:
- `ez-x710-check.py` – Tiny **read-only** python based script to see if card is locked, and what the NVM looks like. (Works on a live card, an NVM dump, or a backup file.)
- `ez-x710-unlock.sh` – Main script, finds the four PHY structures in the NVM, backs up, patches, updates the checksum, and verifies.

> ### ⚠️ Warning
>
> This script writes to the NVM (firmware flash) of your network card! An incorrect write value or an interrupted run can leave the
> card unusable! Read this README, run `--dry-run` first, keep the NVM backup somewhere safe, and **never power off
> if the script tells you not to**. Use at your own peril, provided as-is, without any warranty (see [License](#license)). Modifying the
> card may affect the manufacturer warranty, and you are responsible for the optics you plug in. Caveat emptor.

---

## Contents

- [Quick start](#quick-start)
- [How it works](#how-it-works)
- [Checking a card first](#checking-a-card-first-x710-checkpy)
- [Options](#options)
- [Backups and undo](#backups-and-undo)
- [Several machines](#several-machines)
- [Troubleshooting](#troubleshooting)
- [Tested on](#tested-on)
- [Why another fork? What changed](#why-another-fork-what-changed)
- [Credits](#credits)
- [Built with AI assistance](#built-with-ai-assistance)
- [License](#license)

---

## Quick start

⚠️ **Warning:** Work from the local console or over a separate NIC that is **not** being patched – the driver is reloaded several times and every port on the card drops briefly.

Requirements: Linux with the `i40e` driver, root, `bash`, `iproute2`, `modprobe`, and `gcc` (or prebuilt helpers, see [Several machines](#several-machines)).

```bash
git clone https://github.com/Jas0n99/ez-x710-unlocker
cd ez-x710-unlocker
chmod +x ez-x710-unlock.sh ez-x710-check.py

sudo ./ez-x710-check.py              # Optional: is it locked?
sudo ./ez-x710-unlock.sh --dry-run   # Analyse only: writes nothing
sudo ./ez-x710-unlock.sh             # Run for real: backup, confirm, patch, verify
```

A healthy dry run looks like this (values from a Dell branded X710-DA2 on NVM 9.56):

```
[*] EMP SR offset:        0x6874
[*] PHY offset:           0x69c4
[*] PHY structure size:   0x000d  (stride 0xe)
[*] Struct 0 @ 0x69cc = 0x6b0c  (locked)
[*] Struct 1 @ 0x69da = 0x6b0c  (locked)
[*] Struct 2 @ 0x69e8 = 0x6b0c  (locked)
[*] Struct 3 @ 0x69f6 = 0x6b0c  (locked)
[+] Layout looks sane: four structures, identical apart from bit 11.
```

After a successful run you will see `All four structures unlocked.` Then **power off completely, unplug the machine
for ~30 seconds, plug back in and boot** – a plain reboot is not enough for the card to reload its NVM.

The script aborts **writing nothing** if anything looks off (unknown layout, inconsistent values, unreadable NVM,
untested device ID, your SSH session or default route running over the card).

---

## How it works

The NVM contains four "PHY capability" structures. In each one, bit 11 (`0x0800`) of the MISC0 word makes the
firmware reject SFP+ modules that are not on Intel's list. Clearing that bit in all four and recomputing the NVM
checksum removes the restriction.

The structures are located by following the NVM's own pointers:

```
emp    = word[0x48]
phy    = emp + 0x19 + word[emp + 0x19]
size   = word[phy]                          # stride between structures = size + 1
MISC0  = word[phy + 8 + (size + 1) * i]     # i = 0..3
```

Before writing, the script checks that the offsets are in a plausible range and that all four values agree on every
bit except bit 11 (so a partly patched card is handled correctly). Each word is patched with *its own* value minus
bit 11 – nothing else is changed. The NVM is accessed through the driver's ethtool NVM interface; the driver is
reloaded before every write because i40e can lock further NVM access after one.

Example, locked `0x6b0c` → unlocked `0x630c`.

---

## Checking a card first: `ez-x710-check.py`

A short, read-only, pure Python script (no compiling).

```bash
sudo ./ez-x710-check.py                 # every i40e card (first port of each)
sudo ./ez-x710-check.py -i sfp0         # one interface
./ez-x710-check.py --file nvm.bin       # raw NVM dump (16-bit little-endian words)
./ez-x710-check.py --file backup.txt    # a backup written by ez-x710-unlock.sh
```

Example:

```
Card 0000:01:00.0 (sfp0)  8086:1572
  EMP SR offset       0x6874
  PHY offset          0x69c4
  Structure size      0x000d  (stride 0xe)
  struct 0 @ 0x69cc   0x6b0c   locked
  ...
  Result: LOCKED (bit 11 set in 4/4 structures) - unqualified SFP+ modules will be rejected
```

Exit status: `0` unlocked · `1` locked · `2` partly unlocked · `3` unknown layout or error. If it reports
**UNKNOWN LAYOUT**, do not patch that card with this tool – please open an issue and paste the output!

---

## Options

`ez-x710-unlock.sh`:

| Option              | Meaning                                                                                                |
| ------------------- | ------------------------------------------------------------------------------------------------------ |
| `-i, --iface IFACE` | Use this interface (default: auto-detect; asks if several cards are present)                           |
| `-y, --yes`         | Skip the confirmation prompt                                                                           |
| `--dry-run`         | Analyse and show the plan, write nothing                                                               |
| `--restore`         | Set bit 11 again (re-lock the card)                                                                    |
| `--fix-checksum`    | Only recompute the NVM checksum (after a failed run)                                                   |
| `--force`           | Continue past failed sanity checks / an untested device ID. **Only after reading the dry-run output.** |
| `--no-backup`       | Skip the backup (not recommended)                                                                      |
| `--build-only`      | Build static helper binaries into `./ez-x710-prebuilt` and exit                                        |
| `--prebuilt DIR`    | Use helper binaries from `DIR` instead of compiling                                                    |
| `-h, --help`        | Help                                                                                                   |

Environment: `BACKUP_DIR` (default `./ez-x710-unlock-backups`), `CONSOLE_OVERRIDE=1` (proceed although your connection
runs over the card – you are at the local console and accept the risk).

---

## Backups and undo

Before the first write the script saves the NVM words `0x0000–0x7FFF` (the region it reads and modifies) as a text
file, one `offset value` pair per line, e.g. `69cc 6b0c`. That is 32768 lines × 10 bytes = **327,680 bytes (320 KiB)**
– the size is expected, it is 64 KiB of NVM stored as hex text, not the whole flash chip. The script refuses to
continue if the backup does not have exactly 32768 lines. **Copy it somewhere safe** (on a live USB it sits in RAM).
`ez-x710-check.py --file <backup>` can read it.

- **Undo:** `sudo ./ez-x710-unlock.sh --restore` sets bit 11 again in all four structures and fixes the checksum.
- Restoring arbitrary words from the backup is not automated. Single words can be written with the helper
  `x710_write <devid> <iface> <word_offset> <value>` followed by `x710_csum <devid> <iface>`.
- A later NVM/firmware update (`nvmupdate`) may overwrite the change; run the script again if so.

If the script ever prints **Do NOT power off**, it means a write or the checksum step failed part-way. Re-run the
script (it handles partly patched cards) or use `--fix-checksum` / `--restore` as it instructs.

---

## Several machines

Build the helpers once and reuse them:

```bash
sudo ./ez-x710-unlock.sh --build-only                      # creates ./ez-x710-prebuilt (static binaries)
# copy the repo + ez-x710-prebuilt to the other machine, then:
sudo ./ez-x710-unlock.sh --prebuilt ./ez-x710-prebuilt --dry-run
sudo ./ez-x710-unlock.sh --prebuilt ./ez-x710-prebuilt
```

The helpers are three tiny programs generated from sources embedded in the bash script (`x710_read`, `x710_write`,
`x710_csum`). Nothing is downloaded at run time; build them yourself rather than trusting someone else's binaries.

---

## Troubleshooting

| Symptom                                                    | What to do                                                                                                                                                                              |
| ---------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ioctl: No such process`                                   | The driver locked NVM access after an earlier access. The script retries after a reload automatically; manually: `modprobe -r i40e && modprobe i40e`.                                   |
| `Cannot unload i40e`                                       | Something uses the ports (VMs, containers, bridges). Stop them and re-run. Nothing was written.                                                                                         |
| `Sanity check failed … Nothing was written`                | The NVM layout differs from what is expected. Run `ez-x710-check.py`, open an issue with its output.                                                                                    |
| `Aborting … connection runs over the card`                 | Use the local console or another NIC. `CONSOLE_OVERRIDE=1` overrides at your own risk.                                                                                                  |
| `Device ID … is untested`                                  | Only `8086:1572` has been tested. Do a `--dry-run --force` and check the output carefully before going further.                                                                         |
| Module still rejected after the power-off                  | Run `ez-x710-check.py` – all four must say *unlocked* – and check `dmesg \| grep i40e`.                                                                                                 |
| Link stays down but there is no "unsupported module" error | The unlock worked; check the cabling instead. `ethtool -m <iface>` shows Tx/Rx power: Rx `-inf dBm` means no light is arriving (far end, fiber polarity, fiber type, dirty connectors). |

---

## Tested on

- Dell branded Intel X710-DA2 10GbE SFP+ `8086:1572` (rev 02), firmware 9.856 / NVM 9.56, Debian-based host.
  Unlock completed, all four structures verified, checksum updated. A third-party 10G-LR module is read by the
  card without an "unsupported module" error. Ethtool (-m) shows expected information. Link came up without issues
  with a common 20 meter OS2 cable, and reached 9.90 Gbits/sec with iperf3.
- The script's logic (discovery, sanity checks, partly patched cards, write/checksum failures, driver lock and
  retry, self-cut protection, device-ID refusal) was additionally exercised against a simulated NVM and a stubbed
  driver. That harness is not part of this repository and cannot replace real hardware.
- Other X710/XL710 variants, other NVM versions, X722 and XXV710, other linux distros are **untested**.

Reports from other hardware variants and OSes are very welcome; please include the output of `ez-x710-check.py`.

---

## Why another fork? What changed

This project is a code fork (and English translation) of **[Maxcyber86/x710-unlock](https://github.com/Maxcyber86/x710-unlock)** (MIT), built
on the work of the projects listed under [Credits](#credits). The existing tools differ mainly in how they find the
four structures and how careful they are before writing:

| Project                                    | Finding the structures                                   | Safety                                                                                                              |
| ------------------------------------------ | -------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| terpstra / sretalla                        | by hand: dump the NVM, locate offsets, run the poke tool | manual                                                                                                              |
| bibigon812                                 | NVM pointer walk                                         | writes `0x630c` to structures 0 and 1 only, without confirmation or value check                                     |
| Maxcyber86                                 | scans only for `0x000b` markers and requires exactly four | backup, dry-run, restore, driver reload |

### Changed

- **Discovery** now follows the NVM pointers (as in bibigon812's tool) instead of scanning for `0x000b`.
- Writes use each structure's **own value minus bit 11**, not one constant for all four.
- The device ID is read from sysfs instead of being hardcoded.
- The driver is reloaded only when a read fails and before each write (a `--dry-run` normally does not drop the link).
- Everything is in English; messages were rewritten.

### Fixed

- **Sanity checking:** offsets must be plausible and the four structures must agree except for bit 11; otherwise the
  script writes nothing (`--force` to override).
- A **failed checksum update is fatal** and tells you not to power off (it used to warn and report success).
- The **backup is mandatory**, verified for completeness, and failure to create it stops the run (it used to continue).
- Partly patched cards (e.g. after the bibigon812 tool) are finished correctly.

### Added

- `ez-x710-check.py`, the python-based read-only checker (live card, NVM dump, or backup file).
- `--fix-checksum`, `--force`, `--no-backup`, `--build-only`, `--prebuilt`, `BACKUP_DIR`.
- Self-cut protection also resolves bridges/bonds/VLANs down to the physical ports and detects other ports of the
  same card.
- Retry after a driver reload on read, write and checksum failures.

### Removed

- Downloading prebuilt binaries from the internet (build locally, or build once and use `--prebuilt`).
- Unraid-specific handling and automatic package installation.
- The German README and strings.
- Dependencies on `lspci`, `ethtool` and `grep -P`.

---

## Credits

- **Wesley W. Terpstra** – original research and tools: the four-structure finding, the NVM access method, and the
  first unlocker ([terpstra/xl710-unlocker](https://github.com/terpstra/xl710-unlocker)). The embedded helper
  programs use the same NVM ioctl method as his `mytool`/`mypoke`.
- **sretalla** – [fork and write-up](https://github.com/sretalla/xl710-unlocker) with the step-by-step explanation.
- **bibigon812** – [xl710-unlocker](https://github.com/bibigon812/xl710-unlocker), the NVM pointer walk used for
  discovery here.
- **Maxcyber86** – [x710-unlock](https://github.com/Maxcyber86/x710-unlock), the bash wrapper this project is
  derived from (MIT).

If you are one of the above and would like the credit worded differently, please open an issue.

---

## Built with AI assistance

`ez-x710-unlock.sh`, `ez-x710-check.py`, and this README were developed with the help of **Claude** (Anthropic). Claude read the
upstream projects, compared their logic, rewrote the code, tested it against a simulated NVM and driver, and translated languages. A human
made the decisions for how it should operate, features to add and remove, read over all code (yes, really), and ran it on real hardware.
Human and AI written code can contain mistakes! Read the script before running it as root against your NIC, and use `--dry-run` first! Caveat emptor.

---

## License

MIT. See [LICENSE](LICENSE). The license carries over the upstream copyright notice from Maxcyber86/x710-unlock.
The upstream projects by Terpstra, sretalla and bibigon812 do not state a license; they are credited above. Provided
as-is, without any warranty.
