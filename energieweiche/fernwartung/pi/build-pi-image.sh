#!/usr/bin/env bash
# Baut das Energieweiche-Testimage fuer den Raspberry Pi (3/4/5, Zero 2 W):
# offizielles evcc-Linux-Image (Armbian + Cockpit + Caddy) + NetBird-Client + Fernwartungs-Firewall.
#
# Braucht: Linux, root, curl, unzip, xz, losetup, mtools (mcopy), python3
# Aufruf:  sudo ./build-pi-image.sh [ausgabe-ordner]
# Ergebnis: energieweiche-evcc-rpi-<evcc-version>.img.xz (+ .sha256)

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
GERAET="${HERE}/../geraet"
OUT="${1:-${HERE}/out}"
WORK="$(mktemp -d /tmp/ew-pi.XXXXXX)"
NETBIRD_VERSION="${NETBIRD_VERSION:-0.85.2}"
EVCC_IMG_URL="https://github.com/evcc-io/images/releases/latest/download/evcc_raspberry-pi.img.zip"
EVCC_SHA_URL="https://github.com/evcc-io/images/releases/latest/download/evcc_raspberry-pi.img.sha"
NB_BASE="https://github.com/netbirdio/netbird/releases/download/v${NETBIRD_VERSION}"
MNT="${WORK}/root"

cleanup() {
  mountpoint -q "$MNT" && umount "$MNT"
  rm -rf "$WORK"
}
trap cleanup EXIT

[ "$(id -u)" -eq 0 ] || { echo "Bitte mit sudo ausfuehren."; exit 1; }
for t in curl unzip xz losetup mcopy python3 sha256sum; do
  command -v "$t" >/dev/null || { echo "Werkzeug fehlt: $t"; exit 1; }
done
mkdir -p "$OUT" "$MNT"

echo "==> Lade evcc-Image ..."
curl -fsSL -o "${WORK}/evcc.zip" "$EVCC_IMG_URL"
curl -fsSL -o "${WORK}/evcc.sha" "$EVCC_SHA_URL"
unzip -q -o "${WORK}/evcc.zip" -d "${WORK}/img"
IMG="$(ls "${WORK}"/img/*.img)"
expected="$(awk '{print $1}' "${WORK}/evcc.sha")"
actual="$(sha256sum "$IMG" | awk '{print $1}')"
[ "$expected" = "$actual" ] || { echo "Pruefsumme evcc-Image falsch"; exit 1; }
EVCC_VER="$(basename "$IMG" | sed -n 's/^evcc_\(.*\)_rpi\.img$/\1/p')"
EVCC_VER="${EVCC_VER:-unbekannt}"
echo "    evcc-Image ${EVCC_VER}, Pruefsumme ok"

echo "==> Lade NetBird ${NETBIRD_VERSION} (arm64) ..."
nbfile="netbird_${NETBIRD_VERSION}_linux_arm64.tar.gz"
curl -fsSL -o "${WORK}/${nbfile}" "${NB_BASE}/${nbfile}"
curl -fsSL -o "${WORK}/nb-checksums.txt" "${NB_BASE}/netbird_${NETBIRD_VERSION}_checksums.txt"
(cd "$WORK" && grep " ${nbfile}\$" nb-checksums.txt | sha256sum -c --quiet -)
tar -xzf "${WORK}/${nbfile}" -C "$WORK" netbird

# Partitionstabelle (MBR) lesen: 1 = FAT-Boot, 2 = ext4-Root
read -r BOOT_OFF ROOT_OFF ROOT_SIZE < <(python3 - "$IMG" <<'EOF'
import struct, sys
mbr = open(sys.argv[1], 'rb').read(512)
parts = []
for i in range(4):
    e = mbr[446 + 16*i: 462 + 16*i]
    start, count = struct.unpack('<II', e[8:16])
    if count:
        parts.append((e[4], start * 512, count * 512))
boot = next(p for p in parts if p[0] in (0x0b, 0x0c))
root = next(p for p in parts if p[0] == 0x83)
print(boot[1], root[1], root[2])
EOF
)

echo "==> Root-Dateisystem anpassen ..."
mount -o loop,offset="$ROOT_OFF",sizelimit="$ROOT_SIZE" "$IMG" "$MNT"
EW_ROOT="$MNT" bash "${GERAET}/energieweiche-fernwartung" image-vorbereiten "${WORK}/netbird"
umount "$MNT"

echo "==> Konfigurationsdatei auf die Boot-Partition legen ..."
mcopy -o -i "${IMG}@@${BOOT_OFF}" "${GERAET}/energieweiche.txt" ::energieweiche.txt
mdir -i "${IMG}@@${BOOT_OFF}" ::energieweiche.txt >/dev/null

NAME="energieweiche-evcc-rpi-${EVCC_VER}"
echo "==> Komprimieren (dauert einige Minuten) ..."
xz -T0 -6 -c "$IMG" > "${OUT}/${NAME}.img.xz"
(cd "$OUT" && sha256sum "${NAME}.img.xz" > "${NAME}.img.xz.sha256")
echo "Fertig: ${OUT}/${NAME}.img.xz"
