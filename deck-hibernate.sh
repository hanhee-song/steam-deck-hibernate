#!/usr/bin/env bash
# deck-hibernate.sh - suspend-then-hibernate for Steam Deck (LCD "Jupiter" / OLED "Galileo")
#
# Built on SteamOS 3.9's own (Valve-disabled on Deck) hibernation stack:
#   * /usr/lib/systemd/sleep.conf.d/steamos-suspend-then-hibernate.conf  (Valve: s-t-h, 20min, not on AC)
#   * jupiter-hibernate-disable.service writes /etc/systemd/sleep.conf.d/zz-holo-jupiter-nohibernate.conf
#     at every boot on Jupiter/Galileo -> we MASK it and remove that file
#   * initramfs 'resume' hook runs systemd-hibernate-resume, which finds the image via the
#     HibernateLocation EFI variable systemd-sleep writes -> NO GRUB EDITS NEEDED
#   * Valve's hibernate-post.sh resets the boot counter only for plain 'hibernate', not for
#     suspend-then-hibernate -> our hook does it (fixes the "boot failure after 4-5 resumes" bug)
#
# Inspired by: https://github.com/nazar256/publications/blob/main/guides/steam-deck-hibernation.md
# Usage: sudo ./deck-hibernate.sh <install|uninstall|pause|unpause|status|diagnose|test|help>
#
# v2.1: LCD Wi-Fi (rtw88_8822ce) dies after S4 resume ("mac power on failed") and a later
#       suspend then never wakes -> unload the Wi-Fi driver before every sleep, reload after.
#
# v2.2: review fixes - safe swap resize, hook can never fail (which skipped the Wi-Fi reload),
#       boot counter reset first after resume, timeouts on driver/service calls.
# v2.3: if a SteamOS update is staged (next boot = other A/B slot), sleep without hibernating:
#       resuming an image into a different OS slot would cold boot.
#       Fix skipped hibernations: the RTC alarm has 1-second resolution, so the timer wake can come
#       up to 1 s early; systemd-sleep then thinks a person woke the Deck and stays awake. The hook
#       spots a wake within seconds of the hibernate delay (on battery) and hibernates itself.
# v2.4: on the charger: no timer wake at all (like stock SteamOS). A timer wake on AC makes systemd
#       re-suspend at once, and the charger renegotiating ~3 s later wakes the Deck for good.
# v2.5: on the charger: hibernate too. systemd won't (see v2.4), and unplugging doesn't wake a
#       sleeping Deck, so a sleep that started on the charger drained forever once unplugged. The
#       hook sets its own RTC alarm and hibernates itself when it fires.
#       LCD speaker amps (CS35L41) don't come back from hibernation -> rebind them after resume.
# v2.5.1: don't restart WirePlumber after the amp rebind; it killed running games' audio streams.
# v2.6: never use systemd's hibernate timer. Every sleep gets one RTC alarm of our own and the hook
#       hibernates when it fires, plugged in or not. Fixes a Deck plugged in during sleep waking
#       every 10 min all night (audible) without ever hibernating. Plugging the charger in wakes a
#       sleeping Deck, so that wake goes straight back to sleep.
# v2.6.1: review fixes. Charger plug-in re-sleep removed: no wake counter tells it from a power press.
#       Also: alarm wake measured against the alarm's own time; hibernate queued before
#       the slow repairs and cancelled if the Deck sleeps again first; no stale marker that skipped the
#       next alarm; memory check bypassed for hibernate too; hibernation from the Desktop Mode menu
#       gets the guard and staged-update checks; failed hibernations logged; install checks.
# v2.7: charger plug-in wake: sleep again unless a button press or touch follows within 30 s.
# v2.7: if another suspend (Steam, ~1 s after an alarm wake) beats the queued hibernate, wake
#   again in 30 s and retry, instead of sleeping a full delay.

set -uo pipefail

VERSION="2.7.0"
CONF_DIR=/etc/deck-hibernate
STATE_FILE=$CONF_DIR/state
SELF_COPY=$CONF_DIR/deck-hibernate.sh
LOG=/var/log/deck-hibernate.log
RUN_DIR=/run/deck-hibernate

SWAPFILE=/home/swapfile
SLEEP_BIN=/usr/lib/systemd/systemd-sleep
VALVE_STH_CONF=/usr/lib/systemd/sleep.conf.d/steamos-suspend-then-hibernate.conf
VALVE_NOHIB=/etc/systemd/sleep.conf.d/zz-holo-jupiter-nohibernate.conf
VALVE_DISABLE_UNIT=jupiter-hibernate-disable.service

# "zzz-" sorts after Valve's "zz-holo-..." so our values win.
SLEEP_DROPIN=/etc/systemd/sleep.conf.d/zzz-deck-hibernate.conf
TEST_DROPIN=/run/systemd/sleep.conf.d/zzzz-deck-hibernate-test.conf
# Written by the sleep hook before every sleep so systemd sets no timer wake (the hook arms its
# own alarm); sorts after TEST_DROPIN so it wins.
NOTIMER_DROPIN=/run/systemd/sleep.conf.d/zzzzz-deck-hibernate-notimer.conf
SUSPEND_DROPIN=/etc/systemd/system/systemd-suspend.service.d/50-deck-hibernate.conf
HIBERNATE_DROPIN=/etc/systemd/system/systemd-hibernate.service.d/50-deck-hibernate.conf
LOGIND_DROPIN=/etc/systemd/system/systemd-logind.service.d/50-deck-hibernate.conf
GUARD_DROPIN=/run/systemd/system/systemd-suspend.service.d/99-deck-hibernate-guard.conf
PAUSE_DROPIN=/etc/systemd/system/systemd-suspend.service.d/90-deck-hibernate-pause.conf
HOOK_UNIT=/etc/systemd/system/deck-hibernate-sleephook.service
GUARD_UNIT=/etc/systemd/system/deck-hibernate-guard.service
GUIDE_SYMLINK=/etc/systemd/system/systemd-suspend.service

DEFAULT_SWAP_GIB=20
DEFAULT_DELAY=10min
RESLEEP_WATCH=30   # seconds to wait for a button or touch after a charger plug-in wake

