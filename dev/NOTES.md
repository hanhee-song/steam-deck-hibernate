# Technical notes

For people debugging or changing the script. The user guide is the [README](../README.md).

## Design

SteamOS 3.9 ships suspend-then-hibernate (`/usr/lib/systemd/sleep.conf.d/steamos-suspend-then-hibernate.conf`). On Steam Deck hardware, `jupiter-hibernate-disable.service` writes `/etc/systemd/sleep.conf.d/zz-holo-jupiter-nohibernate.conf` at every boot to turn it off. `deck-hibernate.sh install`:

- masks that service, deletes its file, and writes `/etc/systemd/sleep.conf.d/zzz-deck-hibernate.conf` (`HibernateDelaySec=10min`, `HibernateOnACPower=no`). `zzz-` sorts after Valve's file, so its values win.
- overrides `systemd-suspend.service` (`/etc/systemd/system/systemd-suspend.service.d/50-deck-hibernate.conf`) so every suspend runs `systemd-sleep suspend-then-hibernate`, with `SYSTEMD_BYPASS_HIBERNATION_MEMORY_CHECK=1`.
- grows `/home/swapfile` to 20 GiB.
- changes no bootloader settings. The initramfs `resume` hook runs `systemd-hibernate-resume`, which finds the image through the `HibernateLocation` EFI variable that `systemd-sleep` writes.
- installs `deck-hibernate-guard.service`. At boot it runs the checks from `status`. If any check fails, it writes `/run/systemd/system/systemd-suspend.service.d/99-deck-hibernate-guard.conf`, which makes this boot use plain suspend.
- installs `deck-hibernate-sleephook.service`, which is wanted by `sleep.target`. Its `ExecStart` runs before sleep and its `ExecStop` after resume. It:
  - logs battery state and the sleep mode to `/var/log/deck-hibernate.log`.
  - resets `boot-attempts` with `holo-bootconf` after every non-suspend resume. Each resume from S4 counts as a boot attempt (observed 0 → 1). Valve's `hibernate-post.sh` resets it only for plain `hibernate`, so with s-t-h the counter climbed until the boot-failure menu appeared.
  - unloads `rtw88_8822ce` (LCD Wi-Fi) before sleep and reloads it after, retrying once. Without this, Wi-Fi failed after S4 (`mac power on failed`) and the next deep S3 suspend hung. Override the module with `wifi_module=<name|none>` in `/etc/deck-hibernate/state`. OLED (`ath11k`) is left to Valve's own reload logic.
  - **speaker amps (v2.5, LCD only):** after a resume from hibernation, rebinds the two CS35L41 amps (`/sys/bus/spi/drivers/cs35l41`). The card comes back as a new device and WirePlumber moves running streams onto it. WirePlumber is restarted only if the speaker sink hasn't appeared after 5 s (v2.5.1): a restart kills running game streams. The amps lose power in S4, but the driver resumes them as if they were in their own low-power state: `Wake failed, re-enter hibernate: -42`, `runtime_status` = `error`, every playback open fails with `ASoC error (-22)`, and WirePlumber turns the card off, so only `auto_null` is left once Bluetooth headphones go away. Turn off with `amp_fix=0` in the state file.
  - repairs Bluetooth (rebinds `hci_uart_qca` on OLED, restarts `btusb` and bluetoothd on LCD) if it was on before sleep and is off after.
  - **staged update:** before sleep, compares `steamos-bootconf this-image` with `selected-image`. If they differ, an update is waiting for a restart, and resuming a hibernation image into the other OS slot would cold boot. It then writes `/run/systemd/sleep.conf.d/zzzzz-deck-hibernate-notimer.conf` (`HibernateDelaySec=30d`, `SuspendEstimationSec=30d`) for this one sleep. systemd-sleep reads sleep.conf after the hook runs, so it applies straight away. `post` removes it. `status` shows a WARN line while an update is staged.
  - **one alarm for every sleep (v2.6):** `pre` always writes the no-timer drop-in and arms the RTC itself (`/sys/class/rtc/rtc0/wakealarm`, `+<delay>`), plugged in or not, noting it in `/run/deck-hibernate/acalarm`. systemd's own s-t-h timer is never used: on AC it re-suspends at every timer wake, which made the wake sound every 10 minutes on the charger (v2.5), and its 1 s rounding caused the old early-wake retry. systemd-sleep treats the alarm wake as a user wake and returns; `post` sees a wake within 3 s of the alarm and queues `systemctl hibernate` after 3 s (plain hibernate doesn't check AC). v2.4 left charger sleeps timerless, and unplugging doesn't wake a sleeping Deck, so a Deck that went to sleep on the charger and was unplugged later drained for days (57% to 42% over 44 h on the test Deck).
  - **charger plugged in during sleep (v2.6):** plugging in can wake the Deck. `pre` saves the power-button and charger counts from `/sys/class/wakeup/*/event_count` (`PNP0C0C`/`LNXPWRBN`, `ACAD`); `/sys/power/pm_wakeup_irq` is empty on the LCD. If after the wake the charger count rose and the button count didn't, `post` queues `systemctl suspend` after 10 s, which arms a fresh alarm. The vpower journal line can't be used: it appears about 5 s after `post` runs.
