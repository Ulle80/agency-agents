#!/usr/bin/env python3
"""Energieweiche Verwaltung: evcc- und Home-Assistant-Instanzen ueber NetBird gemeinsam verwalten.

Prototyp, nur Python-Standardbibliothek. Start:
    EW_PASSWORT=geheim python3 app.py            (Port 8800, nur localhost)
    EW_PASSWORT=geheim EW_LISTEN=0.0.0.0 python3 app.py

Daten liegen in ./daten (oder EW_DATEN): geraete.json mit API-Schluesseln/Tokens, Backups, SSH-Schluessel.
"""

import concurrent.futures
import datetime as dt
import hmac
import http.server
import json
import os
import re
import secrets
import shutil
import ssl
import subprocess
import threading
import urllib.error
import urllib.parse
import urllib.request
from http import cookies
from pathlib import Path

VERSION = "0.1.0"
HERE = Path(__file__).resolve().parent
DATA = Path(os.environ.get("EW_DATEN", HERE / "daten")).resolve()
PASSWORD = os.environ.get("EW_PASSWORT", "")
LISTEN = os.environ.get("EW_LISTEN", "127.0.0.1")
PORT = int(os.environ.get("EW_PORT", "8800"))
SSH_USER = "ewadmin"
SSH_KEY = DATA / "ssh" / "id_ed25519"
DEVICE_GROUP = os.environ.get("EW_GRUPPE", "kunden-geraete")

LOCK = threading.Lock()
SESSIONS = set()
ACTION_LOG = []  # letzte Aktionen (nur im Speicher)

# Selbstsignierte Zertifikate auf den Geraeten (Caddy im evcc-Image) zulassen.
# Der Transport ist ohnehin durch WireGuard (NetBird) verschluesselt.
INSECURE = ssl.create_default_context()
INSECURE.check_hostname = False
INSECURE.verify_mode = ssl.CERT_NONE

# Geraete liegen im VPN: niemals ueber einen HTTP-Proxy aus der Umgebung gehen
OPENER_PLAIN = urllib.request.build_opener(urllib.request.ProxyHandler({}))
OPENER_TLS = urllib.request.build_opener(urllib.request.ProxyHandler({}),
                                         urllib.request.HTTPSHandler(context=INSECURE))

EVCC_SETTINGS = {
    # Schluessel: (API-Pfad, Beschreibung, Einheit)
    "residualpower": ("residualpower", "Restleistung (Regelungs-Offset)", "W"),
    "buffersoc": ("buffersoc", "Batterie: Puffer-SoC", "%"),
    "bufferstartsoc": ("bufferstartsoc", "Batterie: Start-SoC fuer Puffer", "%"),
    "prioritysoc": ("prioritysoc", "Batterie: Prioritaets-SoC", "%"),
    "smartcostlimit": ("smartcostlimit", "Guenstig-Laden: Preisgrenze", "EUR/kWh"),
    "batterymode": ("batterymode", "Batterie-Modus (normal, hold, charge)", ""),
}
ACTION_LABELS = {
    "evcc_set": "evcc: Einstellung", "evcc_lp_mode": "evcc: Lademodus", "evcc_backup": "evcc: Backup",
    "evcc_update": "evcc: Update", "ha_backup": "HA: Backup", "ha_update": "HA: Update",
    "ha_restart": "HA: Neustart", "ha_service": "HA: Dienst",
}
LP_MODES = ("off", "now", "smart", "pv", "minpv")  # pv/minpv: aeltere evcc-Versionen


# ------------------------------------------------------------------ Speicher

def load_json(name, default):
    p = DATA / name
    if not p.exists():
        return default
    with p.open(encoding="utf-8") as f:
        return json.load(f)


