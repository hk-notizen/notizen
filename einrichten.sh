#!/bin/bash
# Einrichtung des Notizen-Vermittlers auf IONOS VPS (Ubuntu 24.04)
# Version 1.0.3 – kann gefahrlos erneut ausgefuehrt werden (aktualisiert dann nur).
#
# 1.0.3: Vermittler 1.0.3 (zusaetzlich getfolderpublink und deletepublink: Lesefreigaben aus Notizen Web).
#
# 1.0.2: Vermittler 1.0.2 (haengende pCloud-Downloads nach 20 s abbrechen und wiederholen).
#
# 1.0.1 (gegenueber 1.0.0): SSH (22) bleibt offen (Anmeldung nur mit Schluessel), Antworten komprimiert
#        (Caddy encode), Vermittler 1.0.1 (Dateilisten unveraendert durchgereicht, Pakete komprimiert/begrenzt).
#
# Was das Skript tut:
#  1. Systempakete aktualisieren, Zeitzone Europe/Berlin
#  2. Automatische Sicherheitsupdates mit naechtlichem Neustart (03:30) einschalten
#  3. Caddy (HTTPS mit Let's-Encrypt-Zertifikat) aus der offiziellen Caddy-Paketquelle
#  4. Vermittler-Programm nach /opt/notizen-vermittler, Dienst mit automatischem Neustart
#  5. Firewall: nur HTTP (80), HTTPS (443) und SSH (22) offen
#  6. Pruefung und Zusammenfassung
set -euo pipefail

DOMAIN="kroeger-notizen.de"
PORT=8787
ZIEL=/opt/notizen-vermittler
LOG=/root/einrichtung.log
exec > >(tee -a "$LOG") 2>&1

ok()   { printf '  [OK]   %s\n' "$*"; }
warn() { printf '  [!!]   %s\n' "$*"; }
schritt() { printf '\n=== %s ===\n' "$*"; }

schritt "Notizen-Vermittler einrichten (1.0.3), $(date '+%d.%m.%Y %H:%M')"
[ "$(id -u)" -eq 0 ] || { echo "Bitte als root ausfuehren."; exit 1; }
. /etc/os-release
if [ "${ID:-}" != "ubuntu" ] || [ "${VERSION_ID:-}" != "24.04" ]; then
  warn "Erwartet Ubuntu 24.04, gefunden: ${PRETTY_NAME:-unbekannt} - Abbruch."; exit 1
fi
ok "System: $PRETTY_NAME"
export DEBIAN_FRONTEND=noninteractive

schritt "1. Pakete aktualisieren"
timedatectl set-timezone Europe/Berlin || true
apt-get update -q
apt-get -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
apt-get -y -q install python3 ufw unattended-upgrades curl gnupg ca-certificates \
  debian-keyring debian-archive-keyring apt-transport-https
ok "Pakete aktuell"

schritt "2. Automatische Sicherheitsupdates"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
cat > /etc/apt/apt.conf.d/52notizen-vermittler <<'EOF'
// Notizen-Vermittler: auch Caddy automatisch aktualisieren, bei Bedarf nachts neu starten
Unattended-Upgrade::Origins-Pattern {
        "site=dl.cloudsmith.io";
};
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "03:30";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
ok "Sicherheitsupdates taeglich, Neustart bei Bedarf um 03:30"

schritt "3. Caddy (HTTPS)"
if [ ! -f /usr/share/keyrings/caddy-stable-archive-keyring.gpg ]; then
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
  chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -q
fi
apt-get -y -q install caddy
cat > /etc/caddy/Caddyfile <<EOF
# Notizen-Vermittler - HTTPS fuer $DOMAIN (Zertifikat automatisch von Let's Encrypt)
$DOMAIN {
	encode zstd gzip
	reverse_proxy 127.0.0.1:$PORT {
		flush_interval -1
	}
	header -Server
}
EOF
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
ok "Caddy $(caddy version | cut -d' ' -f1) installiert, Konfiguration gueltig"

