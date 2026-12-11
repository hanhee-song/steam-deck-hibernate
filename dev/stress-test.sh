#!/usr/bin/env bash
# stress-test.sh N [hibernate_after_secs] [awake_secs]
# N suspend-then-hibernate cycles through the REAL sleep path (systemctl suspend).
# The Deck's RTC does not wake it from hibernation, so a person presses POWER to resume each cycle.
# Copy to the Deck, then:  sudo systemd-run --unit=deck-stress --collect /home/deck/stress-test.sh 3
# Results: /var/log/deck-hibernate-stress.log
set -u
N=${1:-3}; DELAY=${2:-15}; AWAKE=${3:-60}
OUT=/var/log/deck-hibernate-stress.log
MAIN_LOG=/var/log/deck-hibernate.log
TEST_DROPIN=/run/systemd/sleep.conf.d/zzzz-deck-hibernate-test.conf
BT_WAKE=$(grep -l 'Bluetooth' /sys/bus/usb/devices/*/product 2>/dev/null | head -n1); BT_WAKE=${BT_WAKE%/product}/power/wakeup
BT_WAKE_OLD=$(cat "$BT_WAKE" 2>/dev/null)
r() { printf '%s %s\n' "$(date -Is)" "$*" >> "$OUT"; }
cnt() { local n; n=$(grep -cE -- "$1" "$MAIN_LOG" 2>/dev/null); echo "${n:-0}"; }

r "=== stress start N=$N hibernate_after=${DELAY}s awake=${AWAKE}s boot_id=$(cat /proc/sys/kernel/random/boot_id)"
for i in $(seq 1 "$N"); do
  st=$(cat /sys/class/power_supply/BAT1/status); cap=$(cat /sys/class/power_supply/BAT1/capacity)
  (( cap < 15 )) && { r "cycle $i ABORT: battery $cap%"; break; }
  hibs0=$(cnt ' post .*mode=hibernate'); pres0=$(cnt ' pre '); alarms0=$(cnt 'hibernating now'); t0=$(date +%s)
  [[ -f $BT_WAKE ]] && echo disabled > "$BT_WAKE"
  mkdir -p "$(dirname "$TEST_DROPIN")"; printf '[Sleep]\nHibernateDelaySec=%ss\n' "$DELAY" > "$TEST_DROPIN"
  r "cycle $i start bat=$cap% status=$st"
  systemctl suspend
  # wait (max 60 min) for a post line with mode=hibernate = it hibernated, user pressed power, it resumed.
  # (The alarm wake before the hibernation logs a post with mode=suspend.)
  for _ in $(seq 1 720); do (( $(cnt ' post .*mode=hibernate') > hibs0 )) && break; sleep 5; done
  t1=$(date +%s)
  sleep "$AWAKE"   # stay awake: lets wifi/bt settle and shows any spurious re-sleep
  post=$(grep ' post ' "$MAIN_LOG" | tail -n1)
  bc=$(grep 'boot-attempts' "$MAIN_LOG" | tail -n1 | sed 's/.*before=//')
  wifi=$(grep -E 'hook wifi' "$MAIN_LOG" | tail -n1 | sed 's/^[^ ]* hook //')
  # one pre for the sleep, plus one per hibernation the hook queued after its alarm
  extra=$(( $(cnt ' pre ') - pres0 - 1 - ($(cnt 'hibernating now') - alarms0) ))
  errs=$(journalctl --since "@$t0" -p err --no-pager -o cat 2>/dev/null | grep -vE 'Bluetooth: hci0: (unexpected|ACL)|DTM TA is not initialized' | sort | uniq -c | sort -rn | head -n 5 | tr '\n' '|')
  bt=$(timeout 5 bluetoothctl show 2>/dev/null | grep -q 'Powered: yes' && echo up || echo DOWN)
  net=$(nmcli -t -f STATE general 2>/dev/null)
  r "cycle $i end wait=$((t1-t0))s ${post#* post } bootcounter=[$bc] wifi=[$wifi] net=$net bt=$bt spurious_resleeps=$extra"
  [[ -n $errs ]] && r "cycle $i journal-errors: $errs"
done
rm -f "$TEST_DROPIN"
[[ -f $BT_WAKE && -n $BT_WAKE_OLD ]] && echo "$BT_WAKE_OLD" > "$BT_WAKE"
r "=== stress done boot_id=$(cat /proc/sys/kernel/random/boot_id) (same as start = no cold reboots)"