def save_json(name, data):
    DATA.mkdir(parents=True, exist_ok=True)
    p = DATA / name
    tmp = p.with_suffix(".tmp")
    with tmp.open("w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
    os.chmod(tmp, 0o600)
    tmp.replace(p)


def devices():
    return load_json("geraete.json", {})


def settings():
    return load_json("einstellungen.json", {"netbird_url": "", "netbird_token": ""})


def log_action(device, action, ok, detail):
    entry = {"zeit": dt.datetime.now().strftime("%d.%m. %H:%M:%S"), "geraet": device,
             "aktion": action, "ok": ok, "detail": str(detail)[:500]}
    with LOCK:
        ACTION_LOG.insert(0, entry)
        del ACTION_LOG[300:]
    return entry


# ------------------------------------------------------------------ HTTP-Helfer

def call(method, url, headers=None, body=None, timeout=8, raw=False):
    data = None
    hdrs = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode()
        hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    opener = OPENER_TLS if url.startswith("https://") else OPENER_PLAIN
    with opener.open(req, timeout=timeout) as r:
        content = r.read()
        if raw:
            return r.status, content, r.headers
        text = content.decode("utf-8", "replace")
        try:
            return r.status, json.loads(text) if text.strip() else None, r.headers
        except json.JSONDecodeError:
            return r.status, text, r.headers


def err_text(e):
    if isinstance(e, urllib.error.HTTPError):
        try:
            body = e.read().decode("utf-8", "replace").strip()
        except Exception:
            body = ""
        return f"HTTP {e.code} {body[:200]}"
    if isinstance(e, urllib.error.URLError):
        return f"nicht erreichbar ({e.reason})"
    return str(e)


# ------------------------------------------------------------------ NetBird

def netbird_sync():
    s = settings()
    if not s.get("netbird_url") or not s.get("netbird_token"):
        raise ValueError("NetBird-URL und Token in den Einstellungen eintragen.")
    base = s["netbird_url"].rstrip("/")
    _, peers, _ = call("GET", f"{base}/api/peers",
                       {"Authorization": f"Token {s['netbird_token']}", "Accept": "application/json"})
    with LOCK:
        devs = devices()
        seen = 0
        for p in peers:
            groups = [g.get("name") for g in p.get("groups", [])]
            if DEVICE_GROUP not in groups:
                continue
            seen += 1
            name = p.get("name") or p.get("hostname") or p.get("ip")
            d = devs.setdefault(name, {})
            d.update({"ip": p.get("ip"), "netbird_id": p.get("id"),
                      "online": bool(p.get("connected")), "zuletzt": p.get("last_seen", "")})
        save_json("geraete.json", devs)
    return seen


# ------------------------------------------------------------------ evcc

def evcc_base(d):
    return d.get("evcc", {}).get("url") or f"http://{d['ip']}:7070"


def evcc_headers(d):
    key = d.get("evcc", {}).get("apikey")
    return {"Authorization": f"Bearer {key}"} if key else {}


def evcc_probe(d):
    for base in (f"http://{d['ip']}:7070", f"https://{d['ip']}"):
        try:
            _, st, _ = call("GET", f"{base}/api/state", timeout=5)
            if isinstance(st, dict) and "version" in st:
                return base, st
        except Exception:
            continue
    return None, None


def evcc_connect(name, password):
    d = devices()[name]
    base, _ = evcc_probe(d)
    if not base:
        raise ValueError("evcc auf diesem Geraet nicht erreichbar.")
    # Login (Cookie) und daraus einen API-Schluessel erzeugen; das Passwort wird nicht gespeichert
    req = urllib.request.Request(f"{base}/api/auth/login", data=json.dumps({"password": password}).encode(),
                                 headers={"Content-Type": "application/json"}, method="POST")
    opener = OPENER_TLS if base.startswith("https://") else OPENER_PLAIN
    with opener.open(req, timeout=8) as r:
        jar = cookies.SimpleCookie()
        for c in r.headers.get_all("Set-Cookie") or []:
            jar.load(c)
    cookie = "; ".join(f"{k}={v.value}" for k, v in jar.items())
    _, res, _ = call("POST", f"{base}/api/auth/apikey", {"Cookie": cookie}, {"password": password})
    key = res["key"]
    with LOCK:
        devs = devices()
        devs[name]["evcc"] = {"url": base, "apikey": key}
        save_json("geraete.json", devs)
    return "verbunden"


def evcc_set(d, key, value):
    path, _, _ = EVCC_SETTINGS[key]
    value = urllib.parse.quote(str(value).strip(), safe=".-")
    _, res, _ = call("POST", f"{evcc_base(d)}/api/{path}/{value}", evcc_headers(d))
    return f"{key} = {res}"


def evcc_lp_mode(d, mode):
    if mode not in LP_MODES:
        raise ValueError("unbekannter Modus")
    _, st, _ = call("GET", f"{evcc_base(d)}/api/state")
    n = len(st.get("loadpoints") or [])
    if n == 0:
        return "keine Ladepunkte"
    for i in range(1, n + 1):
        call("POST", f"{evcc_base(d)}/api/loadpoints/{i}/mode/{mode}", evcc_headers(d))
    return f"{n} Ladepunkt(e) auf {mode}"


def evcc_backup(name, d):
    if not d.get("evcc", {}).get("apikey"):
        raise ValueError("erst evcc verbinden (Passwort)")
    _, content, _ = call("GET", f"{evcc_base(d)}/api/db/backup", evcc_headers(d), timeout=60, raw=True)
    if not content.startswith(b"SQLite format 3"):
        raise ValueError("Antwort ist keine evcc-Datenbank")
    target = DATA / "backups" / safe(name)
    target.mkdir(parents=True, exist_ok=True)
    f = target / f"evcc-{dt.datetime.now():%Y%m%d-%H%M%S}.db"
    f.write_bytes(content)
    return f"{len(content) // 1024} KB gesichert: {f.relative_to(DATA)}"


# ------------------------------------------------------------------ Home Assistant

def ha_base(d):
    return d.get("ha", {}).get("url") or f"http://{d['ip']}:8123"


def ha_headers(d):
    return {"Authorization": f"Bearer {d.get('ha', {}).get('token', '')}"}


def ha_probe(d):
    try:
        call("GET", f"http://{d['ip']}:8123/api/", timeout=5)
        return True
    except urllib.error.HTTPError as e:
        return e.code == 401  # HA antwortet ohne Token mit 401
    except Exception:
        return False


def ha_connect(name, token, url=""):
    d = devices()[name]
    base = url.rstrip("/") if url else f"http://{d['ip']}:8123"
    _, cfg, _ = call("GET", f"{base}/api/config", {"Authorization": f"Bearer {token}"})
    with LOCK:
        devs = devices()
        devs[name]["ha"] = {"url": base, "token": token}
        save_json("geraete.json", devs)
    return f"verbunden (HA {cfg.get('version')})"


def ha_updates(d):
    _, states, _ = call("GET", f"{ha_base(d)}/api/states", ha_headers(d), timeout=15)
    out = []
    for s in states:
        if s["entity_id"].startswith("update.") and s.get("state") == "on":
            a = s.get("attributes", {})
            out.append({"entity_id": s["entity_id"], "titel": a.get("title") or a.get("friendly_name"),
                        "von": a.get("installed_version"), "nach": a.get("latest_version")})
    return out


def ha_has_service(d, domain, service):
    _, svcs, _ = call("GET", f"{ha_base(d)}/api/services", ha_headers(d), timeout=15)
    return any(x["domain"] == domain and service in x.get("services", {}) for x in svcs)


def ha_service(d, domain, service, data=None, timeout=30):
    _, res, _ = call("POST", f"{ha_base(d)}/api/services/{domain}/{service}", ha_headers(d), data or {}, timeout=timeout)
    return res


def ha_backup(d):
    if ha_has_service(d, "hassio", "backup_full"):
        ha_service(d, "hassio", "backup_full", {"name": f"Energieweiche {dt.date.today()}"}, timeout=600)
        return "Vollbackup erstellt (Supervisor)"
    if ha_has_service(d, "backup", "create"):
        ha_service(d, "backup", "create", timeout=600)
        return "Backup erstellt (lokal)"
    if ha_has_service(d, "backup", "create_automatic"):
        ha_service(d, "backup", "create_automatic", timeout=600)
        return "Backup erstellt (laut Backup-Einstellungen in HA)"
    raise ValueError("kein Backup-Dienst gefunden")


def ha_update(d, target):
    ups = ha_updates(d)
    wanted = {
        "core": ["update.home_assistant_core_update"],
        "os": ["update.home_assistant_operating_system_update"],
        "supervisor": ["update.home_assistant_supervisor_update"],
    }
    if target == "alle":
        ids = [u["entity_id"] for u in ups]
    else:
        ids = [u["entity_id"] for u in ups if u["entity_id"] in wanted.get(target, [])]
    if not ids:
        return "nichts zu aktualisieren"
    for eid in ids:
        ha_service(d, "update", "install", {"entity_id": eid, "backup": True}, timeout=30)
    return "gestartet: " + ", ".join(ids)


# ------------------------------------------------------------------ SSH (evcc-Updates)

def ensure_ssh_key():
    if SSH_KEY.exists():
        return
    SSH_KEY.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-C", "energieweiche-verwaltung",
                    "-f", str(SSH_KEY)], check=True, capture_output=True)


