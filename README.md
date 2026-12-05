# Steam Deck hibernation

Put your Deck to sleep, and if you don't pick it back up within 10 minutes, it hibernates: it saves everything and switches itself off. A hibernated Deck uses almost no battery, so it's still charged days later. Press power and you're back in your game.

- Only on battery. On the charger it sleeps like it always has. If it went to sleep on the charger, unplugging it doesn't start the timer: wake it and put it to sleep again.
- Waking from hibernation takes about 20 seconds instead of being instant.
- Needs SteamOS 3.9 or newer and about 25 GB of free space.
- Tested on the LCD Deck. It should work on the OLED, but that hasn't been tested.
- One command removes it.

## Install

You'll type two commands in Desktop Mode. It takes about 10 minutes.

1. **Switch to Desktop Mode.** Press the STEAM button, then Power, then Switch to Desktop.

2. **Open Konsole.** Click the Deck icon in the bottom-left corner, then System, then Konsole. Press STEAM + X if you need the on-screen keyboard.

3. **Set a password,** if you've never done this before. Type `passwd`, press Enter, and type a new password twice. Nothing shows on screen while you type it; that's normal. You'll need this password in the next step.

4. **Download and install.** Type or paste these two lines, pressing Enter after each. To paste in Konsole, use Ctrl+Shift+V.

   ```
   curl -LO https://raw.githubusercontent.com/hanhee-song/steam-deck-hibernate/main/deck-hibernate.sh
   ```

   ```
   sudo bash deck-hibernate.sh install
   ```

   Enter your password, then type `y` when it asks to proceed. It takes a minute or two and ends with **Installed.**

5. **Go back to Game Mode** with the Return to Gaming Mode icon on the desktop.

That's it. Sleep the Deck the way you normally do.

## Using it

Nothing changes until the Deck has been asleep for 10 minutes on battery. After that, the next time you press power:

- Press it once and wait. The screen stays black for about 20 seconds, then your game is back.
- If you press power right after putting the Deck to sleep, it may ignore you for up to 30 seconds while it saves. Wait and press again.
- Wi-Fi takes a few seconds to reconnect.
- A paired Bluetooth controller or keyboard can wake the Deck too, so switch it off before packing the Deck in a bag.

**After a SteamOS update:** if the Deck asks to restart, restart it. Until you do, it sleeps without hibernating, because waking from hibernation into a half-installed update could lose your game.

## Settings and removal

Run these in Konsole:

| To | Run |
|---|---|
| Check that everything's working | `sudo /etc/deck-hibernate/deck-hibernate.sh status` |
| Hibernate after 30 minutes instead of 10 | `sudo /etc/deck-hibernate/deck-hibernate.sh install --delay 30min` |
| Turn hibernation off for now | `sudo /etc/deck-hibernate/deck-hibernate.sh pause` |
| Turn it back on | `sudo /etc/deck-hibernate/deck-hibernate.sh unpause` |
| Remove it completely and get the 20 GB back | `sudo /etc/deck-hibernate/deck-hibernate.sh uninstall` |

## If something goes wrong

**The download fails.** Check the Deck is online, and copy and paste the address instead of typing it.

**It says the password is wrong.** It wants the password you made with `passwd`, not your Steam password.

**Not enough space.** Uninstall a game, or install with a smaller file: `sudo bash deck-hibernate.sh install --swap-gib 16`.

**The screen stays black after pressing power.** Wait 30 seconds and press once more. If that doesn't work, hold power for 12 seconds to force it off, then turn it on again. You'll lose unsaved progress in the game you had open, but nothing else.

**Anything else.** Run `sudo /etc/deck-hibernate/deck-hibernate.sh diagnose`. It saves a report in your home folder. [Open an issue](https://github.com/hanhee-song/steam-deck-hibernate/issues) and attach it.

## Is it safe?

SteamOS already includes hibernation; Valve just leaves it switched off on the Deck. This turns it back on and fixes the problems that come up when you do. It doesn't touch the bootloader or SteamOS's system files, and it checks itself every time the Deck starts. If anything looks wrong, for example after an update, it falls back to normal sleep until you run the installer again.

You're still changing system settings, so use it at your own risk. `uninstall` puts everything back the way it was.

Technical details are in [dev/NOTES.md](dev/NOTES.md). Based on [nazar256's hibernation guide](https://github.com/nazar256/publications/blob/main/guides/steam-deck-hibernation.md).
