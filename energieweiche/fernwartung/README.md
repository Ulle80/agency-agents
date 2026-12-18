# Energieweiche Fernwartung (Testpaket)

Ziel: Kundengeräte mit evcc und/oder Home Assistant aus der Ferne warten, **ohne Zugriff auf das Kundennetz**.
Grundlage ist [NetBird](https://netbird.io): Open Source, baut auf WireGuard auf, mit zentraler Verwaltung,
Zugriffsregeln und Setup-Keys. Das Gerät baut die Verbindung selbst nach außen auf, beim Kunden muss
also kein Port im Router freigegeben werden.

| Ordner | Inhalt |
|---|---|
| `geraet/` | `energieweiche-fernwartung`: Skript für jedes Debian-Gerät (Pi, LXC). Installiert NetBird, Firewall, Kunden-Schalter |
| `pi/` | `build-pi-image.sh`: baut aus dem offiziellen evcc-Image ein Pi-Image mit Fernwartung |
| `proxmox/` | `energieweiche-helper.sh`: legt evcc-LXC und/oder Home-Assistant-OS-VM an |
| `docker/` | `compose.yaml` für NAS/Docker (evcc + NetBird), `compose-homeassistant.yaml` mit HA |

## So wird nur das Gerät erreichbar, nicht das Kundennetz

1. **Zugriffsregel in NetBird:** nur Gruppe `admins` → Gruppe `kunden-geraete`, nur benötigte Ports. Kundengeräte sehen sich untereinander nicht.
2. **Keine Routen:** Der Client läuft mit `--disable-server-routes --disable-client-routes --block-lan-access`. Das Gerät kann also kein Router ins LAN werden, selbst wenn das im Dashboard versehentlich eingestellt würde.
3. **Eigene Firewall auf dem Gerät** (`/etc/energieweiche/firewall.nft`): Auf dem VPN-Interface `wt0` sind nur die TCP-Ports 22 (SSH), 443 (evcc über HTTPS), 7070 (evcc), 8123 (Home Assistant) und 9090 (Cockpit) offen. Forwarding vom und zum VPN ist gesperrt, IP-Forwarding ist aus.
4. **Docker-Variante:** evcc teilt sich das Netzwerk nur mit dem NetBird-Container. Über das VPN ist nur evcc erreichbar, das NAS selbst nicht.
5. **Kunden-Schalter:** `sudo energieweiche-fernwartung aus` (oder in Cockpit unter *Dienste* den Dienst `netbird` stoppen). Mit `an` geht die Fernwartung wieder an.

Ehrlicher Hinweis: Wer per SSH als Admin auf dem Gerät ist, kann von dort aus technisch ins LAN, denn evcc muss ja Wallbox und Wechselrichter erreichen. Die Trennung gilt also auf Netzwerkebene. Dazu kommen der Vertrag (AVV, Einwilligung) und der Kunden-Schalter.

## Schritt 1: NetBird einrichten (zum Testen: NetBird Cloud, kostenlos)

Für den Test reicht der kostenlose Cloud-Plan. Später läuft derselbe Aufbau auf einem eigenen Server (kleiner VPS in Deutschland), dann trägt man nur die eigene `MANAGEMENT_URL` ein.

1. Konto anlegen auf https://app.netbird.io
2. **Gruppen** anlegen: `admins` und `kunden-geraete`.
3. **Access Control → Policies:** Die Standardregel *Default* (alle dürfen mit allen) **deaktivieren oder löschen**. Das ist wichtig!
4. Neue Policy *Admin → Kundengeräte*: Quelle `admins`, Ziel `kunden-geraete`, Protokoll TCP, Ports `22, 443, 7070, 8123, 9090`, nur in eine Richtung.
5. **Setup Keys → Create:** Auto-Gruppe `kunden-geraete`, Ablauf z. B. 7 Tage. Für echte Kunden pro Gerät einen eigenen Einmal-Key.
6. NetBird-Client auf deinem Windows-Rechner installieren, anmelden und das Gerät im Dashboard der Gruppe `admins` zuordnen.

## Schritt 2a: Raspberry Pi

1. Image `energieweiche-evcc-rpi-<version>.img.xz` mit dem Raspberry Pi Imager flashen (*Eigenes Image verwenden*).
2. SD-Karte neu einstecken. Unter Windows erscheint die Boot-Partition. Dort `energieweiche.txt` öffnen und `SETUP_KEY` sowie `GERAETENAME` eintragen. `MANAGEMENT_URL` bleibt für die Cloud leer.
3. Pi mit Netzwerkkabel starten. Nach ein bis drei Minuten erscheint er im NetBird-Dashboard. Der Setup-Key wird danach automatisch aus der Datei gelöscht.
4. Test von deinem Rechner (NetBird verbunden): `https://<netbird-ip>/` (evcc) und `https://<netbird-ip>:9090` (Cockpit, Benutzer `admin` / Passwort `admin`, muss beim ersten Login geändert werden).
5. Gegenprobe: Eine andere IP aus dem Netz des Pi (z. B. den Router) über die NetBird-Verbindung anpingen. Das muss scheitern.

Ohne Key in der Datei startet der Pi als normales evcc-Image, die Fernwartung bleibt aus. Nachträglich geht es im Cockpit-Terminal:
`sudo energieweiche-fernwartung registrieren --setup-key <KEY> --name kunde-test-evcc`

Selbst bauen (Linux, root): `sudo ./pi/build-pi-image.sh` (lädt das aktuelle evcc-Image, prüft die Prüfsummen und fügt die Fernwartung ein).

## Schritt 2b: Proxmox

In der Proxmox-Shell (Knoten → *Shell*) als root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Ulle80/agency-agents/main/energieweiche/fernwartung/proxmox/energieweiche-helper.sh)"
```

Solange der Stand noch nicht in `main` übernommen ist, mit dem Branch:

```bash
EW_REF=claude/project-thread-rcr1yn bash -c "$(curl -fsSL https://raw.githubusercontent.com/Ulle80/agency-agents/claude/project-thread-rcr1yn/energieweiche/fernwartung/proxmox/energieweiche-helper.sh)"
```

Das Menü bietet:
- **evcc im LXC** (Debian 13, unprivilegiert, TUN freigegeben). Es installiert evcc aus dem offiziellen APT-Repo und richtet Fernwartung und Firewall ein. Gibst du einen Setup-Key ein, meldet es den Container auch gleich an.
- **Home Assistant OS als VM** (UEFI, lädt das offizielle HAOS-Image). NetBird kommt danach als Add-on dazu, siehe unten.

## Schritt 2c: NAS / Docker

```bash
cd docker
cp .env.example .env      # SETUP_KEY und GERAETENAME eintragen
docker compose up -d      # evcc + NetBird
# oder mit Home Assistant:
docker compose -f compose-homeassistant.yaml up -d
```

- Synology: Falls `/dev/net/tun` fehlt, einmalig per SSH `sudo insmod /lib/modules/tun.ko` (bzw. als geplante Aufgabe beim Start).
- Einschränkung: evcc und HA laufen hier nicht im Host-Netzwerk. Geräte, die nur per Multicast/Broadcast gefunden werden (z. B. SMA Speedwire, mDNS-Erkennung), muss man mit fester IP konfigurieren.

## Home Assistant OS (Pi oder Proxmox-VM)

1. *Einstellungen → Add-ons → Add-on Store → ⋮ → Repositories*: `https://github.com/netbirdio/addon-netbird`
2. Add-on *NetBird* installieren und konfigurieren: `setup_key`, `hostname` (z. B. `kunde-test-ha`), bei eigenem Server zusätzlich `management_url`.
3. Starten. Das Gerät erscheint in der Gruppe `kunden-geraete`. Zugriff über `http://<netbird-ip>:8123`.
4. Unter HAOS greift die Geräte-Firewall dieses Pakets nicht. Die Trennung kommt hier aus der NetBird-Policy (nur Ports 8123/22) und daraus, dass keine Routen freigegeben sind.
5. evcc gibt es für HAOS als offizielles Add-on (`https://github.com/evcc-io/hassio-addon`).

## Getestet

- Geräte-Skript: Installation, Firewall-Regeln, Konfig-Datei mit Windows-Zeilenenden, Aus/An-Schalter (Testcontainer mit systemd, amd64).
- Docker-Paket: evcc läuft im Netzwerk des NetBird-Containers und ist im LAN auf Port 7070 erreichbar, IP-Forwarding ist aus.
- Pi-Image: wird gebaut, Inhalt geprüft. Der Start auf echter Hardware steht noch aus, das ist dein Test.
- Proxmox-Helper: Syntax geprüft (ShellCheck). Ein echter Proxmox-Lauf steht noch aus.
- Die Anmeldung bei NetBird selbst war in der Testumgebung nicht möglich, weil dort kein Zugang zum NetBird-Server bestand.

## Nächste Schritte

- Eigener NetBird-Server auf einem VPS (Domain z. B. `vpn.energieweiche.de`).
- Verwaltungs-Dashboard: Liste aller Kundengeräte mit Online-Status, evcc-/HA-Version, Update- und Backup-Knopf (über die evcc- und HA-Schnittstellen im VPN).
- Vertragsvorlage: AVV und Einwilligung zur Fernwartung.