def ssh_pubkey():
    try:
        ensure_ssh_key()
        return (SSH_KEY.with_suffix(".pub")).read_text().strip()
    except Exception as e:
        return f"(SSH-Schluessel nicht verfuegbar: {e})"


def ssh_run(d, command, timeout=300):
    ensure_ssh_key()
    known = DATA / "ssh" / "known_hosts"
    r = subprocess.run(["ssh", "-i", str(SSH_KEY), "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                        "-o", "StrictHostKeyChecking=accept-new", "-o", "LogLevel=ERROR", "-o", f"UserKnownHostsFile={known}",
                        f"{SSH_USER}@{d['ip']}", command],
                       capture_output=True, text=True, timeout=timeout)
    out = (r.stdout + r.stderr).strip()
    if r.returncode != 0:
        raise ValueError(f"SSH-Fehler {r.returncode}: {out[-300:]}")
    return out[-300:] or "ok"


def evcc_update(d):
    return ssh_run(d, "sudo /usr/local/sbin/energieweiche-fernwartung evcc-update")


# ------------------------------------------------------------------ Status & Bulk

def refresh_one(name):
    d = devices().get(name)
    if not d or not d.get("ip"):
        return
    status = {"geprueft": dt.datetime.now().strftime("%d.%m. %H:%M")}
    if d.get("online") is False and not d.get("manuell"):
        # laut NetBird offline: alten Stand behalten, nicht minutenlang auf Timeouts warten
        status = dict(d.get("status", {}), geprueft=status["geprueft"] + " (offline)")
        with LOCK:
            devs = devices()
            if name in devs:
                devs[name]["status"] = status
                save_json("geraete.json", devs)
        return
    base, st = evcc_probe(d)
    if st:
        lps = st.get("loadpoints") or []
        status["evcc"] = {"version": st.get("version"), "update": st.get("availableVersion"),
                          "titel": st.get("siteTitle"), "ladepunkte": len(lps),
                          "modi": sorted({lp.get("mode") for lp in lps if lp.get("mode")}),
                          "pv_w": round(st.get("pvPower") or 0), "verbunden": bool(d.get("evcc", {}).get("apikey"))}
    if ha_probe(d):
        h = {"verbunden": bool(d.get("ha", {}).get("token"))}
        if h["verbunden"]:
            try:
                _, cfg, _ = call("GET", f"{ha_base(d)}/api/config", ha_headers(d))
                h["version"] = cfg.get("version")
                h["updates"] = ha_updates(d)
            except Exception as e:
                h["fehler"] = err_text(e)
        status["ha"] = h
    with LOCK:
        devs = devices()
        if name in devs:
            devs[name]["status"] = status
            if base and "evcc" in devs[name]:
                devs[name]["evcc"]["url"] = base
            save_json("geraete.json", devs)


