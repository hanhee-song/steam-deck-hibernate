# Steam Deck: sleep, then hibernate

A Steam Deck in sleep mode loses a few percent of battery every hour. Leave it in a bag for two days and it can be empty.

This script makes the Deck **sleep normally, then fully hibernate after 10 minutes**. Hibernation saves your game to storage and turns the Deck off, so it uses almost no battery. Press the power button and you are back where you left off.

- It only hibernates **on battery**. While charging, the Deck sleeps like it always has.
- It works on **SteamOS 3.9 or newer**.
- It was tested on a Steam Deck **LCD**. The OLED should work, but nobody has tested it there yet.
- One command turns it off again and puts everything back.

## What you need

- About **25 GB of free storage** on the Deck's internal drive (the saved game state goes into a 20 GB file).
- About 10 minutes.
- Optional: a USB or Bluetooth keyboard makes typing easier. The on-screen keyboard works too.

## Install

### 1. Switch to Desktop Mode

Press the **STEAM** button, choose **Power**, then **Switch to Desktop**.

### 2. Open the terminal

Click the application launcher in the bottom-left corner (like a Start menu). Go to **System** and open **Konsole**. A black window with a text prompt appears.

To bring up the on-screen keyboard at any time, press **STEAM + X**.

### 3. Set a password (skip if you already have one)

The install needs administrator access, and that needs a password. A new Deck has none.

Type this and press Enter:

```
passwd
```

Type a new password and press Enter, then type it again and press Enter. **Nothing appears on screen while you type the password.** That is normal. Remember this password.

### 4. Download and run the installer

Type (or copy and paste) these two lines, pressing Enter after each one. To paste into Konsole, use **Ctrl+Shift+V**.

```
curl -LO https://raw.githubusercontent.com/hanhee-song/steam-deck-hibernate/main/deck-hibernate.sh
```

```
sudo bash deck-hibernate.sh install
```

1. Type your password when it asks, then press Enter.
2. It shows a summary and asks `Proceed? [y/N]`. Type `y` and press Enter.
3. Wait. Creating the 20 GB file takes a minute or two and shows a progress counter.
4. You should see a list of `OK` lines and **Installed.** at the end.

