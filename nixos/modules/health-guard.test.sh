# Test of health-guard.sh (checks.nix, `health`): systemctl, curl, nix-env and the systems are fakes in a scratch folder. Usage: bash health-guard.test.sh <path of health-guard.sh>
set -eu
SH="$(command -v bash)"   # the sandbox of the check has no /usr/bin/env: the fakes name bash by its path
guard="$(readlink -f "$1")"; T="$(mktemp -d)"; cd "$T"; mkdir bin world systems
export PATH="$T/bin:$PATH" HEALTH_STATE="$T/state" HEALTH_CURRENT="$T/current" HEALTH_PROFILE="$T/profile" HEALTH_BOOTED="$T/booted" HEALTH_TRIES=4 HEALTH_STEP=0 HEALTH_SETTLE=0
export HEALTH_UNITS="web db" HEALTH_URLS="https://cloud.test/status" HEALTH_OUTBOUND=https://out.test HEALTH_ALERTS=http://alerts HEALTH_REBOOT=1

# world/: down-<unit>, down-url, down-out, failed (unit names), flapping (NRestarts grows at every look)
cat > bin/systemctl <<'F'
#!/usr/bin/env bash
W="$(dirname "$0")/../world"
case "$1" in
  show) u="${2%.service}"; case "$*" in *TriggeredBy*) [ -e "$W/timed-$u" ] && echo "$u.timer"; exit 0 ;; esac; case "$*" in *NRestarts*) n=0; [ -e "$W/flapping" ] && { n=$(cat "$W/n" 2>/dev/null || echo 0); echo $((n + 1)) > "$W/n"; }; echo "$n" ;; *) if [ -e "$W/down-$u" ]; then echo failed; else echo active; fi ;; esac ;;
  list-units) cat "$W/failed" 2>/dev/null || true ;;
  restart) u="${3%.service}"; [ -e "$W/heals-$u" ] && rm -f "$W/down-$u" ;;
esac
exit 0
F
cat > bin/curl <<'F'
#!/usr/bin/env bash
W="$(dirname "$0")/../world"
case "$*" in
  *out.test*) [ ! -e "$W/down-out" ] ;;
  *cloud.test*) if [ -e "$W/down-url" ]; then echo 502; else echo 200; fi ;;
  *alerts*) cat >> "$W/alerts" ;;
esac
F
printf '#!/usr/bin/env bash\nln -sfn "$4" "$2"\n' > bin/nix-env
printf '#!/usr/bin/env bash\necho reboot >> "%s/world/log"\n' "$T" > bin/shutdown
sed -i "1s|.*|#!$SH|" bin/*
chmod +x bin/*

system() {   # system <name> <data versions> <kernel>
  mkdir -p "systems/$1/bin" "systems/$1/etc/tidepool"
  echo "$2" > "systems/$1/etc/tidepool/data-versions"; : > "systems/$1-$3"; ln -sfn "$T/systems/$1-$3" "systems/$1/kernel"
  printf '#!%s\necho "%s $1" >> "%s/world/log"\n[ "$1" = test ] && ln -sfn "%s/systems/%s" "%s/current" && rm -f "%s"/world/down-* "%s/world/failed" "%s/world/flapping"\nexit 0\n' "$SH" "$1" "$T" "$T" "$1" "$T" "$T" "$T" "$T" > "systems/$1/bin/switch-to-configuration"
  chmod +x "systems/$1/bin/switch-to-configuration"
}
system old v1 k1; system new v1 k1; system upgraded v2 k1
reset() { rm -rf world state; mkdir world; ln -sfn "$T/systems/old" current; ln -sfn "$T/systems/old" profile; ln -sfn "$T/systems/old" booted; bash "$guard" before; }
switch_to() { ln -sfn "$T/systems/$1" current; ln -sfn "$T/systems/$1" profile; }
run() { bash "$guard" "$1" > out 2>&1; }
runs() { grep -qx "$1" world/log 2>/dev/null; }
say() { echo "  $1"; }

reset; switch_to new; run after; test ! -e world/log; say "a healthy update stays"
reset; switch_to new; touch world/down-web; ! run after || false; runs "old test"; runs "old boot"; test "$(readlink -f profile)" = "$T/systems/old"; test "$(cat state/rejected)" = "$T/systems/new"
  grep -q UpdateRolledBack world/alerts; grep -q unit:web world/alerts; ! runs reboot || false; say "a service that no longer starts: rolled back, remembered, said"
reset; switch_to new; touch world/down-url; ! run after || false; runs "old test"; say "an address that no longer answers: rolled back"
reset; switch_to new; touch world/down-out; ! run after || false; runs "old test"; say "no way out any more: rolled back"
reset; switch_to new; touch world/flapping; ! run after || false; runs "old test"; say "a unit that restarts over and over: rolled back"
reset; switch_to new; echo "backup.service loaded failed" > world/failed; ! run after || false; runs "old test"; say "a unit that failed only now: rolled back"
reset; switch_to new; echo "backup.service loaded failed" > world/failed; touch world/timed-backup; run after; test ! -e world/log; say "a scheduled job that fails meanwhile is not held against the update"
reset; switch_to new; touch world/down-web world/heals-web; run after; test ! -e state/rejected; say "a unit that comes back when started again is forgiven"
reset; touch world/down-db; bash "$guard" before; switch_to new; run after; test ! -e world/log; say "what was already down before is not held against the update"
reset; switch_to upgraded; touch world/down-web; ! run after || false; ! runs "old test" || false; grep -q UpdateUnhealthy world/alerts; test ! -e state/rejected; say "data that may have been migrated: not rolled back, said"
reset; ln -sfn "$T/systems/new" profile; run after; test "$(cat state/pending)" = "$T/systems/new"; test ! -e world/log
  ln -sfn "$T/systems/new" current; ln -sfn "$T/systems/new" booted; bash "$guard" before; touch world/down-web; ! run boot || false; runs "old test"; test ! -e state/pending; say "a kernel update is judged after the reboot"
reset; run boot; test ! -e world/log; say "a start with nothing waiting does nothing"
system newk v1 k2; reset; switch_to newk; ln -sfn "$T/systems/newk" booted; touch world/down-web; ! run after || false; runs reboot; say "rolling back a booted kernel reboots"
echo "health-guard: all cases as expected"
