#!/usr/bin/env bash
set -u

TAG="$1"
ROOT=/srv/wireup
WORK=/tmp/install-release
RESULTS="$WORK/results.log"
mkdir -p "$WORK"
: > "$RESULTS"

pass() { echo "PASS | $1 | ${2:-}" | tee -a "$RESULTS"; }
fail() { echo "FAIL | $1 | ${2:-}" | tee -a "$RESULTS"; }
site_dir() { echo "$ROOT/site$1"; }
wireup() { local n="$1"; shift; sudo -u wireup -H bash -c "cd $(site_dir "$n") && ./wireup $*"; }
status_of() { curl -s -o /dev/null --max-time 5 -w '%{http_code}' -H "Host: site$1.test" "http://127.0.0.1${2:-/}"; }
site_ok() { [ "$(status_of "$1")" = 200 ]; }
wait_until() { local end=$((SECONDS + $1)); shift; while [ $SECONDS -lt $end ]; do "$@" && return 0; sleep 1; done; return 1; }

uname -m; lsb_release -ds
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq nginx sqlite3 >/dev/null
command -v mysqld >/dev/null || apt-get install -y -qq mysql-server >/dev/null
systemctl start mysql
if mysql -uroot -proot -e 'select 1' >/dev/null 2>&1; then ROOTPW=(-uroot -proot); else ROOTPW=(-uroot); fi
mysql "${ROOTPW[@]}" -e "CREATE USER IF NOT EXISTS 'wireup'@'127.0.0.1' IDENTIFIED BY 'wireup'; GRANT ALL ON *.* TO 'wireup'@'127.0.0.1'; CREATE DATABASE IF NOT EXISTS site2; FLUSH PRIVILEGES;"

curl -sfL -o "$WORK/wireup.tar.gz" "https://github.com/wire-up-dev/wire-up-rs/releases/download/$TAG/wireup-aarch64-linux.tar.gz" \
    && pass "Download $TAG from the public release" "$(du -h "$WORK/wireup.tar.gz" | cut -f1)" || fail "Download $TAG"
curl -sfL -o "$WORK/SHA256SUMS" "https://github.com/wire-up-dev/wire-up-rs/releases/download/$TAG/SHA256SUMS"
(cd "$WORK" && grep wireup-aarch64-linux.tar.gz SHA256SUMS | sed 's/wireup-aarch64-linux.tar.gz/wireup.tar.gz/' | sha256sum -c --quiet) && pass "The archive matches SHA256SUMS" || fail "The archive matches SHA256SUMS"

useradd --system --create-home --home-dir "$ROOT" --shell /bin/bash wireup
for n in 1 2; do
    dir=$(site_dir "$n")
    mkdir -p "$dir"
    tar -xzf "$WORK/wireup.tar.gz" -C "$dir"
    mkdir -p "$dir/storage/app" "$dir/storage/framework" "$dir/storage/logs"
    cp "$dir/.env.example" "$dir/.env"
    set_env() { if grep -q "^$1=" "$dir/.env"; then sed -i "s|^$1=.*|$1=$2|" "$dir/.env"; else echo "$1=$2" >> "$dir/.env"; fi; }
    set_env APP_NAME "\"Site $n\""
    set_env APP_ENV production
    set_env APP_DEBUG false
    set_env APP_KEY ""
    set_env APP_URL "http://site$n.test"
    set_env SERVER_PORT "800$n"
    set_env MAIL_MAILER log
    set_env TRUSTED_PROXIES 127.0.0.1
    if [ "$n" = 2 ]; then set_env DATABASE_URL "mysql://wireup:wireup@127.0.0.1:3306/site2"; else set_env DATABASE_URL "sqlite://$dir/storage/app/database.sqlite?mode=rwc\&journal_mode=wal\&synchronous=normal"; fi
    chown -R wireup:wireup "$ROOT"
    wireup "$n" key:generate --force > "$WORK/install-$n.log" 2>&1
    wireup "$n" migrate --force >> "$WORK/install-$n.log" 2>&1
    wireup "$n" wireup:admin --name "'Owner $n'" --email "owner$n@site.test" --password "'a-long-test-password-$n'" >> "$WORK/install-$n.log" 2>&1
    wireup "$n" wireup:install --no-interaction >> "$WORK/install-$n.log" 2>&1
    grep -q "Wire Up is installed" "$WORK/install-$n.log" && pass "Install site $n ($([ "$n" = 2 ] && echo MySQL || echo SQLite)) following the README" || { fail "Install site $n" "$(tail -5 "$WORK/install-$n.log" | tr '\n' ' ')"; }
