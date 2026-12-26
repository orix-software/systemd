# systemd

ROM bank started by Orix at boot time, before the shell. Its first command,
`sysinit`, does in this order:

1. load the missing banks of `/etc/banks.cnf` in RAM;
2. start the ones it has just loaded;
3. run `autoboot`.

| Command    | Use                                                        |
| ---------- | ---------------------------------------------------------- |
| `sysinit`  | Started by the kernel                                      |
| `bkload`   | Steps 1 and 2, and displays the banks already there        |
| `autoboot` | Step 3                                                     |

Hold a key at boot time to skip all of it (kernel autostart).

## Banks: /etc/banks.cnf

One ROM file by line, loaded in this order. `#` starts a comment:

    # Network first, pkgmgr needs it
    /usr/share/network/2026.4/network.rom
    /usr/share/pkgmgr/2026.4/pkgmgr.rom

No file: nothing is loaded, only `Starting sysinit` is displayed.

A bank is recognized by the name of its first command, its version by its
signature:

| The bank is            | Result                                             |
| ---------------------- | -------------------------------------------------- |
| In ROM                 | Ignored: the kernel searches the ROM banks first. A message is displayed if the version is not the same |
| In RAM, same version   | Kept (reset): the kernel has already started it    |
| In RAM, other version  | Loaded again in the same bank, then started        |
| Missing                | Loaded in a free RAM bank, then started            |

`bkload -f` loads again all the banks of the file which are in RAM, even with
the same signature: for a ROM which is built again without a new version. The
banks in ROM are still ignored.

`bkload -l NAME` does not read the file: it loads the newest
`/usr/share/NAME/<version>/NAME.rom` in RAM, then starts it. For example
`bkload -l network`. The versions are compared as numbers (2026.12 is newer
than 2026.4), and a folder without ROM is ignored. The rules of the table above
are the same. NAME has 8 chars at most. Returns 1 if there is no ROM.

- Do not list a shell in RAM if it runs `bkload`: its code would be replaced
  while it is used. systemd never replaces its own bank.
- The kernels before 2025.2 have 4 processes at most: in `/etc/autoboot`,
  `bkload` loads the banks but can not start them, a message is displayed. It
  can in the shell, and since 2025.2 (8 processes) in `/etc/autoboot` too.
- Only the banks with the autostart header (`"AS"` in `$FFF1-$FFF2`) are
  started, with their first command and no argument, like the kernel does.
- All the files are loaded before the first bank is started: usbcore uses the
  same CH376 as the sdcard.
- A file must be a 16 KB ROM with a valid Orix header. After an error, a
  message is displayed and the next file is loaded.
- When `/etc/banks.cnf` exists, all the RAM banks with a valid ROM are reserved,
  also the ones which are not in the file: after a reset, the kernel only
  reserves the ones with the autostart header.
- Limits: 1024 bytes for the file, 63 chars for a path.
- Boot time in Oricutron: about 0.8 s for each loaded bank, 0.1 s for the file,
  0.1 s more to find 2 banks already loaded.

## Autoboot: /etc/autoboot

`autoboot` reads the shebang of `/etc/autoboot` and runs the file:

| Shebang                    | Command                | Where             |
| -------------------------- | ---------------------- | ----------------- |
| `#!/bin/bash`, `#!/bin/sh` | `bash /etc/autoboot`   | bash ROM          |
| `#!/bin/submit`            | `submit /etc/autoboot` | `/bin/submit`     |

- Only the last part of the path is used, so `/bin/bash` does not need to
  exist. A space after `#!` and CR LF line ends are accepted, the arguments of
  the interpreter are ignored.
- No `/etc/autoboot`: nothing is displayed. No shebang, unknown interpreter or
  missing command: a message is displayed. The shell always starts after.
- A new interpreter is one more line in the `interpreters` table of
  `src/systemd.s`.

## Requirements

- A kernel with the autostart of the ROM banks (`"AS"` in `$FFF1-$FFF2`, see
  `kernel/docs/autostart.md`). With an older kernel, `autoboot` can still be
  typed in the shell.
- `sysinit` must stay the first command of the ROM.
- The `shell` ROM also runs `submit /etc/autoboot` when it starts: with it in
  bank 5, the file is run twice. The bash ROM does not.

## Build

    ./configure      # copies orix-sdk.lib into orixlibs/ (not on the bpm repo)
    bpm build

Output: `build/usr/share/systemd/<version>/systemd.rom`.

## Tests

    tests/run_oricutron.sh <oricutron folder>

Ten cases at the same time, each in its own copy of the emulator: power on
with wrong files, reset, RAM bank not in the file, new version, bank in ROM, no
free bank, no `/etc/banks.cnf`, `bkload -f`, `bkload -l`, systemd in RAM.