schritt "4. Vermittler-Programm"
mkdir -p "$ZIEL"
cat > "$ZIEL/vermittler.py" <<'PYEOF'
#!/usr/bin/env python3
# notizen-vermittler 1.0.3 – reicht pCloud-Aufrufe von Notizen Web durch.
#
# Warum: pCloud bindet Download-Links an die IP-Adresse dessen, der sie anfordert.
# Dieser Dienst laeuft auf einem Server mit fester Adresse und holt Link und Datei
# selbst – so stimmen beide Adressen ueberein.
#
# Sicherheit:
#  - Nur Anfragen mit Origin https://hk-notizen.github.io werden bedient.
#  - Der pCloud-Zugriffsschluessel kommt als Kopfzeile "Authorization: Bearer <...>",
#    wird nur fuer die eine Anfrage verwendet und nirgends gespeichert oder protokolliert.
#  - Im Protokoll stehen nur Methode, Pfad (ohne Parameter), Status und Dauer.
#  - Nur Standardbibliothek von Python 3 (keine Fremdpakete).
#
# Pfade:
#  GET  /status                         Lebenszeichen (ohne Schluessel)
#  GET  /api/<methode>?...              einfache pCloud-Methoden (Freigabeliste)
#  GET  /datei?fileid=123               Dateiinhalt (getfilelink + Download serverseitig)
#  GET  /paket?fileids=1,2,3[&z=1]      mehrere Dateien als ZIP (Eintragsname = fileid; z=1: komprimiert)
#
# 1.0.1: /api-Antworten unveraendert durchgereicht (grosse Dateilisten ohne Umwandlung),
#        /paket mit Gesamtgrenze und wahlweise komprimiert.
# 1.0.2: haengende Downloads nach DL_TIMEOUT (20 s) abbrechen und mit neuem Link wiederholen,
#        auch Haenger mitten im Lesen; Zaehler fuer Haenger/Wiederholungen in /status.
#  POST /hochladen?folderid=1&filename=a.txt   Rumpf = Dateiinhalt -> uploadfile

import http.client
import io
import json
import os
import re
import sys
import time
import uuid
import zipfile
import threading
import urllib.parse
import urllib.request
import urllib.error
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "1.0.3"
ORIGIN = os.environ.get("NZ_ORIGIN", "https://hk-notizen.github.io")
API = os.environ.get("NZ_API", "https://eapi.pcloud.com")
DL_SCHEME = os.environ.get("NZ_DL_SCHEME", "https")      # nur fuer lokale Tests aenderbar
HOST = os.environ.get("NZ_HOST", "127.0.0.1")
PORT = int(os.environ.get("NZ_PORT", "8787"))
TIMEOUT = 60
DL_TIMEOUT = int(os.environ.get("NZ_DL_TIMEOUT", "20"))   # je Verbindungsaufbau/Lesevorgang bei Downloads
LINK_TIMEOUT = int(os.environ.get("NZ_LINK_TIMEOUT", "20")) # getfilelink
MAX_UPLOAD = 1024 * 1024 * 1024        # 1 GB je Datei
PAKET_MAX_DATEIEN = 200
PAKET_MAX_GROESSE = 25 * 1024 * 1024   # groessere Dateien einzeln ueber /datei holen
PAKET_MAX_GESAMT = 48 * 1024 * 1024   # Summe je Paket (Speicherschutz); Rest -> _fehlend "spaeter"
PAKET_PARALLEL = 6
RESULT = re.compile(rb'"result"\s*:\s*(\d+)')
CHUNK = 64 * 1024

ERLAUBT = {
    "userinfo", "listfolder", "stat", "checksumfile",
    "createfolderifnotexists", "deletefile", "deletefolder",
    "renamefile", "renamefolder", "copyfile", "logout",
    # 1.0.3: Lesefreigaben (oeffentlicher Ordnerlink nur fuer den Ordner Freigaben/<Kennung>)
    "getfolderpublink", "deletepublink",
}

START = time.time()
ZAEHLER = {"anfragen": 0, "fehler": 0, "haenger": 0, "wiederholungen": 0}
ZLOCK = threading.Lock()


