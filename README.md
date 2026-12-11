# Stop Steam Deck battery drain in sleep mode with hibernation

Makes the Steam Deck hibernate after it's been asleep for 10 minutes. Normal sleep drains the battery over a day or two; hibernation saves your session to storage and powers off, so the battery barely moves. When you press power it resumes where you left off, game included.

Notes:

- It hibernates on the charger too, so unplugging a sleeping Deck later doesn't leave it draining.
- Resuming from hibernation takes about 20 seconds.
- Requires SteamOS 3.9 or newer and about 25 GB free.
- I've only tested it on an LCD Deck. It should work on an OLED.
- `uninstall` removes everything except its log.

## Install

Takes about 10 minutes, in Desktop Mode.

1. Switch to Desktop Mode: STEAM button > Power > Switch to Desktop.
2. Open Konsole (app launcher in the bottom-left > System > Konsole). STEAM + X brings up the keyboard.
3. If you've never set a password on the Deck, run `passwd` and set one. The characters don't show as you type.
4. Run these two commands (Ctrl+Shift+V pastes in Konsole):

   ```
   curl -LO https://raw.githubusercontent.com/hanhee-song/steam-deck-hibernate/main/deck-hibernate.sh
   ```

   ```
   sudo bash deck-hibernate.sh install
   ```

   Enter your password and answer `y`. It should finish with `Installed.` after a minute or two.
5. Go back to Game Mode.

Use sleep the same way as before.

## What to expect

- 10 minutes after you put it to sleep, the Deck wakes itself up for a few seconds (the screen may turn on), then hibernates and powers off. This is normal. Leave it alone and it'll finish on its own.
- Plugging in the charger can wake a sleeping Deck. If you don't press a button or touch the screen within 30 seconds, it goes back to sleep. Press any button to keep it awake.
- After a hibernation, the screen stays black for about 20 seconds after you press power. Press once and wait.
- If you press power while it's still saving (right after it went to sleep), it can take up to 30 seconds to respond.
- Wi-Fi takes a few seconds to come back.
- Bluetooth controllers and keyboards can wake the Deck. Turn them off before putting the Deck in a bag.
- If a SteamOS update is waiting for a restart, the Deck won't hibernate until you restart it. Resuming into a half-applied update isn't safe.

## Commands

Run in Konsole:

| Task | Command |
|---|---|
| Check status | `sudo /etc/deck-hibernate/deck-hibernate.sh status` |
| Change the delay (e.g. 30 minutes) | `sudo /etc/deck-hibernate/deck-hibernate.sh install --delay 30min` |
| Pause | `sudo /etc/deck-hibernate/deck-hibernate.sh pause` |
| Resume | `sudo /etc/deck-hibernate/deck-hibernate.sh unpause` |
| Update to the latest version | Download it again (install step 4), then `sudo bash deck-hibernate.sh install` |
| Uninstall (frees the swap space) | `sudo /etc/deck-hibernate/deck-hibernate.sh uninstall` |

## Troubleshooting

- **Download fails:** check the Deck is online and paste the URL rather than typing it.
- **Wrong password:** sudo wants the password you set with `passwd`, not your Steam password.
- **Not enough space:** free some up, or use a smaller swap file: `sudo bash deck-hibernate.sh install --swap-gib 16`.
- **Black screen that won't wake:** wait 30 seconds and press power again. If it's still stuck, hold power for 12 seconds to force it off. You'll lose unsaved progress in whatever game was open.
- **Anything else:** run `sudo /etc/deck-hibernate/deck-hibernate.sh diagnose`, which writes a report to your home folder, and [open an issue](https://github.com/hanhee-song/steam-deck-hibernate/issues) with it attached.

## How it works

SteamOS ships with hibernation support but Valve turns it off on the Deck. This turns it back on and works around the problems that come with it (Wi-Fi and the speakers not coming back, no hibernation on the charger, and a few others). It doesn't modify the bootloader or anything under `/usr`. A check runs at every boot, and if something's off (after an update, for example) it falls back to normal sleep until you reinstall.

It changes system settings, so use at your own risk. `uninstall` reverts all of it.

Details: [dev/NOTES.md](dev/NOTES.md). Based on [nazar256's hibernation guide](https://github.com/nazar256/publications/blob/main/guides/steam-deck-hibernation.md).
