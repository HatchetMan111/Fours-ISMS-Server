#!/usr/bin/env bash
# =============================================================================
#  🛡️  FOURS ISMS – One-Click-Installer (Proxmox VE)
#  Installer-Repo: https://github.com/HatchetMan111/Fours-ISMS-Server
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 13) und installiert
#  darin FOURS (https://gitlab.com/dss-it-security/fours, AGPL-3.0-or-later):
#  das kostenlose Open-Source-ISMS für ISO 27001 auf Basis von BSI IT-
#  Grundschutz (FastAPI-Backend + React-Frontend + MariaDB).
#
#  Architektur im Container: Docker CE + offizielle Compose-Architektur aus dem
#  Upstream-Repo (3 Services: foursdb/MariaDB, foursapi1/FastAPI,
#  foursnginx/Nginx+React). DB und API bleiben im internen Docker-Netz, nach
#  außen gehen nur 80 (Redirect) und 443 (HTTPS mit selbstsigniertem Zertifikat
#  für die CT-IP). Admin-Konto wird non-interaktiv angelegt; alle Zugangsdaten
#  landen in /root/fours-zugangsdaten.txt (chmod 600).
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Fours-ISMS-Server/main/install/fours.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --ip 192.168.1.60/24 --gateway 192.168.1.1
#        --admin-email admin@example.org --cores 4 --memory 8192 --rootfs 64
#
#  Update / Deinstall / Status / Debug:
#    ... " --update  |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="fours"
APP_DIR="/opt/fours"
UPSTREAM_REPO="https://gitlab.com/dss-it-security/fours.git"
FOURS_VERSION="1.1.1-1"      # Git-Tag (2026-09-23, Commit 055b6bdc, v1.1.1-1);
                             # --version überschreibt; Update zieht diesen Stand
CT_ID=""                     # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="fours"
CT_STORAGE=""                # leer = automatische Wahl (Thin-Pool zuerst)
CT_ROOTFS=64                 # GB – Upstream-Empfehlung (Docker-Builds + DB + Backups)
CT_CORES=4                   # vCPU – Upstream-Empfehlung (React-Build, FastAPI, MariaDB)
CT_MEMORY=8192               # MB – Upstream-Empfehlung (npm/Python-Build + 3 Services)
CT_SWAP=2048                 # MB Puffer für Build- und Pull-Spitzen
CT_BRIDGE="vmbr0"
CT_IP="dhcp"                 # "dhcp" oder statisch als CIDR, z. B. 192.168.1.60/24
CT_GATEWAY=""                # nur bei statischer IP nötig
CT_PASSWORD=""               # leer = automatisch generieren
CT_SSHKEY=""                 # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""
ADMIN_EMAIL=""               # leer = admin@fours.lan
ADMIN_PASSWORD=""            # leer = automatisch generieren
ADMIN_FIRSTNAME="Admin"
ADMIN_LASTNAME="FOURS"
TEMPLATE_VOLID=""
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
CURRENT_STAGE="Initialisierung"
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Fours-ISMS-Server/main/install/fours.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging) ─────────────────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
touch "$LOG_FILE" 2>/dev/null || true
chmod 600 "$LOG_FILE" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    err "Phase: ${CURRENT_STAGE:-unbekannt} | CTID: ${CT_ID:-<noch nicht gesetzt>}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/fours-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            docker compose --project-directory /opt/fours ps -a 2>/dev/null || true
            echo "--- docker compose logs (letzte 25 Zeilen) ---"
            docker compose --project-directory /opt/fours logs --tail 25 2>/dev/null || true
            echo "--- journalctl -u fours -u docker ---"
            journalctl -u fours --no-pager 2>/dev/null | tail -n 10 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
    local id="$ID_SCAN_START"
    while {
        pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id" ||
        { command -v qm >/dev/null 2>&1 && qm list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; }
    }; do
        id=$((id + 1))
    done
    echo "$id"
}

find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}'
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $().
    local ct_id="$1" ip=""
    ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null \
        | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
    if [[ -z "$ip" && "$CT_IP" != "dhcp" ]]; then
        ip="${CT_IP%%/*}"
    fi
    printf '%s' "$ip"
    return 0
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null \
            | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$ip" != 127.* ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IPv4 bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – apt, Docker-Registry und GitLab brauchen DNS.
    # DHCP-DNS war in der Praxis flaky: 3 Erfolge in Folge verlangen, sonst
    # Fallback-Nameserver + dhclient-Hook.
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts download.docker.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf && chmod 644 /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts download.docker.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    local ct_id="$1" state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null \
            | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            ok "Container läuft (IP: ${ip})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IPv4 (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

select_storage() {
    # Thin-Pools (lvmthin/zfspool/btrfs) vor dir/lvm; Host-Root-Platte vermeiden.
    if [[ -n "$CT_STORAGE" ]]; then
        if command -v pvesm >/dev/null 2>&1; then
            if pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE"; then
                return 0
            fi
            warn "Storage '$CT_STORAGE' ist nicht in pvesm status --content rootdir gelistet – versuche es trotzdem."
        fi
        return 0
    fi
    local pvesm_out="" thin_sel="" other_sel="" name type status _total _used avail _pct
    local skipped="" best_sel="" best_avail=0
    local min_free_kib=$((20 * 1024 * 1024))   # 20 GiB Mindestreserve
    pvesm_out=$(pvesm status --content rootdir 2>/dev/null || true)
    if [[ -n "$pvesm_out" ]]; then
        while read -r name type status _total _used avail _pct; do
            [[ -z "$name" || "$name" == "Name" ]] && continue
            [[ "$status" == "active" ]] || continue
            [[ "$avail" =~ ^[0-9]+$ ]] || avail=0
            if (( avail > best_avail )); then
                best_avail=$avail
                best_sel="$name"
            fi
            if (( avail < min_free_kib )); then
                skipped+="${name} (${type}, $((avail / 1024 / 1024)) GiB frei) "
                continue
            fi
            case "$type" in
                lvmthin|zfspool|btrfs) [[ -z "$thin_sel" ]] && thin_sel="$name" ;;
                dir|lvm) [[ -z "$other_sel" ]] && other_sel="$name" ;;
            esac
        done <<<"$pvesm_out"
    fi
    if [[ -n "$skipped" ]]; then
        warn "Storage(s) mit zu wenig freiem Platz (<20 GiB) übersprungen: ${skipped}"
    fi
    if [[ -n "$thin_sel" ]]; then
        CT_STORAGE="$thin_sel"
        info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool)"
    elif [[ -n "$other_sel" ]]; then
        CT_STORAGE="$other_sel"
        warn "Kein Thin-Pool mit genug Platz verfügbar – nutze '${CT_STORAGE}'."
    elif [[ -n "$best_sel" ]]; then
        CT_STORAGE="$best_sel"
        warn "Kein Storage mit ≥20 GiB frei – nutze den größten: '${CT_STORAGE}' ($((best_avail / 1024 / 1024)) GiB frei)."
    else
        CT_STORAGE="local-lvm"
        warn "Storage nicht ermittelbar – Fallback 'local-lvm'"
    fi
}

