# clipsync: shared clipboard for the Mac and OPENSTEP

clipsync copies plain text between the Mac clipboard and the OPENSTEP pasteboard in both directions.
A copy on one side is ready to paste on the other side after about 1 second.

## Sibling repositories

| Repository | Content |
|---|---|
| [openstep-qemu-env](https://github.com/cunderw/openstep-qemu-env) | QEMU start scripts and the `guest` control script. Its `run-patched.sh` starts and stops `clipsyncd`. |
| [openstep-xtools](https://github.com/cunderw/openstep-xtools) | Cross toolchain (clang on the Mac, assembler and linker in the guest). |
| [openstep-claude](https://github.com/cunderw/openstep-claude) | Claude Code on OPENSTEP. |
| [openstep-dotfiles](https://github.com/cunderw/openstep-dotfiles) | bash setup and a cron job runner for the guest. |
| [openstep-clipsync](https://github.com/cunderw/openstep-clipsync) | This repository. |

Put this repository next to openstep-qemu-env. `run-patched.sh` then finds `../openstep-clipsync/mac/clipsyncd`.

## Parts

| File | Side | Function |
|---|---|---|
| `mac/clipsyncd.swift` | Mac | Listens on 127.0.0.1:7071. Polls the Mac clipboard. Converts UTF-8 to and from NEXTSTEP encoding. |
| `run-patched.sh` (openstep-qemu-env) | Mac | Starts `clipsyncd` before QEMU and stops it when QEMU exits. |
| `guest/nxpbsync.m` | Guest | Polls the OPENSTEP pasteboard. Connects out to the Mac. |
| `install-guest.sh` | Mac | Builds and installs `nxpbsync` in the guest through `guest`. Adds the boot entry. |

## How it works

1. `clipsyncd` on the Mac listens on 127.0.0.1:7071.
2. QEMU user networking maps the guest address 10.0.2.2 to the Mac's 127.0.0.1.
   `nxpbsync` connects out to 10.0.2.2:7071. No hostfwd port and no VM restart are necessary.
3. `nxpbsync` sends a token first. `clipsyncd` closes connections with a wrong token.
4. Each side polls its clipboard change count once per second. When it changes and holds text, that side sends the text.
5. Each side remembers the text it received and does not send it back.

Frames on the connection: `T <n>\n`, then n bytes of NEXTSTEP-encoded text. The first line from the guest is `K <token>\n`.

### Why the guest daemon runs as root first

The desktop pasteboard server (`pbs -a`, owned by `me`) registers only in the Mach subset bootstrap of the desktop login.
A process from the guest agent, telnet or ssh cannot find it ("Can't connect to pbs").
`/usr/bin/pbcopy` from such a process reaches a different pbs.

So `nxpbsync supervise me 10.0.2.2 7071` runs as root. It does these steps:

1. It finds the Workspace process of `me` in `ps -axu`.
2. It forks a child. The child copies the bootstrap port of that Workspace task (`task_by_unix_pid`) and then changes to user `me`.
3. The child uses the pasteboard as `me`, in the desktop login.
4. After a logout or an error, the child stops. The supervisor finds the new login and starts a new child after 5 s.

### Guest autostart

The boot entry is a `# BEGIN CLIPSYNC` block in `/etc/rc.local`. It starts the supervisor at boot, before anyone logs in.
The supervisor waits for the desktop login of `me`, and it follows logout and login.
We did not use `~/.bash_profile`, because the desktop login does not read it. A process started from a shell is also outside the desktop bootstrap.
We did not use a Dock autolaunch item, because it needs a GUI setup and an application bundle.

## Install

### Guest

With the VM running, on the Mac:

    ./install-guest.sh install

`install-guest.sh` uses `../openstep-qemu-env/guest`. Set `NXGUEST` to use a different `guest` script.

The script creates the token `~/Library/Application Support/clipsync/token` if it does not exist.
It copies the token to `/usr/local/etc/nxpbsync.token` (mode 600) in the guest.
It builds `/usr/local/bin/nxpbsync`, adds the boot entry and starts the supervisor. A copy of the old `rc.local` is in `/etc/rc.local.before-clipsync`.
To remove everything: `./install-guest.sh uninstall`.

Stop the guest side without removing it (run `guest` from openstep-qemu-env):

    ./guest 'for p in `ps -axu | awk '"'"'$10=="/usr/local/bin/nxpbsync" {print $2}'"'"'`; do kill $p; done'

Start it again (the same command as the boot entry):

    ./guest '/usr/local/bin/nxpbsync -token /usr/local/etc/nxpbsync.token -d supervise me 10.0.2.2 7071 >>/usr/adm/nxpbsync.log 2>&1'

### Mac

Build the helper (Xcode command line tools):

    cd mac && swiftc -O -o clipsyncd clipsyncd.swift -liconv

Git ignores the built `mac/clipsyncd`.

`run-patched.sh` starts and stops `clipsyncd`. You do not start it yourself.

- Before QEMU starts, the script starts `clipsyncd` in the background. It uses `OPENSTEP_CLIPSYNCD` if you set it,
  else `clipsync/mac/clipsyncd` in its own folder, else `../openstep-clipsync/mac/clipsyncd`.
- It does not start it when the binary or the token file is missing. It does not start it when a process already listens on port 7071.
- When QEMU exits, the script stops the `clipsyncd` that it started. It does not stop a copy that it did not start.
- `OPENSTEP_CLIPSYNC=0 ./run-patched.sh` starts the VM without `clipsyncd`.
- QEMU now runs as a child of the script, not through `exec`. Ctrl-C or `kill` on the script stops QEMU and `clipsyncd`.
- `OPENSTEP_QEMU_BIN=/path/to/stub` replaces the QEMU binary. Use it only for tests.

To run `clipsyncd` by hand while the VM runs: `mac/clipsyncd`. It writes its log to stderr.
Only one `clipsyncd` can listen on port 7071. Stop it with `pkill -f mac/clipsyncd`.

We do not use a launchd agent. `clipsyncd` is necessary only while the VM runs.

## Tests (2026-12-02)

| Test | Result |
|---|---|
| Mac copy "Grüße café", paste in Edit | Correct (user check) |
| Edit copy "naïve résumé", paste on the Mac | Correct (user check) |
| Mac `pbcopy` "café —", guest pasteboard bytes | `caf` 0xDD, 0xD0 (NEXTSTEP é and —) |
| Guest pasteboard "résumé Über", Mac `pbpaste` | Correct, and no echo back |
| Emoji from the Mac | Becomes `?` |
| Kill the guest child process | The supervisor starts a new child and reconnects in 5 s |
| Restart `clipsyncd` | The guest reconnects in 5 s |
| `run-patched.sh` with a stub QEMU (exit 7) | `clipsyncd` runs while the stub runs, the guest connects, `clipsyncd` stops after. Exit code 7. |
| `run-patched.sh` without a token | No `clipsyncd`. QEMU gets the same 51 arguments as with the old script. |
| `run-patched.sh` with port 7071 in use | Message "port 7071 is in use", no second `clipsyncd`, the other copy keeps running |
| SIGTERM to `run-patched.sh` | The stub gets SIGTERM, `clipsyncd` stops, exit code 143 |
| Ctrl-C (SIGINT to the process group) | The stub gets SIGTERM, `clipsyncd` stops, exit code 130 |

We did not test a VM reboot or a logout and login. The boot entry uses the same command as the tested start command.

## Logs

- Mac: `$TMPDIR/clipsyncd.log` (when `run-patched.sh` starts it). Each transfer writes one line with its byte count. No clipboard text goes into the log.
- Guest: `/usr/adm/nxpbsync.log`. It records connect, disconnect and login changes.

## Text encoding

- OPENSTEP pasteboard text (`NSStringPboardType`) uses NEXTSTEP encoding, not UTF-8.
- The Mac side converts with iconv. To the guest it uses `NEXTSTEP//TRANSLIT`, and from the guest it uses `NEXTSTEP`.
- Latin letters with accents (é, ü, ß), the em dash and typographic quotes are in NEXTSTEP encoding and copy correctly.
- iconv approximates characters that NEXTSTEP encoding does not have. It writes `?` when it cannot. Emoji and CJK text become `?`.
- The Mac side changes CR LF and CR line ends to LF.

## Limits

- Only plain text. RTF, EPS, TIFF and file copies do not sync. A rich-text copy syncs as its plain text.
- The delay is up to about 1 s per side.
- The guest daemon syncs only the desktop login of user `me`. The user name is in the `rc.local` block.
- When `clipsyncd` does not run, the guest retries the connection every 5 s. Copies made during that time do not sync later.
- At start or reconnect, neither side sends its current clipboard. Only the next copy syncs.
- Any Mac process that knows the token can connect to port 7071. The token file has mode 600.
- A frame is at most 4 MiB.
- The Mac side runs only while the VM runs from `run-patched.sh`. `run.sh` does not start it.

## Licence

MIT. See `LICENSE`.