done

for kind in web queue schedule; do
    case $kind in web) command="" ;; queue) command=" queue:work" ;; schedule) command=" schedule:work" ;; esac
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

[Install]
WantedBy=multi-user.target
UNIT
done
systemctl daemon-reload
for n in 1 2; do systemctl enable --now "wireup-web@$n" "wireup-queue@$n" "wireup-schedule@$n" 2>/dev/null; done
rm -f /etc/nginx/sites-enabled/default
for n in 1 2; do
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

for n in 1 2; do
    if wait_until 60 site_ok "$n"; then
        pass "Site $n serves through nginx" "home $(status_of "$n"), /login $(status_of "$n" /login), /up $(status_of "$n" /up), /sitemap.xml $(status_of "$n" /sitemap.xml)"
    else
        fail "Site $n serves through nginx" "$(status_of "$n")"
    fi
    out=$(wireup "$n" wireup:check 2>&1)
    echo "$out"
    echo "$out" | grep -q "Up to date" && pass "Site $n: wireup:check finds $TAG and is up to date" || fail "Site $n: wireup:check" "$(echo "$out" | tr '\n' ' ')"
done

before=$(sha256sum "$(site_dir 1)/wireup" | cut -d' ' -f1)
wireup 1 wireup:update --tag="$TAG" --force > "$WORK/update.log" 2>&1
code=$?
cat "$WORK/update.log"
[ $code -eq 0 ] && grep -q "is now on $TAG" "$WORK/update.log" && pass "Site 1 reinstalls $TAG through the updater (real signature, real download)" || fail "Site 1 reinstalls $TAG" "exit $code: $(tail -3 "$WORK/update.log" | tr '\n' ' ')"
[ "$(sha256sum "$(site_dir 1)/wireup" | cut -d' ' -f1)" = "$before" ] && pass "The reinstalled binary is the same as the downloaded one" || fail "The reinstalled binary differs"
sleep 8
wait_until 30 site_ok 1 && pass "Site 1 serves after the reinstall" || fail "Site 1 serves after the reinstall"
ls "$(site_dir 1)/storage/app/backups/" | grep -q "before-$TAG" && pass "Site 1 dumped its database before the reinstall" || fail "Site 1 dumped its database before the reinstall"

wireup 2 wireup:backup:create > "$WORK/backup.log" 2>&1 && ls "$(site_dir 2)/storage/app/backups/" | grep -q -- "-manual.zip" && pass "Site 2 (MySQL) creates a backup" || fail "Site 2 creates a backup" "$(tail -3 "$WORK/backup.log" | tr '\n' ' ')"

for n in 1 2; do
    echo "site $n: web $(( $(systemctl show -p MemoryCurrent --value "wireup-web@$n") / 1048576 )) MB, queue $(( $(systemctl show -p MemoryCurrent --value "wireup-queue@$n") / 1048576 )) MB, schedule $(( $(systemctl show -p MemoryCurrent --value "wireup-schedule@$n") / 1048576 )) MB"
done

{
    echo "## Install $TAG from the public release"
    echo
    echo "| Result | Check | Detail |"
    echo "| --- | --- | --- |"
    awk -F' \\| ' '{print "| " $1 " | " $2 " | " $3 " |"}' "$RESULTS"
} >> "$GITHUB_STEP_SUMMARY"
cat "$RESULTS"
grep -q '^FAIL' "$RESULTS" && exit 1
exit 0