- `pause` writes `90-deck-hibernate-pause.conf` (plain suspend), which persists until `unpause`.

## Files

| Path | Purpose |
|---|---|
| `/etc/deck-hibernate/deck-hibernate.sh` | Installed copy of the script |
| `/etc/deck-hibernate/state` | Original swap size, delay, installed version |
| `/var/log/deck-hibernate.log` | `pre`/`post` lines per sleep, guard results, hook actions |
| `/run/deck-hibernate/` | Per-boot guard state and hook scratch files |

## Reading the journal

A normal cycle looks like this:

1. `Performing sleep operation 'suspend'`
2. `returned from sleep operation 'suspend-then-hibernate'` (the timer woke it)
3. `PM: Image not found (code -16)` (harmless; logged when systemd sets the resume device)
4. `Performing sleep operation 'hibernate'`
5. `hibernation entry`

To see systemd-sleep's decisions, add `Environment=SYSTEMD_LOG_LEVEL=debug` to a runtime drop-in on `systemd-suspend.service`. The lines that matter are `Found at least one discharging battery and no online power sources` and `Attempting to hibernate`.

**Wakes right after sleeping:** read `/sys/power/pm_wakeup_irq`. On the test Deck, the culprit was IRQ 28 (PCIe PME on 00:08.1, the USB controller), triggered by a paired Bluetooth keyboard through the USB Bluetooth radio. Fix: turn the keyboard off, or write `disabled` to that radio's `/sys/bus/usb/devices/<dev>/power/wakeup`.

## Testing

Test switches in `/etc/deck-hibernate/state` (remove them afterwards):

- `simulate_staged=1` makes the staged-update check fire. `test` refuses to run while it's set, so start the sleep by hand: write a 60 s `HibernateDelaySec` to the test drop-in, then `systemctl suspend`.
- `simulate_early_wake=1` treats any suspend wake as the hibernate alarm. Press power before the alarm; the hook should hibernate a few seconds later.

**Steam's idle timer:** a test started over SSH doesn't reset Steam's inactivity timer, and that timer counts time spent asleep. If nobody has touched the Deck for longer than the battery sleep timer (5 min on the test Deck), Steam suspends again about 1 s after resume (`ComputeNextPowerState: active: 366 < 300` in Steam's logs). This doesn't happen when the owner sleeps the Deck through Steam. Touch the Deck before starting a test.

`dev/stress-test.sh N [hibernate_after_secs] [awake_secs]` runs N cycles through the real sleep path. It takes a few extra steps:

1. Copy it to the Deck.
2. Unplug the charger.
3. Run:
   ```
   sudo systemd-run --unit=deck-stress --collect /home/deck/stress-test.sh 3
   ```
4. Press power to resume each cycle. **The RTC alarm does not wake the LCD Deck from S4.**

Results go to `/var/log/deck-hibernate-stress.log`. That log records the mode, the boot counter, the Wi-Fi reload, network and Bluetooth state, spurious re-sleeps and journal errors for each cycle, plus the boot_id at start and end. An unchanged boot_id means no cold boots.

