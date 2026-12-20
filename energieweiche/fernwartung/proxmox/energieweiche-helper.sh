#!/usr/bin/env bash
# Energieweiche Proxmox-Helper
# Legt auf einem Proxmox-VE-Host (8.x/9.x) Testsysteme fuer die Fernwartung an:
#   1) evcc im LXC-Container (Debian 13) + NetBird + Fernwartungs-Firewall
#   2) Home Assistant OS als VM (NetBird danach als Add-on, siehe README)
#   4) eigener NetBird-Server als LXC (Docker + offizielles NetBird-Setup)
#   5) NetBird + Firewall in einen vorhandenen LXC nachruesten
#   6) Verwaltungs-App als LXC
#
# Aufruf in der Proxmox-Shell (als root):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/Ulle80/agency-agents/main/energieweiche/fernwartung/proxmox/energieweiche-helper.sh)"
# Anderen Git-Stand verwenden: EW_REF=<branch> voranstellen.

set -euo pipefail
# Locale, die es in jedem Container gibt (pct exec reicht LANG des Hosts weiter)
export LANG=C.UTF-8 LC_ALL=C.UTF-8

EW_REF="${EW_REF:-claude/project-thread-rcr1yn}"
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
  pct exec "$ctid" -- bash -c "curl -fsSL '${RAW_BASE}/geraet/energieweiche-fernwartung' -o /usr/local/sbin/energieweiche-fernwartung && curl -fsSL '${RAW_BASE}/geraet/energieweiche-schalter' -o /usr/local/sbin/energieweiche-schalter && chmod 755 /usr/local/sbin/energieweiche-fernwartung /usr/local/sbin/energieweiche-schalter"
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

# ---------------------------------------------------------------- Nachruesten
# NetBird + Fernwartungs-Firewall in einen vorhandenen LXC (z. B. evcc) einbauen.
retrofit_lxc() {
  local items=() id status name ctid conf hostname
  while read -r id status _ name; do
    [ -n "$id" ] && items+=("$id" "${name:-?} (${status})")
  done < <(pct list | awk 'NR>1 {print $1, $2, $3, $NF}')
  [ "${#items[@]}" -gt 0 ] || fail "Keine LXC-Container gefunden."
  ctid="$(whiptail --title "$TITLE" --menu "In welchen Container soll NetBird?" 18 70 8 "${items[@]}" 3>&1 1>&2 2>&3)" || exit 1
  hostname="$(pct config "$ctid" | awk '/^hostname:/ {print $2}')"
  hostname="$(ask "" "Name im NetBird-Dashboard:" "${hostname:-evcc}")"
  ask_netbird
  [ -n "$NB_KEY" ] || fail "Zum Nachruesten wird ein Setup-Key gebraucht."

  pct exec "$ctid" -- true 2>/dev/null || { msg "Starte Container ${ctid} ..."; pct start "$ctid"; sleep 5; }
  pct exec "$ctid" -- bash -c 'command -v apt-get >/dev/null && command -v systemctl >/dev/null' \
    || fail "Container ${ctid} ist kein Debian/Ubuntu mit systemd (z. B. Alpine). Dort bitte manuell einrichten."

  conf="/etc/pve/lxc/${ctid}.conf"
  if ! grep -q 'dev/net/tun' "$conf"; then
    msg "Gebe TUN-Geraet fuer Container ${ctid} frei (Container wird neu gestartet) ..."
    cp "$conf" "/root/lxc-${ctid}.conf.vor-netbird"
    {
      echo "lxc.cgroup2.devices.allow: c 10:200 rwm"
      echo "lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file"
    } >> "$conf"
    pct reboot "$ctid"
    for _ in $(seq 1 30); do pct exec "$ctid" -- test -e /dev/net/tun 2>/dev/null && break; sleep 2; done
  fi

  # Steht der NetBird-Server im selben Heimnetz, loest die FRITZ!Box die eigene MyFRITZ!-Adresse
  # intern oft nicht auf. Dann direkt auf die lokale Server-IP zeigen.
  local nbhost localip
  nbhost="$(echo "$NB_URL" | sed -E 's#^[a-zA-Z]+://##; s#[:/].*$##')"
  localip="$(ask "" "Laeuft der NetBird-Server im selben Netz? Dann seine lokale IP (sonst leer lassen):" "")"
  if [ -n "$localip" ]; then
    pct exec "$ctid" -- bash -c "grep -q ' ${nbhost}\$' /etc/hosts || echo '${localip} ${nbhost}' >> /etc/hosts"
  fi

  msg "Installiere Fernwartung in Container ${ctid} ..."
  pct exec "$ctid" -- bash -c "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates nftables >/dev/null"
  pct exec "$ctid" -- bash -c "curl -fsSL '${RAW_BASE}/geraet/energieweiche-fernwartung' -o /usr/local/sbin/energieweiche-fernwartung && curl -fsSL '${RAW_BASE}/geraet/energieweiche-schalter' -o /usr/local/sbin/energieweiche-schalter && chmod 755 /usr/local/sbin/energieweiche-fernwartung /usr/local/sbin/energieweiche-schalter"
  pct exec "$ctid" -- energieweiche-fernwartung installieren
  pct exec "$ctid" -- env NB_SETUP_KEY="$NB_KEY" NB_MANAGEMENT_URL="$NB_URL" NB_HOSTNAME="$hostname" \
    energieweiche-fernwartung registrieren || fail "Anmeldung fehlgeschlagen. Erreicht der Container die Management-URL?"
  pct exec "$ctid" -- energieweiche-fernwartung status || true
  msg "Fertig. Die bisherige Container-Konfiguration liegt (falls geaendert) unter /root/lxc-${ctid}.conf.vor-netbird"
}

