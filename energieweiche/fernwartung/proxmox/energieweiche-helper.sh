#!/usr/bin/env bash
# Energieweiche Proxmox-Helper
# Legt auf einem Proxmox-VE-Host (8.x/9.x) Testsysteme fuer die Fernwartung an:
#   1) evcc im LXC-Container (Debian 13) + NetBird + Fernwartungs-Firewall
#   2) Home Assistant OS als VM (NetBird danach als Add-on, siehe README)
#
# Aufruf in der Proxmox-Shell (als root):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/Ulle80/agency-agents/main/energieweiche/fernwartung/proxmox/energieweiche-helper.sh)"
# Anderen Git-Stand verwenden: EW_REF=<branch> voranstellen.

set -euo pipefail

EW_REF="${EW_REF:-main}"
RAW_BASE="https://raw.githubusercontent.com/Ulle80/agency-agents/${EW_REF}/energieweiche/fernwartung"
TITLE="Energieweiche Fernwartung"

msg()  { echo -e "\e[1;36m==>\e[0m $*"; }
fail() { echo -e "\e[1;31mFEHLER:\e[0m $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "Bitte als root in der Proxmox-Shell ausfuehren."
if ! command -v pct >/dev/null || ! command -v qm >/dev/null; then fail "Das ist kein Proxmox-VE-Host."; fi
command -v whiptail >/dev/null || fail "whiptail fehlt (apt install whiptail)."

ask() { # ask <titel> <frage> <vorgabe>
  whiptail --title "$TITLE" --inputbox "$2" 10 70 "$3" 3>&1 1>&2 2>&3 || exit 1
}
ask_secret() {
  whiptail --title "$TITLE" --passwordbox "$1" 10 70 3>&1 1>&2 2>&3 || exit 1
}

pick_storage() { # pick_storage <content-typ>
  local content="$1" items=() name type avail
  while read -r name type _ _ _ avail _; do
    items+=("$name" "${type}, frei $((avail / 1024 / 1024)) GB")
  done < <(pvesm status -content "$content" 2>/dev/null | awk 'NR>1')
  [ "${#items[@]}" -gt 0 ] || fail "Kein Speicher mit Inhaltstyp '${content}' gefunden."
  if [ "${#items[@]}" -eq 2 ]; then echo "${items[0]}"; return; fi
  whiptail --title "$TITLE" --menu "Speicher fuer ${content} waehlen:" 16 70 6 "${items[@]}" 3>&1 1>&2 2>&3 || exit 1
}

ask_netbird() {
  NB_KEY="$(ask_secret "NetBird Setup-Key (leer lassen = Fernwartung spaeter einrichten):")"
  NB_URL="$(ask "" "NetBird Management-URL (Standard = NetBird Cloud):" "https://api.netbird.io:443")"
}

# ---------------------------------------------------------------- evcc LXC
create_evcc_lxc() {
  local ctid hostname storage tstore bridge mem disk tpl conf
  ctid="$(ask "" "Container-ID:" "$(pvesh get /cluster/nextid)")"
  hostname="$(ask "" "Hostname (so erscheint er auch in NetBird):" "test-evcc")"
  bridge="$(ask "" "Netzwerk-Bridge:" "vmbr0")"
  mem="$(ask "" "Arbeitsspeicher in MB:" "1024")"
  disk="$(ask "" "Festplatte in GB:" "8")"
  storage="$(pick_storage rootdir)"
  tstore="$(pick_storage vztmpl)"
  ask_netbird

  msg "Suche aktuelles Debian-13-Template ..."
  pveam update >/dev/null
  tpl="$(pveam available --section system | awk '{print $2}' | grep -E '^debian-13-standard_.*amd64' | sort -V | tail -1)"
  [ -n "$tpl" ] || fail "Kein Debian-13-Template gefunden."
  pveam list "$tstore" | grep -q "$tpl" || pveam download "$tstore" "$tpl"

  msg "Erstelle Container ${ctid} (${hostname}) ..."
  pct create "$ctid" "${tstore}:vztmpl/${tpl}" \
    --hostname "$hostname" --memory "$mem" --swap 512 --cores 1 \
    --rootfs "${storage}:${disk}" \
    --net0 "name=eth0,bridge=${bridge},ip=dhcp,firewall=0" \
    --unprivileged 1 --features nesting=1 --onboot 1 \
    --tags "energieweiche;evcc" --description "Energieweiche Testsystem: evcc + NetBird"

  # TUN-Geraet fuer den VPN-Client im Container freigeben
  conf="/etc/pve/lxc/${ctid}.conf"
  {
    echo "lxc.cgroup2.devices.allow: c 10:200 rwm"
    echo "lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file"
  } >> "$conf"

  pct start "$ctid"
  msg "Warte auf Netzwerk im Container ..."
  for _ in $(seq 1 30); do
    pct exec "$ctid" -- bash -c 'getent hosts deb.debian.org >/dev/null' && break
    sleep 2
  done

  msg "Installiere Grundpakete, evcc und Fernwartung ..."
  pct exec "$ctid" -- bash -c "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates nftables >/dev/null"
  pct exec "$ctid" -- bash -c "curl -fsSL '${RAW_BASE}/geraet/energieweiche-fernwartung' -o /usr/local/sbin/energieweiche-fernwartung && chmod 755 /usr/local/sbin/energieweiche-fernwartung"
  pct exec "$ctid" -- energieweiche-fernwartung evcc-installieren
  pct exec "$ctid" -- energieweiche-fernwartung installieren

  if [ -n "$NB_KEY" ]; then
    msg "Melde Container bei NetBird an ..."
    pct exec "$ctid" -- env NB_SETUP_KEY="$NB_KEY" NB_MANAGEMENT_URL="$NB_URL" NB_HOSTNAME="$hostname" \
      energieweiche-fernwartung registrieren || msg "Anmeldung fehlgeschlagen, spaeter erneut: pct exec ${ctid} -- energieweiche-fernwartung registrieren --setup-key <KEY>"
  fi

  local ip
  ip="$(pct exec "$ctid" -- hostname -I | awk '{print $1}')"
  msg "Fertig. evcc im LAN: http://${ip}:7070"
  pct exec "$ctid" -- energieweiche-fernwartung status || true
}

# ---------------------------------------------------------------- HAOS VM
create_haos_vm() {
  local vmid name storage bridge mem disk ver url tmp
  vmid="$(ask "" "VM-ID:" "$(pvesh get /cluster/nextid)")"
  name="$(ask "" "VM-Name:" "test-homeassistant")"
  bridge="$(ask "" "Netzwerk-Bridge:" "vmbr0")"
  mem="$(ask "" "Arbeitsspeicher in MB:" "4096")"
  disk="$(ask "" "Festplatte in GB:" "32")"
  storage="$(pick_storage images)"

  ver="$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/home-assistant/operating-system/releases/latest 2>/dev/null | sed 's#.*/##')" || true
  ver="$(ask "" "Home-Assistant-OS-Version:" "${ver:-18.4}")"
  url="https://github.com/home-assistant/operating-system/releases/download/${ver}/haos_ova-${ver}.qcow2.xz"

  tmp="$(mktemp -d)"
  msg "Lade HAOS ${ver} ..."
  curl -fSL --progress-bar -o "${tmp}/haos.qcow2.xz" "$url"
  unxz "${tmp}/haos.qcow2.xz"

  msg "Erstelle VM ${vmid} (${name}) ..."
  qm create "$vmid" --name "$name" --machine q35 --bios ovmf --ostype l26 \
    --cores 2 --memory "$mem" --cpu host --agent enabled=1 \
    --net0 "virtio,bridge=${bridge}" --scsihw virtio-scsi-pci \
    --onboot 1 --tags "energieweiche;homeassistant" \
    --description "Energieweiche Testsystem: Home Assistant OS"
  qm set "$vmid" --efidisk0 "${storage}:0,efitype=4m,pre-enrolled-keys=0" >/dev/null
  qm set "$vmid" --scsi0 "${storage}:0,import-from=${tmp}/haos.qcow2,discard=on,ssd=1" >/dev/null
  qm set "$vmid" --boot order=scsi0 >/dev/null
  qm resize "$vmid" scsi0 "${disk}G" >/dev/null
  rm -rf "$tmp"
  qm start "$vmid"
  msg "Fertig. Home Assistant startet (erste Einrichtung dauert einige Minuten): http://<VM-IP>:8123"
  msg "Danach NetBird-Add-on einrichten, siehe README Abschnitt 'Home Assistant'."
}

choice="$(whiptail --title "$TITLE" --menu "Was soll angelegt werden?" 14 70 3 \
  "1" "evcc im LXC-Container + NetBird (empfohlen)" \
  "2" "Home Assistant OS als VM" \
  "3" "Beides" 3>&1 1>&2 2>&3)" || exit 1

case "$choice" in
  1) create_evcc_lxc ;;
  2) create_haos_vm ;;
  3) create_evcc_lxc; create_haos_vm ;;
esac
