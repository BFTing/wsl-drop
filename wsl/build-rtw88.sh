#!/bin/bash
# Build the rtw88 RTL8811AU/8821AU driver (rtw88_8821au) for the running WSL2
# kernel, with two patches (see patches/):
#   0001  embed rtw8821a_fw.bin in the module: WSL2's kernel firmware loader
#         looks in the utility VM's root, never the distro's /lib/firmware
#   0002  reset firmware left running on the chip ("warm" after a Windows boot
#         or a WSL restart), which otherwise fails with "failed to validate firmware"
# Output: /opt/airdrop-wsl/rtw88/*.ko and KERNEL (the version they match).
# Takes 15-30 minutes the first time (builds all kernel modules once so the
# symbol versions match Microsoft's kernel exactly).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
KVER=$(uname -r)              # e.g. 6.18.33.1-microsoft-standard-WSL2
BASE=${KVER%%-*}              # e.g. 6.18.33.1
SRC=${SRC:-/var/cache/airdrop-wsl/WSL2-Linux-Kernel-$BASE}
OUT=/opt/airdrop-wsl/rtw88
R=drivers/net/wireless/realtek/rtw88
FW_URL=https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/rtw88/rtw8821a_fw.bin
# sha256 of the firmware version this was tested with (42.4.0); if linux-firmware
# ships a new one, check it works and update this (or set FW_SHA256)
FW_SHA256=${FW_SHA256:-4693ece655044d96f81bd3f3e8db14dc352b493219c4fd0a75788a6fbd9eac3c}
export DEBIAN_FRONTEND=noninteractive

echo "== build deps"
apt-get update -qq
apt-get install -y -qq build-essential flex bison libssl-dev libelf-dev bc dwarves \
  git python3 cpio kmod xxd curl >/dev/null

echo "== kernel source for $BASE"
if [ ! -d "$SRC/.git" ]; then
  TAG="linux-msft-wsl-$BASE"
  git ls-remote --exit-code --tags https://github.com/microsoft/WSL2-Linux-Kernel "refs/tags/$TAG" >/dev/null \
    || { echo "no WSL2-Linux-Kernel tag $TAG for this kernel" >&2; exit 1; }
  mkdir -p "$(dirname "$SRC")"
  git clone -q --depth 1 --branch "$TAG" https://github.com/microsoft/WSL2-Linux-Kernel "$SRC"
fi
cd "$SRC"
git checkout -q -- $R            # start from pristine driver sources
rm -f $R/rtw8821a_fw_blob.h

echo "== config: running kernel's config + rtw88 8821AU as modules"
zcat /proc/config.gz > .config
scripts/config --module RTW88 --module RTW88_CORE --module RTW88_USB --module RTW88_88XXA \
               --module RTW88_8821A --module RTW88_8821AU
make olddefconfig >/dev/null
grep -q '^CONFIG_RTW88_8821AU=m' .config

echo "== build kernel modules (long; needed for matching Module.symvers)"
if [ ! -f Module.symvers ] || [ ! -f vmlinux ]; then
  make -j"$(nproc)" vmlinux >/dev/null
  make -j"$(nproc)" modules >/dev/null
fi

echo "== firmware -> C array"
FW=$(mktemp -d)/rtw8821a_fw.bin
curl -fsSL -o "$FW" "$FW_URL"
echo "$FW_SHA256  $FW" | sha256sum -c --quiet - \
  || { echo "rtw8821a_fw.bin checksum mismatch (upstream changed it?), refusing to embed" >&2; exit 1; }
( cd "$(dirname "$FW")" && xxd -i -n rtw8821a_fw_blob rtw8821a_fw.bin ) \
  | sed 's/^unsigned char/static const unsigned char/; s/^unsigned int/static const unsigned int/' \
  > $R/rtw8821a_fw_blob.h

echo "== patches"
for p in "$HERE"/patches/*.patch; do
  echo "   $(basename "$p")"
  git apply "$p"
done

echo "== build rtw88"
make -j"$(nproc)" M=$R modules >/dev/null

echo "== install to $OUT"
mkdir -p "$OUT"
for m in rtw88_core rtw88_usb rtw88_88xxa rtw88_8821a rtw88_8821au; do
  cp $R/$m.ko "$OUT/"
done
echo "$KVER" > "$OUT/KERNEL"
ls -l "$OUT"

# The source tree is ~15 GB after a full module build and is only needed to
# build again, which after a kernel update needs a new tree anyway.
if [ "${KEEP_SRC:-0}" != 1 ]; then
  echo "== removing build tree $SRC (set KEEP_SRC=1 to keep it)"
  cd /
  rm -rf "$SRC"
  fstrim -v / 2>/dev/null || true   # let a later .vhdx compact reclaim the space
fi
echo "== done"