If you see `FAIL` or `ERROR` instead, see [Problems](#problems).

### 5. Go back to Game Mode

Double-click **Return to Gaming Mode** on the desktop.

### 6. Recommended: shorten the automatic sleep timer

In Game Mode, open **Settings → Display** and set the automatic sleep time **on battery** to a few minutes. This covers the rare case where the Deck wakes up and doesn't go back into hibernation by itself.

That's it. Sleep the Deck the way you always do (power button, or Steam menu → Power → Sleep).

## What to expect

| What you do | What happens |
|---|---|
| Sleep the Deck, wake it within 10 minutes | Same as before: instant wake. |
| Sleep the Deck for longer than 10 minutes | It hibernates. The screen is already dark, so you won't notice anything. |
| Press power after it hibernated | The Deck takes **about 20–30 seconds** to come back, then your game is where you left it. |
| Sleep while plugged in | Normal sleep. It never hibernates while charging. |

A few things to know:

- **Press the power button once, briefly**, to wake from hibernation. If nothing happens, wait 30 seconds and press again. Right after the screen goes dark, the Deck may still be saving, and it ignores the button until it's done.
- **Use Game Mode for sleeping.** In Desktop Mode the Deck sometimes goes straight back to sleep right after you wake it. Just press power again.
- Wi-Fi reconnects a few seconds after waking.
- Very rarely, Steam restarts itself right after waking (seen once in testing). Save your game before putting the Deck away for a long time, like you would with any device.

## Check that it works

Optional. This puts the Deck to sleep and makes it hibernate after 60 seconds instead of 10 minutes.

1. **Unplug the charger.**
2. In Konsole (Desktop Mode), run:
   ```
   sudo /etc/deck-hibernate/deck-hibernate.sh test sth 60
   ```
3. Type `y`. The screen turns off.
4. Wait **2 minutes**, then press the power button once.
5. After it wakes, run:
   ```
   sudo /etc/deck-hibernate/deck-hibernate.sh status
   ```
   Under **Recent sleeps**, the last line should end with `hibernate`.

## Everyday commands

Run these in Konsole. They all start with `sudo /etc/deck-hibernate/deck-hibernate.sh`:

| Add this at the end | What it does |
|---|---|
| `status` | Shows if everything is OK, and how much battery each sleep used. |
| `pause` | Turns hibernation off (normal sleep only) until you run `unpause`. Stays off after restarts. |
| `unpause` | Turns hibernation back on. |
| `install --delay 30min` | Changes the 10-minute wait to 30 minutes (any value like `5min`, `1h` works). |
| `uninstall` | Removes everything and restores the Deck's original settings. Frees the 20 GB. |
| `diagnose` | Writes a report file in your home folder that you can share when asking for help. |

For example, to check status:

```
sudo /etc/deck-hibernate/deck-hibernate.sh status
```

## After a SteamOS update

When SteamOS asks you to restart to finish an update, **restart before you put the Deck to sleep**. Waking from hibernation into a half-applied update can fail and start the Deck fresh, losing the game you had open.

Updates usually keep the setup. To be sure, run `status` after an update. If any line says `FAIL`, run the install again:

```
sudo /etc/deck-hibernate/deck-hibernate.sh install
```

If hibernation can't work safely after an update, the script notices when the Deck starts and quietly falls back to normal sleep. You never lose your game to a failed resume; you just lose the battery savings until you reinstall.

## Uninstall

```
sudo /etc/deck-hibernate/deck-hibernate.sh uninstall
```

Type `y` when asked. This removes everything the script added and gives back the 20 GB of storage.

## Problems

**`curl: command not found` or the download fails.** Check that the Deck is online (Wi-Fi icon in the bottom-right corner) and that you typed the address exactly. Copying and pasting is easiest.

**`sudo: a password is required` or the password is refused.** Do step 3 again. The password is the one you set with `passwd`, not your Steam password.

**`not enough space on /home`.** Free up storage (uninstall a game), or use a smaller file: `sudo bash deck-hibernate.sh install --swap-gib 16`.

**`needs SteamOS 3.9+`.** Update SteamOS first: Settings → System → Check for updates.

**The screen stays black after pressing power.** Wait 30 seconds and press once more. If it still doesn't come on, hold the power button for 12 seconds to force it off, then press it again to start normally. Your game will restart from its last save. Then run `diagnose` and open an issue (see below).

**Something else.** Run:

```
sudo /etc/deck-hibernate/deck-hibernate.sh diagnose
```

It creates a file named `deck-hibernate-report-<date>.txt` in your home folder. Open an [issue on GitHub](https://github.com/hanhee-song/steam-deck-hibernate/issues) and attach that file.

## How it works

SteamOS 3.9 already contains everything hibernation needs, but Valve switches it off on the Steam Deck. This script switches it back on and fixes the problems found while testing:

- Turns on SteamOS's own "suspend, then hibernate" mode and sets it to 10 minutes. No bootloader changes.
- Makes the swap file big enough to hold the Deck's memory (20 GB).
- Resets SteamOS's boot counter after each hibernation. Without this, the Deck shows a boot-failure screen after 4–5 resumes.
- Restarts the LCD model's Wi-Fi around each sleep. Without this, Wi-Fi dies after hibernating and a later sleep can freeze the Deck.
- Repairs Bluetooth if it doesn't come back after waking.
- Checks the setup every time the Deck starts and falls back to normal sleep if anything is wrong.

Technical details, test results and known issues are in [dev/NOTES.md](dev/NOTES.md).

Based on [nazar256's Steam Deck hibernation guide](https://github.com/nazar256/publications/blob/main/guides/steam-deck-hibernation.md).

## Disclaimer

This changes system settings on your Deck. It was written carefully and tested, but use it at your own risk. `uninstall` puts the original settings back.
