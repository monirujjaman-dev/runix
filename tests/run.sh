#!/usr/bin/env bash
#
# runix end-to-end tests. Runs everything against a temporary root with test doubles for
# systemd, nginx, caddy, SELinux tools and firewalld (tests/fake-bin), so it works in any
# container without a running systemd. Used by .github/workflows/distros.yml on each distro.
#
#   bash tests/run.sh            (as root)
#
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
RUNIX_SRC=$(cd "$HERE/.." && pwd)/runix
W=$(mktemp -d /tmp/runix-test.XXXXXX)
T=$W/root
export RUNIX_TEST_STATE=$W/state
export RUNIX_APPS_ROOT=$T/opt/apps RUNIX_CONF_DIR=$T/etc/runix RUNIX_UNIT_DIR=$T/etc/systemd/system
export RUNIX_RUNTIME_ROOT=$T/opt/runtimes RUNIX_BIN_DIR=$T/usr/local/bin RUNIX_LOG_DIR=$T/var/log/runix
export RUNIX_LOCK_DIR=$T/run/lock RUNIX_NGINX_DIR=$T/etc/nginx/conf.d RUNIX_NGINX_LOG_DIR=$T/var/log/nginx
export RUNIX_JOURNALD_DIR=$T/etc/systemd/journald.conf.d RUNIX_CADDYFILE=$T/etc/caddy/Caddyfile
export RUNIX_CADDY_DIR=$T/etc/caddy/runix RUNIX_CADDY_LOG_DIR=$T/var/log/caddy RUNIX_MIN_FREE_MB=10
export PATH="$HERE/fake-bin:$T/usr/local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export NO_COLOR=1
mkdir -p "$RUNIX_TEST_STATE" "$T/run/lock" "$T/etc/caddy" "$T/var/log/nginx"