### Results (LCD, SteamOS 3.9.5, 2026-12-04)

- **v2.0, 6-cycle run:** Wi-Fi died after the first S4 and a later S3 hung, which needed a forced power-off. That led to the v2.1 Wi-Fi reload.
- **v2.1, 6 cycles in Game Mode:**
  - 5 cycles hibernated and resumed cleanly. Wi-Fi reloaded on the first try every time, Bluetooth was up, the boot counter went 1 → 0, and the boot_id never changed.
  - 1 cycle came back from the suspend phase without hibernating, so the Deck stayed awake. v2.3 found the cause: the timer woke the Deck slightly early (v2.6 no longer uses that timer; see "one alarm for every sleep" above).
  - Steam crashed once (`steamclient.so` segfault) at resume while Wi-Fi was reloading, and restarted itself.

### v2.3 (LCD, 2026-12-04)

Installed over v2.1 with `install --yes`; all checks OK.

- `test sth 60`: hibernated through systemd's own timer and resumed. Wi-Fi reloaded on the first try.
- The first `test sth 60` attempt hit the early timer wake (0.67 s early) and stayed awake. This is the cause of the "skipped hibernation" seen in the v2.1 runs. Fixed by the early-wake retry.
- `simulate_staged=1` with a 60 s delay: stayed in S3 for 137 s and the drop-in was removed after resume.
- `simulate_early_wake=1`, woken by hand at 46 s: hook logged the early wake, hibernated 6 s later, resumed cleanly.

### v2.6 (LCD, 2026-12-09)

