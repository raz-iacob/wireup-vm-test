#!/usr/bin/env bash
set -u

ARTIFACTS="$1"
REPO="$GITHUB_REPOSITORY"
ROOT=/srv/wireup
WORK=/tmp/server-test
SITES="1 2 3 4 5 6"
RESULTS="$WORK/results.log"
mkdir -p "$WORK"
: > "$RESULTS"

log() { echo "[$(date +%T)] $*"; }
pass() { echo "PASS | $1 | ${2:-}" | tee -a "$RESULTS"; }
fail() { echo "FAIL | $1 | ${2:-}" | tee -a "$RESULTS"; }
note() { echo "NOTE | $1 | ${2:-}" | tee -a "$RESULTS"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }

site_dir() { echo "$ROOT/site$1"; }
is_mysql() { [ "$1" -ge 5 ]; }
as_site() { local n="$1"; shift; sudo -u wireup -H bash -c "cd $(site_dir "$n") && $*"; }
wireup() { local n="$1"; shift; as_site "$n" "./wireup $*"; }

mysql_root() { if mysql -uroot -proot -e 'select 1' >/dev/null 2>&1; then mysql -uroot -proot "$@"; else mysql -uroot "$@"; fi; }
sql() {
    local n="$1" query="$2"
    if is_mysql "$n"; then
        mysql -uwireup -pwireup -h127.0.0.1 -N -B "site$n" -e "$query" 2>/dev/null
    else
        sqlite3 "$(site_dir "$n")/storage/app/database.sqlite" "$query"
    fi
}
site_ok() { [ "$(status_of "$1")" = 200 ]; }
status_of() { curl -s -o /dev/null --max-time 5 -w '%{http_code}' -H "Host: site$1.test" "http://127.0.0.1${2:-/}"; }
web_pid() { systemctl show -p MainPID --value "wireup-web@$1"; }
exe_sha() { sha256sum "/proc/$1/exe" 2>/dev/null | cut -d' ' -f1; }
file_sha() { sha256sum "$1" | cut -d' ' -f1; }
wait_until() {
    local seconds="$1"; shift
    local end=$((SECONDS + seconds))
    while [ $SECONDS -lt $end ]; do
        if "$@"; then return 0; fi
        sleep 1
    done
    return 1
}
update_state() { sql "$1" "select value from cache where \`key\` like '%wireup:update:state'" 2>/dev/null; }
sqlite_safe_state() {
    if is_mysql "$1"; then update_state "$1"; else sqlite3 "$(site_dir "$1")/storage/app/database.sqlite" "select value from cache where key like '%wireup:update:state'" 2>/dev/null; fi
}

log "Machine"
uname -m; lsb_release -ds; nproc; free -m | sed -n 2p; nginx -v 2>&1 || true

log "Packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq nginx sqlite3 >/dev/null
command -v mysqld >/dev/null || apt-get install -y -qq mysql-server >/dev/null
systemctl start mysql
mysql_root -e "CREATE USER IF NOT EXISTS 'wireup'@'127.0.0.1' IDENTIFIED BY 'wireup'; GRANT ALL ON *.* TO 'wireup'@'127.0.0.1'; CREATE DATABASE IF NOT EXISTS site5; CREATE DATABASE IF NOT EXISTS site6; FLUSH PRIVILEGES;"
check "MySQL is reachable" mysql -uwireup -pwireup -h127.0.0.1 -e 'select 1' site5
nginx -v 2>&1; mysql --version; systemctl --version | head -1

log "Release files"
for tag in v0.1.0 v0.1.1; do
    mkdir -p "$WORK/$tag"
    gh release download "$tag" --repo "$REPO" --dir "$WORK/$tag" --clobber
done
NEW_SHA=$(tar -xzOf "$WORK/v0.1.1/wireup-aarch64-linux.tar.gz" ./wireup | sha256sum | cut -d' ' -f1)
OLD_SHA=$(tar -xzOf "$WORK/v0.1.0/wireup-aarch64-linux.tar.gz" ./wireup | sha256sum | cut -d' ' -f1)
log "v0.1.0 binary $OLD_SHA"
log "v0.1.1 binary $NEW_SHA"
tar -tzf "$WORK/v0.1.0/wireup-aarch64-linux.tar.gz" | grep -q env.example && pass "The release archive has .env.example" || fail "The release archive has .env.example"

