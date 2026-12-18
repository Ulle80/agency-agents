# Energieweiche Verwaltung (Prototyp)

Web-App, um alle evcc- und Home-Assistant-Instanzen der Kunden gemeinsam zu verwalten. Die Verbindung läuft über NetBird. Die App ist selbst ein NetBird-Teilnehmer in der Gruppe `admins` und erreicht damit alle Geräte der Gruppe `kunden-geraete`.

## Was sie kann

| Bereich | Funktion | Weg |
|---|---|---|
| Geräte | Liste automatisch aus NetBird (Gruppe `kunden-geraete`), online/offline, manuell ergänzen | NetBird-API (Personal Access Token) |
| evcc | Version, verfügbares Update, Titel, Ladepunkte, Modi | evcc-API `/api/state` |
| evcc | Einstellungen in Serie setzen: Restleistung, Batterie-Puffer/Start/Priorität, Preisgrenze, Batterie-Modus | evcc-API |
| evcc | Lademodus aller Ladepunkte | evcc-API |
| evcc | Datenbank sichern (SQLite-Datei je Gerät und Zeitpunkt) | evcc-API `/api/db/backup` mit API-Schlüssel |
| evcc | evcc aktualisieren | SSH als `ewadmin`, darf nur `energieweiche-fernwartung evcc-update` |
| HA | Version, offene Updates (Core, OS, Supervisor, Add-ons) | HA-REST-API mit Token |
| HA | Backup anlegen, Updates einspielen (mit Backup vorher), Neustart, beliebigen Dienst aufrufen | HA-REST-API |

Jede Aktion läuft parallel auf allen gewählten Geräten. Ein Fehler bei einem Gerät stoppt die anderen nicht, das Protokoll zeigt das Ergebnis pro Gerät.

## Zugangsdaten

- **evcc:** Einmal pro Gerät „Mit Passwort verbinden“. Die App erzeugt daraus einen evcc-API-Schlüssel und speichert nur diesen, nicht das Passwort.
- **Home Assistant:** Ein langlebiges Zugriffstoken pro Gerät (HA → Profil → Sicherheit).
- **NetBird:** Ein Personal Access Token (NetBird-Dashboard → Team → Service Users → Token), eingetragen unter *Einstellungen*.
- **SSH für evcc-Updates:** Die App erzeugt beim ersten Start einen eigenen Schlüssel (*Einstellungen* zeigt ihn an). Auf jedem Gerät einmal hinterlegen:
  `sudo energieweiche-fernwartung admin-zugang "ssh-ed25519 AAAA... energieweiche-verwaltung"`
  Der Benutzer `ewadmin` hat kein Passwort und darf per sudo nur `evcc-update`, `status` und `netbird-update`.

Alle Zugangsdaten liegen in `daten/` (bzw. `EW_DATEN`) mit Rechten nur für den Dienstbenutzer.

## Installation

Am einfachsten über den Proxmox-Helper, Menüpunkt **6**. Er legt einen kleinen Debian-LXC an, installiert NetBird im Verwaltungsmodus (ohne Geräte-Firewall, nimmt keine Verbindungen aus dem VPN an) und startet die App als Dienst auf Port 8800. Dafür braucht es einen Setup-Key mit Auto-Gruppe **`admins`**.

Manuell (z. B. zum Ausprobieren auf einem Rechner mit NetBird-Client):

```bash
EW_PASSWORT=geheim python3 app.py           # http://127.0.0.1:8800
EW_PASSWORT=geheim EW_LISTEN=0.0.0.0 python3 app.py
```

Nur Python 3 Standardbibliothek, für evcc-Updates zusätzlich `ssh`/`ssh-keygen`.

## Sicherheit

- Die App hat Zugang zu allen Kundengeräten. Sie gehört nur ins eigene Netz, nie ins Internet. Der Zugang ist mit Passwort geschützt.
- Die Weboberfläche nutzt HTTP. Im Heimnetz ist das für den Prototyp vertretbar. Für den echten Betrieb sollte ein Reverse-Proxy mit HTTPS davor oder der Zugriff nur über NetBird erfolgen.
- Die NetBird-Policy bleibt die eigentliche Grenze: Gruppe `admins` darf nur auf die freigegebenen Ports der `kunden-geraete`.

## Getestet

Gegen echte Instanzen in Containern: evcc 0.321.1 und Home Assistant 2026.12.2.
- evcc: Status, Verbinden mit Passwort (falsches Passwort wird abgelehnt), Restleistung und Preisgrenze setzen, Lademodus, Datenbank-Backup
- HA: Erkennung, Token, Version und Updates, Backup, Dienstaufruf
- SSH-Zugang: Einrichten, erlaubter Befehl läuft, andere sudo-Befehle werden abgelehnt
- NetBird-Abgleich gegen eine nachgebaute NetBird-API

Nicht getestet: das echte `apt`-Update von evcc und HA-Updates auf Home Assistant OS (gab es in der Testumgebung nicht).

## Grenzen des Prototyps

- Kein Mandanten- oder Rechtekonzept, ein Passwort für alles.
- evcc-Updates nur für evcc als Paket (Pi-Image, LXC). evcc im Docker-Container wird über das Image aktualisiert.
- Das Protokoll liegt nur im Speicher und ist nach einem Neustart leer.
