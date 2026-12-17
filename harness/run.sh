#!/usr/bin/env bash
# =============================================================================
#  🛡️  Fours-ISMS-Server – Mock-Harness
#  Testet install/fours.sh End-to-End gegen gemockte Proxmox-/Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/pvesm/curl/apt-get/docker/systemctl/hostname/getent/git als Mocks
#   - Inner-Script läuft ECHT in der Mock-Root (Docker/systemctl/apt/curl/git
#     gemockt; openssl/cert-Erzeugung real) inkl. nackter-Debian-Bootstrap
#     (kein curl, kein docker → apt "installiert" curl, Docker-Repo-Setup)
#  Usage: bash harness/run.sh   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/install/fours.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/fours-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
FIXTURE="$MK/fixture"
CASES="$MK/cases"
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" "$FIXTURE" \
         "$MK/etc" "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
CT_IP="10.120.5.42"
echo "$CT_IP" > "$HS/ct_ip"
: > "$HS/ct_list"
echo "getent_mode=ok" > "$HS/getent_mode"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""
pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t() { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_file() { if [[ -f "$1" ]]; then pass "Datei: $1"; else fail "Datei fehlt: $1"; fi; }
assert_no_file() { if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): $1"; else pass "Datei fehlt (korrekt): $1"; fi; }
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$(basename "$1") matcht: $2"
    else fail "$(basename "$1") matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_perm() {
    local got; got=$(stat -c %a "$1" 2>/dev/null || echo "fehlt")
    if [[ "$got" == "$2" ]]; then pass "$(basename "$1") Rechte $got"
    else fail "$(basename "$1") Rechte $got, erwartet $2"; fi
}
assert_feq() {
    local fname="$1" key="$2" want="$3" got
    got=$(file_val "$STATE_PATH" "$key")
    if [[ "$got" == "$want" ]]; then pass "$fname: $key stimmt überein"
    else fail "$fname: $key ist '${got:0:40}…', erwartet '${want:0:40}…'"; fi
}
assert_calls() {
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_docker() {
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
    else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}
assert_match() {
    if [[ "$1" =~ $2 ]]; then pass "$3"; else fail "$3 (Wert: '${1:0:60}…')"; fi
}
dump_case() {
    echo "---- out.log ($CUR_NAME) ----"; tail -n 40 "$CUR_DIR/out.log" 2>/dev/null
    echo "---- calls.log ----"; tail -n 25 "$HS/calls.log" 2>/dev/null
    echo "---- docker_calls.log ----"; tail -n 25 "$HS/docker_calls.log" 2>/dev/null
}
file_val() {
    local f="$1" k="$2" line
    [[ -f "$f" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in "$k="*) printf '%s' "${line#*=}"; return 0 ;; esac
    done < "$f"
    return 0
}

# ── Fixture: Upstream-Sample-Dateien (verkleinert, aber mit den relevanten Zeilen) ──
cat > "$FIXTURE/compose.yaml.sample" <<'EOF'
services:
  db:
    container_name: foursdb
    image: mariadb:lts-noble
    command: '--collation-server=utf8mb4_general_ci --default-authentication-plugin=mysql_native_password'
    secrets:
      - db-password
    volumes:
      - db-data:/var/lib/mysql
      - type: bind
        source: /var/lib/fours
        target: /var/lib/fours
    environment:
      - MYSQL_DATABASE=production
      - MYSQL_ROOT_PASSWORD_FILE=/run/secrets/db-password
  api1:
    container_name: foursapi1
    build: ./backend
    environment:
      - WORKER_THREADS=4
      - DATABASE_URL=mysql://root:${DATABASE_PASSWORD}@db/production?auth_plugin=mysql_native_password
      - DATABASE_PASSWORD=${DATABASE_PASSWORD}
      - DATABASE_MIGRATION=true
      - DISABLE_DOCS=true
      - VITE_HOST=https://fours.example.com
  nginx:
    container_name: foursnginx
    build: ./frontend
    ports:
      - '0.0.0.0:80:80'
      - '0.0.0.0:443:443'
    volumes:
      - type: bind
        source: /etc/letsencrypt
        target: /etc/letsencrypt
volumes:
  db-data:
secrets:
  db-password:
    file: backend/db/.password
EOF
mkdir -p "$FIXTURE/backend/db" "$FIXTURE/frontend/nginx"
cat > "$FIXTURE/backend/.env-sample" <<'EOF'
# Front facing variables
VITE_HOST=https://fours.example.com
VITE_TITLE=FOURS Software
VITE_DESCRIPTION=FOURS Software der DSSIT GmbH
VITE_COMPANY=DSS IT Security GmbH
VITE_COOKIE_PREFIX=fours
VITE_FEATURE_SHOWCASE=0
VITE_PORT=5173
VITE_API_PORT=8000
VITE_DEV=false
SECRET_KEY=TOTAlGeheimratseckensindeinklaresZeichenfürIlluminati 
DATABASE_URL=mysql://dev:dev@127.0.0.1:3307/dev
DATABASE_PASSWORD=passwordforcontainerdb
DATABASE_MIGRATION=true
MAIL_SYSTEM_ACTIVE=false 
MAIL_HOST=your.mail-server.com
MAIL_PORT=587
MAIL_TLS=true
MAIL_FROM=your@mail.com
MAIL_REPLY=your@mail.com
MAIL_USER=your@mail.com
MAIL_PASS=emailpass
DISABLE_DOCS=1
MAX_LOGIN_FAILURES=3 
AUTH_TOKEN_EXPIRES=60
WORKER_THREADS=4
PDF_WHITELABEL=true
MAX_MANDANTS=0
CUSTOMER_EMAIL=client@example.com
CANCEL_EMAIL=yourcompany@example.con
EOF
cat > "$FIXTURE/frontend/.env-sample" <<'EOF'
VITE_HOST=http://localhost
VITE_TITLE=FOURS Software
VITE_DESCRIPTION=FOURS Software der DSSIT GmbH
VITE_COMPANY=DSS IT Security GmbH
VITE_DEV=0
VITE_FEATURE_SHOWCASE=0
VITE_PORT=5173
VITE_API_PORT=8000
VITE_COOKIE_PREFIX=fours 
VITE_PROGRESS_UPDATE_INTERVAL=3000
EOF
cat > "$FIXTURE/frontend/Dockerfile.sample" <<'EOF'
FROM node:24-trixie-slim AS build
WORKDIR /app
COPY package.json /app/package.json
RUN npm install --loglevel info
ENV VITE_PORT=80
ENV VITE_HOST=https://fours.example.com
COPY . .
RUN npm run build
FROM nginx:mainline-bookworm
COPY --from=build /app/nginx/nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=build /app/dist .
ENTRYPOINT ["nginx", "-g", "daemon off;"]
EOF
cat > "$FIXTURE/frontend/nginx/nginx.conf.sample" <<'EOF'
limit_req_zone $binary_remote_addr zone=apilimit:10m rate=20r/s;
upstream loadbalancer {
  server api1:8000;
}
server {
  listen [::]:443 ssl ipv6only=on;
  listen 443 ssl;
  http2 on;
  ssl_certificate /etc/letsencrypt/live/fours.example.com/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/fours.example.com/privkey.pem;
  include /etc/ssl/options-ssl-nginx.conf;
  server_name localhost;
  index index.html index.htm;
  location / {
    root   /usr/share/nginx/html;
    try_files $uri /index.html =404;
  }
  location /api {
    proxy_pass http://loadbalancer;
  }
}
server {
  listen 80;
  listen [::]:80;
  return 301 https://$host$request_uri;
}
EOF

# ── Mock-Umgebung bauen (env -i: Profil-Funktionen wie grep→ugrep meiden) ──
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id uname hostname dpkg wc ln
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"

link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64 dpkg install
ln -sf "$MK/mock-sleep" "$INNERBIN/sleep"
cat > "$MK/mock-pigz" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
ln -sf "$MK/mock-pigz" "$INNERBIN/pigz"
# Mock-Binaries, die der Initial-Zustand NICHT hat (nacktes Debian):
# curl + docker kommen per apt-Mock; git ist ein eigener Mock (Repo-Fixture).
ln -sf "$MK/mock-git"       "$INNERBIN/git"
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-hostname"  "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"    "$INNERBIN/getent"

seed_inner_tools() {
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-docker" "$INNERBIN/docker"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/docker"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
echo "Name             Type     Status           Total            Used       Available        %"
if [[ -f "$HS/pvesm_dir_only" ]]; then
    echo "local            dir      active        100000000        1000000         99000000    1.00%"
elif [[ -f "$HS/pvesm_thin_full" ]]; then
    echo "local            dir      active         71126168       30827788        36639628   43.34%"
    echo "local-lvm        lvmthin  active        165195776      156622115         8573660   94.81%"
else
    echo "local            dir      active        100000000        1000000         99000000    1.00%"
    echo "local-lvm        lvmthin  active        500000000        1000000        499000000    0.20%"
fi
exit 0
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
case "${1:-}" in
    list)
        if [[ -d "$HS/templates" ]]; then
            for f in "$HS/templates"/*; do
                [[ -e "$f" ]] || continue
                echo "local:vztmpl/$(basename "$f")  123456789"
            done
        fi
        exit 0 ;;
    available)
        if [[ -f "$HS/pveam_empty" ]]; then exit 0; fi
        if [[ -f "$HS/pveam_both_arch" ]]; then
            echo "system          debian-13-standard_13.6-1_arm64.tar.zst  123456789"
        fi
        echo "system          debian-13-standard_13.2-1_amd64.tar.zst  123456789"
        exit 0 ;;
    update) exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        f="${3:-}"
        [[ -n "$f" ]] && touch "$HS/templates/$(basename "$f")"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    create)
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="${1:-}"; shift || true
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"; net0=""
        prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            if [[ "$prev" == "--net0" ]]; then net0="$a"; fi
            if [[ "$prev" == "--ssh-public-keys" && -f "$a" ]]; then /bin/cat "$a" > "$HS/sshkey.seen"; fi
            prev="$a"
        done
        # statische IP im net0 → ct_ip setzen (hostname -I im CT liefert sie)
        if [[ "$net0" =~ ip=([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)/ ]]; then
            echo "${BASH_REMATCH[1]}" > "$HS/ct_ip"
        fi
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        if [[ -f "$HS/spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
            /bin/sed -i "s|^$id .*|$id stopped $hostname|" "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            exit 0
        fi
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname"
        # pct destroy löscht das CT-Rootfs → Mock-Root aufräumen (neuer CT = frisch)
        rm -rf "$MK/opt/fours" "$MK/etc/letsencrypt" "$MK/var/lib/fours"
        rm -f "$MK/root/fours-zugangsdaten.txt" "$MK/root/setup-inner.sh" \
              "$MK/etc/systemd/system/fours.service" "$MK/etc/resolv.conf" \
              "$MK/etc/apt/keyrings/docker.asc" "$MK/etc/apt/sources.list.d/docker.list" \
              "$MK/var/log/fours-setup.log" "$MK/bin-inner/curl" "$MK/bin-inner/docker"
        rm -rf "$MK/etc/dhcp"
        mkdir -p "$MK/etc/apt/sources.list.d" "$MK/etc/apt/keyrings" "$MK/etc/systemd/system"
        exit 0 ;;
    push)
        src="$1"; dst="$2"; shift 2
        mkdir -p "$MK$(dirname "$dst")"
        # Inner-Script: Pfade auf die Mock-Root umschreiben. Reihenfolge WICHTIG:
        # /tmp zuerst – spätere Ersetzungen injizieren selbst /tmp-Pfade.
        /bin/sed \
            -e "s|/tmp/|$MK/tmp/|g" \
            -e "s|/etc/|$MK/etc/|g" \
            -e "s|/var/lib/fours|$MK/var/lib/fours|g" \
            -e "s|/root/|$MK/root/|g" \
            "$src" > "$MK$dst"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            a="${a//\/var\/lib\/fours/$MK/var/lib/fours}"
            a="${a//\/opt\/fours/$MK/opt/fours}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do newenvs+=("$(rewrite_path "$a")"); done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME="$MK/root" TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    enter|config|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: Health-/HTTP-Checks → 200/000; Downloads → Stub-Dateien
set -u
HS="${HARNESS_STATE:?}"
url=""; outfile=""
prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://download.docker.com/linux/debian/gpg)
        [[ -n "$outfile" ]] || { echo "curl mock: gpg ohne -o" >&2; exit 1; }
        mkdir -p "$(dirname "$outfile")"
        printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\nMOCK\n-----END PGP PUBLIC KEY BLOCK-----\n' > "$outfile"
        exit 0 ;;
    *.pub)
        [[ -n "$outfile" ]] || { echo "curl mock: sshkey ohne -o" >&2; exit 1; }
        printf 'ssh-ed25519 AAAAMOCK test@example\n' > "$outfile"
        exit 0 ;;
esac

code="200"
if [[ -n "${MKROOT:-}" ]]; then
    [[ -f "$HS/fail_web" ]] && code="000"
    [[ -f "$HS/web_502" ]] && code="502"
else
    [[ -f "$HS/host_curl_fail" ]] && code="000"
fi
echo "$code"
[[ "$code" == "000" ]] && exit 7 || exit 0
EOF

cat > "$MK/mock-git" <<'EOF'
#!/usr/bin/env bash
# git-Mock: clone kopiert die Fixture (Upstream-Samples) in APP_DIR
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "git $*" >> "$HS/calls.log"
cmd="${1:-}"
case "$cmd" in
    clone)
        dest="${@: -1}"
        /bin/mkdir -p "$dest"
        /bin/cp -a "$MK/fixture/." "$dest/"
        /bin/mkdir -p "$dest/.git"
        exit 0 ;;
    fetch|checkout) exit 0 ;;
    rev-parse) echo "055b6bd"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) exit 0 ;;
    inspect)
        cname="${@: -1}"
        case "$cname" in
            foursdb)   svc="db" ;;
            foursapi1) svc="api1" ;;
            foursnginx) svc="nginx" ;;
            *) echo "Error: No such object: $cname" >&2; exit 1 ;;
        esac
        if [[ -f "$HS/cmd_${svc}_exited" ]]; then echo "exited"; exit 0; fi
        if [[ -f "$HS/cmd_${svc}_starting" ]]; then echo "starting"; exit 0; fi
        if [[ -f "$HS/running_${svc}" ]]; then echo "healthy"; exit 0; fi
        echo "starting"; exit 0 ;;
    compose)
        shift
        while [[ "${1:-}" == --* ]]; do
            case "$1" in
                --project-directory|--file|-f|--env-file) shift 2 ;;
                *) shift ;;
            esac
        done
        c="${1:-}"; shift || true
        case "$c" in
            version) echo "Docker Compose version v2.39.2"; exit 0 ;;
            config)
                [[ -f "$HS/docker_config_fail" ]] && exit 1
                exit 0 ;;
            pull)   exit 0 ;;
            build)  exit 0 ;;
            up)
                for a in "$@"; do
                    case "$a" in
                        db|api1|nginx) touch "$HS/running_$a" ;;
                    esac
                done
                touch "$HS/stack_up"
                exit 0 ;;
            run)
                if [[ -f "$HS/nginx_test_fail" ]]; then
                    echo "nginx: [emerg] mock config error" >&2; exit 1
                fi
                exit 0 ;;
            exec)
                if echo "$*" | /bin/grep -q "createadmin"; then
                    if [[ -f "$HS/admin_fail" ]]; then
                        echo "mock: createadmin failure" >&2; exit 1
                    fi
                    if [[ -f "$HS/admin_created" ]]; then
                        echo "checking if email is already taken"
                        echo "Email already registered"
                        exit 0
                    fi
                    echo "checking if email is already taken"
                    echo "Email is available"
                    echo "Admin successfully created"
                    touch "$HS/admin_created"
                    exit 0
                fi
                if [[ -f "$HS/exec_cmd_fail" ]]; then exit 1; fi
                exit 0 ;;
            stop)
                rm -f "$HS/running_db" "$HS/running_api1" "$HS/running_nginx" "$HS/stack_up"
                exit 0 ;;
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                for svc in db api1 nginx; do
                    if [[ -f "$HS/ps_bad_${svc}" ]]; then
                        echo "$svc exited"
                    elif [[ -f "$HS/running_${svc}" || -f "$HS/stack_up" ]]; then
                        echo "$svc running"
                    fi
                done
                exit 0 ;;
            logs) echo "mock-compose-log-line"; exit 0 ;;
            *) exit 0 ;;
        esac ;;
    *) echo "mock-docker: $sub (ignored)"; exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"
svc=""
for a in "$@"; do
    case "$a" in -*) ;; *) svc="$a" ;; esac
done
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"; echo "$svc" >> "$HS/enabled_units"; exit 0 ;;
    start)
        if [[ "$svc" == "fours" ]]; then
            [[ -f "$unitdir/fours.service" ]] || { echo "mock: fours.service fehlt" >&2; exit 1; }
            touch "$HS/fours_active"
        elif [[ "$svc" == "docker" ]]; then
            touch "$HS/docker_active"
        fi
        exit 0 ;;
    stop)
        if [[ "$svc" == "fours" ]]; then
            rm -f "$HS/fours_active" "$HS/running_db" "$HS/running_api1" "$HS/running_nginx" "$HS/stack_up"
        elif [[ "$svc" == "docker" ]]; then
            rm -f "$HS/docker_active"
        fi
        exit 0 ;;
    is-active)
        if [[ "$svc" == "fours" && -f "$HS/fours_active" ]]; then exit 0; fi
        if [[ "$svc" == "docker" && -f "$HS/docker_active" ]]; then exit 0; fi
        exit 3 ;;
    status) echo "mock: $svc active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-I" ]]; then
    [[ -f "$HS/no_ip" ]] && exit 0
    IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
    printf '%s 2601:db8::1 \n' "$IP"
    exit 0
fi
echo "fours"
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    flaky)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        if [[ $((n % 4)) -eq 0 ]]; then exit 2; fi
        exit 0 ;;
    fail_then_ok)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        if [[ "$n" -le 9 ]]; then exit 2; fi
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: "installiert" curl/docker real in der Inner-Fakebin (Bootstrap)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
is_install=0
for a in "$@"; do [[ "$a" == "install" ]] && is_install=1; done
if [[ "$is_install" == "1" ]]; then
    for a in "$@"; do
        if [[ "$a" == "curl" && ! -e "$INNERBIN_DIR/curl" ]]; then
            ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl"
        fi
        case "$a" in
            docker-ce|docker-ce-cli|docker-compose-plugin|docker-buildx-plugin|containerd.io)
                [[ -e "$INNERBIN_DIR/docker" ]] || ln -sf "$MK/mock-docker" "$INNERBIN_DIR/docker" ;;
        esac
    done
fi
exit 0
EOF

chmod +x "$MK"/mock-* "$MK"/bin-host/* "$MK"/bin-inner/* 2>/dev/null

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS" "${MK:?}/opt" "${MK:?}/root" "${MK:?}/var" "${MK:?}/tmp" "${MK:?}/etc"
    mkdir -p "$HS" "$HS/templates" \
        "$MK/etc/systemd/system" "$MK/etc/letsencrypt" \
        "$MK/etc/apt/sources.list.d" "$MK/etc/apt/keyrings" \
        "$MK/opt" "$MK/root" "$MK/var/log" "$MK/var/lib" "$MK/tmp"
    printf 'PRETTY_NAME="Debian GNU/Linux 13 (trixie)"\nVERSION_CODENAME=trixie\n' > "$MK/etc/os-release"
    echo "$CT_IP" > "$HS/ct_ip"
    : > "$HS/ct_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    unseed_inner_tools
}
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_stdin() {
    local input="$1"; shift
    ( printf '%s\n' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c() { # ECHTES bash -c-Muster: Option wird als $0 geliefert
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "--status" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
seed_repo() {
    mkdir -p "$MK/opt/fours/.git"
    /bin/cp -a "$FIXTURE/." "$MK/opt/fours/"
}
make_seed_cert() {
    openssl req -x509 -nodes -days 1 -newkey rsa:2048 \
        -keyout "$MK/seed-privkey.pem" -out "$MK/seed-fullchain.pem" \
        -subj "/CN=10.120.5.42" -addext "subjectAltName=IP:10.120.5.42" >/dev/null 2>&1
    chmod 600 "$MK/seed-privkey.pem"
    chmod 644 "$MK/seed-fullchain.pem"
}
seed_ct() { # laufender CT 200 mit installiertem Stack + State
    reset_state
    echo "200 running fours" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "fours" > "$HS/ct_200.hostname"
    seed_repo
    seed_inner_tools
    touch "$HS/stack_up" "$HS/fours_active" "$HS/docker_active" "$HS/admin_created"
    touch "$HS/running_db" "$HS/running_api1" "$HS/running_nginx"
    mkdir -p "$MK/etc/systemd/system"
    printf '[Unit]\nDescription=FOURS\n' > "$MK/etc/systemd/system/fours.service"
    mkdir -p "$MK/etc/letsencrypt/live/10.120.5.42"
    /bin/cp "$MK/seed-fullchain.pem" "$MK/etc/letsencrypt/live/10.120.5.42/fullchain.pem"
    /bin/cp "$MK/seed-privkey.pem" "$MK/etc/letsencrypt/live/10.120.5.42/privkey.pem"
    chmod 644 "$MK/etc/letsencrypt/live/10.120.5.42/fullchain.pem"
    chmod 600 "$MK/etc/letsencrypt/live/10.120.5.42/privkey.pem"
    cat > "$MK/root/fours-zugangsdaten.txt" <<'EOF'
# FOURS ISMS – Zugangsdaten (Seed)
FOURS_DB_PASSWORD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
FOURS_SECRET_KEY=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
FOURS_ADMIN_EMAIL=admin@seed.local
FOURS_ADMIN_PASSWORD=SeedPass123
FOURS_ADMIN_FIRSTNAME=Admin
FOURS_ADMIN_LASTNAME=FOURS
FOURS_HOST=10.120.5.42
FOURS_VERSION=1.1.0
EOF
    chmod 600 "$MK/root/fours-zugangsdaten.txt"
}

ENV_PATH="$MK/opt/fours/backend/.env"
ROOTENV_PATH="$MK/opt/fours/.env"
DBPW_PATH="$MK/opt/fours/backend/db/.password"
FEENV_PATH="$MK/opt/fours/frontend/.env"
DOCKERFILE_PATH="$MK/opt/fours/frontend/Dockerfile"
NGINX_PATH="$MK/opt/fours/frontend/nginx/nginx.conf"
COMPOSE_PATH="$MK/opt/fours/compose.yaml"
STATE_PATH="$MK/root/fours-zugangsdaten.txt"
CERT_DIR="$MK/etc/letsencrypt/live/10.120.5.42"
UNIT_PATH="$MK/etc/systemd/system/fours.service"

make_seed_cert
echo "════════════════════════════════════════════════════════════"
echo " 🛡️  Fours-ISMS-Server Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
t "--help"
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "FOURS ISMS – Proxmox-Installer"
assert_out "--admin-email"
assert_out "--update"

t "unbekannte Option"
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "--cores ungültig"
ec=$(run_installer --cores 0); assert_exit 1 "$ec"
assert_out "Ungültige CPU-Anzahl"

t "--memory zu klein"
ec=$(run_installer --memory 1024); assert_exit 1 "$ec"
assert_out "Ungültiger RAM"

t "--rootfs zu klein"
ec=$(run_installer --rootfs 8); assert_exit 1 "$ec"
assert_out "Ungültige Disk-Größe"

t "--ip ungültig"
ec=$(run_installer --ip "kaputt"); assert_exit 1 "$ec"
assert_out "Ungültige --ip-Angabe"

t "--gateway ungültig"
ec=$(run_installer --ip 192.168.1.60/24 --gateway "x"); assert_exit 1 "$ec"
assert_out "Ungültiges --gateway"

t "--version mit Shell-Metazeichen"
ec=$(run_installer --version "1.0; rm -rf"); assert_exit 1 "$ec"
assert_out "Ungültige --version-Angabe"

t "--admin-email ungültig"
ec=$(run_installer --admin-email "keinmail"); assert_exit 1 "$ec"
assert_out "Ungültige --admin-email"

t "--admin-email reservierte .local-Domain (email-validator)"
ec=$(run_installer --admin-email "admin@fours.local"); assert_exit 1 "$ec"
assert_out "Domain 'fours.local' ist reserviert"

t "--admin-password zu kurz"
ec=$(run_installer --admin-password "Ab1"); assert_exit 1 "$ec"
assert_out "mindestens 8 Zeichen"

t "--admin-password ohne Ziffer/Groß"
ec=$(run_installer --admin-password "abcdefghij"); assert_exit 1 "$ec"
assert_out "1 Kleinbuchstaben, 1 Großbuchstaben und 1 Ziffer"

t "--admin-password enthält Nachnamen (FOURS-Regel)"
ec=$(run_installer --admin-password "Fours1234"); assert_exit 1 "$ec"
assert_out "darf den Nachnamen"

t "--admin-password enthält Vornamen (FOURS-Regel)"
ec=$(run_installer --admin-password "Admin1234"); assert_exit 1 "$ec"
assert_out "darf den Vornamen"

t "\$0-Fallback (bash -c-Muster: Option als \$0)"
ec=$(run_installer_bash_c); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname 'fours' gefunden"

# ════════════════ B. Install (Happy Path) ════════════════
t "Install Happy Path (Defaults)"
reset_state
ec=$(run_installer --yes); assert_exit 0 "$ec"
assert_out "FOURS ISMS ist bereit!"
assert_out "https://10.120.5.42/"
assert_out "Admin-Login: admin@fours.lan"
assert_out "Vom Host erreichbar mit gültigem Zertifikat: https://10.120.5.42/ (HTTP 200)"
assert_out "Compose-Services laufen (db, api1, nginx)"
assert_out "Admin-Konto erstellt"
assert_file "$STATE_PATH"; assert_perm "$STATE_PATH" 600
assert_feq "State" FOURS_HOST "10.120.5.42"
assert_feq "State" FOURS_VERSION "1.1.1-1"
assert_feq "State" FOURS_ADMIN_EMAIL "admin@fours.lan"
DBPW=$(file_val "$STATE_PATH" FOURS_DB_PASSWORD)
SECKEY=$(file_val "$STATE_PATH" FOURS_SECRET_KEY)
ADMINPW=$(file_val "$STATE_PATH" FOURS_ADMIN_PASSWORD)
[[ "$DBPW" =~ ^[0-9a-f]{64}$ ]] && pass "DB-Passwort 64-Hex" || fail "DB-Passwort nicht 64-Hex: '${DBPW:0:12}…'"
[[ "$SECKEY" =~ ^[0-9a-f]{128}$ ]] && pass "SECRET_KEY 128-Hex" || fail "SECRET_KEY nicht 128-Hex: '${SECKEY:0:12}…'"
[[ "$ADMINPW" =~ ^[A-Za-z0-9]{15}$ ]] && pass "Admin-PW generiert (15 alnum)" || fail "Admin-PW unerwartet: '$ADMINPW'"
assert_out "Admin-PW:    ${ADMINPW}"
assert_file "$ENV_PATH"; assert_perm "$ENV_PATH" 600
assert_fcontains "$ENV_PATH" "VITE_HOST=https://10.120.5.42"
assert_fcontains "$ENV_PATH" "SECRET_KEY=${SECKEY}"
assert_fcontains "$ENV_PATH" "DATABASE_PASSWORD=${DBPW}"
assert_fcontains "$ENV_PATH" "MAIL_SYSTEM_ACTIVE=false"
assert_fcontains "$ENV_PATH" "VITE_DEV=false"
assert_fcontains "$ENV_PATH" "VITE_FEATURE_SHOWCASE=0"
assert_fcontains "$ENV_PATH" "MAX_LOGIN_FAILURES=3"
assert_fcontains "$ENV_PATH" "WORKER_THREADS=4"
assert_no_fcontains "$ENV_PATH" "TOTAlGeheimratsecken"
assert_file "$ROOTENV_PATH"; assert_perm "$ROOTENV_PATH" 600
assert_fcontains "$ROOTENV_PATH" "DATABASE_PASSWORD=${DBPW}"
assert_file "$DBPW_PATH"; assert_perm "$DBPW_PATH" 600
if [[ "$(cat "$DBPW_PATH")" == "$DBPW" ]]; then pass "backend/db/.password == State-DB-PW"; else fail "backend/db/.password weicht ab"; fi
assert_file "$FEENV_PATH"
assert_fcontains "$FEENV_PATH" "VITE_HOST=https://10.120.5.42"
assert_fcontains "$FEENV_PATH" "VITE_DEV=0"
assert_fcontains "$FEENV_PATH" "VITE_FEATURE_SHOWCASE=0"
assert_fregex "$FEENV_PATH" "^VITE_COOKIE_PREFIX=fours$"
assert_file "$DOCKERFILE_PATH"
assert_fcontains "$DOCKERFILE_PATH" "ENV VITE_PORT=80"
assert_fcontains "$DOCKERFILE_PATH" "ENV VITE_HOST=https://10.120.5.42"
assert_file "$NGINX_PATH"
assert_fcontains "$NGINX_PATH" "/etc/letsencrypt/live/10.120.5.42/fullchain.pem"
assert_fcontains "$NGINX_PATH" "/etc/letsencrypt/live/10.120.5.42/privkey.pem"
assert_fcontains "$NGINX_PATH" "server_name 10.120.5.42;"
assert_no_fcontains "$NGINX_PATH" "fours.example.com"
assert_file "$COMPOSE_PATH"
assert_fcontains "$COMPOSE_PATH" "VITE_HOST=https://10.120.5.42"
assert_fcontains "$COMPOSE_PATH" 'DATABASE_PASSWORD=${DATABASE_PASSWORD}'
assert_no_fcontains "$COMPOSE_PATH" "fours.example.com"
assert_file "$CERT_DIR/fullchain.pem"; assert_file "$CERT_DIR/privkey.pem"
assert_perm "$CERT_DIR/privkey.pem" 600
assert_perm "$CERT_DIR/fullchain.pem" 644
if openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -text 2>/dev/null | /bin/grep -q "IP Address:10.120.5.42"; then
    pass "Zertifikat SAN=IP:10.120.5.42"
else fail "Zertifikat SAN fehlt"; fi
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "docker compose --project-directory /opt/fours up"
assert_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "Requires=docker.service"
assert_file "$MK/root/setup-inner.sh"
assert_calls 1 "--hostname fours"
assert_calls 1 "--cores 4"
assert_calls 1 "--memory 8192"
assert_calls 1 "--rootfs local-lvm:64"
assert_calls 1 "--unprivileged 1"
assert_calls 1 "--features nesting=1,keyctl=1"
assert_calls 1 "--onboot 1"
assert_calls 1 "--start 1"
assert_calls 1 "ip=dhcp,firewall=0"
if /bin/grep -q "debian-13-standard_13.2-1_amd64.tar.zst" "$HS/ct_200.create" 2>/dev/null; then
    pass "Template amd64 gewählt"
else fail "Template amd64 nicht gewählt"; fi
assert_no_fcontains "$HS/ct_200.create" "arm64"
assert_calls 1 "apt-get"
assert_docker 1 "compose pull db"
assert_docker 1 "compose build api1"
assert_docker 1 "compose build nginx"
assert_docker 1 "compose up -d --no-deps --no-build --pull never db"
assert_docker 1 "compose up -d --no-deps --no-build --pull never api1"
assert_docker 1 "compose up -d --no-deps --no-build --pull never nginx"
assert_docker 1 "compose run --rm --no-deps --entrypoint nginx nginx -t"
assert_docker 1 "compose exec -T api1 /app/backend/cmd.sh createadmin --email admin@fours.lan"
assert_docker 1 "--password ${ADMINPW}"
assert_calls 1 "curl -s -o /dev/null -w %{http_code} --max-time 8 --noproxy * --cacert"
assert_calls 1 "pveam download local"
assert_file "$MK/etc/apt/keyrings/docker.asc"
assert_fcontains "$MK/etc/apt/sources.list.d/docker.list" "download.docker.com/linux/debian trixie stable"

t "Install statische IP + Custom-Admin + Ressourcen + Version"
reset_state
ec=$(run_installer --yes --id 210 --ip 192.168.1.60/24 --gateway 192.168.1.1 \
    --cores 2 --memory 4096 --rootfs 32 \
    --admin-email admin@test.lan --admin-password TestPass123 --version 1.1.0)
assert_exit 0 "$ec"
assert_out "https://192.168.1.60/"
assert_out "Admin-Login: admin@test.lan"
assert_fcontains "$HS/ct_210.create" "ip=192.168.1.60/24,gw=192.168.1.1,firewall=0"
assert_fcontains "$HS/ct_210.create" "local-lvm:32"
assert_fcontains "$HS/ct_210.create" "--cores 2"
assert_fcontains "$HS/ct_210.create" "--memory 4096"
assert_feq "State" FOURS_ADMIN_EMAIL "admin@test.lan"
assert_feq "State" FOURS_ADMIN_PASSWORD "TestPass123"
assert_feq "State" FOURS_HOST "192.168.1.60"
assert_feq "State" FOURS_VERSION "1.1.0"
assert_fcontains "$ENV_PATH" "VITE_HOST=https://192.168.1.60"
assert_fcontains "$NGINX_PATH" "/etc/letsencrypt/live/192.168.1.60/fullchain.pem"
assert_file "$MK/etc/letsencrypt/live/192.168.1.60/fullchain.pem"
assert_docker 1 "createadmin --email admin@test.lan --password TestPass123"
assert_calls 1 "--branch 1.1.0"

t "Install: Storage-Fallback bei dir-only"
reset_state
touch "$HS/pvesm_dir_only"
ec=$(run_installer --yes); assert_exit 0 "$ec"
assert_out "Kein Thin-Pool mit genug Platz verfügbar"
assert_fcontains "$HS/ct_200.create" "--rootfs local:64"

t "Install: fast voller Thin-Pool (94,8 %) wird übersprungen → local"
reset_state
touch "$HS/pvesm_thin_full"
ec=$(run_installer --yes); assert_exit 0 "$ec"
assert_out "zu wenig freiem Platz"
assert_out "local-lvm (lvmthin, 8 GiB frei)"
assert_out "nutze 'local'"
assert_fcontains "$HS/ct_200.create" "--rootfs local:64"
assert_no_fcontains "$HS/ct_200.create" "--rootfs local-lvm"

# ════════════════ C. Update ════════════════
t "Update erhält Secrets/Admin und baut neu"
seed_ct
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "Update abgeschlossen"
assert_out "Admin-Konto existiert bereits"
assert_out "Admin-PW:    siehe /root/fours-zugangsdaten.txt im CT"
assert_feq "State" FOURS_DB_PASSWORD "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
assert_feq "State" FOURS_SECRET_KEY "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
assert_feq "State" FOURS_ADMIN_EMAIL "admin@seed.local"
assert_feq "State" FOURS_ADMIN_PASSWORD "SeedPass123"
assert_feq "State" FOURS_VERSION "1.1.1-1"
assert_fcontains "$ENV_PATH" "SECRET_KEY=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
assert_fcontains "$ENV_PATH" "DATABASE_PASSWORD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
assert_calls 1 "git fetch --depth 1 origin 1.1.1-1"
assert_docker 1 "compose build api1"
assert_docker 1 "compose build nginx"
assert_docker 1 "compose exec -T api1 /app/backend/cmd.sh createadmin --email admin@seed.local --password SeedPass123"

t "Update erkennt IP-Wechsel und baut Zertifikat/Config neu"
seed_ct
sed -i 's/^FOURS_HOST=.*/FOURS_HOST=10.120.5.99/' "$STATE_PATH"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "CT-Host/IP hat sich geändert: 10.120.5.99 → 10.120.5.42"
assert_feq "State" FOURS_HOST "10.120.5.42"
assert_feq "State" FOURS_DB_PASSWORD "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
assert_fcontains "$NGINX_PATH" "/etc/letsencrypt/live/10.120.5.42/fullchain.pem"
assert_file "$CERT_DIR/fullchain.pem"

t "Update: gestoppter CT wird gestartet"
seed_ct
echo "stopped" > "$HS/ct_200.status"
sed -i 's/^200 .*/200 stopped fours/' "$HS/ct_list"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "läuft nicht (Status: stopped) – starte ihn"
assert_fcontains "$HS/ct_list" "200 running fours"

t "Update ohne vorhandenen CT"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'fours' gefunden"

# ════════════════ D. DNS-Fallback ════════════════
t "DNS flaky → Fallback + dhclient-Hook"
reset_state
echo "getent_mode=fail_then_ok" > "$HS/getent_mode"
ec=$(run_installer --yes); assert_exit 0 "$ec"
assert_out "DNS-Fallback aktiv"
assert_fcontains "$MK/etc/resolv.conf" "nameserver 1.1.1.1"
assert_fcontains "$MK/etc/resolv.conf" "nameserver 9.9.9.9"
assert_file "$MK/etc/dhcp/dhclient-enter-hooks.d/no-dns"
assert_fcontains "$MK/etc/dhcp/dhclient-enter-hooks.d/no-dns" "make_resolv_conf"

t "DNS dauerhaft defekt → Abbruch"
reset_state
echo "getent_mode=fail" > "$HS/getent_mode"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "DNS im Container weiterhin ohne Funktion"

# ════════════════ E. Template / Container-Fehler ════════════════
t "Template-Cache mit arm64-Decoy → amd64 gewählt"
reset_state
touch "$HS/pveam_both_arch"
ec=$(run_installer --yes); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.2-1_amd64.tar.zst"
assert_no_fcontains "$HS/ct_200.create" "arm64"
assert_out "Template: debian-13-standard_13.2-1_amd64.tar.zst (arch amd64)"

t "Spawn-Fehler (pct create --start Exit 0, CT stopped)"
reset_state
touch "$HS/spawn_fail"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "startet nicht"
assert_out "--force"

t "Kein Template verfügbar"
reset_state
touch "$HS/pveam_empty"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "Kein debian-12/13-standard_amd64-Template gefunden"

t "Existierender CT ohne --force"
reset_state
echo "200 running fours" > "$HS/ct_list"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_no_out "pct destroy"

t "--force legt CT neu an"
seed_ct
ec=$(run_installer --yes --force); assert_exit 0 "$ec"
assert_out "lösche und lege neu an"
assert_calls 1 "pct destroy 200"
assert_calls 1 "pct create 200"

t "docker compose config schlägt fehl → Fehlerkette"
reset_state
touch "$HS/docker_config_fail"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "docker compose config meldet Fehler"
assert_out "Fehlgeschlagener Befehl"

t "MariaDB exited → klare Meldung"
reset_state
touch "$HS/cmd_db_exited"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "MariaDB-Container foursdb ist beendet"

t "API exited → klare Meldung"
reset_state
touch "$HS/cmd_api1_exited"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "API-Container foursapi1 ist beendet"

t "Admin-Anlage schlägt fehl"
reset_state
touch "$HS/admin_fail"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "Admin-Konto konnte nicht angelegt werden"

t "nginx -t schlägt fehl"
reset_state
touch "$HS/nginx_test_fail"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "nginx -t ist fehlgeschlagen"

# ════════════════ F. Status / Uninstall ════════════════
t "Status: laufender CT"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Service:   fours läuft"
assert_out "https://10.120.5.42/  (HTTP 200)"
assert_out "Admin:     admin@seed.local"
assert_out "Version:   1.1.0"
assert_out "Zertifikat SHA-256:"

t "Status: gestoppter CT"
reset_state
echo "200 stopped fours" > "$HS/ct_list"
echo "stopped" > "$HS/ct_200.status"
echo "fours" > "$HS/ct_200.hostname"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "nicht gestartet"

t "Status: kein CT"
reset_state
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname 'fours' gefunden"

t "Uninstall --yes"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "entfernt"
assert_calls 1 "pct stop 200"
assert_calls 1 "pct destroy 200"
if [[ ! -s "$HS/ct_list" ]]; then pass "ct_list leer"; else fail "ct_list nicht leer"; fi

t "Uninstall ohne Bestätigung (nicht-interaktiv) → nichts gelöscht"
seed_ct
ec=$(run_installer --uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung erhalten"
assert_no_out "pct destroy 200"

t "Uninstall mit 'nein' bricht ab"
seed_ct
ec=$(run_installer_stdin "nein" --uninstall); assert_exit 0 "$ec"
assert_out "Abgebrochen – nichts gelöscht."
assert_no_out "pct destroy 200"

t "Uninstall: kein CT"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "nichts zu tun"

# ════════════════ G. Weitere Optionen ════════════════
t "SSH-Key-URL wird heruntergeladen und übergeben"
reset_state
ec=$(run_installer --yes --sshkey https://example.com/id.pub); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_200.create" "--ssh-public-keys"
assert_fcontains "$HS/sshkey.seen" "ssh-ed25519 AAAAMOCK"

t "SSH-Key-Datei fehlt → Fehler"
reset_state
ec=$(run_installer --yes --sshkey /tmp/does-not-exist-fours.pub); assert_exit 1 "$ec"
assert_out "SSH-Key-Datei nicht gefunden"

t "Host-Erreichbarkeit fehlgeschlagen → harter Fehler"
reset_state
touch "$HS/host_curl_fail"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "Im CT OK, aber vom Proxmox-Host nicht erreichbar"

t "Web-UI im CT antwortet nicht (fail_web)"
reset_state
touch "$HS/fail_web"
ec=$(run_installer --yes); assert_exit 1 "$ec"
assert_out "Web-UI antwortet nicht per HTTPS"

echo ""
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: ${PASSED} PASS, ${FAILED} FAIL"
echo "════════════════════════════════════════════════════════════"
if ((FAILED > 0)); then
    echo "Letzter Case: ${CUR_NAME}"
    [[ -f "$CUR_DIR/out.log" ]] && tail -n 30 "$CUR_DIR/out.log"
    exit 1
fi
exit 0