def run_action(name, action, params):
    d = devices()[name]
    if action == "evcc_set":
        return evcc_set(d, params["key"], params["value"])
    if action == "evcc_lp_mode":
        return evcc_lp_mode(d, params["mode"])
    if action == "evcc_backup":
        return evcc_backup(name, d)
    if action == "evcc_update":
        return evcc_update(d)
    if action == "ha_backup":
        return ha_backup(d)
    if action == "ha_update":
        return ha_update(d, params.get("target", "core"))
    if action == "ha_restart":
        ha_service(d, "homeassistant", "restart")
        return "Neustart ausgeloest"
    if action == "ha_service":
        data = params.get("data") or {}
        if isinstance(data, str):
            data = json.loads(data) if data.strip() else {}
        res = ha_service(d, params["domain"], params["service"], data)
        return f"ok ({len(res) if isinstance(res, list) else 0} Zustaende geaendert)"
    raise ValueError(f"unbekannte Aktion {action}")


def bulk(names, action, params):
    results = []

    def one(n):
        try:
            return log_action(n, ACTION_LABELS.get(action, action), True, run_action(n, action, params))
        except Exception as e:  # pro Geraet weitermachen
            return log_action(n, ACTION_LABELS.get(action, action), False, err_text(e))

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
        results = list(ex.map(one, names))
    return results


def safe(name):
    return re.sub(r"[^A-Za-z0-9._-]", "_", name)


def public_devices():
    out = []
    for name, d in sorted(devices().items()):
        out.append({"name": name, "ip": d.get("ip"), "online": d.get("online"),
                    "status": d.get("status", {}), "manuell": d.get("manuell", False)})
    return out


# ------------------------------------------------------------------ Webserver