prepare_template() {
    # ARCH-BEWUSST: im Template-Cache können amd64 UND arm64 liegen – sort -rV
    # würde _arm64 vor _amd64 wählen; ein falsches Rootfs startet nicht.
    local host_arch template=""
    host_arch=$(dpkg --print-architecture 2>/dev/null || uname -m || true)
    case "$host_arch" in
        x86_64|amd64)  host_arch="amd64" ;;
        aarch64|arm64) host_arch="arm64" ;;
        *) die "Nicht unterstützte Host-Architektur: '${host_arch}' (amd64/arm64 erwartet)" ;;
    esac
    info "Host-Architektur: ${host_arch}"

    local pattern="debian-1[23]-standard[^ ]*_${host_arch}\\.tar\\.(zst|gz)"
    template=$(pveam list local 2>/dev/null | awk '{print $1}' \
        | grep -oE "$pattern" | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein Debian-12/13-${host_arch}-Template lokal – lade es herunter ..."
        pveam update >/dev/null 2>&1 || true
        template=$(pveam available --section system 2>/dev/null | awk '{print $2}' \
            | grep -oE "$pattern" | sort -rV | head -1 || true)
        [[ -n "$template" ]] || die "Kein debian-12/13-standard_${host_arch}-Template gefunden (pveam available)."
        pveam download local "$template" >/dev/null 2>&1 || die "Template-Download fehlgeschlagen: $template"
    fi
    pveam list local 2>/dev/null | awk '{print $1}' | grep -qF "$template" \
        || die "Template $template nicht im lokalen Speicher gefunden (pveam list local)."
    TEMPLATE_VOLID="local:vztmpl/${template}"
    ok "Template: $template (arch ${host_arch})"
}

generate_hex() {
    local bytes="$1"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$bytes"
    else
        od -An -N "$bytes" -tx1 /dev/urandom | tr -d ' \n'
    fi
}

generate_admin_password() {
    local i cand=""
    for i in $(seq 1 10); do
        cand="$(generate_hex 6)Aa1"
        if ( validate_admin_password "$cand" ) >/dev/null 2>&1; then
            printf '%s' "$cand"
            return 0
        fi
    done
    printf '%s' "$cand"
}