# ---------------------------------------------------------------- helpers
c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_bld=$'\e[1m'; c_off=$'\e[0m'
[[ -t 1 ]] || { c_red=; c_grn=; c_yel=; c_bld=; c_off=; }
say()  { printf '%s\n' "$*"; }
info() { printf '%s==>%s %s\n' "$c_bld" "$c_off" "$*"; }
warn() { printf '%sWARN:%s %s\n' "$c_yel" "$c_off" "$*" >&2; }
die()  { printf '%sERROR:%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }
log()  { printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG" 2>/dev/null; }
need_root() { [[ $EUID -eq 0 ]] || die "run with sudo:  sudo $0 $*"; }
confirm() { [[ ${ASSUME_YES:-0} == 1 ]] && return 0; local a; read -r -p "$1 [y/N] " a; [[ $a == [yY]* ]]; }
state_get() { [[ -f $STATE_FILE ]] && sed -n "s/^$1=//p" "$STATE_FILE" | tail -n1; }
state_set() { mkdir -p "$CONF_DIR"; touch "$STATE_FILE"; sed -i "/^$1=/d" "$STATE_FILE"; printf '%s=%s\n' "$1" "$2" >> "$STATE_FILE"; }

deck_model() {
  case $(cat /sys/class/dmi/id/board_name 2>/dev/null) in
    Jupiter) echo "LCD (Jupiter)";; Galileo) echo "OLED (Galileo)";; *) echo "unknown ($(cat /sys/class/dmi/id/board_name 2>/dev/null))";;
  esac
}
swap_gib()    { [[ -f $SWAPFILE ]] && echo $(( $(stat -c %s "$SWAPFILE") / 1073741824 )) || echo 0; }
swap_active() { awk 'NR>1 {print $1}' /proc/swaps | grep -qx "$SWAPFILE"; }
mem_gib()     { awk '/^MemTotal/ {printf "%d", ($2/1048576)+0.999}' /proc/meminfo; }
logind_can()  { busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager "Can$1" 2>/dev/null | awk '{gsub(/"/,"",$2); print $2}'; }
# "name=count" for every wakeup source with a nonzero count. post logs the ones that moved, for
# diagnosis only: on the LCD every wake moves the power button's PNP0C0C counters (an RTC alarm wake
# too), and plugging in moves ACAD whether or not that woke it, so they can't say what woke the Deck.
wake_snapshot() { local w; for w in /sys/class/wakeup/wakeup*; do printf '%s=%s\n' "$(cat "$w/name" 2>/dev/null)" "$(cat "$w/event_count" 2>/dev/null)"; done | grep -v '=0$'; }
on_ac() { grep -qx 1 /sys/class/power_supply/{AC,ACAD,ADP1}*/online 2>/dev/null; }
# Wakeup count of the AC adapter (ACAD, AC or ADP1) in a wake_snapshot read from stdin.
ac_count() { sed -nE 's/^(ACAD|AC|ADP1)=//p' | head -n1; }
# Returns 0 if someone presses a button or touches the screen within $1 seconds.
# Built-in controller: Steam takes its input in Game Mode, so its input devices stay silent; read its
# raw HID state reports instead (report type 0x09; bytes 8-15 are the buttons and capacitive touches,
# all zero when nobody touches it). Touchscreen: any EV_KEY press (BTN_TOUCH) on its input device.
input_seen() {
  local secs=$1 f h e n pids=() i
  f=$(mktemp) || return 0
  rm -f "$f"
  for h in /sys/class/hidraw/hidraw*; do
    grep -q '^HID_ID=0003:000028DE:00001205' "$h/device/uevent" 2>/dev/null || continue
    ( timeout "$secs" od -An -v -tx1 -w64 "/dev/${h##*/}" 2>/dev/null \
        | awk '$3=="09" && ($9 $10 $11 $12 $13 $14 $15 $16) != "0000000000000000" {hit=1; exit} END {exit !hit}' && touch "$f" ) &
    pids+=($!)
  done
  for e in /sys/class/input/event*; do
    n=$(cat "$e/device/name" 2>/dev/null)
    [[ $n == FTS3528* && $n != *UNKNOWN ]] || continue
    ( timeout "$secs" od -An -v -tu2 -w24 "/dev/input/${e##*/}" 2>/dev/null \
        | awk '$9==1 && $11==1 {hit=1; exit} END {exit !hit}' && touch "$f" ) &
    pids+=($!)
  done
  (( ${#pids[@]} )) || { log "hook no controller or touchscreen found to watch"; return 0; }
  for (( i = 0; i < secs * 4; i++ )); do [[ -e $f ]] && break; sleep 0.25; done
  kill "${pids[@]}" 2>/dev/null
  [[ -e $f ]] && { rm -f "$f"; return 0; }
  return 1
}
bootconf_get(){ holo-bootconf config --get boot-attempts 2>/dev/null || steamos-bootconf config --get boot-attempts 2>/dev/null || echo "?"; }
# Prints "A->B" and returns 0 if the next boot will use a different OS slot than this one
# (an update is staged and waiting for a restart). state key simulate_staged=1 forces it, for testing.
staged_update() {
  local cur next
  cur=$(timeout 5 steamos-bootconf this-image 2>/dev/null); next=$(timeout 5 steamos-bootconf selected-image 2>/dev/null)
  [[ $(state_get simulate_staged) == 1 ]] && { echo "${cur:-?}->simulated"; return 0; }
  [[ -n $cur && -n $next && $cur != "$next" ]] || return 1
  echo "$cur->$next"
}
initramfs_img() { ls /boot/initramfs-*.img 2>/dev/null | grep -v fallback | head -n1; }
battery_read() {
  local b; b=$(ls -d /sys/class/power_supply/BAT* 2>/dev/null | head -n1)
  [[ -n $b ]] || { echo "cap=? charge=? full=? status=?"; return; }
  printf 'cap=%s charge=%s full=%s status=%s\n' "$(cat "$b/capacity" 2>/dev/null || echo ?)" \
    "$(cat "$b/charge_now" 2>/dev/null || cat "$b/energy_now" 2>/dev/null || echo ?)" \
    "$(cat "$b/charge_full" 2>/dev/null || cat "$b/energy_full" 2>/dev/null || echo ?)" \
    "$(tr ' ' _ < "$b/status" 2>/dev/null || echo ?)"
}

# ---------------------------------------------------------------- checks
# Prints OK/WARN/FAIL lines; returns number of FAILs. Some checks need root.
check_config() {
  local fails=0 f
  ok()   { printf 'OK   %s\n' "$*"; }
  wrn()  { printf 'WARN %s\n' "$*"; }
  fail() { printf 'FAIL %s\n' "$*"; fails=$((fails+1)); }

  grep -qw disk /sys/power/state 2>/dev/null && ok "kernel supports hibernation" || fail "kernel lacks hibernation (/sys/power/state)"

  local g; g=$(swap_gib)
  if (( g >= 16 )); then ok "swapfile ${g} GiB (RAM $(mem_gib) GiB)"
  elif (( g >= 8 )); then wrn "swapfile only ${g} GiB; hibernation can fail when RAM is full"
  else fail "swapfile only ${g} GiB - too small (rerun install)"; fi
  swap_active && ok "swapfile active" || fail "swapfile not active"

  [[ -f $SLEEP_DROPIN ]] && ok "sleep drop-in present ($(sed -n 's/^HibernateDelaySec=//p' "$SLEEP_DROPIN"))" || fail "missing $SLEEP_DROPIN"
  [[ $(systemctl is-enabled "$VALVE_DISABLE_UNIT" 2>/dev/null) == masked ]] && ok "$VALVE_DISABLE_UNIT masked" || fail "$VALVE_DISABLE_UNIT not masked"
  [[ -f $VALVE_NOHIB ]] && wrn "$VALVE_NOHIB exists (overridden by ours, but should be gone)"
  for f in "$SUSPEND_DROPIN" "$HIBERNATE_DROPIN" "$HOOK_UNIT" "$GUARD_UNIT"; do [[ -f $f ]] || fail "missing $f"; done
  [[ -x $SELF_COPY ]] || fail "missing $SELF_COPY (the sleep hook) - rerun install"
  grep -q 'resume_offset=' /proc/cmdline && wrn "kernel command line has resume_offset= (from a guide); it must match $SWAPFILE or resume cold boots. Remove it from /etc/default/grub"

  local cs; cs=$(logind_can SuspendThenHibernate)
  [[ $cs == yes ]] && ok "logind CanSuspendThenHibernate=yes" || fail "logind CanSuspendThenHibernate=${cs:-?}"

  [[ -w /sys/firmware/efi/efivars ]] || findmnt -no OPTIONS /sys/firmware/efi/efivars 2>/dev/null | grep -q '^rw' \
    && ok "efivars writable (HibernateLocation)" || fail "efivars not writable - boot could not find the image"
  local st; if [[ $EUID -eq 0 ]] && st=$(staged_update); then
    wrn "SteamOS update waiting for a restart ($st): sleep will not hibernate until you restart"
  fi
  [[ -e /sys/class/rtc/rtc0/wakealarm ]] && ok "RTC wake alarm available" || fail "no RTC wakealarm"

  if [[ $EUID -eq 0 ]] && command -v lsinitcpio >/dev/null; then
    local img; img=$(initramfs_img)
    if [[ -n $img ]] && lsinitcpio "$img" 2>/dev/null | grep -q 'systemd-hibernate-resume'; then ok "initramfs has systemd-hibernate-resume ($img)"
    else fail "initramfs ${img:-?} lacks systemd-hibernate-resume - resume would cold boot"; fi
  fi
  return $fails
}

# ---------------------------------------------------------------- guard (boot)
cmd_guard() {
  mkdir -p "$RUN_DIR"
  local out rc changed=0
  out=$(check_config 2>&1); rc=$?
  printf '%s\n' "$out" > "$RUN_DIR/guard-report"
  if (( rc > 0 )); then
    if [[ ! -f $GUARD_DROPIN ]]; then
      mkdir -p "$(dirname "$GUARD_DROPIN")"
      printf '# deck-hibernate guard: checks failed -> plain suspend this boot\n[Service]\nExecStart=\nExecStart=%s suspend\n' "$SLEEP_BIN" > "$GUARD_DROPIN"
      changed=1
    fi
    echo FALLBACK > "$RUN_DIR/guard-state"
    log "guard FALLBACK-to-suspend: $(grep '^FAIL' <<<"$out" | tr '\n' ';')"
  else
    [[ -f $GUARD_DROPIN ]] && { rm -f "$GUARD_DROPIN"; changed=1; }
    echo OK > "$RUN_DIR/guard-state"
    log "guard OK"
  fi
  (( changed )) && systemctl daemon-reload
  return 0
}

# ---------------------------------------------------------------- sleep hook
bt_fix() {
  command -v bluetoothctl >/dev/null || return 0
  [[ $(cat "$RUN_DIR/bt-was-on" 2>/dev/null) == 1 ]] || return 0
  sleep 2
  timeout 5 bluetoothctl show 2>/dev/null | grep -q 'Powered: yes' && return 0
  log "hook bluetooth not powered after resume - repairing"
  if [[ -d /sys/bus/serial/drivers/hci_uart_qca ]]; then   # OLED
    echo serial0-0 > /sys/bus/serial/drivers/hci_uart_qca/unbind 2>/dev/null; sleep 1
    echo serial0-0 > /sys/bus/serial/drivers/hci_uart_qca/bind 2>/dev/null; sleep 2
  else                                                      # LCD: Realtek on btusb
    timeout 15 systemctl restart bluetooth.service; sleep 3
    if ! timeout 5 bluetoothctl show 2>/dev/null | grep -q 'Powered: yes'; then
      timeout 10 modprobe -r btusb 2>/dev/null; sleep 1; timeout 10 modprobe btusb; sleep 3; timeout 15 systemctl restart bluetooth.service; sleep 2
    fi
  fi
  timeout 5 bluetoothctl power on >/dev/null 2>&1
  timeout 5 bluetoothctl show 2>/dev/null | grep -q 'Powered: yes' && log "hook bluetooth repaired" || log "hook bluetooth STILL DOWN"
}

# LCD speaker amps (2x Cirrus CS35L41 on SPI) lose power in hibernation, but the driver resumes
# them as if they were still in their own low-power state: "Wake failed, re-enter hibernate: -42",
# then every playback fails and WirePlumber turns the speaker card off (auto_null). Rebinding the
# driver re-probes them and reloads their firmware; the card comes back as a new device.
# Only on Jupiter (the only model tested). state key amp_fix=0 turns it off.
amp_fix() {
  [[ $(cat /sys/class/dmi/id/board_name 2>/dev/null) == Jupiter && $(state_get amp_fix) != 0 ]] || return 0
  local drv=/sys/bus/spi/drivers/cs35l41 devs d u
  devs=$(ls "$drv" 2>/dev/null | grep '^spi-'); [[ -n $devs ]] || return 0
  for d in $devs; do echo "$d" > "$drv/unbind" 2>/dev/null; done
  sleep 1
  for d in $devs; do echo "$d" > "$drv/bind" 2>/dev/null; done
  log "hook speaker amps rebound ($(for d in $devs; do printf '%s=%s ' "$d" "$(cat /sys/bus/spi/devices/$d/power/runtime_status 2>/dev/null)"; done))"
  # The rebind removes and re-adds the sound card; WirePlumber picks up the new card by itself and
  # moves running streams onto it. Don't restart WirePlumber unless the speaker sink doesn't come
  # back: a restart kills running game streams (Octopath Traveler stayed silent until restarted).
  local name i ok
  for u in $(loginctl list-users --no-legend 2>/dev/null | awk '{print $1}'); do
    name=$(id -nu "$u" 2>/dev/null) || continue; ok=0
    for i in $(seq 1 10); do
      timeout 3 runuser -u "$name" -- env XDG_RUNTIME_DIR="/run/user/$u" pactl list short sinks 2>/dev/null \
        | grep -q 'acp5x.*Speaker' && { ok=1; break; }
      sleep 0.5
    done
    (( ok )) && continue
    timeout 10 runuser -u "$name" -- env XDG_RUNTIME_DIR="/run/user/$u" systemctl --user restart wireplumber 2>/dev/null
    log "hook speaker sink missing for $name after rebind - restarted WirePlumber"
  done
}

# Wi-Fi driver to unload across sleep. LCD: Realtek rtw88 (breaks after hibernation).
# OLED: Valve already handles ath11k via /home/deck/.force-ath11k-reload, so we leave it alone.
wifi_module() {
  local m; m=$(state_get wifi_module)
  [[ -n $m ]] && { [[ $m == none ]] || echo "$m"; return; }
  lsmod | awk '{print $1}' | grep -m1 -E '^rtw88_8[0-9]{3}[a-z]*e$'   # e.g. rtw88_8822ce (not rtw88_core/pci)
}
wifi_iface() { ls /sys/class/net 2>/dev/null | grep -m1 '^wl'; }
wifi_pre() {
  local m; m=$(wifi_module); [[ -n $m ]] || return 0
  echo "$m" > "$RUN_DIR/wifi-module"
  if timeout 10 modprobe -r "$m" 2>/dev/null; then log "hook wifi unloaded $m"; else log "hook wifi unload $m FAILED"; fi
}
wifi_post() {
  local m i n; m=$(cat "$RUN_DIR/wifi-module" 2>/dev/null); rm -f "$RUN_DIR/wifi-module"
  [[ -n $m ]] || return 0
  for n in 1 2; do
    modprobe "$m" 2>/dev/null
    for i in $(seq 1 20); do [[ -n $(wifi_iface) ]] && break; sleep 0.5; done
    if [[ -n $(wifi_iface) ]] && ! journalctl -k --since "-15s" -o cat 2>/dev/null | grep -q 'mac power on failed'; then
      log "hook wifi reloaded $m iface=$(wifi_iface) try=$n"; return 0
    fi
    log "hook wifi reload $m try=$n failed - retrying"; modprobe -r "$m" 2>/dev/null; sleep 2
  done
  modprobe "$m" 2>/dev/null; log "hook wifi STILL DOWN after reload of $m"
}

# Effective HibernateDelaySec in whole seconds (0 if unknown). Read before TEST_DROPIN is removed.
hibernate_delay_secs() {
  local v us; v=$(systemd-analyze cat-config systemd/sleep.conf 2>/dev/null | sed -n 's/^HibernateDelaySec=//p' | tail -n1)
  [[ -n $v ]] || { echo 0; return; }
  us=$(systemd-analyze timespan "$v" 2>/dev/null | sed -n 's/.*s: *\([0-9]\+\)$/\1/p' | head -n1)
  [[ $us =~ ^[0-9]+$ ]] && echo $(( us / 1000000 )) || echo 0
}

reset_boot_counter() {
  local before after
  before=$(bootconf_get)
  holo-bootconf config --set boot-attempts 0 >/dev/null 2>&1 || steamos-bootconf config --set boot-attempts 0 >/dev/null 2>&1
  after=$(bootconf_get)
  log "hook boot-attempts before=$before after=$after"
}

# True if the sleep starting now is a hibernation (queued by post, `test hibernate`, or the Desktop
# Mode menu) rather than a suspend. Its job is already queued while sleep.target runs the hook.
hibernate_job() { timeout 5 systemctl list-jobs --no-legend 2>/dev/null | grep -qE 'systemd-(hibernate|hybrid-sleep)\.service'; }
# Cancel a hibernation or re-sleep that post queued but that hasn't run yet (the Deck went to sleep again
# first, e.g. Steam's idle timer): it would otherwise fire right after the next wake.
cancel_queued() { systemctl stop --no-block 'deck-hibernate-retry-*' 'deck-hibernate-resleep-*' >/dev/null 2>&1; }
# Queue `systemctl $3` after $2 s, outside the sleep transaction that is still finishing: it waits
# until this hook's post has ended (or been killed), so slow Wi-Fi/Bluetooth repairs can't drop it.
queue_sleep() { # $1 name, $2 delay s, $3 verb
  systemd-run --quiet --collect --no-block --unit="deck-hibernate-$1-$(date +%s)" /bin/bash -c \
    "sleep $2; for i in \$(seq 1 150); do [[ \$(systemctl show -p ActiveState --value deck-hibernate-sleephook.service) == deactivating ]] || break; sleep 1; done; exec systemctl $3 --check-inhibitors=no" >/dev/null 2>&1 \
    || log "hook could not queue $3"
}

cmd_hook() {
  mkdir -p "$RUN_DIR"
  case ${1:-} in
    pre)
      date +%s > "$RUN_DIR/pre-epoch"
      wake_snapshot > "$RUN_DIR/pre-wake-all"
      if timeout 3 bluetoothctl show 2>/dev/null | grep -q 'Powered: yes'; then echo 1; else echo 0; fi > "$RUN_DIR/bt-was-on"
      log "pre epoch=$(date +%s) $(battery_read) guard=$(cat "$RUN_DIR/guard-state" 2>/dev/null || echo ?)"
      # v2.6: systemd's own timer is never used. On AC it re-suspends at every timer wake instead of
      # hibernating (and wakes the Deck every HibernateDelaySec all night, each wake audible through
      # the speakers); unplugging doesn't wake a sleeping Deck; and its wake can come 1 s early and be
      # taken for a person. Instead: no systemd timer, one RTC alarm of our own, and post hibernates
      # when it fires, plugged in or not. Staged update: no alarm, plain sleep.
      # systemd-sleep reads sleep.conf after this hook, so the drop-in applies to the sleep starting now.
      local st why= d hib=0 deny=
      d=$(hibernate_delay_secs)   # before NOTIMER_DROPIN exists
      rm -f "$RUN_DIR/alarm"
      if hibernate_job; then hib=1; else cancel_queued; fi
      # An alarm wake queued a hibernate but something else (Steam re-suspends ~1 s after a wake it
      # didn't see a person cause) got its suspend in first, and cancel_queued just dropped ours. Wake
      # again soon and retry, rather than after a full delay. Up to 5 times, then back to normal.
      local due=0 due_at=0; read -r due due_at < "$RUN_DIR/hib-due" 2>/dev/null; rm -f "$RUN_DIR/hib-due"
      [[ $due =~ ^[0-9]+$ && $due_at =~ ^[0-9]+$ ]] && (( $(date +%s) - due_at < 120 )) || due=0
      if (( ! hib && due > 0 && due <= 5 && d > 0 )); then d=30; echo "$due" > "$RUN_DIR/hib-pending"; fi
      st=$(staged_update) && why="update staged ($st)"
      # A hibernation started some other way (Desktop Mode menu, systemctl hibernate) gets the same
      # safety checks as ours: refuse it, and the Deck stays awake.
      if (( hib )); then
        if [[ -n $why ]]; then deny=$why; elif [[ -f $GUARD_DROPIN ]]; then deny="guard fell back to plain suspend"; fi
      fi
      mkdir -p "$(dirname "$NOTIMER_DROPIN")"
      { printf '# deck-hibernate: no systemd timer this sleep (%s)\n[Sleep]\nHibernateDelaySec=30d\nSuspendEstimationSec=30d\n' "${why:-own alarm}"
        [[ -n $deny ]] && printf 'AllowHibernation=no\n'; } > "$NOTIMER_DROPIN"
      if (( hib )); then
        [[ -n $deny ]] && log "hook refusing hibernation ($deny) - staying awake"
      elif [[ -n $why ]]; then log "hook $why - plain sleep, no hibernation alarm"
      elif [[ -f $PAUSE_DROPIN || -f $GUARD_DROPIN ]]; then :   # plain suspend by design
      elif (( d <= 0 )); then log "hook could not read the hibernate delay - no alarm, this sleep won't hibernate"
      elif echo 0 > /sys/class/rtc/rtc0/wakealarm 2>/dev/null && echo "+$d" > /sys/class/rtc/rtc0/wakealarm 2>/dev/null; then
        echo $(( $(date +%s) + d )) > "$RUN_DIR/alarm"   # absolute: pre's own run time doesn't count
        if [[ -f $RUN_DIR/hib-pending ]]; then log "hook hibernation was pre-empted by another sleep (try $(cat "$RUN_DIR/hib-pending")) - wake alarm in ${d}s to retry"
        else log "hook wake alarm in ${d}s ($(on_ac && echo charger || echo battery)), hibernating then"; fi
      else log "hook could not set the RTC wake alarm - this sleep won't hibernate"; fi
      wifi_pre
      ;;
    post)
      # Order matters: boot counter first (cheap, critical), then queue any re-sleep, then repairs.
      local pre mode j now
      pre=$(cat "$RUN_DIR/pre-epoch" 2>/dev/null || date +%s)
      j=$(journalctl --since "@$pre" -o cat 2>/dev/null)
      # "hibernation exit" is logged after a failed hibernation too, so it doesn't count as success.
      if grep -qE "Image restored successfully|returned from sleep operation 'hibernate'" <<<"$j"; then mode=hibernate
      elif grep -qE "hibernation entry|Performing sleep operation 'hibernate'" <<<"$j"; then mode=hibernate-failed
      elif grep -qE 'PM: suspend exit' <<<"$j"; then mode=suspend
      else mode=unknown; fi
      now=$(date +%s)
      log "post epoch=$now $(battery_read) mode=$mode slept=$(( now - pre ))s"
      [[ $mode == suspend ]] || reset_boot_counter
      # Our own alarm (see pre) fired: hibernate, plugged in or not. systemd took the wake for a
      # person and returned. A wake before the alarm is a person; leave it awake.
      local slept retry=0 at tries
      tries=$(cat "$RUN_DIR/hib-pending" 2>/dev/null); rm -f "$RUN_DIR/hib-pending"
      slept=$(( now - pre ))
      at=$(cat "$RUN_DIR/alarm" 2>/dev/null); rm -f "$RUN_DIR/alarm"
      if [[ $at =~ ^[0-9]+$ ]]; then
        echo 0 > /sys/class/rtc/rtc0/wakealarm 2>/dev/null
        # The RTC rounds down, so the alarm can fire up to 1 s early; resume and this hook take a
        # few seconds after it.
        local win=0; (( now >= at - 3 && now <= at + 60 )) && win=1
        [[ $(state_get simulate_alarm_wake) == 1 ]] && win=1   # testing: treat any wake as the alarm
        if [[ $mode == suspend ]] && (( win )) && [[ ! -f $PAUSE_DROPIN && ! -f $GUARD_DROPIN ]]; then
          retry=1; log "hook wake alarm (slept ${slept}s, $(on_ac && echo charger || echo battery)) - hibernating now"
        fi
      fi
      # Plugging the charger in can also wake it, and the wake counters can't tell that from a power
      # press (see wake_snapshot). So after a wake where the charger was plugged in, watch for a button
      # press or touch for RESLEEP_WATCH seconds; with none, sleep again (fresh alarm). Never twice in
      # a row: the wake after such a re-sleep always stays.
      local snap acb aca resleep=0 again=0
      snap=$(wake_snapshot)
      [[ $mode == suspend ]] && log "hook wake sources moved: $(grep -vxFf "$RUN_DIR/pre-wake-all" <<<"$snap" 2>/dev/null | tr '\n' ' ')"
      acb=$(ac_count < "$RUN_DIR/pre-wake-all" 2>/dev/null); aca=$(ac_count <<<"$snap")
      [[ -f $RUN_DIR/resleep-last ]] && { again=1; rm -f "$RUN_DIR/resleep-last"; }
      if [[ $mode == suspend && $retry == 0 && $at =~ ^[0-9]+$ ]] && (( ${aca:-0} > ${acb:-0} )) && (( ! again )) \
         && on_ac && [[ ! -f $PAUSE_DROPIN && ! -f $GUARD_DROPIN && $(state_get resleep) != 0 ]]; then
        resleep=1; log "hook charger plugged in during sleep - sleeping again unless a button or the screen is touched within ${RESLEEP_WATCH}s"
      fi
      [[ $mode == hibernate-failed ]] && log "hook hibernation FAILED (journalctl -b | grep -i hibernat)"
      [[ -f $TEST_DROPIN ]] && { rm -f "$TEST_DROPIN"; log "hook removed test delay drop-in"; }
      rm -f "$NOTIMER_DROPIN"
      (( retry )) && { echo "$(( ${tries:-0} + 1 )) $(date +%s)" > "$RUN_DIR/hib-due"; queue_sleep retry 3 hibernate; }
      (( resleep )) && { systemd-run --quiet --collect --no-block --unit="deck-hibernate-resleep-$(date +%s)" "$SELF_COPY" _resleep >/dev/null 2>&1 \
                         || log "hook could not start the re-sleep watch"; }
      wifi_post
      [[ $mode == hibernate ]] && amp_fix
      bt_fix
      ;;
    *) die "usage: _hook pre|post" ;;
  esac
  return 0   # never fail: a failed pre would make systemd skip post (Wi-Fi left unloaded)
}