log "Install six sites"
id wireup >/dev/null 2>&1 || useradd --system --create-home --home-dir "$ROOT" --shell /bin/bash wireup
cp "$ARTIFACTS/signers/allowed_signers" "$ROOT/allowed_signers"
for n in $SITES; do
    dir=$(site_dir "$n")
    mkdir -p "$dir"
    tar -xzf "$WORK/v0.1.0/wireup-aarch64-linux.tar.gz" -C "$dir"
    mkdir -p "$dir/storage/app" "$dir/storage/framework" "$dir/storage/logs"
    if is_mysql "$n"; then
        database="mysql://wireup:wireup@127.0.0.1:3306/site$n"
    else
        database="sqlite://$dir/storage/app/database.sqlite?mode=rwc\&journal_mode=wal\&synchronous=normal"
    fi
    cp "$dir/.env.example" "$dir/.env"
    set_env() { if grep -q "^$1=" "$dir/.env"; then sed -i "s|^$1=.*|$1=$2|" "$dir/.env"; else echo "$1=$2" >> "$dir/.env"; fi; }
    set_env APP_NAME "\"Site $n\""
    set_env APP_ENV production
    set_env APP_DEBUG false
    set_env APP_KEY ""
    set_env APP_URL "http://site$n.test"
    set_env SERVER_PORT "800$n"
    set_env DATABASE_URL "$database"
    set_env MAIL_MAILER log
    set_env TRUSTED_PROXIES 127.0.0.1
    set_env WIREUP_RELEASES_REPO "$REPO"
    set_env WIREUP_RELEASE_SIGNERS "$ROOT/allowed_signers"
    grep -E "^(CACHE_STORE|SESSION_DRIVER|QUEUE_CONNECTION|APP_ENV|DATABASE_URL)=" "$dir/.env"
    chown -R wireup:wireup "$ROOT"
    wireup "$n" key:generate --force > "$WORK/install-$n.log" 2>&1
    wireup "$n" migrate --force >> "$WORK/install-$n.log" 2>&1
    wireup "$n" wireup:admin --name "'Owner $n'" --email "owner$n@site.test" --password "'a-long-test-password-$n'" >> "$WORK/install-$n.log" 2>&1
    if ! wireup "$n" wireup:install --no-interaction >> "$WORK/install-$n.log" 2>&1; then
        note "wireup:install --no-interaction failed on site $n" "retried with an answer on stdin"
        as_site "$n" "printf '\n\n' | ./wireup wireup:install" >> "$WORK/install-$n.log" 2>&1
    fi
    if grep -q "Wire Up is installed" "$WORK/install-$n.log"; then pass "Install site $n ($( is_mysql "$n" && echo MySQL || echo SQLite ))"; else fail "Install site $n" "$(tail -3 "$WORK/install-$n.log" | tr '\n' ' ')"; fi
done

log "systemd"
cat > /etc/systemd/system/wireup.slice <<'UNIT'
[Slice]
MemoryAccounting=yes
MemoryMax=600M
UNIT
for kind in web queue schedule; do
    case $kind in
        web) command="" ;;
        queue) command=" queue:work" ;;
        schedule) command=" schedule:work" ;;
    esac
    cat > "/etc/systemd/system/wireup-$kind@.service" <<UNIT
[Unit]
Description=Wire Up site %i ($kind)
After=network.target mysql.service

[Service]
User=wireup
WorkingDirectory=$ROOT/site%i
ExecStart=$ROOT/site%i/wireup$command
Restart=always
Environment=MALLOC_ARENA_MAX=2
Slice=wireup.slice

[Install]
WantedBy=multi-user.target
UNIT
done
systemctl daemon-reload
for n in $SITES; do systemctl enable --now "wireup-web@$n" "wireup-queue@$n" "wireup-schedule@$n" 2>/dev/null; done

log "nginx"
rm -f /etc/nginx/sites-enabled/default
for n in $SITES; do
    cat > "/etc/nginx/sites-enabled/site$n" <<CONF