# ---------------------------------------------------------------- Verwaltungs-App LXC
# Web-App zur gemeinsamen Verwaltung aller evcc-/HA-Geraete. Der Container ist selbst ein
# NetBird-Teilnehmer in der Gruppe "admins" (eigener Setup-Key mit Auto-Gruppe admins).
create_admin_app() {
  local ctid hostname storage tstore bridge tpl conf apppw apppw2 nbhost localip ip
  ctid="$(ask "" "Container-ID:" "$(pvesh get /cluster/nextid)")"
  hostname="$(ask "" "Hostname:" "ew-verwaltung")"
  bridge="$(ask "" "Netzwerk-Bridge:" "vmbr0")"
  apppw="$(ask_secret "Passwort fuer die Weboberflaeche der App (mind. 10 Zeichen):")"
  apppw2="$(ask_secret "Passwort wiederholen:")"
  [ "$apppw" = "$apppw2" ] || fail "Passwoerter stimmen nicht ueberein."
  [ "${#apppw}" -ge 10 ] || fail "Passwort zu kurz."
  NB_KEY="$(ask_secret "NetBird Setup-Key mit Auto-Gruppe 'admins' (NICHT kunden-geraete):")"
  [ -n "$NB_KEY" ] || fail "Ohne Setup-Key erreicht die App die Geraete nicht."
  NB_URL="$(ask "" "NetBird Management-URL:" "https://api.netbird.io:443")"
  localip="$(ask "" "Laeuft der NetBird-Server im selben Netz? Dann seine lokale IP (sonst leer lassen):" "")"
  storage="$(pick_storage rootdir)"
  tstore="$(pick_storage vztmpl)"

  pveam update >/dev/null
  tpl="$(pveam available --section system | awk '{print $2}' | grep -E '^debian-13-standard_.*amd64' | sort -V | tail -1)"
  [ -n "$tpl" ] || fail "Kein Debian-13-Template gefunden."
  pveam list "$tstore" | grep -q "$tpl" || pveam download "$tstore" "$tpl"

  msg "Erstelle Container ${ctid} (${hostname}) ..."
  pct create "$ctid" "${tstore}:vztmpl/${tpl}" \
    --hostname "$hostname" --memory 512 --swap 256 --cores 1 \
    --rootfs "${storage}:4" \
    --net0 "name=eth0,bridge=${bridge},ip=dhcp,firewall=0" \
    --unprivileged 1 --features nesting=1 --onboot 1 \
    --tags "energieweiche;verwaltung" --description "Energieweiche Verwaltungs-App (evcc/HA ueber NetBird)"
  conf="/etc/pve/lxc/${ctid}.conf"
  {
    echo "lxc.cgroup2.devices.allow: c 10:200 rwm"
    echo "lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file"
  } >> "$conf"
  pct start "$ctid"
  for _ in $(seq 1 30); do pct exec "$ctid" -- bash -c 'getent hosts deb.debian.org >/dev/null' && break; sleep 2; done

  nbhost="$(echo "$NB_URL" | sed -E 's#^[a-zA-Z]+://##; s#[:/].*$##')"
  [ -n "$localip" ] && pct exec "$ctid" -- bash -c "echo '${localip} ${nbhost}' >> /etc/hosts"

  msg "Installiere App und NetBird ..."
  pct exec "$ctid" -- bash -c "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 openssh-client curl ca-certificates nftables >/dev/null"
  pct exec "$ctid" -- bash -c "curl -fsSL '${RAW_BASE}/geraet/energieweiche-fernwartung' -o /usr/local/sbin/energieweiche-fernwartung && chmod 755 /usr/local/sbin/energieweiche-fernwartung"
  pct exec "$ctid" -- energieweiche-fernwartung installieren --admin
  pct exec "$ctid" -- env NB_SETUP_KEY="$NB_KEY" NB_MANAGEMENT_URL="$NB_URL" NB_HOSTNAME="$hostname" \
    energieweiche-fernwartung registrieren || msg "NetBird-Anmeldung fehlgeschlagen, spaeter: pct exec ${ctid} -- energieweiche-fernwartung registrieren --setup-key <KEY>"

  local app_base="${RAW_BASE%/fernwartung}/verwaltung"
  pct exec "$ctid" -- bash -c "mkdir -p /opt/energieweiche-verwaltung/static /var/lib/energieweiche-verwaltung && \
    curl -fsSL '${app_base}/app.py' -o /opt/energieweiche-verwaltung/app.py && \
    curl -fsSL '${app_base}/static/index.html' -o /opt/energieweiche-verwaltung/static/index.html"
  # Passwort per Datei uebergeben, nicht ueber die Kommandozeile
  printf 'EW_PASSWORT=%s\nEW_LISTEN=0.0.0.0\nEW_PORT=8800\nEW_DATEN=/var/lib/energieweiche-verwaltung\n' "$apppw" \
    | pct exec "$ctid" -- bash -c "umask 077; cat > /etc/energieweiche-verwaltung.env"
  pct exec "$ctid" -- bash -c "cat > /etc/systemd/system/energieweiche-verwaltung.service <<'EOF'
[Unit]
Description=Energieweiche Verwaltungs-App
After=network-online.target netbird.service
Wants=network-online.target

[Service]
EnvironmentFile=/etc/energieweiche-verwaltung.env
ExecStart=/usr/bin/python3 /opt/energieweiche-verwaltung/app.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload && systemctl enable --now energieweiche-verwaltung"
  ip="$(pct exec "$ctid" -- hostname -I | awk '{print $1}')"
  msg "Fertig. App im Heimnetz: http://${ip}:8800"
}