validate_admin_password() {
    local pw="${1:-}" fn="${ADMIN_FIRSTNAME:-}" ln="${ADMIN_LASTNAME:-}"
    [[ -n "$pw" ]] || die "Admin-Passwort darf nicht leer sein."
    ((${#pw} >= 8)) || die "Admin-Passwort muss mindestens 8 Zeichen lang sein."
    if ! [[ "$pw" =~ [a-z] && "$pw" =~ [A-Z] && "$pw" =~ [0-9] ]]; then
        die "Admin-Passwort braucht mindestens 1 Kleinbuchstaben, 1 Großbuchstaben und 1 Ziffer (FOURS-Regel)."
    fi
    if [[ "$pw" == *[[:cntrl:]]* ]]; then
        die "Admin-Passwort darf keine Steuerzeichen enthalten."
    fi
    local lc_pw lc_fn lc_ln
    lc_pw=$(printf '%s' "$pw" | tr '[:upper:]' '[:lower:]')
    lc_fn=$(printf '%s' "$fn" | tr '[:upper:]' '[:lower:]')
    lc_ln=$(printf '%s' "$ln" | tr '[:upper:]' '[:lower:]')
    if [[ -n "$lc_fn" && "$lc_pw" == *"$lc_fn"* ]]; then
        die "Admin-Passwort darf den Vornamen (${fn}) nicht enthalten (FOURS-Regel)."
    fi
    if [[ -n "$lc_ln" && "$lc_pw" == *"$lc_ln"* ]]; then
        die "Admin-Passwort darf den Nachnamen (${ln}) nicht enthalten (FOURS-Regel)."
    fi
}

validate_options() {
    if [[ -n "$CT_ID" ]]; then
        [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "Container-ID muss numerisch sein: '$CT_ID'"
        ((CT_ID >= 100 && CT_ID <= 999999999)) || die "Container-ID muss zwischen 100 und 999999999 liegen."
    fi
    [[ "$CT_CORES" =~ ^[0-9]+$ ]] && ((CT_CORES >= 1 && CT_CORES <= 64)) || die "Ungültige CPU-Anzahl: '$CT_CORES' (1–64)."
    [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] && ((CT_MEMORY >= 2048 && CT_MEMORY <= 1048576)) || die "Ungültiger RAM: '$CT_MEMORY' MB (mind. 2048)."
    [[ "$CT_SWAP" =~ ^[0-9]+$ ]] || die "Ungültiger Swap: '$CT_SWAP' MB."
    [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] && ((CT_ROOTFS >= 16 && CT_ROOTFS <= 4096)) || die "Ungültige Disk-Größe: '$CT_ROOTFS' GB (16–4096)."
    [[ -n "$CT_BRIDGE" ]] || die "Bridge darf nicht leer sein."
    if [[ "$CT_IP" != "dhcp" ]]; then
        [[ "$CT_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] \
            || die "Ungültige --ip-Angabe: '$CT_IP' (erwartet 'dhcp' oder z. B. 192.168.1.60/24)."
    fi
    if [[ -n "$CT_GATEWAY" && ! "$CT_GATEWAY" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        die "Ungültiges --gateway: '$CT_GATEWAY' (IPv4 erwartet, z. B. 192.168.1.1)."
    fi
    [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] \
        || die "Ungültiger Hostname: '$CT_HOSTNAME' (lowercase, Ziffern, Bindestriche)."
    [[ "$FOURS_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$FOURS_VERSION" != *..* ]] \
        || die "Ungültige --version-Angabe: '$FOURS_VERSION' (Git-Tag/Commit erwartet, z. B. 1.1.1-1)."
    if [[ -n "$ADMIN_EMAIL" ]]; then
        [[ "$ADMIN_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] \
            || die "Ungültige --admin-email: '$ADMIN_EMAIL'"
        # email-validator (Backend-Pflichtabhängigkeit) lehnt reservierte
        # Special-Use-Domains ab (u. a. .local) – sonst scheitert createadmin.
        local email_domain
        email_domain=$(printf '%s' "${ADMIN_EMAIL##*@}" | tr '[:upper:]' '[:lower:]')
        case "$email_domain" in
            local|localhost|invalid|test|onion|arpa|*.local|*.localhost|*.invalid|*.test|*.onion|*.arpa)
                die "Ungültige --admin-email: Domain '${email_domain}' ist reserviert und wird vom Backend abgelehnt (z. B. admin@fours.lan verwenden)." ;;
        esac
    fi
    [[ "$ADMIN_FIRSTNAME" =~ ^[^[:cntrl:]]+$ && ${#ADMIN_FIRSTNAME} -le 80 ]] \
        || die "Ungültiger --admin-firstname (max. 80 Zeichen, keine Steuerzeichen)."
    [[ "$ADMIN_LASTNAME" =~ ^[^[:cntrl:]]+$ && ${#ADMIN_LASTNAME} -le 80 ]] \
        || die "Ungültiger --admin-lastname (max. 80 Zeichen, keine Steuerzeichen)."
    if [[ -n "$ADMIN_PASSWORD" ]]; then
        validate_admin_password "$ADMIN_PASSWORD"
    fi
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --id)              CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)        CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)         CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs|--disk)   CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)           CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)          CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)            CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)          CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)              CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)         CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)        CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)          CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --admin-email)     ADMIN_EMAIL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --admin-password)  ADMIN_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --admin-firstname) ADMIN_FIRSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --admin-lastname)  ADMIN_LASTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)         FOURS_VERSION="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)           FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)          ASSUME_YES=true; i=$((i+1)) ;;
            --update)          UPDATE=true; i=$((i+1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i+1)) ;;
            --status)          STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)           set -x; i=$((i+1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    validate_options
}

print_help() {
    cat <<'EOF'
🛡️  FOURS ISMS – Proxmox-Installer (ISO 27001 / BSI IT-Grundschutz, dss-it-security/fours)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Fours-ISMS-Server/main/install/fours.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID              Container-ID (Default: nächste freie ab 200)
  --hostname NAME      Container-Hostname (Default: fours)
  --storage NAME       Storage für rootfs (Default: automatisch, Thin-Pool zuerst)
  --rootfs GB          Disk-Größe (Default: 64 – Upstream-Empfehlung)
  --cores N            vCPUs (Default: 4 – Upstream-Empfehlung)
  --memory MB          RAM (Default: 8192 – Upstream-Empfehlung)
  --swap MB            Swap (Default: 2048)
  --bridge BR          Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR|dhcp       Statische IP, z. B. 192.168.1.60/24 (+ --gateway 192.168.1.1)
                       Empfohlen: feste IP/DHCP-Reservierung, weil VITE_HOST und
                       HTTPS-Zertifikat an die IP gebunden sind (--update zieht
                       die Konfiguration nach einem IP-Wechsel nach).
  --gateway GW         Gateway für statische IP
  --password PW        Root-Passwort des Containers (Default: automatisch generiert)
  --sshkey PFAD|URL    Public-Key-Datei oder URL – SSH-Login als root im CT
  --admin-email MAIL   E-Mail des ersten FOURS-Admin-Kontos (Default: admin@fours.lan)
  --admin-password PW  Passwort des Admin-Kontos (Default: automatisch generiert;
                       Regeln: min. 8 Zeichen, 1 Groß-, 1 Kleinbuchstabe, 1 Ziffer,
                       kein Vor-/Nachname im Passwort). Beim ersten Login muss es
                       ohnehin geändert werden.
  --admin-firstname N  Vorname des Admin-Kontos (Default: Admin)
  --admin-lastname N   Nachname des Admin-Kontos (Default: FOURS)
  --version REF        FOURS-Git-Tag/-Commit (Default: 1.1.1-1)
  --force              Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y           Rückfragen überspringen
  --update             FOURS im bestehenden Container aktualisieren (Daten/Secrets bleiben)
  --uninstall          Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status             Status anzeigen
  --debug              Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
  URL nach Installation: https://<CT-IP>  (selbstsigniertes Zertifikat)
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script
# expandiert. Alle Werte kommen als Umgebungsvariablen via `pct exec -- env …`
# in den Container; das vermeidet Escaping-Gruben bei Passwörtern/Sonderzeichen.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# FOURS ISMS In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, REPO_URL, FOURS_VERSION, FOURS_HOST, HOST_DNS,
#                    ADMIN_EMAIL, ADMIN_PASSWORD, ADMIN_FIRSTNAME, ADMIN_LASTNAME
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT

err()  { echo "✘ $1" >&2; }
ok()   { echo "✔ $1"; }
warn() { echo "⚠ $1"; }
die()  { err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${REPO_URL:?REPO_URL fehlt (env)}"
: "${FOURS_VERSION:?FOURS_VERSION fehlt (env)}"
: "${FOURS_HOST:?FOURS_HOST fehlt (env)}"
HOST_DNS="${HOST_DNS:-1.1.1.1}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@fours.lan}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
ADMIN_FIRSTNAME="${ADMIN_FIRSTNAME:-Admin}"
ADMIN_LASTNAME="${ADMIN_LASTNAME:-FOURS}"

STATE_FILE="/root/fours-zugangsdaten.txt"
CERT_BASE="/etc/letsencrypt/live"
DATA_DIR="/var/lib/fours"

echo ">>> DNS festnageln + apt-Sandbox lesbar halten ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# FOURS: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' \
    > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'domain home.arpa\nsearch home.arpa\nnameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' \
    "${HOST_DNS}" > /etc/resolv.conf
chmod 644 /etc/resolv.conf   # _apt-Sandbox muss die Datei lesen können

apt_get() {
    # APT::Sandbox::User=root umgeht _apt-Permission-Probleme in frischen CTs
    apt-get -o APT::Sandbox::User=root "$@"
}

echo ">>> Basis-Pakete installieren/aktualisieren ..."
if ! command -v curl >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1 \
   || ! command -v openssl >/dev/null 2>&1 || ! command -v pigz >/dev/null 2>&1; then
    apt_get update -qq
    apt_get install -y -qq ca-certificates curl gnupg git openssl iproute2 pigz
else
    echo "    Basis-Pakete bereits vorhanden"
fi

echo ">>> Docker CE installieren/prüfen ..."
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL --retry 3 --max-time 60 https://download.docker.com/linux/debian/gpg \
        -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck disable=SC1091
    . /etc/os-release
    DOCKER_ARCH=$(dpkg --print-architecture)
    : "${VERSION_CODENAME:?VERSION_CODENAME fehlt in /etc/os-release}"
    echo "deb [arch=${DOCKER_ARCH} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable" \
        > /etc/apt/sources.list.d/docker.list
    apt_get update -qq
    apt_get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
else
    echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo unbekannt)"
fi
if ! docker compose version >/dev/null 2>&1; then
    die "docker compose (v2-Plugin) fehlt.\n  Debug: docker --version; ls /usr/libexec/docker/cli-plugins/"
fi
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker || true
    DOCKER_UP=""
    for _ in $(seq 1 30); do
        if docker info >/dev/null 2>&1; then DOCKER_UP=1; break; fi
        sleep 1
    done
    [[ -n "$DOCKER_UP" ]] || die "Docker-Daemon startet nicht.\n  Debug: journalctl -u docker -e"
fi

echo ">>> FOURS-Quellcode holen (${FOURS_VERSION}) ..."
if [[ -d "$APP_DIR/.git" ]]; then
    cd "$APP_DIR"
    if ! git fetch --depth 1 origin "$FOURS_VERSION" >/dev/null 2>&1; then
        git fetch --depth 1 origin "refs/tags/${FOURS_VERSION}" >/dev/null 2>&1 \
            || die "Git-Ref '${FOURS_VERSION}' konnte nicht von ${REPO_URL} geladen werden."
    fi
    git checkout -f FETCH_HEAD >/dev/null 2>&1 || die "Git-Checkout von '${FOURS_VERSION}' fehlgeschlagen."
else
    if [[ -e "$APP_DIR" && -n "$(ls -A "$APP_DIR" 2>/dev/null || true)" ]]; then
        die "$APP_DIR existiert, ist aber kein Git-Repo – bitte prüfen/entfernen."
    fi
    mkdir -p "$(dirname "$APP_DIR")"
    git clone --depth 1 --branch "$FOURS_VERSION" "$REPO_URL" "$APP_DIR" >/dev/null 2>&1 \
        || die "git clone von ${REPO_URL} (Ref ${FOURS_VERSION}) fehlgeschlagen."
    cd "$APP_DIR"
fi
for f in compose.yaml.sample backend/.env-sample frontend/.env-sample \
         frontend/Dockerfile.sample frontend/nginx/nginx.conf.sample; do
    [[ -f "$f" ]] || die "Upstream-Datei fehlt nach Checkout: $f (Ref ${FOURS_VERSION} unerwartet?)"
done
ok "FOURS-Quellcode bereit: $(git rev-parse --short HEAD 2>/dev/null || echo unbekannt)"

# ── Secrets/State lesen bzw. erzeugen ──────────────────────────────────────
state_get() {
    local key="$1" line
    [[ -f "$STATE_FILE" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key="*) printf '%s' "${line#*=}"; return 0 ;;
        esac
    done < "$STATE_FILE"
    return 0
}

dotenv_get() {
    local file="$1" key="$2" line
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key="*) printf '%s' "${line#*=}"; return 0 ;;
        esac
    done < "$file"
    return 0
}

dotenv_set() {
    # Key setzen/ersetzen; fehlende Datei wird erzeugt (kein sed → keine
    # Sonderzeichen-Probleme mit | & \ im Wert).
    local file="$1" key="$2" value="$3" tmp="${1}.tmp.$$" line found=false
    if [[ -f "$file" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                "$key="*) printf '%s=%s\n' "$key" "$value"; found=true ;;
                *) printf '%s\n' "$line" ;;
            esac
        done < "$file" > "$tmp"
        if [[ "$found" != "true" ]]; then
            printf '%s=%s\n' "$key" "$value" >> "$tmp"
        fi
    else
        printf '%s=%s\n' "$key" "$value" > "$tmp"
    fi
    mv -f "$tmp" "$file"
}

generate_hex() {
    local bytes="$1"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$bytes"
    else
        od -An -N "$bytes" -tx1 /dev/urandom | tr -d ' \n'
    fi
}

DB_PASSWORD="$(state_get FOURS_DB_PASSWORD)"
if [[ -z "$DB_PASSWORD" && -f "$APP_DIR/backend/db/.password" ]]; then
    DB_PASSWORD="$(tr -d '\r\n' < "$APP_DIR/backend/db/.password" || true)"
fi
[[ -n "$DB_PASSWORD" ]] || DB_PASSWORD="$(generate_hex 32)"

SECRET_KEY="$(state_get FOURS_SECRET_KEY)"
if [[ -z "$SECRET_KEY" && -f "$APP_DIR/backend/.env" ]]; then
    SECRET_KEY="$(dotenv_get "$APP_DIR/backend/.env" SECRET_KEY)"
fi
[[ -n "$SECRET_KEY" ]] || SECRET_KEY="$(generate_hex 64)"

EXISTING_HOST="$(state_get FOURS_HOST)"
if [[ -n "$EXISTING_HOST" && "$EXISTING_HOST" != "$FOURS_HOST" ]]; then
    warn "CT-Host/IP hat sich geändert: ${EXISTING_HOST} → ${FOURS_HOST}"
    warn "VITE_HOST, Nginx-Konfiguration und Zertifikat werden neu aufgebaut (Rebuild)."
fi

STATE_ADMIN_EMAIL="$(state_get FOURS_ADMIN_EMAIL)"
if [[ -n "$STATE_ADMIN_EMAIL" ]]; then ADMIN_EMAIL="$STATE_ADMIN_EMAIL"; fi
STATE_ADMIN_PASSWORD="$(state_get FOURS_ADMIN_PASSWORD)"
if [[ -n "$STATE_ADMIN_PASSWORD" ]]; then ADMIN_PASSWORD="$STATE_ADMIN_PASSWORD"; fi
STATE_ADMIN_FIRSTNAME="$(state_get FOURS_ADMIN_FIRSTNAME)"
if [[ -n "$STATE_ADMIN_FIRSTNAME" ]]; then ADMIN_FIRSTNAME="$STATE_ADMIN_FIRSTNAME"; fi
STATE_ADMIN_LASTNAME="$(state_get FOURS_ADMIN_LASTNAME)"
if [[ -n "$STATE_ADMIN_LASTNAME" ]]; then ADMIN_LASTNAME="$STATE_ADMIN_LASTNAME"; fi
if [[ -z "$ADMIN_PASSWORD" ]]; then
    # 12 Hex + Aa1 garantiert Groß-/Kleinbuchstabe/Ziffer; enthält keine Namen
    ADMIN_PASSWORD="$(generate_hex 6)Aa1"
fi

echo ">>> Konfigurationsdateien aus den Upstream-Samples erzeugen ..."
cd "$APP_DIR"
mkdir -p backend/db "$DATA_DIR" "$CERT_BASE/$FOURS_HOST"

# 1) DB-Passwort als Compose-Secret (ohne Trailing-Newline)
( umask 077; printf '%s' "$DB_PASSWORD" > backend/db/.password )
chmod 600 backend/db/.password

# 2) Backend-.env (wird auch ins Image kopiert) + Root-.env für Compose-Interpolation
cp -f backend/.env-sample backend/.env
dl_set() { dotenv_set "$APP_DIR/backend/.env" "$1" "$2"; }
dl_set VITE_HOST "https://${FOURS_HOST}"
dl_set VITE_DEV "false"
dl_set VITE_FEATURE_SHOWCASE "0"
dl_set VITE_PORT "5173"
dl_set VITE_API_PORT "8000"
dl_set VITE_COOKIE_PREFIX "fours"
dl_set SECRET_KEY "$SECRET_KEY"
dl_set DATABASE_PASSWORD "$DB_PASSWORD"
dl_set DATABASE_MIGRATION "true"
dl_set MAIL_SYSTEM_ACTIVE "false"
dl_set DISABLE_DOCS "true"
dl_set MAX_LOGIN_FAILURES "3"
dl_set WORKER_THREADS "4"
chmod 600 backend/.env
cp -f backend/.env .env
chmod 600 .env

# 3) Frontend-.env (Build-Zeit, kein Secret)
cp -f frontend/.env-sample frontend/.env
fe_set() { dotenv_set "$APP_DIR/frontend/.env" "$1" "$2"; }
fe_set VITE_HOST "https://${FOURS_HOST}"
fe_set VITE_DEV "0"
fe_set VITE_FEATURE_SHOWCASE "0"
fe_set VITE_PORT "5173"
fe_set VITE_API_PORT "8000"
fe_set VITE_COOKIE_PREFIX "fours"
fe_set VITE_PROGRESS_UPDATE_INTERVAL "3000"
chmod 644 frontend/.env

# 4) compose.yaml aus Sample (VITE_HOST ersetzen; DB bleibt intern)
cp -f compose.yaml.sample compose.yaml
sed -i -E "s|^([[:space:]]*-[[:space:]]*VITE_HOST=).*|\1https://${FOURS_HOST}|" compose.yaml
grep -q "VITE_HOST=https://${FOURS_HOST}" compose.yaml \
    || die "VITE_HOST in compose.yaml konnte nicht gesetzt werden (Sample geändert?)."

# 5) Frontend-Dockerfile (VITE_PORT=80, VITE_HOST)
cp -f frontend/Dockerfile.sample frontend/Dockerfile
sed -i -E "s|^ENV VITE_PORT=.*|ENV VITE_PORT=80|; s|^ENV VITE_HOST=.*|ENV VITE_HOST=https://${FOURS_HOST}|" frontend/Dockerfile
grep -q "^ENV VITE_HOST=https://${FOURS_HOST}$" frontend/Dockerfile \
    || die "VITE_HOST in frontend/Dockerfile konnte nicht gesetzt werden."

# 6) Nginx-Konfiguration (Zertifikatspfad + server_name)
cp -f frontend/nginx/nginx.conf.sample frontend/nginx/nginx.conf
sed -i "s|fours.example.com|${FOURS_HOST}|g; s|server_name localhost;|server_name ${FOURS_HOST};|" \
    frontend/nginx/nginx.conf
grep -q "live/${FOURS_HOST}/fullchain.pem" frontend/nginx/nginx.conf \
    || die "Zertifikatspfad in nginx.conf konnte nicht gesetzt werden."

# 7) Selbstsigniertes Zertifikat (nur erzeugen, wenn für den Host noch keins da ist)
CERT_DIR="${CERT_BASE}/${FOURS_HOST}"
if [[ ! -s "${CERT_DIR}/fullchain.pem" || ! -s "${CERT_DIR}/privkey.pem" ]]; then
    if [[ "$FOURS_HOST" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        CERT_SAN="IP:${FOURS_HOST}"
    else
        CERT_SAN="DNS:${FOURS_HOST}"
    fi
    openssl req -x509 -nodes -days 3650 -newkey rsa:4096 \
        -keyout "${CERT_DIR}/privkey.pem" \
        -out "${CERT_DIR}/fullchain.pem" \
        -subj "/CN=${FOURS_HOST}" \
        -addext "subjectAltName=${CERT_SAN}" >/dev/null 2>&1 \
        || die "Zertifikat konnte nicht erzeugt werden."
    chmod 600 "${CERT_DIR}/privkey.pem"
    chmod 644 "${CERT_DIR}/fullchain.pem"
    ok "Selbstsigniertes Zertifikat erzeugt: ${CERT_DIR}"
else
    echo "    Zertifikat bereits vorhanden: ${CERT_DIR}"
fi

# 8) Zugangsdaten/State schreiben (chmod 600)
(
    umask 077
    cat > "$STATE_FILE" <<STATEEOF
# FOURS ISMS – Zugangsdaten (automatisch erzeugt vom Proxmox-Installer)
# VERTRAULICH behandeln – enthält DB-Passwort, SECRET_KEY und Admin-Passwort!
FOURS_DB_PASSWORD=${DB_PASSWORD}
FOURS_SECRET_KEY=${SECRET_KEY}
FOURS_ADMIN_EMAIL=${ADMIN_EMAIL}
FOURS_ADMIN_PASSWORD=${ADMIN_PASSWORD}
FOURS_ADMIN_FIRSTNAME=${ADMIN_FIRSTNAME}
FOURS_ADMIN_LASTNAME=${ADMIN_LASTNAME}
FOURS_HOST=${FOURS_HOST}
FOURS_VERSION=${FOURS_VERSION}
STATEEOF
)
chmod 600 "$STATE_FILE"

echo ">>> systemd-Unit 'fours' schreiben (docker compose up, Restart=always) ..."
cat > /etc/systemd/system/fours.service <<'UNITEOF'
[Unit]
Description=FOURS ISMS (Docker Compose: MariaDB + FastAPI + Nginx/React)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
# Attached `docker compose up`: systemd überwacht den Compose-Prozess,
# Restart=always startet den Stack bei Crash/Abbruch neu. Die Container
# tragen zusätzlich restart: unless-stopped (in der Compose-Datei).
Type=simple
WorkingDirectory=/opt/fours
ExecStart=/usr/bin/docker compose --project-directory /opt/fours up
ExecStop=/usr/bin/docker compose --project-directory /opt/fours stop
Restart=always
RestartSec=15
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable fours >/dev/null 2>&1 || true

echo ">>> Compose-Konfiguration prüfen ..."
docker compose config --quiet || die "docker compose config meldet Fehler.\n  Debug: cd $APP_DIR && docker compose config"

echo ">>> MariaDB-Image ziehen ..."
docker compose pull db

echo ">>> Backend-Image bauen (FastAPI, Python 3.13) ..."
docker compose build api1

echo ">>> Frontend-/Nginx-Image bauen (React/Vite + Nginx) ..."
docker compose build nginx

echo ">>> Laufenden Stack stoppen (für sauberes Recreate) ..."
systemctl stop fours >/dev/null 2>&1 || true

echo ">>> Datenbank starten und auf Healthy warten ..."
docker compose up -d --no-deps --no-build --pull never db
DB_READY=""
for _ in $(seq 1 90); do
    DB_STATE=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' foursdb 2>/dev/null || true)
    if [[ "$DB_STATE" == "healthy" ]]; then DB_READY=1; break; fi
    if [[ "$DB_STATE" == "exited" || "$DB_STATE" == "dead" ]]; then
        docker compose logs --tail 50 db || true
        die "MariaDB-Container foursdb ist beendet (Status: ${DB_STATE})."
    fi
    if (( _ % 15 == 0 )); then
        echo "    ... warte auf MariaDB (Status: ${DB_STATE:-startet})"
    fi
    sleep 2
done
[[ -n "$DB_READY" ]] || die "MariaDB wurde nicht healthy (Status: ${DB_STATE:-unbekannt}).\n  Logs: cd $APP_DIR && docker compose logs --tail 50 db"
ok "MariaDB ist healthy"

echo ">>> API starten (DB-Migration läuft beim Boot) und auf Healthy warten ..."
docker compose up -d --no-deps --no-build --pull never api1
API_READY=""
for _ in $(seq 1 180); do
    API_STATE=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' foursapi1 2>/dev/null || true)
    if [[ "$API_STATE" == "healthy" ]]; then API_READY=1; break; fi
    if [[ "$API_STATE" == "exited" || "$API_STATE" == "dead" ]]; then
        docker compose logs --tail 80 api1 || true
        die "API-Container foursapi1 ist beendet (Status: ${API_STATE})."
    fi
    if (( _ % 15 == 0 )); then
        echo "    ... warte auf API/DB-Migration (Status: ${API_STATE:-startet})"
    fi
    sleep 2
done
if [[ -z "$API_READY" ]]; then
    docker compose logs --tail 80 api1 || true
    die "API wurde nicht healthy (Status: ${API_STATE:-unbekannt}; Migration zu langsam oder Config-Fehler)."
fi
ok "API ist healthy (DB-Migration abgeschlossen)"

echo ">>> Nginx-Konfiguration testen ..."
docker compose run --rm --no-deps --entrypoint nginx nginx -t \
    || die "nginx -t ist fehlgeschlagen (nginx.conf/Zertifikat prüfen)."

echo ">>> Nginx starten ..."
docker compose up -d --no-deps --no-build --pull never nginx

echo ">>> Admin-Konto anlegen/prüfen (${ADMIN_EMAIL}) ..."
ADMIN_OUT=""
ADMIN_RC=0
ADMIN_OUT=$(docker compose exec -T api1 /app/backend/cmd.sh createadmin \
    --email "$ADMIN_EMAIL" \
    --password "$ADMIN_PASSWORD" \
    --firstname "$ADMIN_FIRSTNAME" \
    --lastname "$ADMIN_LASTNAME" 2>&1) || ADMIN_RC=$?
echo "$ADMIN_OUT"
if [[ $ADMIN_RC -ne 0 ]]; then
    die "Admin-Konto konnte nicht angelegt werden (Exit ${ADMIN_RC}).\n  Debug: cd $APP_DIR && docker compose exec api1 /app/backend/cmd.sh createadmin --email $ADMIN_EMAIL"
fi
if grep -q "already registered" <<<"$ADMIN_OUT"; then
    ok "Admin-Konto existiert bereits"
elif grep -q "Admin successfully created" <<<"$ADMIN_OUT"; then
    ok "Admin-Konto erstellt"
else
    warn "Admin-Ausgabe unerwartet – bitte prüfen (siehe oben)."
fi

echo ">>> systemd-Service starten (übernimmt den laufenden Stack) ..."
systemctl start fours
systemctl is-active --quiet fours || die "systemd-Service fours ist nicht aktiv.\n  Debug: journalctl -u fours -e"

echo ">>> Warte auf HTTPS (https://127.0.0.1/) ..."
WEB_OK=""
CODE="000"
for _ in $(seq 1 60); do
    CODE=$(curl -sk -o /dev/null --max-time 3 -w '%{http_code}' https://127.0.0.1/ || true)
    if [[ "$CODE" == "200" ]]; then WEB_OK=1; break; fi
    sleep 2
done
if [[ -z "$WEB_OK" ]]; then
    docker compose logs --tail 50 nginx || true
    die "Web-UI antwortet nicht per HTTPS (letzter HTTP-Code: ${CODE:-keiner})."
fi
ok "Web-UI antwortet per HTTPS (HTTP ${CODE})"

echo ">>> Prüfe Health-Endpoint /api/stats/health ..."
HEALTH_OK=""
CODE="000"
for _ in $(seq 1 30); do
    CODE=$(curl -sk --head -o /dev/null --max-time 3 -w '%{http_code}' \
        https://127.0.0.1/api/stats/health || true)
    if [[ "$CODE" == "200" ]]; then HEALTH_OK=1; break; fi
    sleep 2
done
if [[ -z "$HEALTH_OK" ]]; then
    docker compose logs --tail 50 nginx api1 || true
    die "Health-Endpoint antwortet nicht (letzter HTTP-Code: ${CODE:-keiner})."
fi
ok "Health-Endpoint antwortet (HTTP ${CODE})"

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    CURRENT_STAGE="App-Installation"
    header "⚙️  Installiere FOURS im Container $ct_id"
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    local ct_ip="$2"
    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht
    # durch `tee` maskiert werden.
    pct exec "$ct_id" -- env APP_DIR="$APP_DIR" REPO_URL="$UPSTREAM_REPO" \
        FOURS_VERSION="$FOURS_VERSION" FOURS_HOST="$ct_ip" \
        HOST_DNS="${HOST_DNS:-1.1.1.1}" \
        ADMIN_EMAIL="$ADMIN_EMAIL" ADMIN_PASSWORD="$ADMIN_PASSWORD" \
        ADMIN_FIRSTNAME="$ADMIN_FIRSTNAME" ADMIN_LASTNAME="$ADMIN_LASTNAME" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/fours-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" ct_ip="" host_code=""
    CURRENT_STAGE="Verifikation"

    header "✅ Verifikation"

    # systemd-Service aktiv?
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet fours 2>/dev/null; then
            ok "Service fours läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service fours läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u fours -e && pct exec $ct_id -- systemctl status fours"
        fi
        sleep 1
    done

    # Compose-Services oben?
    local ps_out="" missing=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    for svc in db api1 nginx; do
        if ! grep -qE "^${svc}[[:space:]]+running" <<<"$ps_out"; then
            missing+="${svc} "
        fi
    done
    if [[ -n "$missing" ]]; then
        die "Compose-Services fehlen oder sind nicht hochgekommen: ${missing}\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR ps -a\n  Logs:  pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50"
    fi
    ok "Compose-Services laufen (db, api1, nginx)"

    # HTTPS im CT (self-signed → -k)
    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -sk -o /dev/null --max-time 3 -w '%{http_code}' \
               https://127.0.0.1/ || true)
        if [[ "$code" == "200" ]]; then
            ok "Web-UI antwortet im CT per HTTPS (HTTP ${code})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Web-UI antwortet im CT nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50 nginx"
        fi
        sleep 2
    done

    # Health-Endpoint im CT
    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -sk --head -o /dev/null --max-time 3 -w '%{http_code}' \
               https://127.0.0.1/api/stats/health || true)
        if [[ "$code" == "200" ]]; then
            ok "Health-Endpoint antwortet (HTTP ${code})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Health-Endpoint antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50 api1"
        fi
        sleep 2
    done

    # Erreichbarkeit vom PROXMOX-HOST aus + Zertifikatsprüfung gegen das
    # selbstsignierte Zertifikat (SAN=IP, daher --cacert statt -k).
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -z "$ct_ip" ]]; then
        die "Container $ct_id hat keine IPv4 – Erreichbarkeit nicht prüfbar."
    fi
    local cert_file="$TMP_DIR/fours-cert.pem"
    if pct exec "$ct_id" -- cat "/etc/letsencrypt/live/${ct_ip}/fullchain.pem" > "$cert_file" 2>/dev/null && [[ -s "$cert_file" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 --noproxy '*' \
                    --cacert "$cert_file" "https://${ct_ip}/" || true)
        if [[ "$host_code" == "200" ]]; then
            ok "Vom Host erreichbar mit gültigem Zertifikat: https://${ct_ip}/ (HTTP ${host_code})"
        else
            die "Im CT OK, aber vom Proxmox-Host nicht erreichbar oder Zertifikat ungültig (HTTP ${host_code:-000} über https://${ct_ip}/).\n  Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall'), Bridge und Zertifikat:\n  pct exec $ct_id -- openssl x509 -in /etc/letsencrypt/live/${ct_ip}/fullchain.pem -noout -text | grep -A2 'Subject Alternative Name'"
        fi
    else
        die "Zertifikat /etc/letsencrypt/live/${ct_ip}/fullchain.pem im CT nicht lesbar."
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🛡️  FOURS ISMS ist bereit!"

    local ct_ip="" admin_email="" state_email="" fp=""
    ct_ip=$(get_ct_ip "$CT_ID")
    [[ -n "$ct_ip" ]] || ct_ip="<IP-ADRESSE>"
    state_email=$(pct exec "$CT_ID" -- sed -n 's/^FOURS_ADMIN_EMAIL=//p' /root/fours-zugangsdaten.txt 2>/dev/null | head -1 || true)
    admin_email="${state_email:-${ADMIN_EMAIL:-admin@fours.lan}}"
    if [[ -n "$ct_ip" && "$ct_ip" != "<IP-ADRESSE>" ]]; then
        fp=$(pct exec "$CT_ID" -- openssl x509 -in "/etc/letsencrypt/live/${ct_ip}/fullchain.pem" \
             -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//' || true)
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  📋 ISMS-Web-UI: https://${ct_ip}/${NC}"
    echo -e "  ${GREEN}  👤 Admin-Login: ${admin_email}${NC}"
    if [[ "${SHOW_ADMIN_PASSWORD:-false}" == "true" && -n "${ADMIN_PASSWORD:-}" ]]; then
        echo -e "  ${GREEN}  🔑 Admin-PW:    ${ADMIN_PASSWORD}  (temporär – muss beim ersten Login geändert werden)${NC}"
    else
        echo -e "  ${GREEN}  🔑 Admin-PW:    siehe /root/fours-zugangsdaten.txt im CT${NC}"
    fi
    echo -e "  ${GREEN}  💾 Zugangsdaten: /root/fours-zugangsdaten.txt (im CT, chmod 600)${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:    pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:     ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  📦 Version:     ${FOURS_VERSION}  ·  Installer v${INSTALLER_VERSION}${NC}"
    echo -e "  ${GREEN}  🧱 Container:   ${CT_ID} (${CT_HOSTNAME}) · ${CT_CORES} vCPU · ${CT_MEMORY} MB RAM · ${CT_ROOTFS} GB${NC}"
    if [[ -n "$fp" ]]; then
        echo -e "  ${GREEN}  🔏 Zertifikat (SHA-256): ${fp}${NC}"
    fi
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. https://${ct_ip}/ im Browser öffnen und das selbstsignierte Zertifikat"
    echo "     akzeptieren (Fingerprint oben; das ist eine reine LAN-Instanz)."
    echo "  2. Mit ${admin_email} und dem Admin-Passwort anmelden – beim ersten"
    echo "     Login vergibt FOURS ein neues Passwort (change_password)."
    echo "  3. Mandant/Organisation in der UI anlegen und mit der ISO-27001-/"
    echo "     IT-Grundschutz-Arbeit beginnen."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Logs:      pct exec ${CT_ID} -- docker compose --project-directory ${APP_DIR} logs -f"
    echo "  Zugangsd.: pct exec ${CT_ID} -- cat /root/fours-zugangsdaten.txt"
    echo ""
    warn "Sicherheit: Kein Port-Forwarding ins Internet – Zugriff nur im LAN oder"
    warn "über VPN. DB (3306) und API (8000) sind nur im Docker-Netz erreichbar;"
    warn "nach außen gehen nur 80 (Redirect) und 443 (selbstsigniertes Zertifikat)."
    warn "Backups: Proxmox-Backup des CTs (vzdump) oder /var/lib/fours + Docker-Volumes;"
    warn "Daten liegen in Docker-Volumes im CT – pct destroy löscht sie."
    warn "Die Datei /root/fours-zugangsdaten.txt enthält DB-Passwort, SECRET_KEY und"
    warn "Admin-Passwort – sicher aufbewahren und nicht ins Internet stellen."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – VITE_HOST und Zertifikat sind an die IP gebunden. Bei"
        warn "IP-Wechsel: DHCP-Reservierung setzen oder '--update' ausführen"
        warn "(baut Konfiguration/Zertifikat automatisch für die neue IP neu)."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    CURRENT_STAGE="Vorbereitung"
    header "🛡️  Installiere FOURS ISMS (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    # Bereits vorhanden?
    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    # Admin-E-Mail: interaktive Abfrage (Default admin@fours.lan), sonst Default.
    if [[ -z "$ADMIN_EMAIL" ]]; then
        if [[ -t 0 ]] && ! $ASSUME_YES; then
            local admin_input=""
            read -erp "Admin-E-Mail für FOURS [admin@fours.lan]: " admin_input
            ADMIN_EMAIL="${admin_input:-admin@fours.lan}"
        else
            ADMIN_EMAIL="admin@fours.lan"
        fi
    fi
    # Admin-Passwort generieren, wenn leer; dann Regeln prüfen.
    if [[ -z "$ADMIN_PASSWORD" ]]; then
        ADMIN_PASSWORD="$(generate_admin_password)"
    fi
    validate_admin_password "$ADMIN_PASSWORD"
    validate_options

    # CT-ID bestimmen/validieren
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if pct status "$CT_ID" &>/dev/null || { command -v qm >/dev/null 2>&1 && qm status "$CT_ID" &>/dev/null; }; then
        die "ID $CT_ID ist bereits belegt (CT oder VM)."
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD="$(generate_hex 8)"
    fi

    CURRENT_STAGE="Storage/Template"
    local host_mem_mb=0
    host_mem_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo 2>/dev/null || echo 0)
    if [[ "$host_mem_mb" =~ ^[0-9]+$ ]] && (( host_mem_mb > 0 && CT_MEMORY + 1024 > host_mem_mb )); then
        warn "Host hat nur ${host_mem_mb} MB RAM – CT mit ${CT_MEMORY} MB RAM kann zu Swap/OOM führen; ggf. --memory verringern."
    fi

    select_storage
    prepare_template

    CURRENT_STAGE="Container-Erstellung"
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ "$CT_IP" != "dhcp" && -n "$CT_GATEWAY" ]]; then
        net0+=",gw=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"

    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            curl -fsSL --retry 3 -o "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" \
                || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        [[ -s "$TMP_DIR/sshkey.pub" ]] || die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi

    info "Ressourcen: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk, Storage ${CT_STORAGE}"
    pct create "$CT_ID" "$TEMPLATE_VOLID" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        ${ssh_keys_args[@]+"${ssh_keys_args[@]}"}

    # STARTVERIFIKATION: pct create --start 1 meldet gescheiterten Spawn NICHT
    # über den Exit-Code (sync_wait-Fehler nur auf stderr).
    local start_ok="" i
    for i in $(seq 1 15); do
        if [[ "$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')" == "running" ]]; then
            start_ok=1
            break
        fi
        sleep 1
    done
    if [[ -z "$start_ok" ]]; then
        die "Container $CT_ID startet nicht (pct create --start lief trotzdem Exit 0).\n\n  Häufigste Ursache: Template-Architektur passt nicht zum Host.\n  Prüfe: pct config $CT_ID | grep arch && dpkg --print-architecture\n  Aufräumen: pct destroy $CT_ID --purge\n  Neu (löscht den kaputten CT selbst):  ${ONE_LINER} --force"
    fi
    ok "Container $CT_ID erstellt und gestartet"

    CURRENT_STAGE="Netzwerk"
    wait_for_ct_network "$CT_ID"
    CURRENT_STAGE="DNS-Prüfung"
    verify_ct_dns "$CT_ID"

    local ct_ip=""
    ct_ip=$(get_ct_ip "$CT_ID")
    [[ -n "$ct_ip" ]] || die "Container $CT_ID hat keine IPv4 erhalten."

    run_inner_setup "$CT_ID" "$ct_ip"
    verify_installation "$CT_ID"
    CURRENT_STAGE="Zusammenfassung"
    SHOW_ADMIN_PASSWORD=true
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    CURRENT_STAGE="Update"
    header "🔄 Update FOURS ISMS (${FOURS_VERSION}; Secrets/Daten bleiben erhalten)"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    local ct_ip=""
    ct_ip=$(get_ct_ip "$ct_id")
    [[ -n "$ct_ip" ]] || die "Container $ct_id hat keine IPv4 erhalten."

    run_inner_setup "$ct_id" "$ct_ip"
    verify_installation "$ct_id"
    SHOW_ADMIN_PASSWORD=false
    ok "Update abgeschlossen – DB-Daten, Secrets und Zertifikat blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    CURRENT_STAGE="Deinstallation"
    header "🗑️  Deinstalliere FOURS ISMS"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: MariaDB-Datenbank, Anhänge (/var/lib/fours),"
    warn "Zertifikate und Zugangsdaten."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    CURRENT_STAGE="Status"
    header "📊 Status FOURS ISMS"
    info "Installer-Version: v${INSTALLER_VERSION} | Script-Pin: ${FOURS_VERSION}"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Stack/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet fours 2>/dev/null; then
        ok "Service:   fours läuft (systemctl is-active)"
    else
        err "Service:   fours läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u fours -e"
    fi

    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:     $(echo "$ps_out" | tr '\n' ' ' | sed 's/ $//')"
    else
        warn "Stack:     docker compose ps lieferte nichts (Stack noch nie gestartet?)"
    fi

    local admin_email="" version="" ip="" code="" fp=""
    admin_email=$(pct exec "$ct_id" -- sed -n 's/^FOURS_ADMIN_EMAIL=//p' /root/fours-zugangsdaten.txt 2>/dev/null | head -1 || true)
    version=$(pct exec "$ct_id" -- sed -n 's/^FOURS_VERSION=//p' /root/fours-zugangsdaten.txt 2>/dev/null | head -1 || true)
    if [[ -n "$admin_email" ]]; then
        info "Admin:     ${admin_email} (Passwort in /root/fours-zugangsdaten.txt im CT)"
    fi
    if [[ -n "$version" ]]; then
        info "Version:   ${version}"
    fi

    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://${ip}/" || true)
        if [[ "$code" == "200" ]]; then
            ok "Web-UI:    https://${ip}/  (HTTP ${code})"
        else
            warn "Web-UI:    HTTP-Code ${code:-unbekannt} von https://${ip}/"
        fi
        fp=$(pct exec "$ct_id" -- openssl x509 -in "/etc/letsencrypt/live/${ip}/fullchain.pem" \
             -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//' || true)
        if [[ -n "$fp" ]]; then
            info "Zertifikat SHA-256: ${fp}"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