# Started by post after a wake with the charger plugged in (see there).
cmd_resleep() {
  if input_seen "$RESLEEP_WATCH"; then log "resleep: button or touch seen - staying awake"; return 0; fi
  [[ -f $PAUSE_DROPIN || -f $GUARD_DROPIN ]] && return 0
  touch "$RUN_DIR/resleep-last"
  log "resleep: no button or touch in ${RESLEEP_WATCH}s - sleeping again"
  systemctl suspend --check-inhibitors=no
}

# ---------------------------------------------------------------- install
preflight() {
  local t
  grep -qi steamos /etc/os-release 2>/dev/null || warn "not SteamOS - continuing anyway"
  [[ -f $VALVE_STH_CONF ]] || die "$VALVE_STH_CONF missing: this version needs SteamOS 3.9+ (native hibernation stack)"
  for t in mkswap swapon swapoff dd systemctl journalctl busctl; do command -v "$t" >/dev/null || die "missing tool $t"; done
  [[ -x $SLEEP_BIN ]] || die "$SLEEP_BIN not found"
  [[ $(findmnt -no FSTYPE -T /home) == ext4 ]] || die "/home is not ext4"
  [[ -f $(readlink -f "$0") ]] || die "run the downloaded file, not a pipe:  sudo bash deck-hibernate.sh install"
}

