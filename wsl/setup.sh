#!/bin/bash
# WSL side of wsl-drop. Run as root inside the WSL distro (install.ps1 does this):
#   setup.sh --win-app-dir 'C:\Users\me\AirDropTray' --recv-dir 'C:\Users\me\Downloads\AirDrop' [--rebuild]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OWLY_VERSION=${OWLY_VERSION:-0.4.3}
# sha256 of owly_0.4.3-1_amd64.deb (matches the digest GitHub shows for the release).
# Set OWLY_SHA256 when overriding OWLY_VERSION.
OWLY_SHA256=${OWLY_SHA256:-bbad6251ed796b3815c40babb7f556b85c213d09ca910bf33d2d16b5b21fd2ab}
WIN_APP_DIR_W="" RECV_DIR_W="" REBUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --win-app-dir) WIN_APP_DIR_W="$2"; shift 2 ;;
    --recv-dir)    RECV_DIR_W="$2"; shift 2 ;;
    --rebuild)     REBUILD=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
[ -n "$WIN_APP_DIR_W" ] && [ -n "$RECV_DIR_W" ] || { echo "need --win-app-dir and --recv-dir" >&2; exit 2; }
[ "$(ps -p 1 -o comm=)" = systemd ] || { echo "systemd is not running: set [boot] systemd=true in /etc/wsl.conf" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

echo "== config"
WIN_APP_DIR=$(wslpath -u "$WIN_APP_DIR_W")
RECV_DIR=$(wslpath -u "$RECV_DIR_W")
STAGING_DIR=/var/lib/airdrop-wsl/incoming
mkdir -p "$WIN_APP_DIR" "$RECV_DIR" "$STAGING_DIR"
cat > /etc/airdrop-wsl.conf <<EOF
# written by wsl-drop setup.sh
WIN_APP_DIR="$WIN_APP_DIR"
RECV_DIR="$RECV_DIR"
STAGING_DIR="$STAGING_DIR"
EOF
cat /etc/airdrop-wsl.conf

echo "== packages"
apt-get update -qq
apt-get install -y -qq network-manager wireless-regdb iw usbutils inotify-tools \
  python3-dbus python3-gi curl >/dev/null

echo "== owly $OWLY_VERSION"
if [ "$(dpkg-query -W -f='${Version}' owly 2>/dev/null || true)" != "$OWLY_VERSION-1" ]; then
  deb=$(mktemp --suffix=.deb)
  curl -fsSL -o "$deb" "https://github.com/t4t5/owly/releases/download/v$OWLY_VERSION/owly_${OWLY_VERSION}-1_amd64.deb"
  echo "$OWLY_SHA256  $deb" | sha256sum -c --quiet - \
    || { echo "owly .deb checksum mismatch, refusing to install" >&2; rm -f "$deb"; exit 1; }
  apt-get install -y -qq "$deb" >/dev/null
  rm -f "$deb"
fi
# radio.toml: replace it only if it is missing or still exactly the copy we
# installed last time (its sha256 is recorded); keep a file the user edited.
mkdir -p /etc/owly /var/lib/airdrop-wsl
new="$HERE/owly/radio.toml" cur=/etc/owly/radio.toml rec=/var/lib/airdrop-wsl/radio.toml.sha256
if [ ! -f "$cur" ] || cmp -s "$cur" "$new" || [ "$(sha256sum "$cur" | cut -d' ' -f1)" = "$(cat "$rec" 2>/dev/null)" ]; then
  install -m 644 "$new" "$cur"
  sha256sum "$cur" | cut -d' ' -f1 > "$rec"
  rm -f "$cur.wsl-drop-new"
else
  install -m 644 "$new" "$cur.wsl-drop-new"
  echo "kept your edited $cur; the new default is in $cur.wsl-drop-new"
fi

echo "== rtw88 driver"
mkdir -p /opt/airdrop-wsl/src
cp -r "$HERE/build-rtw88.sh" "$HERE/patches" /opt/airdrop-wsl/src/
chmod +x /opt/airdrop-wsl/src/build-rtw88.sh
if [ "$REBUILD" = 1 ] || [ "$(cat /opt/airdrop-wsl/rtw88/KERNEL 2>/dev/null)" != "$(uname -r)" ]; then
  /opt/airdrop-wsl/src/build-rtw88.sh
else
  echo "already built for $(uname -r) (use --rebuild to force)"
fi

echo "== scripts, services"
install -m 755 "$HERE/bin/airdrop-ctl" /usr/local/bin/airdrop-ctl
mkdir -p /usr/local/lib/airdrop-wsl
for f in rtw88-load mover status-loop bluez-shim; do
  install -m 755 "$HERE/lib/$f" /usr/local/lib/airdrop-wsl/$f
done
install -m 644 "$HERE/dbus/airdrop-bluez-shim.conf" /etc/dbus-1/system.d/airdrop-bluez-shim.conf
systemctl reload dbus || true
for u in "$HERE"/systemd/*.service; do
  install -m 644 "$u" /etc/systemd/system/
done
systemctl daemon-reload
systemctl enable airdrop-rtw88 airdrop-radio airdrop-receive airdrop-mover airdrop-status airdrop-bluez-shim
systemctl restart airdrop-rtw88 airdrop-mover airdrop-status airdrop-bluez-shim || true
systemctl restart airdrop-radio --no-block
systemctl restart airdrop-receive --no-block

echo "== setup done"