PASS=0 FAIL=0 FAILED=()
R="$T/usr/local/bin/runix"
out=""
run() { out=$("$@" 2>&1); rc=$?; }
check() {   # check "description" <condition...>
  local d=$1; shift
  if "$@"; then PASS=$((PASS + 1)); echo "  ok    $d"
  else FAIL=$((FAIL + 1)); FAILED+=("$d"); echo "  FAIL  $d"; echo "$out" | sed 's/^/        | /' | tail -n 15; fi
}
has() { grep -qE -- "$1" <<<"$out"; }
file_has() { grep -qE -- "$2" "$1" 2>/dev/null; }
cleanup() { pkill -f "$W/" 2>/dev/null; for p in "$RUNIX_TEST_STATE"/*.pid; do [[ -f $p ]] && kill "$(cat "$p")" 2>/dev/null; done; rm -rf "$W"; }
trap cleanup EXIT

echo "== $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}") | bash $BASH_VERSION | $(uname -m)"

# ── fixtures ────────────────────────────────────────────────────────────────
F=$W/fixtures; mkdir -p "$F"
mk_dotnet_runtime() {
  local d=$F/dotnet; mkdir -p "$d/shared/Microsoft.NETCore.App/8.0.11" "$d/shared/Microsoft.AspNetCore.App/8.0.11"
  cat >"$d/dotnet" <<'EOF'
#!/usr/bin/env bash
case $1 in
  --list-runtimes) echo "Microsoft.AspNetCore.App 8.0.11 [x]"; echo "Microsoft.NETCore.App 8.0.11 [x]" ;;
  --list-sdks) ;;
  *) echo "app $1 urls=$ASPNETCORE_URLS"; grep -q CRASH "$1" && { echo "Unhandled exception. boom"; exit 1; }; exec sleep 300 ;;
esac
EOF
  chmod +x "$d/dotnet"; tar -czf "$F/dotnet-runtime-8.0.11-linux-x64.tar.gz" -C "$d" .
}
mk_node_runtime() {
  local d=$F/node-v20.11.1-linux-x64; mkdir -p "$d/bin"
  printf '#!/usr/bin/env bash\n[[ $1 == --version ]] && { echo v20.11.1; exit 0; }\necho "node $* PORT=$PORT HOST=$HOST NODE_OPTIONS=$NODE_OPTIONS"; exec sleep 300\n' >"$d/bin/node"
  chmod +x "$d/bin/node"; tar -cJf "$F/node-v20.11.1-linux-x64.tar.xz" -C "$F" "node-v20.11.1-linux-x64"
}
mk_api() {   # mk_api <name> <dll content>
  local d=$F/$1/publish; mkdir -p "$d"
  echo "$2" >"$d/MyApi.dll"; echo '{}' >"$d/appsettings.json"
  printf '{"runtimeOptions":{"tfm":"net8.0","frameworks":[{"name":"Microsoft.NETCore.App","version":"8.0.0"},{"name":"Microsoft.AspNetCore.App","version":"8.0.0"}]}}\n' >"$d/MyApi.runtimeconfig.json"
}
mk_dotnet_runtime; mk_node_runtime
mk_api api1 v1; tar -czf "$F/api1.tar.gz" -C "$F/api1" publish
mk_api api2 v2; (cd "$F/api2/publish" && unzip -v >/dev/null 2>&1 && zip -qr "$F/api2.zip" . 2>/dev/null) || tar -czf "$F/api2.zip.tgz" -C "$F/api2/publish" .
mk_api bad "CRASH"; tar -czf "$F/bad.tar.gz" -C "$F/bad/publish" .
mkdir -p "$F/web"; printf '{"name":"web","main":"server.js"}\n' >"$F/web/package.json"; echo 'x' >"$F/web/server.js"; tar -czf "$F/web.tar.gz" -C "$F" web
mkdir -p "$F/site/dist/assets"; echo '<h1>hi</h1>' >"$F/site/dist/index.html"; echo x >"$F/site/dist/assets/a.js"; tar -czf "$F/site.tar.gz" -C "$F/site" dist
API2=$F/api2.zip; [[ -f $API2 ]] || API2=$F/api2.zip.tgz

# ── 1. install ───────────────────────────────────────────────────────────────
echo "-- install"
run bash -n "$RUNIX_SRC";                      check "script parses with this bash" [ $rc -eq 0 ]
run "$RUNIX_SRC" self-install;                 check "self-install" [ $rc -eq 0 -a -x "$R" ]
run "$R" version;                              check "version runs" has '^runix [0-9]'
run "$R" doctor;                               check "doctor runs and shows the distro" has ' on '
run "$R" runtime install "$F/dotnet-runtime-8.0.11-linux-x64.tar.gz" "$F/node-v20.11.1-linux-x64.tar.xz"
check "runtime install (.NET tar.gz + Node tar.xz)" [ $rc -eq 0 -a -x "$RUNIX_RUNTIME_ROOT/dotnet/dotnet" -a -x "$RUNIX_RUNTIME_ROOT/node/current/bin/node" ]

# ── 2. deploy / rollback ─────────────────────────────────────────────────────
echo "-- deploy"
run "$R" deploy api "$F/api1.tar.gz" --port 5000 --wait 1
check "deploy .NET app (creates system user)" [ $rc -eq 0 ]
check "system user 'api' exists" id -u api
check "unit has full sandbox (systemd 252)" file_has "$RUNIX_UNIT_DIR/api.service" '^ProtectSystem=strict'
run "$R" deploy api "$API2" --wait 1;          check "redeploy from zip" [ $rc -eq 0 ]
run "$R" deploy api "$F/bad.tar.gz" --wait 2;  check "crashing release is rolled back" has 'rolling back'
check "failed release is marked" bash -c "ls '$RUNIX_APPS_ROOT/api/releases' | grep -q '\.failed$'"
run "$R" rollback api --wait 1;                check "manual rollback" [ $rc -eq 0 ]
run "$R" deploy web "$F/web.tar.gz" --port 5000 --user root;  check "port conflict with another app is refused" has 'already used by app'
run "$R" deploy web "$F/web.tar.gz" --port 4100 --user root --memory 1G --cpu 50 --wait 1
check "deploy Node app with limits" [ $rc -eq 0 ]
check "Node heap sized to memory limit" file_has "$RUNIX_UNIT_DIR/web.service" 'NODE_OPTIONS=--max-old-space-size=768'
check "MemoryMax + CPUQuota written" file_has "$RUNIX_UNIT_DIR/web.service" '^CPUQuota=50%'
run "$R" list;                                  check "list shows both apps" has 'api .*active' 
run "$R" history api;                           check "history records rollback" has 'result=rolled-back'
run "$R" env api set 'ConnectionStrings__Default=Host=db;Password=x' --restart --wait 1; check "env set + restart" [ $rc -eq 0 ]
run "$R" env api;                               check "secrets are masked" has 'ConnectionStrings__Default=\*+'

# ── 3. old systemd (RHEL 7 / Amazon Linux 2 era) ─────────────────────────────
echo "-- old systemd"
RUNIX_SYSTEMD_VERSION=219 RUNIX_TEST_SYSTEMD=219 run "$R" config api --memory 256M --restart --wait 1
check "config on systemd 219" [ $rc -eq 0 ]
check "systemd 219: ProtectSystem=full instead of strict" file_has "$RUNIX_UNIT_DIR/api.service" '^ProtectSystem=full'
check "systemd 219: MemoryLimit instead of MemoryMax" file_has "$RUNIX_UNIT_DIR/api.service" '^MemoryLimit=256M'
check "systemd 219: no unknown directives" bash -c "! grep -qE 'ProtectClock|ProtectKernelLogs|ProtectHostname|ReadWritePaths' '$RUNIX_UNIT_DIR/api.service'"
run "$R" refresh;                               check "refresh restores full sandbox on new systemd" file_has "$RUNIX_UNIT_DIR/api.service" '^ProtectSystem=strict'

# ── 4. static site, nginx, caddy, SELinux, firewalld ─────────────────────────
echo "-- web servers"
run "$R" deploy site "$F/site.tar.gz";          check "static site deploy (dist/ unwrapped)" [ $rc -eq 0 -a -f "$RUNIX_APPS_ROOT/site/current/index.html" ]
RUNIX_TEST_SELINUX=Enforcing RUNIX_TEST_FIREWALLD=1 run "$R" nginx site --domain app.test
check "nginx site for static app" [ $rc -eq 0 ]
check "SELinux: static files labelled httpd_sys_content_t" file_has "$RUNIX_TEST_STATE/selinux.log" 'semanage fcontext -a -t httpd_sys_content_t'
check "firewalld: hint to open port 80" has 'firewalld blocks port'
RUNIX_TEST_SELINUX=Enforcing run "$R" nginx api --domain app.test --path /api/ --wait 1
check "nginx proxy for API on same domain" [ $rc -eq 0 ]
check "SELinux: httpd_can_network_connect enabled" file_has "$RUNIX_TEST_STATE/selinux.log" 'setsebool -P httpd_can_network_connect 1'
check "API moved to 127.0.0.1" file_has "$RUNIX_UNIT_DIR/api.service" 'ASPNETCORE_URLS=http://127.0.0.1:5000'
check "nginx file has both apps" file_has "$RUNIX_NGINX_DIR/runix-app.test.conf" 'Apps: api site'
RUNIX_TEST_NGINX_NO_CONFD=1 run "$R" nginx web --domain web.test --wait 1
check "warns when nginx doesn't load conf.d (Arch)" has 'not loading'
echo BADCONF >"$RUNIX_NGINX_DIR/zz.conf"; run "$R" nginx web --domain other.test
check "nginx -t failure keeps old config" [ $rc -ne 0 -a ! -f "$RUNIX_NGINX_DIR/runix-other.test.conf" ]; rm -f "$RUNIX_NGINX_DIR/zz.conf"
run "$R" caddy web --domain web.test --tls internal --wait 1
check "move app from nginx to caddy" [ $rc -eq 0 -a -f "$RUNIX_CADDY_DIR/runix-web.test.caddy" -a ! -f "$RUNIX_NGINX_DIR/runix-web.test.conf" ]
check "Caddyfile imports runix sites" file_has "$RUNIX_CADDYFILE" '^import .*/\*\.caddy$'
check "caddy tls internal" file_has "$RUNIX_CADDY_DIR/runix-web.test.caddy" 'tls internal'
run "$R" proxy;                                 check "proxy overview" has 'caddy +web.test'

# ── 5. disk, cleanup, update, uninstall ──────────────────────────────────────
echo "-- maintenance"
run "$R" disk;                                  check "disk report" has 'RELEASES'
run "$R" cleanup --keep 1;                      check "cleanup" [ $rc -eq 0 ]
RUNIX_MIN_FREE_MB=999999999 run "$R" deploy api "$F/api1.tar.gz"; check "disk safety refuses deploy" has 'not enough disk space'
mkdir -p "$W/upd/runix-main"; sed 's/^VERSION="\([0-9]*\)\.\([0-9]*\)\.\([0-9]*\)"/VERSION="\1.\2.99"/' "$RUNIX_SRC" >"$W/upd/runix-main/runix"
(cd "$W/upd" && tar -czf runix-main.tar.gz runix-main)
run "$R" update "$W/upd/runix-main.tar.gz";    check "update from archive" has 'installed'
run "$R" version;                               check "new version active" has '\.99$'
run "$R" update --rollback --yes;               check "update --rollback" [ $rc -eq 0 ]
run "$R" remove web --purge --yes;              check "remove --purge" [ $rc -eq 0 -a ! -d "$RUNIX_APPS_ROOT/web" ]
run "$R" uninstall --purge --yes;               check "uninstall --purge" [ $rc -eq 0 -a ! -e "$R" -a ! -d "$RUNIX_CONF_DIR" ]
check "no runix unit files left" bash -c "! ls '$RUNIX_UNIT_DIR'/*.service 2>/dev/null | grep -q ."
check "system user removed" bash -c "! id -u api 2>/dev/null"
check "Caddyfile import line removed" bash -c "! grep -q 'import' '$RUNIX_CADDYFILE'"

echo
echo "== $PASS passed, $FAIL failed"
((FAIL == 0)) || { printf '   - %s\n' "${FAILED[@]}"; exit 1; }