class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "Energieweiche-Verwaltung/" + VERSION

    def log_message(self, fmt, *args):
        pass

    def send(self, code, obj=None, ctype="application/json", extra=None):
        body = obj if isinstance(obj, (bytes, bytearray)) else json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def authed(self):
        c = cookies.SimpleCookie(self.headers.get("Cookie", ""))
        tok = c.get("ew_session")
        return tok is not None and tok.value in SESSIONS

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}") if n else {}

    def do_GET(self):
        if self.path in ("/", "/index.html"):
            return self.send(200, (HERE / "static" / "index.html").read_bytes(), "text/html; charset=utf-8")
        if not self.authed():
            return self.send(401, {"fehler": "nicht angemeldet"})
        if self.path == "/api/geraete":
            return self.send(200, public_devices())
        if self.path == "/api/protokoll":
            return self.send(200, ACTION_LOG)
        if self.path == "/api/einstellungen":
            s = settings()
            return self.send(200, {"netbird_url": s.get("netbird_url", ""), "token_gesetzt": bool(s.get("netbird_token")),
                                   "ssh_pubkey": ssh_pubkey(), "gruppe": DEVICE_GROUP, "version": VERSION,
                                   "evcc_settings": {k: [v[1], v[2]] for k, v in EVCC_SETTINGS.items()}})
        return self.send(404, {"fehler": "unbekannt"})

    def do_POST(self):
        if self.path == "/api/login":
            b = self.body()
            if PASSWORD and hmac.compare_digest(str(b.get("passwort", "")), PASSWORD):
                tok = secrets.token_urlsafe(32)
                SESSIONS.add(tok)
                return self.send(200, {"ok": True},
                                 extra={"Set-Cookie": f"ew_session={tok}; HttpOnly; SameSite=Strict; Path=/"})
            return self.send(403, {"fehler": "Passwort falsch"})
        if not self.authed():
            return self.send(401, {"fehler": "nicht angemeldet"})
        if self.headers.get("X-EW") != "1":  # einfacher CSRF-Schutz
            return self.send(403, {"fehler": "Header fehlt"})
        try:
            b = self.body()
            if self.path == "/api/einstellungen":
                with LOCK:
                    s = settings()
                    s["netbird_url"] = b.get("netbird_url", s.get("netbird_url", "")).strip()
                    if b.get("netbird_token"):
                        s["netbird_token"] = b["netbird_token"].strip()
                    save_json("einstellungen.json", s)
                return self.send(200, {"ok": True})
            if self.path == "/api/sync":
                n = netbird_sync()
                with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
                    list(ex.map(refresh_one, list(devices())))
                return self.send(200, {"ok": True, "anzahl": n})
            if self.path == "/api/aktualisieren":
                names = b.get("geraete") or list(devices())
                with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
                    list(ex.map(refresh_one, names))
                return self.send(200, {"ok": True})
            if self.path == "/api/geraet":
                name, ip = b["name"].strip(), b["ip"].strip()
                with LOCK:
                    devs = devices()
                    devs.setdefault(name, {}).update({"ip": ip, "manuell": True})
                    save_json("geraete.json", devs)
                refresh_one(name)
                return self.send(200, {"ok": True})
            if self.path == "/api/geraet/entfernen":
                with LOCK:
                    devs = devices()
                    devs.pop(b["name"], None)
                    save_json("geraete.json", devs)
                return self.send(200, {"ok": True})
            if self.path == "/api/verbinden/evcc":
                msg = evcc_connect(b["name"], b["passwort"])
                refresh_one(b["name"])
                return self.send(200, log_action(b["name"], "evcc verbinden", True, msg))
            if self.path == "/api/verbinden/ha":
                msg = ha_connect(b["name"], b["token"].strip(), b.get("url", ""))
                refresh_one(b["name"])
                return self.send(200, log_action(b["name"], "HA verbinden", True, msg))
            if self.path == "/api/bulk":
                names = [n for n in b.get("geraete", []) if n in devices()]
                if not names:
                    return self.send(400, {"fehler": "keine Geraete gewaehlt"})
                res = bulk(names, b["aktion"], b.get("parameter") or {})
                with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
                    list(ex.map(refresh_one, names))
                return self.send(200, res)
        except Exception as e:
            return self.send(400, {"fehler": err_text(e)})
        return self.send(404, {"fehler": "unbekannt"})


def main():
    if not PASSWORD:
        raise SystemExit("Bitte EW_PASSWORT setzen (Passwort fuer die Weboberflaeche).")
    DATA.mkdir(parents=True, exist_ok=True)
    os.chmod(DATA, 0o700)
    if shutil.which("ssh-keygen"):
        ensure_ssh_key()
    srv = http.server.ThreadingHTTPServer((LISTEN, PORT), Handler)
    print(f"Energieweiche Verwaltung {VERSION} auf http://{LISTEN}:{PORT}  (Daten: {DATA})")
    srv.serve_forever()


if __name__ == "__main__":
    main()
