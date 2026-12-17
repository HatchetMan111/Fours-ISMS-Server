# 🛡️ FOURS ISMS – Proxmox-Installer

Ein-Klick-Installer für [FOURS](https://gitlab.com/dss-it-security/fours) (AGPL-3.0-or-later)
auf Proxmox VE – im Stil der [Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE/).

**FOURS** ist ein kostenloses Open-Source-ISMS (Informations-Sicherheits-Management-System)
für **ISO 27001 auf Basis von BSI IT-Grundschutz**: Mandanten/Organisationen, Assets,
Bausteine, Risiken, Maßnahmen, SOA-Export, Aufgaben, Audits und NIS2-Unterstützung.
Es besteht aus einem FastAPI-Backend, einem React-Frontend und einer MariaDB und wird
als Docker-Composition betrieben.

Grundlage: [Anleitung „FOURS – kostenloses ISMS für ISO 27001 … unter Debian 13 installieren“](https://blog.ralf-peter-kleinert.de/anleitungen/fours-kostenloses-isms-fuer-iso-27001-auf-der-basis-von-it-grundschutz-unter-debian-13-installieren/).

## Installation (Einzeiler, auf dem Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Fours-ISMS-Server/main/install/fours.sh)"
```

Das Script:

- erstellt einen **unprivilegierten LXC** (Default: **4 vCPU, 8 GB RAM, 64 GB Disk** –
  Upstream-Empfehlung, Debian 13 bevorzugt, `nesting=1,keyctl=1`, `onboot=1`, Hostname
  `fours`, nächste freie CT-ID ab 200). Das Template wird **arch-bewusst** gewählt
  (amd64/arm64 passend zum Host) und der Container-Start aktiv verifiziert.
- wählt den Storage automatisch: Thin-Pools zuerst, aber nur mit **≥ 20 GiB frei**
  (fast volle Thin-Pools werden mit Warnung übersprungen, damit z. B. ein zu 95 %
  gefüllter `local-lvm` nicht den Host-Storage volllaufen lässt); warnt, wenn der Host
  weniger RAM als den CT-Wert hat.
- installiert **Docker CE** aus dem offiziellen Debian-Repository (`download.docker.com`).
- klont das FOURS-Repo **gepinnt auf Tag `1.1.1-1`** (Commit `055b6bdc`, 2026-09-23) nach
  `/opt/fours` und baut die beiden Images `api1` (FastAPI/Python 3.13) und `nginx`
  (React/Vite + Nginx) lokal – MariaDB kommt als offizielles `mariadb:lts-noble`-Image.
- erzeugt alle nötigen Konfigurationsdateien aus den Upstream-Samples:
  - `backend/db/.password` (64-Hex-DB-Passwort, Compose-Secret),
  - `backend/.env` + `.env` (Secret Key 128-Hex, DB-Passwort, `VITE_HOST=https://<IP>`,
    `MAIL_SYSTEM_ACTIVE=false`, `VITE_DEV=false`, `MAX_LOGIN_FAILURES=3`, …),
  - `frontend/.env`, `frontend/Dockerfile`, `frontend/nginx/nginx.conf`, `compose.yaml`.
- erstellt ein **selbstsigniertes HTTPS-Zertifikat** (RSA 4096, 10 Jahre, SAN=IP) unter
  `/etc/letsencrypt/live/<CT-IP>/` und konfiguriert Nginx auf `server_name <CT-IP>`;
  Port 80 leitet auf 443 um. Die Anwendung ist nur im LAN erreichbar – **kein**
  Port-Forwarding, DB (3306) und API (8000) bleiben im internen Docker-Netz.
- richtet **systemd** ein (`fours.service`: attached `docker compose up`, `Restart=always`)
  → reboot-sicher.
- legt das erste **Admin-Konto** non-interaktiv an (`cmd.sh createadmin --email … --password …`).
  Der Admin muss das Passwort beim ersten Login ändern (FOURS-Regel `change_password`).
  Generierte Admin-Passwörter erfüllen die Backend-Regeln (8+ Zeichen, Groß-/Klein-
  buchstabe, Ziffer, kein Vor-/Nachname im Passwort).
- schreibt alle Zugangsdaten in **`/root/fours-zugangsdaten.txt` (chmod 600)** im CT:
  DB-Passwort, `SECRET_KEY`, Admin-E-Mail/Passwort, Host, Version.
- verifiziert: systemd-Service aktiv, alle 3 Compose-Services laufen, HTTPS-Web-UI + Health-
  Endpoint (`/api/stats/health`) antworten, vom Proxmox-Host mit Zertifikatsprüfung erreichbar.

Am Ende bekommst du:

- **Web-UI:** `https://<LXC-IP>/` (selbstsigniertes Zertifikat akzeptieren)
- **Admin-Login:** E-Mail + temporäres Passwort (in `/root/fours-zugangsdaten.txt`, wird beim
  ersten Login geändert)

### Optionen (hinter dem schließenden Anführungszeichen anhängen)

```bash
... " --id 210 --ip 192.168.1.60/24 --gateway 192.168.1.1
... " --admin-email admin@example.org --admin-password 'MeinPasswort1'
... " --cores 4 --memory 8192 --rootfs 64
... " --version 1.1.1-1
... " --force
```

| Option | Bedeutung | Default |
|---|---|---|
| `--id ID` | Container-ID | nächste freie ab 200 |
| `--hostname NAME` | Container-Hostname | `fours` |
| `--storage NAME` | Storage für rootfs | automatisch (Thin-Pool zuerst) |
| `--rootfs GB` / `--disk GB` | Disk-Größe | `64` |
| `--cores N` | vCPUs | `4` |
| `--memory MB` | RAM | `8192` |
| `--swap MB` | Swap | `2048` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--ip CIDR\|dhcp` | Statische IP | `dhcp` |
| `--gateway GW` | Gateway für statische IP | – |
| `--password PW` | Root-Passwort des CT | generiert |
| `--sshkey PFAD\|URL` | SSH-Public-Key für root im CT | – |
| `--admin-email MAIL` | E-Mail des ersten Admin-Kontos | `admin@fours.lan` |
| `--admin-password PW` | Admin-Passwort | generiert |
| `--admin-firstname N` | Vorname des Admins | `Admin` |
| `--admin-lastname N` | Nachname des Admins | `FOURS` |
| `--version REF` | Git-Tag/-Commit von FOURS | `1.1.1-1` |
| `--force` | vorhandenen CT mit gleichem Hostname löschen und neu anlegen | – |
| `--yes` / `-y` | Rückfragen überspringen | – |
| `--update` | FOURS im bestehenden CT aktualisieren | – |
| `--uninstall` | CT stoppen und löschen (ALLE Daten weg!) | – |
| `--status` | Status anzeigen | – |
| `--debug` | vollständiges `bash -x`-Trace | – |

### Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Build + Betrieb (Default, Upstream-Empfehlung) | 4 | 8192 MB | 64 GB |
| Minimal (kleine Instanz, langsamere Builds) | 2 | 4096 MB | 32 GB |

Der erste Build (npm/Vite + Python-Pakete in Docker) ist CPU- und RAM-intensiv; 4 GB RAM
sind Untergrenze, 8 GB empfohlen. Das Disk-Image ist auf Thin-Pools nur so groß wie
tatsächlich belegt.

## Nach dem Paste – Schritt für Schritt

1. **Abfragen:** Admin-E-Mail (nur interaktiv; `--admin-email` überspringt die Frage) –
   danach läuft alles automatisch.
2. **Template + CT:** Debian-13-Template (passende Architektur) wird geladen/prüfend
   gewählt, Container `fours` angelegt und gestartet (Start wird aktiv verifiziert).
3. **Netzwerk + DNS:** IPv4 abwarten, DNS 3× prüfen (bei flaky DHCP-DNS automatischer
   Fallback + dhclient-Hook).
4. **Basis + Docker:** Pakete installieren, Docker CE aus dem offiziellen Debian-Repo.
5. **FOURS:** Quellcode pinnen/klonen, Konfiguration + Secrets + Zertifikat erzeugen,
   Images bauen, MariaDB → API (Migration) → Nginx starten (mit Health-Wartezeiten),
   Admin-Konto anlegen, systemd-Service starten.
6. **Verifikation:** Service aktiv, 3 Compose-Services laufen, HTTPS/Health im CT,
   Erreichbarkeit vom Host mit Zertifikatsprüfung.
7. **URL:** `https://<CT-IP>/` – Zertifikat im Browser akzeptieren, mit dem Admin-Konto
   anmelden und das temporäre Passwort ändern.

## Update / Status / Deinstall

```bash
# Update auf den im Script gepinnten Stand (git fetch+checkout, Images neu bauen,
# Stack neu starten; DB-Daten, Secrets, Zertifikat bleiben erhalten)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Fours-ISMS-Server/main/install/fours.sh)" --update

# Anderen Git-Tag/Commit einspielen
... " --update --version 1.1.2

# Status (Service, Compose-Services, HTTPS, Zertifikat-Fingerprint)
... " --status

# Deinstallieren (CT + alle Daten; Sicherheitsabfrage, mit --yes überspringen)
... " --uninstall
```

**IP-Wechsel (DHCP):** `VITE_HOST` wird ins Frontend-Image gebacken und das Zertifikat ist
an die IP gebunden. Das Installations-Script erkennt beim `--update` eine geänderte CT-IP,
baut Konfiguration + Zertifikat neu und rebuildet die Images. Besser: statische IP
(`--ip … --gateway …`) oder DHCP-Reservierung im Router.

## Architektur im Container

```
LXC fours (Debian 13, unprivileged, nesting=1,keyctl=1, onboot=1)
├── Docker CE
│   ├── foursdb     mariadb:lts-noble   (nur internes Compose-Netz, Volume db-data, /var/lib/fours)
│   ├── foursapi1   Build ./backend     (FastAPI/Python 3.13, DB-Migration beim Start, Port 8000 intern)
│   └── foursnginx  Build ./frontend    (React/Vite-Build + Nginx, 0.0.0.0:80 → 443)
├── /etc/letsencrypt/live/<IP>/         (selbstsigniertes Zertifikat, 10 Jahre)
├── /opt/fours/                         (Quellcode + generierte Configs + .env)
├── /root/fours-zugangsdaten.txt        (chmod 600: DB-PW, SECRET_KEY, Admin-Zugang)
└── systemd: fours.service              (docker compose up, Restart=always)
```

## Sicherheit & Stolpersteine

- **Selbstsigniertes Zertifikat:** normal für eine LAN-Instanz ohne Domain. Browser-Warnung
  akzeptieren; Fingerprint (SHA-256) zeigt der Installer in Zusammenfassung und `--status`.
  Für eine öffentliche Domain bräuchte es ein echtes Zertifikat (certbot/ACME) – die
  Nginx-Konfiguration nutzt denselben Pfad `/etc/letsencrypt/live/<name>/`.
- **Kein Internet-Exposure:** Ports 80/443 nur im LAN erreichbar lassen; Fernzugriff über
  VPN (z. B. WireGuard). Kein Port-Forwarding im Router.
- **Zugangsdaten:** `/root/fours-zugangsdaten.txt` im CT ist chmod 600 und enthält alle
  Secrets. Sicher aufbewahren (Passwortmanager), nicht in Backups/Repos veröffentlichen.
  Das Admin-Passwort ist temporär und wird beim ersten Login geändert.
- **Backups:** `vzdump`/Proxmox-Backup des CTs oder regelmäßiger `mariadb-dump` (im Repo
  gibt es `backend/db/backup.sh` als Vorlage). Daten liegen in Docker-Volumes im CT;
  `pct destroy` löscht sie.
- **Docker in LXC:** benötigt `nesting=1,keyctl=1` (setzt der Installer). Unprivilegiert
  ist Default; kein privilegierter CT nötig.
- **Erster Build dauert:** npm install + Vite-Build + Python-Abhängigkeiten laufen in
  Docker; auf schwacher Hardware 5–15 Minuten. Der Installer wartet auf DB-/API-Health,
  bevor Nginx startet.
- **Mail-Versand:** standardmäßig aus (`MAIL_SYSTEM_ACTIVE=false`). Für Passwort-Reset-
  Mails SMTP-Daten in `/opt/fours/backend/.env` eintragen und `--update` ausführen.
- **Upstream-Änderungen:** Configs werden bei jedem `--update` aus den aktuellen
  `*.sample`-Dateien neu erzeugt (Secrets/Admin bleiben aus dem State erhalten). Eigene
  Anpassungen an `.env`/`compose.yaml` werden dabei überschrieben.

## Troubleshooting

- **`createadmin` scheitert mit „special-use or reserved name“:** Das Backend nutzt
  `email-validator`; reservierte Domains wie `.local` werden abgelehnt. Der Installer
  prüft das bereits und schlägt `admin@fours.lan` als Default vor – für die eigene
  Admin-Adresse eine normale Domain oder z. B. `.lan`/`.internal` verwenden.
- **Nginx startet nicht mit `socket() [::]:443 failed (97: Address family not supported
  by protocol)`:** Auf Hosts mit deaktiviertem IPv6 die beiden `listen [::]:…`-Zeilen in
  `/opt/fours/frontend/nginx/nginx.conf` entfernen und `--update` ausführen (baut das
  Nginx-Image neu).
- **Build bricht mit Speicherfehler ab:** `--memory 12288` (12 GB) oder mehr setzen und
  erneut installieren; der erste Frontend-/Backend-Build ist der RAM-Höhepunkt.
- **CT-IP hat sich per DHCP geändert:** `--update` ausführen (Konfiguration, Zertifikat
  und Images werden auf die neue IP gebracht) oder statische IP/DHCP-Reservierung setzen.
- **Logs:** `pct exec <CTID> -- docker compose --project-directory /opt/fours logs -f`
  bzw. `/var/log/fours-setup.log` im CT; der Installer schreibt zusätzlich ein Log unter
  `/tmp/fours-installer-*.log` auf dem Host (chmod 600).

## Dateien

- `install/fours.sh` – Host-Installer (Einzeiler-Ziel) inkl. In-Container-Setup
- `harness/run.sh` – Mock-Harness (Testet Installer-Logik ohne Proxmox-Host)
- `LICENSE` – MIT (Installer; FOURS selbst ist AGPL-3.0-or-later)