make_swap() { # $1 GiB
  local gib=$1 cur avail; cur=$(swap_gib); avail=$(df --output=avail -B1G /home | tail -n1 | tr -d ' ')
  (( avail + cur >= gib + 5 )) || die "not enough space on /home for ${gib} GiB swap (+5 spare). Try --swap-gib 16."
  if swap_active; then
    local used_kb avail_kb
    used_kb=$(awk -v f="$SWAPFILE" '$1==f {print $4}' /proc/swaps)
    avail_kb=$(awk '/^MemAvailable/ {print $2}' /proc/meminfo)
    (( ${used_kb:-0} + 1048576 < ${avail_kb:-0} )) || die "too much memory in use to resize swap safely. Close any running game, then try again."
    swapoff "$SWAPFILE" || die "could not turn off the old swapfile. Close any running game (or reboot), then try again."
  fi
  # A resume_offset= from a guide points at the old file's blocks; a new file would make resume cold boot.
  grep -q 'resume_offset=' /proc/cmdline && die "the kernel command line has resume_offset= (from a hibernation guide). Remove resume= and resume_offset= from /etc/default/grub, run sudo update-grub, reboot, then try again."
  info "Recreating $SWAPFILE at ${gib} GiB (a minute or two)..."
  rm -f "$SWAPFILE"
  dd if=/dev/zero of="$SWAPFILE" bs=1M count=$((gib * 1024)) status=progress conv=fsync || die "dd failed"
  chmod 600 "$SWAPFILE"
  mkswap "$SWAPFILE" >/dev/null || die "mkswap failed"
  swapon "$SWAPFILE" || die "swapon failed"
}