class Fehler(Exception):
    def __init__(self, status, result, text, extra=None):
        super().__init__(text)
        self.status, self.result, self.text, self.extra = status, result, text, extra or {}


def zaehle(name, n=1):
    with ZLOCK:
        ZAEHLER[name] += n


def pcloud(methode, params, token, timeout=TIMEOUT):
    """POST an die pCloud-API, Antwort als dict."""
    daten = dict(params)
    daten["access_token"] = token
    body = urllib.parse.urlencode(daten).encode()
    req = urllib.request.Request(API + "/" + methode, data=body, method="POST",
                                 headers={"Content-Type": "application/x-www-form-urlencoded",
                                          "User-Agent": "notizen-vermittler/" + VERSION})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        raise Fehler(502, 9010, "pCloud-API antwortet mit HTTP %d" % e.code)
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise Fehler(502, 9011, "pCloud-API nicht erreichbar: %s" % type(e).__name__)


def pcloud_roh(methode, params, token):
    """POST an die pCloud-API, Antwort unveraendert als (bytes, Content-Type)."""
    daten = dict(params)
    daten["access_token"] = token
    body = urllib.parse.urlencode(daten).encode()
    req = urllib.request.Request(API + "/" + methode, data=body, method="POST",
                                 headers={"Content-Type": "application/x-www-form-urlencoded",
                                          "User-Agent": "notizen-vermittler/" + VERSION})
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
            return r.read(), (r.headers.get("Content-Type") or "application/json; charset=utf-8")
    except urllib.error.HTTPError as e:
        raise Fehler(502, 9010, "pCloud-API antwortet mit HTTP %d" % e.code)
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise Fehler(502, 9011, "pCloud-API nicht erreichbar: %s" % type(e).__name__)


def oeffne_datei(fileid, token, versuche=3):
    """Holt Download-Link und oeffnet die Datei. Gibt (antwort, versuch, speicherserver) zurueck.
    1.0.2: kurze Zeitlimits (DL_TIMEOUT/LINK_TIMEOUT); haengt etwas, gibt es einen neuen Link."""
    letzter = None
    for versuch in range(1, versuche + 1):
        if versuch > 1:
            zaehle("wiederholungen")
        try:
            link = pcloud("getfilelink", {"fileid": fileid, "forcedownload": "1"}, token, timeout=LINK_TIMEOUT)
        except Fehler as f:
            if f.result == 9011:          # pCloud-API haengt/nicht erreichbar: neuer Versuch
                zaehle("haenger")
                letzter = "getfilelink " + f.text
                continue
            raise
        if link.get("result") != 0:
            raise Fehler(200, link.get("result", 9012), link.get("error", "getfilelink fehlgeschlagen"),
                         {"pcloud": True})
        for host in link.get("hosts", []):
            url = "%s://%s%s" % (DL_SCHEME, host, link.get("path", ""))
            req = urllib.request.Request(url, headers={"User-Agent": "notizen-vermittler/" + VERSION})
            try:
                return urllib.request.urlopen(req, timeout=DL_TIMEOUT), versuch, host.split(".")[0][:20]
            except urllib.error.HTTPError as e:
                letzter = e.code
                e.close()
            except (urllib.error.URLError, TimeoutError, OSError) as e:
                letzter = type(e).__name__
                if "timed out" in str(e) or isinstance(e, TimeoutError):
                    zaehle("haenger")
    raise Fehler(502, 9004, "Download gescheitert", {"letzter_status": letzter})