# ---------------------------------------------------------------- NetBird-Server LXC
# Offizielles NetBird-Selbsthosting (getting-started.sh: Traefik + netbird-server + Dashboard)
# in einem Debian-LXC mit Docker. NetBird braucht eine Domain mit gueltigem Zertifikat. Zwei Wege:
#   A) DynDNS + Portfreigabe (TCP 443, UDP 3478): funktioniert im Heimnetz UND von aussen
#   B) DuckDNS + DNS-Challenge: nur Heimnetz, KEINE Portfreigabe noetig
create_netbird_server() {
  local ctid hostname storage tstore bridge tpl conf mode domain email ddtoken ip
  mode="$(whiptail --title "$TITLE" --menu "Wie soll der NetBird-Server erreichbar sein?" 15 78 2 \
    "A" "Heimnetz + von aussen (DynDNS, Portfreigabe 443/TCP + 3478/UDP)" \
    "B" "Nur Heimnetz, ohne Portfreigabe (kostenlose DuckDNS-Domain)" 3>&1 1>&2 2>&3)" || exit 1
  ctid="$(ask "" "Container-ID:" "$(pvesh get /cluster/nextid)")"
  hostname="$(ask "" "Hostname:" "netbird-server")"
  bridge="$(ask "" "Netzwerk-Bridge:" "vmbr0")"
  if [ "$mode" = "A" ]; then
    domain="$(ask "" "Domain des Servers (DynDNS-Name, zeigt auf deine oeffentliche IP), z. B. vpn.meinname.myfritz.net:" "")"
  else
    domain="$(ask "" "DuckDNS-Subdomain (nur der Teil vor .duckdns.org):" "energieweiche-test")"
    domain="${domain%.duckdns.org}.duckdns.org"
    ddtoken="$(ask_secret "DuckDNS-Token (steht auf duckdns.org nach dem Login):")"
    [ -n "$ddtoken" ] || fail "Ohne DuckDNS-Token geht Variante B nicht."
  fi
  # nur den Namen behalten: https://, Pfad, Port und Leerzeichen entfernen
  domain="$(echo "$domain" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s#:[0-9]+$##; s#[[:space:]]##g')"
  [ -n "$domain" ] || fail "Ohne Domain kein NetBird-Server."
  email="$(ask "" "E-Mail fuer Let's Encrypt (Zertifikats-Hinweise):" "")"
  [ -n "$email" ] || fail "Let's Encrypt braucht eine E-Mail-Adresse."
  storage="$(pick_storage rootdir)"
  tstore="$(pick_storage vztmpl)"

  msg "Suche aktuelles Debian-13-Template ..."
  pveam update >/dev/null
  tpl="$(pveam available --section system | awk '{print $2}' | grep -E '^debian-13-standard_.*amd64' | sort -V | tail -1)"
  [ -n "$tpl" ] || fail "Kein Debian-13-Template gefunden."
  pveam list "$tstore" | grep -q "$tpl" || pveam download "$tstore" "$tpl"

  msg "Erstelle Container ${ctid} (${hostname}) ..."
  pct create "$ctid" "${tstore}:vztmpl/${tpl}" \
    --hostname "$hostname" --memory 2048 --swap 512 --cores 2 \
    --rootfs "${storage}:10" \
    --net0 "name=eth0,bridge=${bridge},ip=dhcp,firewall=0" \
    --unprivileged 1 --features nesting=1,keyctl=1 --onboot 1 \
    --tags "energieweiche;netbird" --description "Energieweiche: NetBird-Server (${domain})"
  pct start "$ctid"
  msg "Warte auf Netzwerk im Container ..."
  for _ in $(seq 1 30); do
    pct exec "$ctid" -- bash -c 'getent hosts deb.debian.org >/dev/null' && break
    sleep 2
  done
  ip="$(pct exec "$ctid" -- hostname -I | awk '{print $1}')"

  if [ "$mode" = "B" ]; then
    msg "Setze ${domain} auf die Heimnetz-Adresse ${ip} ..."
    local sub="${domain%.duckdns.org}" res
    res="$(curl -fsS "https://www.duckdns.org/update?domains=${sub}&token=${ddtoken}&ip=${ip}" || true)"
    [ "$res" = "OK" ] || fail "DuckDNS-Aktualisierung fehlgeschlagen (Antwort: ${res:-keine}). Subdomain und Token pruefen."
  fi

  msg "Installiere Docker (offizielles Skript von get.docker.com) ..."
  pct exec "$ctid" -- bash -c "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates jq openssl iproute2 >/dev/null"
  pct exec "$ctid" -- bash -c "curl -fsSL https://get.docker.com | sh >/dev/null"

  msg "Installiere NetBird-Server (offizielles getting-started.sh) ..."
  pct exec "$ctid" -- bash -c "mkdir -p /opt/netbird && cd /opt/netbird && curl -fsSL -o getting-started.sh https://github.com/netbirdio/netbird/releases/latest/download/getting-started.sh"
  pct exec "$ctid" -- env NETBIRD_DOMAIN="$domain" NETBIRD_LETSENCRYPT_EMAIL="$email" NETBIRD_NON_INTERACTIVE=true \
    bash -c "cd /opt/netbird && bash getting-started.sh </dev/null >install.log 2>&1; rc=\$?; tail -n 25 install.log; exit \$rc" \
    || fail "NetBird-Setup fehlgeschlagen, ganzes Protokoll: pct exec ${ctid} -- cat /opt/netbird/install.log"

  if [ "$mode" = "B" ]; then
    msg "Stelle Zertifikat auf DNS-Challenge (DuckDNS) um ..."
    pct exec "$ctid" -- bash -c "cd /opt/netbird && \
      sed -i 's#\"--certificatesresolvers.letsencrypt.acme.tlschallenge=true\"#\"--certificatesresolvers.letsencrypt.acme.dnschallenge=true\"\n      - \"--certificatesresolvers.letsencrypt.acme.dnschallenge.provider=duckdns\"#' docker-compose.yml && \
      printf 'services:\n  traefik:\n    environment:\n      DUCKDNS_TOKEN: \"%s\"\n' '${ddtoken}' > docker-compose.override.yml && \
      chmod 600 docker-compose.override.yml && \
      docker compose up -d --force-recreate traefik"
    msg "Das Zertifikat kommt in 1-2 Minuten. Im Router ggf. DNS-Rebind-Schutz fuer ${domain} ausnehmen (FRITZ!Box: Heimnetz > Netzwerk > Netzwerkeinstellungen)."
  else
    msg "Portfreigaben im Router auf ${ip} einrichten: TCP 443 und UDP 3478. Ohne diese gibt es kein Zertifikat."
  fi

  msg "Fertig. Dashboard: https://${domain}  (beim ersten Aufruf Admin-Konto anlegen)"
  msg "Management-URL fuer Geraete: https://${domain}:443"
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

choice="$(whiptail --title "$TITLE" --menu "Was soll angelegt werden?" 17 74 6 \
  "1" "evcc im LXC-Container + NetBird" \
  "2" "Home Assistant OS als VM" \
  "3" "evcc-LXC und HAOS-VM" \
  "4" "Eigener NetBird-Server als LXC (statt NetBird Cloud)" \
  "5" "NetBird in vorhandenen LXC nachruesten (z. B. evcc)" \
  "6" "Verwaltungs-App (alle evcc/HA gemeinsam verwalten)" 3>&1 1>&2 2>&3)" || exit 1

case "$choice" in
  1) create_evcc_lxc ;;
  2) create_haos_vm ;;
  3) create_evcc_lxc; create_haos_vm ;;
  4) create_netbird_server ;;
  5) retrofit_lxc ;;
  6) create_admin_app ;;
esac