write_units() { # $1 delay
  mkdir -p "$CONF_DIR" "$(dirname "$SLEEP_DROPIN")" "$(dirname "$SUSPEND_DROPIN")" "$(dirname "$HIBERNATE_DROPIN")" "$(dirname "$LOGIND_DROPIN")"
  local src; src=$(readlink -f "$0")
  [[ $src == "$SELF_COPY" ]] || install -m 755 "$src" "$SELF_COPY" || die "could not copy the script to $SELF_COPY"
  cat > "$SLEEP_DROPIN" <<EOF
# deck-hibernate: re-enable SteamOS's own suspend-then-hibernate on Steam Deck
[Sleep]
AllowSuspend=yes
AllowHibernation=yes
AllowSuspendThenHibernate=yes
AllowHybridSleep=no
# Read by the sleep hook, which arms its own wake alarm; systemd's timer is turned off every sleep.
HibernateDelaySec=$1
EOF
  cat > "$SUSPEND_DROPIN" <<EOF
# deck-hibernate: every normal suspend (Steam menu, power button, lid) becomes suspend-then-hibernate
[Service]
Environment=SYSTEMD_BYPASS_HIBERNATION_MEMORY_CHECK=1
ExecStart=
ExecStart=$SLEEP_BIN suspend-then-hibernate
EOF
  # Every real hibernation (the hook's, after its alarm) goes through logind and systemd-hibernate,
  # which both refuse when free swap < memory in use. The kernel compresses the image, so it fits.
  # logind picks this up at its next restart (next boot).
  cat > "$HIBERNATE_DROPIN" <<EOF
[Service]
Environment=SYSTEMD_BYPASS_HIBERNATION_MEMORY_CHECK=1
EOF
  cp "$HIBERNATE_DROPIN" "$LOGIND_DROPIN"
  cat > "$HOOK_UNIT" <<EOF
[Unit]
Description=deck-hibernate sleep/resume hook (wake alarm, boot counter, Wi-Fi, speakers, Bluetooth)
Before=sleep.target
StopWhenUnneeded=yes

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=-$SELF_COPY _hook pre
ExecStop=-$SELF_COPY _hook post
TimeoutStartSec=30
TimeoutStopSec=120

[Install]
WantedBy=sleep.target
EOF
  cat > "$GUARD_UNIT" <<EOF
[Unit]
Description=deck-hibernate boot guard (falls back to plain suspend if hibernation is not safe)
After=local-fs.target swap.target systemd-logind.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$SELF_COPY _guard

[Install]
WantedBy=multi-user.target
EOF
}

