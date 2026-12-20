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
3. **Eigene Firewall direkt am VPN-Interface** (`/etc/energieweiche/firewall.nft`, nftables `netdev ingress` an `wt0`): Über das VPN kommen nur ICMP und die TCP-Ports 22 (SSH), 443 (evcc über HTTPS), 7070 (evcc), 8123 (Home Assistant) und 9090 (Cockpit) herein, und das nur an Adressen im NetBird-Netz (100.64.0.0/10). Pakete an Adressen im Kundennetz werden schon am Interface verworfen. Zusätzlich ist IP-Forwarding aus.
   Warum am Interface und nicht in einer normalen input-Kette: NetBird trägt in fremde input/forward-Ketten eigene „accept“-Regeln für `wt0` ein (für firewalld/ufw) und würde sie damit aushebeln. Das hat der erste Test am Pi gezeigt.
4. **Docker-Variante:** evcc teilt sich das Netzwerk nur mit dem NetBird-Container. Über das VPN ist nur evcc erreichbar, das NAS selbst nicht.
5. **Kunden-Schalter:** Webseite `http://<geraet-ip>:8090` im Heimnetz (Handy oder PC), ein Knopf *Fernwartung ausschalten* bzw. *einschalten*. Siehe Abschnitt [Kunden-Schalter](#kunden-schalter). Alternativ im Terminal `sudo energieweiche-fernwartung aus` bzw. `an`.

Ehrlicher Hinweis: Wer per SSH als Admin auf dem Gerät ist, kann von dort aus technisch ins LAN, denn evcc muss ja Wallbox und Wechselrichter erreichen. Die Trennung gilt also auf Netzwerkebene. Dazu kommen der Vertrag (AVV, Einwilligung) und der Kunden-Schalter.

## Schritt 1: NetBird einrichten (zum Testen: NetBird Cloud, kostenlos)

Für den Test reicht der kostenlose Cloud-Plan. Später läuft derselbe Aufbau auf einem eigenen Server (kleiner VPS in Deutschland), dann trägt man nur die eigene `MANAGEMENT_URL` ein.

1. Konto anlegen auf https://app.netbird.io
2. **Gruppen** anlegen: `admins` und `kunden-geraete`.
3. **Access Control → Policies:** Die Standardregel *Default* (alle dürfen mit allen) **deaktivieren oder löschen**. Das ist wichtig!
4. Neue Policy *Admin → Kundengeräte*: Quelle `admins`, Ziel `kunden-geraete`, Protokoll TCP, Ports `22, 443, 7070, 8123, 9090`, nur in eine Richtung.
5. **Setup Keys → Create:** Auto-Gruppe `kunden-geraete`, Ablauf z. B. 7 Tage. Für echte Kunden pro Gerät einen eigenen Einmal-Key.
6. NetBird-Client auf deinem Windows-Rechner installieren, anmelden und das Gerät im Dashboard der Gruppe `admins` zuordnen.

### Alternative: eigener NetBird-Server auf Proxmox

Statt der Cloud kann der NetBird-Server als LXC auf deinem Proxmox laufen. Das geht über Menüpunkt **4** im Proxmox-Helper (siehe Schritt 2b). Er installiert Docker und das offizielle NetBird-Setup (Traefik, NetBird-Server, Dashboard). Der Container bekommt 2 Kerne, 2 GB RAM und 10 GB Speicher.

NetBird braucht immer eine **Domain mit gültigem Zertifikat**, eine nackte IP-Adresse reicht nicht. Deshalb fragt das Skript, welche von zwei Varianten du willst:

| | A: Heimnetz + von außen | B: nur Heimnetz |
|---|---|---|
| Wofür | Testgeräte auch außerhalb, z. B. bei Familie | Pi und Proxmox im eigenen Netz |
| Domain | DynDNS-Name, der auf deine öffentliche IP zeigt (MyFRITZ!, DuckDNS, DynDNS des Providers) | kostenlose Subdomain bei [duckdns.org](https://www.duckdns.org). Das Skript stellt sie auf die Heimnetz-IP des Containers |
| Router | Portfreigabe auf den Container: **TCP 443** und **UDP 3478** | keine Portfreigabe |
| Zertifikat | Let's Encrypt über Port 443 | Let's Encrypt über DNS-Challenge (DuckDNS-Token) |

So richtest du die Portfreigabe bei einer FRITZ!Box ein (Variante A): *Internet → Freigaben → Portfreigaben → Gerät für Freigaben hinzufügen*. Dort den NetBird-Container wählen und zwei Freigaben anlegen: TCP 443 und UDP 3478. Für den DynDNS-Namen trägst du unter *Internet → Freigaben → DynDNS* deinen Anbieter ein oder nutzt die MyFRITZ!-Adresse.

Wichtig für Variante A: Hat dein Anschluss **DS-Lite** (keine eigene öffentliche IPv4-Adresse, häufig bei Kabel und Glasfaser), sind Portfreigaben über IPv4 nicht möglich. Dann nimm Variante B oder später den VPS.

Wichtig für Variante B: Viele Router blockieren Domains, die auf eine Heimnetz-Adresse zeigen (DNS-Rebind-Schutz). Bei der FRITZ!Box trägst du die Domain unter *Heimnetz → Netzwerk → Netzwerkeinstellungen → DNS-Rebind-Schutz* als Ausnahme ein.

Falls `netbird-server` ständig neu startet und im Protokoll `could not initialize geolocation service ... pkgs.netbird.io ... 0.0.0.0` steht, blockiert ein DNS-Filter (Pi-hole, AdGuard, Router-Filter) die Adresse `pkgs.netbird.io`. Dann `pkgs.netbird.io` dort freigeben oder dem Container einen anderen DNS-Server geben: `pct set <ID> --nameserver 9.9.9.9 && pct reboot <ID>`.

Wenn das Dashboard „Unauthenticated“ meldet, läuft meist `netbird-server` nicht. Das zeigt `pct exec <ID> -- bash -c "cd /opt/netbird && docker compose ps"`. Nach einem Reset hilft außerdem ein privates Browserfenster.

Danach geht es so weiter:
1. `https://<deine-domain>` öffnen und beim ersten Aufruf das Admin-Konto anlegen.
2. Gruppen, Policy und Setup-Key wie oben in den Punkten 2 bis 5 einrichten.
3. Als Management-URL überall `https://<deine-domain>:443` eintragen: in `energieweiche.txt` (Pi), im Proxmox-Helper, in der `.env` (Docker) und im HA-Add-on (`management_url` und `admin_url`).
4. Den NetBird-Client auf deinem Rechner mit derselben URL verbinden (in den Client-Einstellungen *Management URL* ändern).

Für echte Kunden später lieber einen kleinen VPS nutzen. Er hat eine feste IP, und dein Heimnetz ist dann nicht der Knotenpunkt.

## Schritt 2a: Raspberry Pi

1. Image `energieweiche-evcc-rpi-<version>.img.xz` mit dem Raspberry Pi Imager flashen (*Eigenes Image verwenden*).
2. SD-Karte neu einstecken. Unter Windows erscheint die Boot-Partition. Dort `energieweiche.txt` öffnen und `SETUP_KEY` sowie `GERAETENAME` eintragen, optional `SCHALTER_PIN`. `MANAGEMENT_URL` bleibt für die Cloud leer.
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
- **Eigener NetBird-Server als LXC**, siehe oben „Alternative: eigener NetBird-Server auf Proxmox“.

## Nachrüsten: vorhandener Proxmox mit evcc-LXC und Home-Assistant-VM

**evcc-LXC:** Proxmox-Helper starten, Menüpunkt **5 „NetBird in vorhandenen LXC nachrüsten“**. Das Skript
- fragt, welcher Container, den Namen im Dashboard, den Setup-Key und die Management-URL,
- gibt bei Bedarf das TUN-Gerät frei (der Container startet dann einmal neu; die alte Konfiguration wird unter `/root/lxc-<ID>.conf.vor-netbird` gesichert),
- trägt auf Wunsch die lokale IP des NetBird-Servers ein (wenn der Server im selben Netz steht),
- installiert NetBird und die Firewall und meldet den Container an.
evcc selbst bleibt unverändert. Voraussetzung ist ein Debian- oder Ubuntu-Container (so sind z. B. die evcc-LXC der Proxmox-Community-Skripte aufgebaut).

**Home-Assistant-VM (HAOS):** NetBird läuft dort als Add-on, siehe Abschnitt „Home Assistant OS“ unten. Mit eigenem Server zusätzlich `management_url: https://<domain>:443` und `admin_url: https://<domain>` setzen.

**Server im selben Heimnetz:** Wenn Geräte die MyFRITZ!-Adresse im Heimnetz nicht auflösen können, am besten im eigenen DNS (z. B. Pi-hole: *Local DNS → DNS Records*, AdGuard Home: *DNS-Umschreibungen*) einen Eintrag `<domain> → <lokale IP des NetBird-Servers>` anlegen. Dann gilt das für alle Geräte, auch für die HA-VM.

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

## Kunden-Schalter

Ab Version 0.4.0 hat jedes Gerät (Pi-Image, evcc-LXC) eine kleine Schalterseite:

- Aufruf im Heimnetz: `http://<ip-des-geraets>:8090`. Sie zeigt, ob die Fernwartung an ist, und hat einen großen Knopf zum Aus- bzw. Einschalten.
- **Ausschalten wirkt sofort** (NetBird wird getrennt und deaktiviert) und **bleibt auch nach einem Neustart aus**. Ab dann ist das Gerät für Energieweiche nicht mehr erreichbar. evcc läuft normal weiter.
- **Nur aus dem Heimnetz erreichbar.** Port 8090 ist in der Geräte-Firewall am VPN nicht freigegeben, und die Seite weist zusätzlich alle Anfragen aus dem NetBird-Netz ab. Energieweiche kann den Schalter also nicht aus der Ferne bedienen.
- **Optionale PIN**, damit z. B. Gäste im WLAN nicht schalten: in `energieweiche.txt` `SCHALTER_PIN=` eintragen (wird beim ersten Start übernommen und aus der Datei gelöscht) oder später `sudo energieweiche-fernwartung schalter-pin 1234` (ohne PIN: entfernen). Nach 5 falschen PINs sperrt die Seite bis zum Neustart des Dienstes.
- **Protokoll** mit Zeitstempel (`/var/lib/energieweiche/schalter.log`), auch für `aus`/`an` im Terminal. Die letzten Einträge stehen auf der Seite und dienen beiden Seiten als Nachweis.
- Technik: Python-Standardbibliothek, Dienst `energieweiche-schalter`, keine Abhängigkeiten.

Tipp für die Übergabe: Die Adresse als QR-Code-Aufkleber aufs Gerät kleben und im Router eine feste IP für das Gerät vergeben.

## Getestet

- Firewall (v0.2.0): Testpakete in ein `wt0`-Interface eingespeist. Erlaubter Port kommt durch, gesperrter Port und Ziel im Kundennetz werden verworfen.
- Kunden-Schalter (0.4.0): Seite, Aus/An, PIN richtig/falsch, Sperre nach 5 Fehlversuchen, Anfrage aus dem NetBird-Netz abgewiesen (403), Protokoll, Einbau ins Image.
- Geräte-Skript: Installation, Firewall-Regeln, Konfig-Datei mit Windows-Zeilenenden, Aus/An-Schalter (Testcontainer mit systemd, amd64).
- Docker-Paket: evcc läuft im Netzwerk des NetBird-Containers und ist im LAN auf Port 7070 erreichbar, IP-Forwarding ist aus.
- Pi-Image: wird gebaut, Inhalt geprüft. Der Start auf echter Hardware steht noch aus, das ist dein Test.
- Proxmox-Helper: Syntax geprüft (ShellCheck). Ein echter Proxmox-Lauf steht noch aus.
- NetBird-Server: Das offizielle Setup läuft unbeaufsichtigt durch und startet alle Container. Die Umstellung auf die DuckDNS-Challenge ergibt eine gültige Compose-Konfiguration. Ein echtes Zertifikat und die Anmeldung waren in der Testumgebung nicht möglich, weil der Server dort keinen Internetzugang hatte.
- Die Anmeldung bei NetBird selbst war in der Testumgebung nicht möglich, weil dort kein Zugang zum NetBird-Server bestand.

## Verwaltungs-App

Alle Geräte gemeinsam verwalten (evcc und Home Assistant, Bulk-Aktionen): siehe [`../verwaltung/README.md`](../verwaltung/README.md), Installation über Menüpunkt **6** im Proxmox-Helper.

## Nächste Schritte

- Eigener NetBird-Server auf einem VPS (Domain z. B. `vpn.energieweiche.de`).
- Vertragsvorlage: AVV und Einwilligung zur Fernwartung.