server {
    listen 80;
    server_name site$n.test;
    location / {
        proxy_pass http://127.0.0.1:800$n;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
CONF
done
nginx -t && systemctl restart nginx
for n in $SITES; do
    if wait_until 60 site_ok "$n"; then
        pass "Site $n serves through nginx" "home $(status_of "$n"), /login $(status_of "$n" /login)"
    else
        fail "Site $n serves through nginx" "status $(status_of "$n")"
        journalctl -u "wireup-web@$n" --no-pager | tail -20
    fi
done

for n in $SITES; do echo "site $n web pid $(web_pid "$n") exe $(exe_sha "$(web_pid "$n")")"; done
declare -A BEFORE_PID
for n in $SITES; do BEFORE_PID[$n]=$(web_pid "$n"); done

log "Downtime poller"
( while true; do
    for n in $SITES; do
        code=$(status_of "$n")
        echo "$(date +%T.%N | cut -c1-12) site$n $code" >> "$WORK/poll.log"
    done
    sleep 0.2
  done ) &
POLLER=$!

log "Update all six at once to v0.1.1"
for n in $SITES; do
    if is_mysql "$n"; then
        sql "$n" "insert into settings (\`key\`, value, created_at, updated_at) values ('auto_update', 'true', now(), now()) on duplicate key update value = 'true'"
        sql "$n" "insert into settings (\`key\`, value, created_at, updated_at) values ('contact_email', '\"owner$n@site.test\"', now(), now()) on duplicate key update value = '\"owner$n@site.test\"'"
    else
        sql "$n" "insert into settings (key, value, created_at, updated_at) values ('auto_update', 'true', datetime('now'), datetime('now')) on conflict(key) do update set value = 'true'"
        sql "$n" "insert into settings (key, value, created_at, updated_at) values ('contact_email', '\"owner$n@site.test\"', datetime('now'), datetime('now')) on conflict(key) do update set value = excluded.value"
    fi
    wireup "$n" cache:clear > /dev/null 2>&1
done
CHECKS=()
for n in $SITES; do wireup "$n" wireup:check > "$WORK/check-$n.log" 2>&1 & CHECKS+=($!); done
wait "${CHECKS[@]}"
for n in $SITES; do
    if grep -q "Auto-update to v0.1.1 queued" "$WORK/check-$n.log"; then pass "Site $n queues the auto-update"; else fail "Site $n queues the auto-update" "$(tr '\n' ' ' < "$WORK/check-$n.log")"; fi
done

all_updated() {
    for n in $SITES; do
        local pid; pid=$(web_pid "$n")
        [ "$(file_sha "$(site_dir "$n")/wireup")" = "$NEW_SHA" ] || return 1
        [ "$(exe_sha "$pid")" = "$NEW_SHA" ] || return 1
        [ "$(status_of "$n")" = 200 ] || return 1
    done
}
MAX_RUNNING=0
end=$((SECONDS + 1500))
while [ $SECONDS -lt $end ]; do
    running=0
    line="$(date +%T)"
    for n in $SITES; do
        state=$(sqlite_safe_state "$n" | python3 -c 'import json,sys
try: s=json.loads(sys.stdin.read()); print(s.get("status","-"))
except Exception: print("-")')
        line="$line site$n=$state"
        [ "$state" = running ] && running=$((running + 1))
    done
    echo "$line" >> "$WORK/update-states.log"
    [ $running -gt $MAX_RUNNING ] && MAX_RUNNING=$running
    all_updated && break
    sleep 1
done
tail -3 "$WORK/update-states.log"
if all_updated; then pass "All six sites updated to v0.1.1 and restarted on it" "$(( SECONDS ))s into the test"; else fail "All six sites updated to v0.1.1" "$(tail -1 "$WORK/update-states.log")"; fi
if [ "$MAX_RUNNING" -le 1 ]; then pass "Updates ran one at a time (server lock)" "most running at once: $MAX_RUNNING"; else fail "Updates ran one at a time" "$MAX_RUNNING ran at once"; fi
for n in $SITES; do
    dir=$(site_dir "$n")
    pid=$(web_pid "$n")
    queue_pid=$(systemctl show -p MainPID --value "wireup-queue@$n")
    schedule_pid=$(systemctl show -p MainPID --value "wireup-schedule@$n")
    [ "$pid" != "${BEFORE_PID[$n]}" ] && [ "$(exe_sha "$queue_pid")" = "$NEW_SHA" ] && [ "$(exe_sha "$schedule_pid")" = "$NEW_SHA" ] \
        && pass "Site $n: web, queue and scheduler restarted on v0.1.1" \
        || fail "Site $n: processes on v0.1.1" "web $(exe_sha "$pid" | cut -c1-8) queue $(exe_sha "$queue_pid" | cut -c1-8) schedule $(exe_sha "$schedule_pid" | cut -c1-8)"
    ls "$dir/storage/app/backups/" 2>/dev/null | grep -q "before-v0.1.1" && pass "Site $n dumped its database before updating" || fail "Site $n dumped its database before updating" "$(ls "$dir/storage/app/backups/" 2>/dev/null | tr '\n' ' ')"
    journalctl -u "wireup-schedule@$n" -u "wireup-queue@$n" -u "wireup-web@$n" --no-pager | grep -qi "updated to v0.1.1" && pass "Site $n emailed its owner about the update" || fail "Site $n emailed its owner about the update" "no log line says updated to v0.1.1"
done
downtime=$(awk '$3 != 200' "$WORK/poll.log" | wc -l)
total=$(wc -l < "$WORK/poll.log")
if [ "$downtime" -eq 0 ]; then pass "No failed requests during the updates" "$total requests through nginx"; else note "Failed requests during the updates" "$downtime of $total; $(awk '$3 != 200' "$WORK/poll.log" | head -5 | tr '\n' ' ')"; fi
: > "$WORK/poll.log"

log "A failed update rolls back"
mkdir -p "$WORK/v0.1.2" "$WORK/v0.1.3"
gh release create v0.1.2 "$ARTIFACTS"/later/v0.1.2/* --repo "$REPO" --target "$GITHUB_SHA" --title v0.1.2 --notes "- Test release with a failing migration." --latest=false
MIGRATIONS_BEFORE=$(sql 1 "select count(*) from migrations")
wireup 1 wireup:update --tag=v0.1.2 > "$WORK/update-fail.log" 2>&1
code=$?
cat "$WORK/update-fail.log"
[ $code -ne 0 ] && pass "The update to v0.1.2 reports failure" "exit $code" || fail "The update to v0.1.2 reports failure" "exit $code"
check "Site 1 binary is back on v0.1.1" test "$(file_sha "$(site_dir 1)/wireup")" = "$NEW_SHA"
check "Site 1 still runs v0.1.1" test "$(exe_sha "$(web_pid 1)")" = "$NEW_SHA"
check "The probe table from the failed update is gone" test "$(sql 1 "select count(*) from sqlite_master where name = 'update_probe'")" = 0
check "The migrations table is unchanged" test "$(sql 1 "select count(*) from migrations")" = "$MIGRATIONS_BEFORE"
grep -qi "put back on v0.1.1" "$WORK/update-fail.log" && pass "The command says it rolled back to v0.1.1" || fail "Rollback message" "$(tail -3 "$WORK/update-fail.log" | tr '\n' ' ')"
sleep 8
downtime=$(awk '$2 == "site1" && $3 != 200' "$WORK/poll.log" | wc -l)
[ "$downtime" -eq 0 ] && pass "Site 1 kept serving during the failed update" || note "Site 1 failed requests during the failed update" "$downtime"
check "Site 1 serves after the failed update" test "$(status_of 1)" = 200

log "An update signed by an unknown key is refused"
gh release create v0.1.3 "$ARTIFACTS"/later/v0.1.3/* --repo "$REPO" --target "$GITHUB_SHA" --title v0.1.3 --notes "- Test release signed by an unknown key." --latest=false
wireup 2 wireup:update --tag=v0.1.3 > "$WORK/update-unsigned.log" 2>&1
code=$?
cat "$WORK/update-unsigned.log"
[ $code -ne 0 ] && pass "The update to v0.1.3 is refused" "$(grep -i -m1 "sign" "$WORK/update-unsigned.log")" || fail "The update to v0.1.3 is refused" "exit $code"
check "Site 2 binary is unchanged" test "$(file_sha "$(site_dir 2)/wireup")" = "$NEW_SHA"
check "Site 2 serves" test "$(status_of 2)" = 200

log "Backups restore"
for n in 3 5; do
    wireup "$n" wireup:backup:create > "$WORK/backup-$n.log" 2>&1
    archive=$(ls -t "$(site_dir "$n")/storage/app/backups/" | grep -m1 -- "-manual.zip")
    if [ -z "$archive" ]; then fail "Site $n creates a backup" "$(tail -3 "$WORK/backup-$n.log" | tr '\n' ' ')"; continue; fi
    pass "Site $n creates a backup" "$archive"
    wireup "$n" wireup:admin --name "'Added later'" --email "later$n@site.test" --password "'another-long-password'" >> "$WORK/backup-$n.log" 2>&1
    before=$(sql "$n" "select count(*) from users")
    wireup "$n" wireup:backup:restore "$archive" --force >> "$WORK/backup-$n.log" 2>&1
    after=$(sql "$n" "select count(*) from users")
    [ "$before" = 2 ] && [ "$after" = 1 ] && pass "Site $n restore removes the user added after the backup" "users $before → $after" || fail "Site $n restore" "users $before → $after; $(tail -3 "$WORK/backup-$n.log" | tr '\n' ' ')"
    check "Site $n serves after the restore" test "$(status_of "$n")" = 200
done

log "A crashed process comes back"
old=$(web_pid 4)
kill -9 "$old"
if wait_until 30 bash -c "[ \"\$(systemctl show -p MainPID --value wireup-web@4)\" != \"$old\" ] && [ \"\$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: site4.test' http://127.0.0.1/)\" = 200 ]"; then pass "Site 4 restarts after kill -9"; else fail "Site 4 restarts after kill -9"; fi

log "Scheduler"
heartbeat_seen() { for n in $SITES; do [ -n "$(sql "$n" "select value from cache where \`key\` like '%wireup:scheduler:heartbeat'" 2>/dev/null)" ] || return 1; done; }
if wait_until 360 heartbeat_seen; then pass "All six schedulers record their heartbeat"; else fail "Scheduler heartbeat" "$(for n in $SITES; do echo -n "site$n=$(sql "$n" "select count(*) from cache where \`key\` like '%wireup:scheduler:heartbeat'") "; done)"; fi
minutes=""
for n in $SITES; do
    m=$(wireup "$n" schedule:list --json 2>/dev/null | python3 -c 'import json,sys
try:
    tasks=json.load(sys.stdin)
    print(sorted({t["expression"].split()[0] for t in tasks if "wireup:check" in t.get("command","")} or ["?"])[0])
except Exception as e: print("?")')
    minutes="$minutes site$n=$m"
done
note "Nightly update check minute per site" "$minutes"
distinct=$(echo "$minutes" | tr ' ' '\n' | grep -v '^$' | cut -d= -f2 | sort -u | wc -l)
if echo "$minutes" | grep -q '=?'; then note "Could not read the schedule" "$minutes"; elif [ "$distinct" -ge 4 ]; then pass "Sites check for updates at different minutes" "$minutes"; else fail "Sites check for updates at different minutes" "$minutes"; fi

log "Memory"
note "All six sites together, peak" "$(( $(systemctl show -p MemoryPeak --value wireup.slice) / 1048576 )) MB (cap 600 MB), now $(( $(systemctl show -p MemoryCurrent --value wireup.slice) / 1048576 )) MB"
for n in $SITES; do
    echo "site $n web peak $(( $(systemctl show -p MemoryPeak --value "wireup-web@$n") / 1048576 )) MB, queue $(( $(systemctl show -p MemoryPeak --value "wireup-queue@$n") / 1048576 )) MB, schedule $(( $(systemctl show -p MemoryPeak --value "wireup-schedule@$n") / 1048576 )) MB"
done | tee -a "$WORK/memory.log"

kill "$POLLER" 2>/dev/null
cp "$RESULTS" "$WORK/results.log" 2>/dev/null
{
    echo "## Server test"
    echo
    echo "| Result | Check | Detail |"
    echo "| --- | --- | --- |"
    awk -F' \\| ' '{print "| " $1 " | " $2 " | " $3 " |"}' "$RESULTS"
} >> "$GITHUB_STEP_SUMMARY"
echo
cat "$RESULTS"
grep -q '^FAIL' "$RESULTS" && exit 1
exit 0