cmd_install() {
  need_root install
  # Re-running the installer (update, or after the guard fell back) keeps earlier choices.
  local gib delay
  gib=$(state_get swap_gib)
  [[ -z $gib && -n $(state_get installed_version) ]] && swap_active && gib=$(swap_gib)   # installed before 2.4.1
  [[ $gib =~ ^[0-9]+$ ]] || gib=$DEFAULT_SWAP_GIB
  delay=$(state_get delay); [[ -n $delay ]] || delay=$DEFAULT_DELAY
  while [[ $# -gt 0 ]]; do
    case $1 in --swap-gib) gib=${2:-}; shift 2;; --delay) delay=${2:-}; shift 2;; -y|--yes) ASSUME_YES=1; shift;; *) die "unknown option $1";; esac
  done
  [[ $gib =~ ^[0-9]+$ ]] || die "--swap-gib must be a number"
  local us; us=$(systemd-analyze timespan "$delay" 2>/dev/null | sed -n 's/.*s: *\([0-9]\+\)$/\1/p' | head -n1)
  [[ $us =~ ^[0-9]+$ ]] && (( us >= 60000000 )) || die "--delay must be a time of at least 1 minute, e.g. 10min or 1h (got '$delay')"
  preflight
  local cur; cur=$(swap_gib)
  say "${c_bld}deck-hibernate $VERSION install${c_off}"
  say "  Device: $(deck_model), RAM $(mem_gib) GiB, SteamOS $(. /etc/os-release; echo "$VERSION_ID")"
  say "  Swapfile $SWAPFILE: ${cur} GiB -> $(( cur >= gib ? cur : gib )) GiB"
  say "  Hibernate after $delay of sleep (on the charger too)"
  say "  Masks $VALVE_DISABLE_UNIT, adds sleep drop-ins + 2 services. No GRUB/bootloader changes."
  confirm "Proceed?" || die "aborted"

  mkdir -p "$CONF_DIR"; touch "$LOG"
  [[ -n $(state_get orig_swap_gib) ]] || state_set orig_swap_gib "$cur"
  state_set delay "$delay"; state_set swap_gib "$gib"

  [[ -L $GUIDE_SYMLINK ]] && { info "Removing guide's symlink $GUIDE_SYMLINK"; rm -f "$GUIDE_SYMLINK"; }
  grep -q 'resume_offset=' /etc/default/grub 2>/dev/null && warn "/etc/default/grub has resume params from the guide; not needed anymore (harmless if they match)"

  if (( cur < gib )) || ! swap_active; then make_swap "$gib"; else info "Swapfile already ${cur} GiB"; fi

  systemctl mask "$VALVE_DISABLE_UNIT" >/dev/null 2>&1 || die "could not mask $VALVE_DISABLE_UNIT"
  rm -f "$VALVE_NOHIB"
  write_units "$delay"
  systemctl daemon-reload
  systemctl enable deck-hibernate-sleephook.service deck-hibernate-guard.service >/dev/null 2>&1 || die "enable failed"
  state_set installed_version "$VERSION"
  systemctl restart deck-hibernate-guard.service   # re-run checks now (start is a no-op if already ran this boot)
  log "install v$VERSION swap=$(swap_gib)G delay=$delay model=$(deck_model)"

  say ""
  cmd_status || true
  say ""
  info "${c_grn}Installed.${c_off} Active now (reboot optional). Try:  sudo $SELF_COPY test sth 60"
}