- Found from real use: asleep on the charger, the Deck made the wake sound every 10 minutes (systemd's timer re-suspending on AC).
- `test sth 60` on battery: own alarm woke it, hibernated, resumed cleanly.
- `test sth 60`, charger plugged in right after sleep: no plug-in wake; alarm woke it at 61 s, hibernated on the charger, amps rebound on resume.
- Plugged in, then woke it with the power button: counters button 195->198, charger 16->17, so it stayed awake as it should.
- Not yet seen: a plug-in wake on its own being put back to sleep.

### v2.5.1 (LCD, 2026-12-09)

- Found from real use: after a hibernation resume, Bluetooth headphones got no game sound until the game was restarted. Reproduced with Octopath Traveler (Proton): amp rebind plus WirePlumber restart removed the game's stream entirely. Amp rebind alone moved the stream to `auto_null` and back onto the new speaker sink, then on to a new default sink.
- Hibernated with the game running, resumed, connected WF-1000XM6 headphones: the game kept its stream and played through the headphones.
- Testing pitfall: `pactl set-default-sink` writes `default.configured.audio.sink`, which pins that output, so newly connected headphones don't take over. Clear it afterwards with `pw-metadata -n default 0 default.configured.audio.sink -d`.
- The Steam idle-timer re-sleep (see Testing) hit again after this remote test: Steam asked for suspend 1 s after resume.

### v2.5 (LCD, 2026-12-07)

- Found from real use: a sleep that started on the charger (v2.4, no timer) stayed in S3 for 44 h after being unplugged. The journal shows no wake at the unplug; vpower only noticed after resume.
- Found from real use: speakers silent since the first S4 on 2026-12-04 (`Wake failed` on both amps); hidden by Bluetooth headphones until they were off. Rebinding the amps by hand plus a WirePlumber restart brought the speakers back.
- `test sth 60` on the charger: own alarm woke it at 60 s, `post` hibernated, resumed cleanly 70 s later. The amps were rebound automatically (`runtime_status` active) and the speaker sink was back.

### v2.4.1 (LCD, 2026-12-04)

- Re-running `install` keeps the earlier `--delay` and swap size (stored in the state file) instead of resetting them to 10min / 20 GiB. Checked: install with `--delay 30min`, then plain `install` kept 30min.
- Charger re-sleep now measures kernel suspend entry -> suspend exit (< 8 s) instead of entry -> hook time (< 20 s). Replayed against the two real charger wakes from the v2.3 tests: both 3 s. A power press after a timer check is now only mistaken for it inside that 8 s window.
- `/sys/power/pm_wakeup_irq` is empty on the LCD (S3 wakes go through ACPI firmware), so the wake source can't be read directly; both the early-wake retry and the charger re-sleep stay timing-based.
- One sleep on the charger with v2.4.1: plain sleep, no re-sleep, drop-in cleaned up.

### v2.4 charger tests (LCD, 2026-12-04)

- Asleep on AC with v2.3: at the 60 s timer systemd re-suspended, then the charger woke the Deck 3 s later and it stayed awake. Happened twice, also with the paired keyboard's `WakeAllowed` set to false.
- v2.4, asleep on AC the whole time: no timer, stayed asleep 124 s until power was pressed.
- v2.4, unplugged during sleep: hibernated (through the early-wake retry).
- v2.4, plugged in during sleep: re-suspended at each 60 s timer and stayed asleep until power was pressed. The battery showed `Full`, and the charger didn't wake it this time, so the 10 s re-sleep path has not run on a device yet.

### v2.2 (code review fixes)

- `make_swap` refuses to continue if `swapoff` fails or swapped-out memory would not fit in RAM. Before this, a failed `swapoff` let it delete the old swapfile while its blocks were still in use, then write 20 GiB more, which could fill `/home`.
- The sleep hook always exits 0, and the unit uses `ExecStart=-`. If `pre` failed, for example because the log couldn't be written, systemd skipped `post`, so Wi-Fi stayed unloaded.
- `post` resets the boot counter first, before the slower Wi-Fi and Bluetooth repairs, so a stop timeout can't skip it.
- `modprobe`, `systemctl restart bluetooth` and similar calls now have timeouts. The hook unit gets `TimeoutStartSec=30` and `TimeoutStopSec=120`.
- The Wi-Fi module regex no longer matches `rtw88_core`.
- Uninstall no longer creates a 1 GiB swapfile when no original size was recorded, and it still finishes if shrinking the swapfile fails.
- `test sth` warns on any battery state other than `Discharging`.
- The `status` drop calculation handles `?` values.
- `stress-test.sh`'s counter no longer fails on an empty log.

## Open risks (from review)

- **Pending A/B update:** handled in v2.3 by comparing the current and next slot before each sleep. Only tested with `simulate_staged`, not with a real staged update.
- **Alarm window:** a person pressing power within 3 s of the hibernate alarm gets hibernated instead of woken. They press power again.
- **OLED:** Valve's ath11k reload may be gated on plain `hibernate`, like its boot-counter reset, so OLED Wi-Fi may break after s-t-h. This is untested.
- **Wi-Fi reload happens after user space thaws,** so Steam briefly runs without Wi-Fi. This may explain the `steamclient.so` crash.
- **Testing gaps:**
  - `stress-test.sh` turns off Bluetooth USB wake, which differs from real use.
  - Unplugging during a charger sleep was not retested after v2.5; the alarm doesn't depend on AC, so it should behave the same.
  - The charger plug-in re-sleep (v2.6) has not fired in a test yet.
  - The longest run had no more than 5 hibernations in a row.
  - Nothing covers a full disk.

## Known issues

- **Idle timers after a remote test:** SteamOS sets KDE (Desktop Mode, `/etc/xdg/powerdevilrc`) to turn the screen off after 60 s and suspend after 300 s idle on battery; Steam (Game Mode) suspends after its own battery timer. A sleep started over SSH resets none of them, so after resume the screen goes dark or the Deck sleeps again at once. The v2.0 "Desktop Mode re-sleeps 0.2 s after wake" was this. A Desktop Mode `test sth 60` started right after touching the screen stayed awake (v2.3, and it also caught a real early timer wake).
- **Power button ignored while saving:** while the image is being written, about 30 s after the screen goes dark, the power button does nothing.
- **Upstream changes:** Valve may enable hibernation on Jupiter, rename files, or change the initramfs. Check `systemd-analyze cat-config systemd/sleep.conf` and `systemctl cat jupiter-hibernate-disable.service` after major updates.