def lies_datei(fileid, token, pruefe=None, versuche=3):
    """Datei vollstaendig lesen. Haengt das Lesen (DL_TIMEOUT) oder bricht es ab, neuer Link und neuer
    Versuch. pruefe(laenge) kann einen Grund zurueckgeben (z. B. "zu gross"), dann (None, grund).
    Gibt (daten, None) zurueck."""
    letzter = None
    for versuch in range(1, versuche + 1):
        if versuch > 1:
            zaehle("wiederholungen")
        try:
            r, _, _ = oeffne_datei(fileid, token)
        except Fehler as f:
            if f.result == 9004:
                letzter = f.extra.get("letzter_status")
                continue
            raise
        try:
            with r:
                laenge = int(r.headers.get("Content-Length") or 0)
                grund = pruefe(laenge) if pruefe else None
                if grund:
                    return None, grund
                daten = r.read(PAKET_MAX_GROESSE + 1)
                if laenge and len(daten) < laenge:
                    raise http.client.IncompleteRead(daten, laenge - len(daten))
                return daten, None
        except (TimeoutError, OSError, http.client.HTTPException) as e:
            letzter = type(e).__name__
            zaehle("haenger")
    raise Fehler(502, 9004, "Download gescheitert", {"letzter_status": letzter})


class Handler(BaseHTTPRequestHandler):
    server_version = "notizen-vermittler/" + VERSION
    sys_version = ""

    # --- Protokoll: nur Methode, Pfad ohne Parameter, Status, Dauer ---
    def log_message(self, fmt, *args):
        pass

    def protokoll(self, status):
        dauer = (time.time() - self._t0) * 1000
        pfad = self.path.split("?", 1)[0]
        if pfad.startswith("/api/"):
            pfad = "/api/" + pfad[5:40]
        sys.stdout.write("%s %s %s %.0fms\n" % (self.command, pfad[:60], status, dauer))
        sys.stdout.flush()

    # --- Kopfzeilen ---
    def cors(self):
        self.send_header("Access-Control-Allow-Origin", ORIGIN)
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type")
        self.send_header("Access-Control-Expose-Headers", "X-Versuch, X-Speicher, X-Fehlend")
        self.send_header("Access-Control-Max-Age", "86400")
        self.send_header("Vary", "Origin")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")

    def antwort_json(self, obj, status=200):
        daten = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.cors()
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(daten)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(daten)
        self.protokoll(status)
        if status >= 400 or (isinstance(obj, dict) and obj.get("result", 0) not in (0, None)):
            with ZLOCK:
                ZAEHLER["fehler"] += 1

    def antwort_roh(self, daten, ctype):
        """pCloud-Antwort unveraendert weitergeben (nur Fehler zaehlen)."""
        self.send_response(200)
        self.cors()
        self.send_header("Content-Type", ctype if "json" in ctype else "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(daten)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(daten)
        self.protokoll(200)
        m = RESULT.search(daten[:400])
        if not m or m.group(1) != b"0":
            with ZLOCK:
                ZAEHLER["fehler"] += 1

    def schluessel(self):
        if self.headers.get("Origin") != ORIGIN:
            raise Fehler(403, 9001, "Herkunft nicht erlaubt")
        auth = self.headers.get("Authorization", "")
        token = auth[7:].strip() if auth.startswith("Bearer ") else ""
        if not token or len(token) > 512:
            raise Fehler(401, 9002, "Kein Zugriffsschluessel")
        return token

    def parameter(self):
        q = urllib.parse.urlsplit(self.path).query
        return dict(urllib.parse.parse_qsl(q, keep_blank_values=True))

    # --- Methoden ---
    def do_OPTIONS(self):
        self._t0 = time.time()
        self.send_response(204)
        self.cors()
        self.send_header("Content-Length", "0")
        self.end_headers()
        self.protokoll(204)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        self._start()
        try:
            pfad = urllib.parse.urlsplit(self.path).path
            if pfad == "/status":
                return self.antwort_json({
                    "dienst": "notizen-vermittler", "version": VERSION, "result": 0,
                    "laufzeit_s": int(time.time() - START),
                    "anfragen": ZAEHLER["anfragen"], "fehler": ZAEHLER["fehler"],
                    "haenger": ZAEHLER["haenger"], "wiederholungen": ZAEHLER["wiederholungen"],
                    "python": sys.version.split()[0],
                })
            token = self.schluessel()
            p = self.parameter()
            if pfad.startswith("/api/"):
                m = pfad[5:]
                if m not in ERLAUBT:
                    raise Fehler(403, 9005, "Methode nicht erlaubt")
                p.pop("access_token", None)
                return self.antwort_roh(*pcloud_roh(m, p, token))
            if pfad == "/datei":
                return self.datei(p, token)
            if pfad == "/paket":
                return self.paket(p, token)
            raise Fehler(404, 9006, "Unbekannter Pfad")
        except Fehler as f:
            self.fehler(f)
        except (BrokenPipeError, ConnectionResetError):
            self.protokoll("abgebrochen")

    def do_POST(self):
        self._start()
        try:
            pfad = urllib.parse.urlsplit(self.path).path
            token = self.schluessel()
            p = self.parameter()
            if pfad == "/hochladen":
                return self.hochladen(p, token)
            if pfad.startswith("/api/"):
                # gleiche Methoden auch per POST mit Formular-Rumpf
                m = pfad[5:]
                if m not in ERLAUBT:
                    raise Fehler(403, 9005, "Methode nicht erlaubt")
                laenge = int(self.headers.get("Content-Length") or 0)
                if laenge > 65536:
                    raise Fehler(413, 9007, "Rumpf zu gross")
                rumpf = self.rfile.read(laenge).decode("utf-8", "replace") if laenge else ""
                p.update(dict(urllib.parse.parse_qsl(rumpf, keep_blank_values=True)))
                p.pop("access_token", None)
                return self.antwort_roh(*pcloud_roh(m, p, token))
            raise Fehler(404, 9006, "Unbekannter Pfad")
        except Fehler as f:
            self.fehler(f)
        except (BrokenPipeError, ConnectionResetError):
            self.protokoll("abgebrochen")

    def _start(self):
        self._t0 = time.time()
        with ZLOCK:
            ZAEHLER["anfragen"] += 1

    def fehler(self, f):
        obj = {"result": f.result, "error": f.text}
        obj.update(f.extra)
        obj.pop("pcloud", None)
        try:
            self.antwort_json(obj, f.status)
        except (BrokenPipeError, ConnectionResetError):
            self.protokoll("abgebrochen")

    # /datei?fileid=123
    def datei(self, p, token):
        fileid = p.get("fileid", "")
        if not fileid.isdigit():
            raise Fehler(400, 9003, "fileid fehlt")
        r, versuch, speicher = oeffne_datei(fileid, token)
        laenge = r.headers.get("Content-Length")
        ctype = r.headers.get("Content-Type") or "application/octet-stream"
        daten = None
        if laenge and laenge.isdigit() and int(laenge) <= PAKET_MAX_GROESSE:
            # 1.0.2: kleinere Dateien erst vollstaendig lesen – haengt es, neuer Versuch, bevor etwas gesendet ist
            try:
                with r:
                    daten = r.read(int(laenge) + 1)
                if len(daten) != int(laenge):
                    raise http.client.IncompleteRead(daten, int(laenge) - len(daten))
            except (TimeoutError, OSError, http.client.HTTPException):
                zaehle("haenger")
                daten, _ = lies_datei(fileid, token)
                versuch += 1
            r = None
        self.send_response(200)
        self.cors()
        self.send_header("Content-Type", ctype)
        if daten is not None:
            self.send_header("Content-Length", str(len(daten)))
        elif laenge:
            self.send_header("Content-Length", laenge)
        self.send_header("X-Versuch", str(versuch))
        self.send_header("X-Speicher", speicher)
        self.end_headers()
        if self.command == "HEAD":
            if r is not None:
                r.close()
        elif daten is not None:
            self.wfile.write(daten)
        else:
            try:
                with r:
                    while True:
                        block = r.read(CHUNK)
                        if not block:
                            break
                        self.wfile.write(block)
            except (TimeoutError, http.client.HTTPException):
                # Haenger mitten in einer grossen Datei: Verbindung abbrechen, Notizen Web wiederholt
                zaehle("haenger")
                self.close_connection = True
                self.protokoll("haenger")
                return
        self.protokoll(200)

    # /paket?fileids=1,2,3  -> ZIP, Eintragsname = fileid; Fehlschlaege in "_fehlend.json"
    def paket(self, p, token):
        ids = [x for x in p.get("fileids", "").split(",") if x]
        if not ids or not all(x.isdigit() for x in ids):
            raise Fehler(400, 9003, "fileids fehlt")
        if len(ids) > PAKET_MAX_DATEIEN:
            raise Fehler(400, 9008, "Hoechstens %d Dateien je Paket" % PAKET_MAX_DATEIEN)
        ids = list(dict.fromkeys(ids))
        komprimiert = p.get("z") == "1"
        summe = [0]
        slock = threading.Lock()

        def reserviere(n):
            with slock:
                if summe[0] + n > PAKET_MAX_GESAMT:
                    return False
                summe[0] += n
                return True

        def hole(fid):
            reserviert = [0]

            def pruefe(laenge):
                if laenge > PAKET_MAX_GROESSE:
                    return "zu gross"
                if not reserviere(laenge):
                    return "spaeter"
                reserviert[0] = laenge
                return None
            try:
                daten, grund = lies_datei(fid, token, pruefe)
                if grund:
                    return fid, None, grund
                if len(daten) > PAKET_MAX_GROESSE:
                    return fid, None, "zu gross"
                if len(daten) > reserviert[0] and not reserviere(len(daten) - reserviert[0]):
                    return fid, None, "spaeter"
                return fid, daten, None
            except Fehler as f:
                return fid, None, "%s %s" % (f.result, f.text)
            except Exception as e:  # nie das ganze Paket scheitern lassen
                return fid, None, "spaeter " + type(e).__name__

        with ThreadPoolExecutor(max_workers=PAKET_PARALLEL) as ex:
            ergebnisse = list(ex.map(hole, ids))
        fehlend = {fid: grund for fid, daten, grund in ergebnisse if daten is None}

        puffer = io.BytesIO()
        art = zipfile.ZIP_DEFLATED if komprimiert else zipfile.ZIP_STORED
        with zipfile.ZipFile(puffer, "w", art) as z:
            for fid, daten, _ in ergebnisse:
                if daten is not None:
                    z.writestr(zipfile.ZipInfo(fid, (1980, 1, 1, 0, 0, 0)), daten, compress_type=art,
                               compresslevel=6 if komprimiert else None)
            z.writestr("_fehlend.json", json.dumps(fehlend))
        inhalt = puffer.getvalue()
        self.send_response(200)
        self.cors()
        self.send_header("Content-Type", "application/zip")
        self.send_header("Content-Length", str(len(inhalt)))
        self.send_header("X-Fehlend", str(len(fehlend)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(inhalt)
        self.protokoll(200)

    # POST /hochladen?folderid=1&filename=a.txt   (Rumpf = Dateiinhalt)
    def hochladen(self, p, token):
        folderid, name = p.get("folderid", ""), p.get("filename", "")
        if not folderid.isdigit() or not name or "/" in name or len(name) > 255:
            raise Fehler(400, 9003, "folderid/filename fehlt oder ungueltig")
        laenge = self.headers.get("Content-Length")
        if laenge is None or not laenge.isdigit():
            raise Fehler(411, 9009, "Content-Length fehlt")
        laenge = int(laenge)
        if laenge > MAX_UPLOAD:
            raise Fehler(413, 9007, "Datei zu gross")

        grenze = "nz" + uuid.uuid4().hex
        def feld(n, wert):
            return ("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n"
                    % (grenze, n, wert)).encode("utf-8")
        dateiname = name.replace('"', "_").replace("\r", "_").replace("\n", "_")
        kopf = (feld("access_token", token) + feld("folderid", folderid) + feld("nopartial", "1")
                + ("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%s\"\r\n"
                   "Content-Type: application/octet-stream\r\n\r\n" % (grenze, dateiname)).encode("utf-8"))
        fuss = ("\r\n--%s--\r\n" % grenze).encode("utf-8")
        rfile = self.rfile

        def teile():
            yield kopf
            rest = laenge
            while rest > 0:
                block = rfile.read(min(CHUNK, rest))
                if not block:
                    raise Fehler(400, 9003, "Rumpf unvollstaendig")
                rest -= len(block)
                yield block
            yield fuss

        req = urllib.request.Request(
            API + "/uploadfile", data=teile(), method="POST",
            headers={"Content-Type": "multipart/form-data; boundary=" + grenze,
                     "Content-Length": str(len(kopf) + laenge + len(fuss)),
                     "User-Agent": "notizen-vermittler/" + VERSION})
        try:
            with urllib.request.urlopen(req, timeout=max(TIMEOUT, 600)) as r:
                obj = json.loads(r.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            raise Fehler(502, 9010, "pCloud-API antwortet mit HTTP %d" % e.code)
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            raise Fehler(502, 9011, "pCloud-API nicht erreichbar: %s" % type(e).__name__)
        self.antwort_json(obj)


def main():
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    srv.daemon_threads = True
    sys.stdout.write("notizen-vermittler %s lauscht auf %s:%d, Origin %s\n" % (VERSION, HOST, PORT, ORIGIN))
    sys.stdout.flush()
    srv.serve_forever()


if __name__ == "__main__":
    main()
PYEOF
chmod 0644 "$ZIEL/vermittler.py"
python3 -I -m py_compile "$ZIEL/vermittler.py" && rm -rf "$ZIEL/__pycache__"
cat > /etc/systemd/system/notizen-vermittler.service <<EOF
[Unit]
Description=Notizen-Vermittler (pCloud fuer Notizen Web)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/python3 -I $ZIEL/vermittler.py
Environment=NZ_PORT=$PORT
Environment=PYTHONUNBUFFERED=1
Restart=always
RestartSec=3
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
MemoryMax=1G

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable notizen-vermittler >/dev/null 2>&1
systemctl restart notizen-vermittler
ok "Dienst notizen-vermittler eingerichtet (startet automatisch neu)"

schritt "5. Firewall"
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw allow 443/udp >/dev/null
ufw allow 22/tcp >/dev/null
ufw --force enable >/dev/null
ok "Offen: 80, 443 und 22 (SSH, Anmeldung nur mit Schluessel)"

schritt "6. Pruefung"
systemctl restart caddy
sleep 3
FEHLER=0
if systemctl is-active --quiet notizen-vermittler; then ok "Vermittler laeuft"; else warn "Vermittler laeuft NICHT"; FEHLER=1; fi
if systemctl is-active --quiet caddy; then ok "Caddy laeuft"; else warn "Caddy laeuft NICHT"; FEHLER=1; fi
STATUS=$(curl -s --max-time 5 "http://127.0.0.1:$PORT/status" || true)
case "$STATUS" in *'"result": 0'*) ok "Vermittler antwortet: $STATUS";; *) warn "Vermittler antwortet nicht"; FEHLER=1;; esac
EIGENE_IP=$(curl -4 -s --max-time 10 https://api.ipify.org || hostname -I | awk '{print $1}')
DNS_IP=$(getent ahostsv4 "$DOMAIN" | awk 'NR==1{print $1}' || true)
ok "Adresse dieses Servers: $EIGENE_IP"
if [ -n "$DNS_IP" ] && [ "$DNS_IP" = "$EIGENE_IP" ]; then
  ok "$DOMAIN zeigt auf diesen Server"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if curl -s --max-time 10 "https://$DOMAIN/status" | grep -q '"result": 0'; then
      ok "HTTPS funktioniert: https://$DOMAIN/status"; break
    fi
    [ "$i" -eq 12 ] && { warn "HTTPS noch nicht erreichbar (Zertifikat?) - spaeter erneut pruefen"; FEHLER=1; }
    sleep 10
  done
else
  warn "$DOMAIN zeigt noch nicht auf diesen Server (DNS: ${DNS_IP:-keine Antwort})."
  warn "Caddy holt das Zertifikat automatisch, sobald der DNS-Eintrag stimmt."
fi

schritt "Fertig"
if [ "$FEHLER" -eq 0 ]; then echo "  ERGEBNIS: alles in Ordnung"; else echo "  ERGEBNIS: bitte Meldungen mit [!!] pruefen"; fi
echo "  Protokoll: $LOG"
