#!/usr/bin/env bash
# =============================================================================
# The health check of an automatic update, and the way back (docs/decisions/0025-unattended-updates.md). Run by modules/deploy.nix:
#   before   just before the server looks for a change: note what is healthy now and which system runs
#   after    when the upgrade ends, well or badly: judge a system that was switched to; remember one that only waits for the reboot
#   boot     at start-up: judge a system that waited for the reboot
# A system is healthy when everything that passed BEFORE passes again (a unit active and not restarting over and over, an address answering, the way out to the Internet) and no unit failed
# that had not. If it is not, the previous system is put back and the rejected one is not applied again, unless a program that migrates its data changed version (the old one could not read it).
# =============================================================================
set -uo pipefail
STATE="${HEALTH_STATE:-/var/lib/tidepool-deploy}"
CURRENT="${HEALTH_CURRENT:-/run/current-system}"
PROFILE="${HEALTH_PROFILE:-/nix/var/nix/profiles/system}"
BOOTED="${HEALTH_BOOTED:-/run/booted-system}"
WINDOW="${HEALTH_WINDOW:-600}"; TRIES="${HEALTH_TRIES:-30}"; STEP="${HEALTH_STEP:-20}"; SETTLE="${HEALTH_SETTLE:-90}"   # ten minutes to come back, then ninety seconds of calm
mkdir -p "$STATE"

# the ids of the checks that pass now
passing() {
  local u url host code
  for u in ${HEALTH_UNITS:-}; do [ "$(systemctl show "$u.service" -p ActiveState --value)" = active ] && echo "unit:$u"; done
  for url in ${HEALTH_URLS:-}; do
    host="${url#https://}"; host="${host%%/*}"
    code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$host:443:127.0.0.1" "$url" 2>/dev/null)"
    case "$code" in 2??|3??|401) echo "url:$url" ;; esac
  done
  [ -n "${HEALTH_OUTBOUND:-}" ] && curl -s -o /dev/null --max-time 15 "$HEALTH_OUTBOUND" 2>/dev/null && echo "outbound"
  return 0
}
# A unit a timer starts is a scheduled job (a backup, a certificate renewal): it can fail on its own at any time, has its own alert, and says nothing about the update
failed_units() {
  local unit
  systemctl list-units --state=failed --plain --no-legend | while read -r unit _; do
    case "$unit" in nixos-upgrade.service|tidepool-health.service|tidepool-alert@*) continue ;; esac
    case "$(systemctl show "$unit" -p TriggeredBy --value)" in *.timer*) ;; *) echo "failed:$unit" ;; esac
  done
}
# what was healthy and is not any more, and what has failed since: one line each
broken() {   # broken <baseline file>
  passing > "$STATE/now"; failed_units >> "$STATE/now"
  grep -v '^failed:' "$1" | grep -vxF -f "$STATE/now"
  grep '^failed:' "$STATE/now" | grep -vxF -f "$1"
}
restarts() { local u; for u in ${HEALTH_UNITS:-}; do echo "$u $(systemctl show "$u.service" -p NRestarts --value)"; done; }

alert() {   # alert <name> <text>: a mail that says what happened (the failed unit alone would only say that it failed)
  echo "$1: $2"
  [ -n "${HEALTH_ALERTS:-}" ] || return 0
  jq -n --arg name "$1" --arg text "$2" --arg starts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ends "$(date -u -d '+6 hours' +%Y-%m-%dT%H:%M:%SZ)" \
    '[{ labels: { alertname: $name, severity: "critical" }, annotations: { summary: $text }, startsAt: $starts, endsAt: $ends }]' |
    curl -s --max-time 10 -X POST -H 'Content-Type: application/json' -d @- "$HEALTH_ALERTS" >/dev/null || echo "the alert could not be sent"
}

# 0 when the running system is healthy; otherwise 1, with what is wrong in $STATE/wrong
verify() {
  local i before x again=1 start=$SECONDS
  cp "$STATE/baseline" "$STATE/expected"   # the next look of the timer writes a new baseline: this one is kept
  for i in $(seq 1 "$TRIES"); do
    broken "$STATE/expected" > "$STATE/wrong"
    if [ ! -s "$STATE/wrong" ]; then
      before="$(restarts)"; sleep "$SETTLE"
      broken "$STATE/expected" > "$STATE/wrong"
      [ "$(restarts)" = "$before" ] || echo "a unit keeps restarting" >> "$STATE/wrong"
      [ -s "$STATE/wrong" ] || return 0
    fi
    [ $((SECONDS - start)) -lt "$WINDOW" ] || break   # by the clock too: a unit in a restart loop looks well for a moment, and each such look costs the calm period
    if [ -n "$again" ] && { [ "$i" -ge $((TRIES / 2)) ] || [ $((SECONDS - start)) -ge $((WINDOW / 2)) ]; }; then   # once, half way: what is down is started again (a one-off at a switch is not a bad update)
      again=""; systemctl reset-failed
      while IFS=: read -r kind x; do case "$kind" in unit) systemctl restart --no-block "$x.service" ;; failed) systemctl restart --no-block "$x" ;; esac; done < "$STATE/wrong"
    fi
    sleep "$STEP"
  done
  return 1
}

judge() {   # judge <new system> <previous system>
  local new="$1" prev="$2" wrong
  if verify; then echo "health: the system is well"; return 0; fi
  wrong="$(tr '\n' ' ' < "$STATE/wrong")"
  if [ ! -e "$prev/etc/tidepool/data-versions" ] || ! cmp -s "$new/etc/tidepool/data-versions" "$prev/etc/tidepool/data-versions"; then
    alert UpdateUnhealthy "the update left these unwell and was NOT rolled back (a program that migrates its data changed version, or the previous system does not say): $wrong"
    return 1
  fi
  echo "$new" > "$STATE/rejected"
  nix-env -p "$PROFILE" --set "$prev"
  "$prev/bin/switch-to-configuration" test || echo "the switch back reported an error"
  "$prev/bin/switch-to-configuration" boot || echo "the boot entry of the previous system was not written"
  alert UpdateRolledBack "the update was rolled back, it left these unwell: $wrong"
  if [ "${HEALTH_REBOOT:-0}" = 1 ] && [ "$(readlink -f "$prev/kernel")" != "$(readlink -f "$BOOTED/kernel")" ]; then shutdown -r +1; fi
  return 1
}

current="$(readlink -f "$CURRENT")"
pending="$(cat "$STATE/pending" 2>/dev/null || true)"
case "${1:-}" in
  before)
    [ "$pending" = "$current" ] && exit 0   # a system that has just started is being judged: its baseline is the one from before the reboot
    { passing; failed_units; } > "$STATE/baseline"; echo "$current" > "$STATE/previous" ;;
  after)
    prev="$(cat "$STATE/previous" 2>/dev/null || true)"
    [ -n "$prev" ] && [ "$pending" != "$current" ] || exit 0   # a system waiting to be judged after its start belongs to `boot`
    if [ "$current" != "$prev" ]; then rm -f "$STATE/pending"; judge "$current" "$prev"
    else
      next="$(readlink -f "$PROFILE")"
      if [ "$next" != "$current" ]; then echo "$next" > "$STATE/pending"; fi
    fi ;;
  boot)
    [ -n "$pending" ] && [ "$pending" = "$current" ] || exit 0
    prev="$(cat "$STATE/previous")"; rm -f "$STATE/pending"
    judge "$current" "$prev" ;;
  *) echo "usage: health-guard.sh before|after|boot" >&2; exit 64 ;;
esac
