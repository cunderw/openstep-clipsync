#!/bin/sh
# Install or remove the guest side of clipsync through the guest agent.
#   ./install-guest.sh install     build, install, add boot entry, start
#   ./install-guest.sh uninstall   stop, remove boot entry and files
# The VM must be running. This script does not restart the VM.
# NXGUEST: the guest control script (default: ../guest, else ../openstep-qemu-env/guest).
set -e
here="$(cd "$(dirname "$0")" && pwd)"
GUEST="${NXGUEST:-$here/../guest}"
[ -n "$NXGUEST" ] || [ -x "$GUEST" ] || GUEST="$here/../openstep-qemu-env/guest"
[ -x "$GUEST" ] || { echo "install-guest.sh: set NXGUEST to the guest control script" >&2; exit 1; }
TOKEN="$HOME/Library/Application Support/clipsync/token"

# Run ./guest; retry when another client holds the agent socket.
g() {
    i=0
    while [ $i -lt 5 ]; do
        out=$("$GUEST" "$@" 2>&1) || true
        case "$out" in
            *ConnectionRefused*|*synchronization*) sleep 15; i=$((i + 1)) ;;
            *) echo "$out"; return 0 ;;
        esac
    done
    echo "guest agent busy: $out" >&2
    exit 1
}

STOP='for p in `/bin/ps -axu | awk '"'"'$10 == "/usr/local/bin/nxpbsync" {print $2}'"'"'`; do kill $p; done'

# Remove the CLIPSYNC block from rc.local; with "add", append a new one.
RCEDIT='rc=/etc/rc.local
[ -f $rc.before-clipsync ] || cp -p $rc $rc.before-clipsync
awk '"'"'
$0 == "# BEGIN CLIPSYNC" {skip=1; next}
$0 == "# END CLIPSYNC" {skip=0; next}
skip == 0 {print}
END {
  if (mode == "add") {
    print "# BEGIN CLIPSYNC"
    print "if [ -x /usr/local/bin/nxpbsync ] && [ -f /usr/local/etc/nxpbsync.token ]; then"
    print "    /usr/local/bin/nxpbsync -token /usr/local/etc/nxpbsync.token -d supervise me 10.0.2.2 7071 >>/usr/adm/nxpbsync.log 2>&1"
    print "fi"
    print "# END CLIPSYNC"
  }
}'"'"' mode=MODE $rc > $rc.clipsync.tmp && cp $rc.clipsync.tmp $rc && rm -f $rc.clipsync.tmp && echo rc.local updated'

case "$1" in
install)
    if [ ! -f "$TOKEN" ]; then
        mkdir -p "$(dirname "$TOKEN")"
        (umask 077; openssl rand -hex 16 > "$TOKEN")
    fi
    g 'rm -rf /tmp/clipsync-build; mkdir /tmp/clipsync-build'
    g put "$here/guest/nxpbsync.m" /tmp/clipsync-build/nxpbsync.m >/dev/null
    g put "$TOKEN" /tmp/clipsync-build/token >/dev/null
    echo "Building nxpbsync in the guest (a few minutes under TCG)..."
    GUEST_TIMEOUT=900 g 'cd /tmp/clipsync-build && cc -O -o nxpbsync nxpbsync.m -framework AppKit -framework Foundation 2>&1; ls -l nxpbsync'
    g '[ -x /tmp/clipsync-build/nxpbsync ] || { echo "BUILD FAILED; nothing installed"; exit 1; }
'"$STOP"'
cp /tmp/clipsync-build/nxpbsync /usr/local/bin/nxpbsync && chmod 755 /usr/local/bin/nxpbsync
cp /tmp/clipsync-build/token /usr/local/etc/nxpbsync.token && chmod 600 /usr/local/etc/nxpbsync.token
rm -rf /tmp/clipsync-build
'"$(echo "$RCEDIT" | sed 's/MODE/add/')"'
/usr/local/bin/nxpbsync -token /usr/local/etc/nxpbsync.token -d supervise me 10.0.2.2 7071 >>/usr/adm/nxpbsync.log 2>&1
echo started'
    ;;
uninstall)
    g "$STOP"'
'"$(echo "$RCEDIT" | sed 's/MODE/remove/')"'
rm -f /usr/local/bin/nxpbsync /usr/local/etc/nxpbsync.token
echo removed'
    ;;
*)
    echo "usage: $0 install|uninstall" >&2
    exit 64
    ;;
esac
