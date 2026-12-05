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
  - repairs Bluetooth (rebinds `hci_uart_qca` on OLED, restarts `btusb` and bluetoothd on LCD) if it was on before sleep and is off after.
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
  - 1 cycle came back from the suspend phase without hibernating, so the Deck stayed awake. The rerun with debug logging hibernated normally. The most likely cause is an early wake from something other than the timer, shortly after unplugging; systemd treats that as the user waking the Deck. SteamOS's own inactivity timer then puts the Deck back to sleep, which is why the README recommends a short timer.
  - Steam crashed once (`steamclient.so` segfault) at resume while Wi-Fi was reloading, and restarted itself.

### v2.2 (code review fixes, not yet run on a device)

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

- **Pending A/B update:** if an update is staged and the Deck hibernates before rebooting, resume may boot the other slot, which has a different kernel. The likely outcome is a cold boot. The README tells users to restart first. A guard check comparing the current slot with the next one would be better.
- **OLED:** Valve's ath11k reload may be gated on plain `hibernate`, like its boot-counter reset, so OLED Wi-Fi may break after s-t-h. This is untested.
- **Wi-Fi reload happens after user space thaws,** so Steam briefly runs without Wi-Fi. This may explain the `steamclient.so` crash.
- **Testing gaps:**
  - `stress-test.sh` turns off Bluetooth USB wake, which differs from real use.
  - No test plugs or unplugs the charger during the suspend phase.
  - The longest run had no more than 5 hibernations in a row.
  - Nothing covers a full disk.

## Known issues

- **Desktop Mode:** KDE PowerDevil requests a suspend about 0.2 s after resume, so the wake press can put the Deck straight back to sleep. This did not happen in Game Mode.
- **Power button ignored while saving:** while the image is being written, about 30 s after the screen goes dark, the power button does nothing.
- **Upstream changes:** Valve may enable hibernation on Jupiter, rename files, or change the initramfs. Check `systemd-analyze cat-config systemd/sleep.conf` and `systemctl cat jupiter-hibernate-disable.service` after major updates.