# ---------------------------------------------------------------- uninstall
cmd_uninstall() {
  need_root uninstall
  local keep_swap=0
  while [[ $# -gt 0 ]]; do case $1 in --keep-swap) keep_swap=1; shift;; -y|--yes) ASSUME_YES=1; shift;; *) die "unknown option $1";; esac; done
  local orig; orig=$(state_get orig_swap_gib); orig=${orig:-0}
  (( orig < 1 )) && keep_swap=1   # no usable original size recorded: leave the swapfile alone
  say "Removes deck-hibernate and restores Valve's default (hibernation disabled on Deck)."
  (( keep_swap )) || say "Swapfile shrinks back to ${orig} GiB (--keep-swap to keep it)."
  confirm "Proceed?" || die "aborted"
  systemctl disable deck-hibernate-sleephook.service deck-hibernate-guard.service >/dev/null 2>&1
  systemctl stop --no-block 'deck-hibernate-retry-*' >/dev/null 2>&1
  rm -f "$HOOK_UNIT" "$GUARD_UNIT" "$SLEEP_DROPIN" "$SUSPEND_DROPIN" "$HIBERNATE_DROPIN" "$LOGIND_DROPIN" "$PAUSE_DROPIN" "$GUARD_DROPIN" "$TEST_DROPIN" "$NOTIMER_DROPIN"
  rmdir --ignore-fail-on-non-empty "$(dirname "$SUSPEND_DROPIN")" "$(dirname "$HIBERNATE_DROPIN")" "$(dirname "$LOGIND_DROPIN")" 2>/dev/null
  systemctl unmask "$VALVE_DISABLE_UNIT" >/dev/null 2>&1
  systemctl daemon-reload
  systemctl start "$VALVE_DISABLE_UNIT" 2>/dev/null   # recreates Valve's nohibernate drop-in
  log "uninstall"
  if (( ! keep_swap )) && (( $(swap_gib) > orig )); then
    if ! ( make_swap "$orig" ); then
      # Keep the script and the recorded size so the shrink can be retried.
      rm -rf "$RUN_DIR"
      warn "swapfile left at $(swap_gib) GiB. Close running games, then: sudo $SELF_COPY uninstall"; return 1
    fi
  fi
  rm -rf "$CONF_DIR" "$RUN_DIR"
  info "${c_grn}Uninstalled.${c_off} Log kept at $LOG."
}

# ---------------------------------------------------------------- pause
cmd_pause() {
  need_root pause
  mkdir -p "$(dirname "$PAUSE_DROPIN")"
  printf '# deck-hibernate PAUSED: plain suspend (no hibernation) until: deck-hibernate.sh unpause
[Service]
ExecStart=
ExecStart=%s suspend
' "$SLEEP_BIN" > "$PAUSE_DROPIN"
  systemctl daemon-reload; log "pause"
  info "Paused: sleep is plain suspend (survives reboots). Undo: sudo $SELF_COPY unpause"
}
cmd_unpause() {
  need_root unpause
  rm -f "$PAUSE_DROPIN"; systemctl daemon-reload; log "unpause"
  info "Unpaused: sleep hibernates after $(sed -n 's/^HibernateDelaySec=//p' "$SLEEP_DROPIN" 2>/dev/null)."
}

# ---------------------------------------------------------------- status
sleep_history() {
  [[ -r $LOG ]] || { say "  (no log yet)"; return; }
  awk -v n="${1:-10}" '
    function kv(k,  i,a){ for(i=1;i<=NF;i++){ split($i,a,"="); if(a[1]==k) return a[2] } return "" }
    $2=="pre"  { pe=kv("epoch"); pc=kv("charge"); pf=kv("full"); pcap=kv("cap"); have=1; next }
    $2=="post" && have {
      e=kv("epoch"); c=kv("charge"); cap=kv("cap"); m=kv("mode"); h=(e-pe)/3600
      d=(pf+0>0 && pc ~ /^[0-9]+$/ && c ~ /^[0-9]+$/) ? (pc-c)*100/pf : pcap-cap
      rate=(h>0.02) ? sprintf("%.2f%%/h", d/h) : "-"
      line[++cnt]=sprintf("  %s %6.2fh  %3s%%->%3s%%  drop %5.2f%%  %9s  %s", substr($1,1,16), h, pcap, cap, d, rate, m); have=0 }
    END { if(!cnt){print "  (no complete sleep sessions yet)"; exit}
          s=cnt-n+1; if(s<1)s=1; for(i=s;i<=cnt;i++) print line[i] }' "$LOG"
}

cmd_status() {
  say "${c_bld}deck-hibernate status${c_off} (script v$VERSION, installed v$(state_get installed_version))"
  say "Device: $(deck_model)  SteamOS $(. /etc/os-release; echo "$VERSION_ID $BUILD_ID")  kernel $(uname -r)"
  [[ $EUID -eq 0 ]] || say "(run with sudo for the initramfs check)"
  local out rc; out=$(check_config); rc=$?
  sed -e "s/^OK  /${c_grn}OK${c_off}  /" -e "s/^WARN/${c_yel}WARN${c_off}/" -e "s/^FAIL/${c_red}FAIL${c_off}/" <<<"$out"
  if [[ -f $GUARD_DROPIN ]]; then say "Guard: ${c_red}FALLBACK${c_off} - plain suspend this boot (no hibernation). Fix FAILs, rerun install."
  else say "Guard: $(cat "$RUN_DIR/guard-state" 2>/dev/null || echo 'not run this boot')"; fi
  [[ -f $PAUSE_DROPIN ]] && say "${c_yel}PAUSED${c_off} - plain suspend until: sudo $SELF_COPY unpause"
  say "Wi-Fi driver reloaded across sleep: $(wifi_module || true)$( [[ -z $(wifi_module) ]] && echo none)"
  say "Sleep runs: $(systemctl show -p ExecStart --value systemd-suspend.service 2>/dev/null | sed -n 's/.*argv\[\]=\([^;]*\).*/\1/p' | head -n1)"
  say "Boot attempts counter: $(bootconf_get 2>/dev/null)"
  say "Recent sleeps (start, length, battery, drop, rate, mode):"
  sleep_history 10
  (( rc == 0 ))
}

# ---------------------------------------------------------------- diagnose
cmd_diagnose() {
  need_root diagnose
  local home_dir=/home/${SUDO_USER:-deck}; [[ -d $home_dir ]] || home_dir=/root
  local out="$home_dir/deck-hibernate-report-$(date +%Y%m%d-%H%M%S).txt"
  sec() { printf '\n===== %s =====\n' "$*"; }
  run() { printf '$ %s\n' "$*"; timeout 30 bash -c "$*" 2>&1; }
  {
    say "deck-hibernate diagnostic report v$VERSION $(date -Is)"
    sec device;   say "model: $(deck_model)"; run "cat /sys/class/dmi/id/bios_version"
    sec os;       run "grep -E 'VERSION_ID|BUILD_ID' /etc/os-release"; run "uname -r"; run "systemctl --version | head -n1"
    sec checks;   check_config
    sec guard;    run "cat $RUN_DIR/guard-state $RUN_DIR/guard-report"; run "ls -l $GUARD_DROPIN"
    sec state;    run "cat $STATE_FILE"
    sec swap;     run "cat /proc/swaps"; run "ls -l $SWAPFILE /home/hibernation.swapfile /home/.hibernation.metadata"; run "df -h /home"; run "free -h"
    sec power;    run "for f in state disk mem_sleep resume resume_offset image_size; do printf '%s: ' \$f; cat /sys/power/\$f; done"
                  run "ls /sys/firmware/efi/efivars | grep -i hibern"
    sec sleepconf; run "systemd-analyze cat-config systemd/sleep.conf | grep -E '^# /|^[A-Z]'"
    sec units;    run "systemctl cat systemd-suspend.service | grep -E '^# /|ExecStart|Environment'"
                  run "systemctl is-enabled $VALVE_DISABLE_UNIT deck-hibernate-guard.service deck-hibernate-sleephook.service"
                  run "systemctl status --no-pager deck-hibernate-guard.service deck-hibernate-sleephook.service"
    sec logind;   for x in Suspend Hibernate SuspendThenHibernate; do say "Can$x: $(logind_can $x)"; done
    sec initramfs; run "lsinitcpio $(initramfs_img) | grep -E 'hibernate-resume|hooks/resume'"; run "cat /etc/mkinitcpio.conf.d/*.conf"
    sec bootcounter; run "holo-bootconf config --get boot-attempts"; run "steamos-bootconf this-image"; run "steamos-bootconf dump-config"
    sec battery;  battery_read
    sec wifi;     run "lsmod | grep -E '^rtw88|^ath11k'"; run "nmcli -t -f DEVICE,STATE dev"; run "journalctl -k -b --no-pager | grep -E 'rtw88|ath11k' | tail -n 20"
    sec bluetooth; run "lsmod | grep -E '^bt|hci_uart'"; run "timeout 5 bluetoothctl show | grep -E 'Controller|Powered'"
    sec log;      run "tail -n 100 $LOG"
    sec history;  sleep_history 30
    sec "journal this boot (sleep)"; run "journalctl -b -o short-iso --no-pager | grep -iE 'PM: |hibernat|systemd-sleep|deck-hibernate|system-sleep|resume' | tail -n 200"
    sec "previous boot tail"; run "journalctl -b -1 -o short-iso --no-pager | tail -n 60"
    sec boots;    run "journalctl --list-boots --no-pager | tail -n 10"
    sec "kernel errors"; run "journalctl -k -b -p err --no-pager | tail -n 60"
  } > "$out" 2>&1
  chown "${SUDO_USER:-deck}:" "$out" 2>/dev/null
  info "Report written to $out"
}

# ---------------------------------------------------------------- test
cmd_test() {
  need_root test
  [[ -f $GUARD_DROPIN ]] && die "guard fell back to plain suspend this boot - run status"
  [[ -f $PAUSE_DROPIN ]] && die "paused - run: sudo $0 unpause"
  check_config >/dev/null || die "checks failing - run: sudo $0 status"
  local st; st=$(staged_update) && die "a SteamOS update is waiting ($st) - restart the Deck first, then test"
  case ${1:-} in
    hibernate)
      say "Hibernating NOW. Press POWER to resume."; confirm "Hibernate now?" || exit 0
      log "test hibernate"; sync; systemctl hibernate ;;
    sth)
      local s=${2:-60}
      [[ $s =~ ^[0-9]+$ ]] && (( s >= 30 )) || die "seconds must be a number, at least 30"
      mkdir -p "$(dirname "$TEST_DROPIN")"; printf '[Sleep]\nHibernateDelaySec=%ss\n' "$s" > "$TEST_DROPIN"
      say "Sleeping; hibernates after ${s}s. Wait ~$((s+40))s after screen off, then press POWER."
      confirm "Sleep now?" || { rm -f "$TEST_DROPIN"; exit 0; }
      log "test sth delay=${s}s"; sync
      systemctl suspend || { rm -f "$TEST_DROPIN"; die "suspend refused"; } ;;
    *) die "usage: $0 test hibernate | test sth [seconds]" ;;
  esac
}

usage() {
  cat <<EOF
deck-hibernate $VERSION - suspend-then-hibernate for Steam Deck (SteamOS 3.9+)
  sudo $0 install [--swap-gib 20] [--delay 10min] [-y]   install / reinstall (idempotent)
  sudo $0 uninstall [--keep-swap] [-y]                    remove, restore Valve defaults
  sudo $0 pause | unpause                                 plain suspend for now / hibernate again
  sudo $0 status                                          checks + battery drain per sleep
  sudo $0 diagnose                                        write report file for debugging
  sudo $0 test hibernate | test sth [seconds]             manual tests
EOF
}

case ${1:-help} in
  install|reinstall) shift; cmd_install "$@" ;;
  uninstall) shift; cmd_uninstall "$@" ;;
  pause)     cmd_pause ;;
  unpause)   cmd_unpause ;;
  status)    cmd_status ;;
  diagnose)  cmd_diagnose ;;
  test)      shift; cmd_test "$@" ;;
  _hook)     shift; cmd_hook "$@" ;;
  _guard)    cmd_guard ;;
  _resleep)  cmd_resleep ;;
  help|-h|--help) usage ;;
  *) usage; exit 1 ;;
esac
