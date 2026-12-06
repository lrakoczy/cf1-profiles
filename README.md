# CF1 Profiles

A tiny macOS menu bar app (no Dock icon) for the **CYCplus F1** smart fan, for households where more than one person rides. The fan follows only one heart rate strap; CF1 Profiles pairs it with the strap of **whoever is riding** and applies that rider's **power range and heart rate range**, without opening the CYCplus app.

- **macOS:** 14 Sonoma or later (15 Sequoia, 26 Tahoe, 27, …)
- **Hardware:** Intel and Apple Silicon – one universal `.app`. Needs Bluetooth LE; no ANT+ adapter.
- **Languages:** English (default) and Polish

> [!WARNING]
> The fan's Bluetooth protocol is not documented by CYCplus. CF1 Profiles sends the same bytes the CYCplus app sends (see [docs/PROTOCOL.md](docs/PROTOCOL.md)), but a fan firmware update may change them. Use at your own risk.

## Download

Get the latest `CF1Profiles-x.y.z.zip` from [Releases](https://github.com/lrakoczy/cf1-profiles/releases/latest), unzip it, move `CF1Profiles.app` to Applications and see [Running on another Mac](#running-on-another-mac) for the first launch.

## How it works

The fan talks to the straps over ANT+ and to the CYCplus app over Bluetooth, and it remembers one HR strap. CF1 Profiles connects to the fan over Bluetooth, like the app, and:

1. reads which strap is paired and whether it is connected;
2. if that strap is connected, keeps it and does not search at all (searching would make the fan drop it). This holds even when another strap is transmitting, and even for a strap without a profile;
3. otherwise asks the fan to search for straps. A strap transmits only while worn, so the fan reports the rider's strap, with its signal strength;
4. if the paired strap is among them (it had only dropped out, or the fan had not connected to it yet), pairs it again. Otherwise pairs the known strap that transmits (the stronger one if more do). If none does, it pairs the previous strap again;
5. sets the rider's power range and heart rate range, if the fan has different ones, and waits for the fan to confirm them;
6. disconnects. Nothing stays connected during the ride, so the CYCplus phone app keeps working.

A run takes 2–30 seconds, depending on whether a search is needed.

### Two straps transmitting at once

**The strap that is already connected always stays.** If one person is riding and the other puts on a strap (or leaves a worn strap next to the trainer), the automatic switch never takes the fan away from the rider, so a workout is not interrupted. Signal strength decides only when the fan has no strap connected and its own strap is not transmitting either, i.e. before anyone has started.

To hand the fan over on purpose, use **Switch To → rider** in the menu. That is the only way a connected strap is replaced.

## Menu bar icon

| Icon | Meaning |
|---|---|
| dimmed fan | the fan is off, or connected to another device (e.g. the CYCplus phone app) |
| fan with the rider's badge, e.g. ♥ | the fan is on and this rider's strap is paired in it (the badge is chosen in the profile) |
| fan alone | the fan is on, and the paired rider has no badge, or no strap is paired |
| fan with a "?" badge | the fan is on and a strap without a profile is paired |
| fan with an "A" badge | checking or switching the fan right now, or waiting to retry |
| warning sign | the last check failed; the menu says why. A strap that is not worn is not a failure, nor is a fan that is off or busy with the other Mac or the phone. |

"On" means the fan is advertising over Bluetooth: it does so about every 3 s while it is on and nothing is connected to it, so 30 s of silence counts as off. While CF1 Profiles itself talks to the fan, it counts as on.

The badge is the size of the system's "A", so the icon stays as narrow as a plain fan. The rider's name is in the menu and in the icon's tooltip.

The rider shown is the one **as far as this Mac knows**. The fan does not say in its advertisement which strap is paired; that takes a connection. So the badge comes from this Mac's last check, and it is refreshed:

- after every automatic switch, **Detect Rider Now** and **Switch To**;
- when the fan is turned on (see below). If nobody wears a known strap, or automatic switching is off, this is a **read-only check**: about 5 s connected, reading the paired strap and the ranges, changing nothing. Meanwhile the CYCplus phone app cannot connect to the fan.

The other Mac or the CYCplus app may change the fan in between; the menu shows when this Mac last checked. Both Macs hear the same straps and check the fan on their own, and a CYCplus app connected for more than 2 minutes counts as the fan turning on once it disconnects, so the badge is rarely out of date. If the read-only check does not reach the fan, the last known rider stays.

## When it runs

Menu: *Switch Automatically*, on by default. It does not matter where the training app runs (usually MyWhoosh on a phone): CF1 Profiles only listens to Bluetooth advertisements. See [Listening to the straps and the fan](#listening-to-the-straps-and-the-fan).

- **When a strap is put on or taken off.**
- **When the fan is turned on** while a known strap is already worn. Without one, the fan is only read (see [Menu bar icon](#menu-bar-icon)).
- **Detect Rider Now** in the menu.
- **Switch To → rider** in the menu switches to that rider's strap and ranges, even if another strap is connected. It takes about 15 s, during which the fan has no HR strap. The rider's strap has to be worn: the fan rejects a strap it does not hear. If it is not transmitting, the menu says so (no warning sign) and the previous strap stays.
- `pkill -USR1 -x CF1Profiles` runs the automatic switch from a script.

### Listening to the straps and the fan

Heart rate straps also advertise over Bluetooth, and Garmin straps put their ANT+ ID in the advertised name: `HRM200:204518`, `HRMPro+:227435`. CF1 Profiles listens to these advertisements passively (it connects neither to the straps nor to the fan), so it knows which profile's strap is worn without any setup. A Garmin strap only wakes up when worn, so "advertising" means "someone is wearing it".

- **A known strap appears** (its first advertisement) → after 5–15 s the automatic switch runs. If the other rider is still riding, nothing changes. If the fan is still off, it tries again every 30 s, at most 10 times.
- **A known strap disappears** (no advertisement for 60 s) while another known strap is on → the automatic switch runs, so the fan moves to the strap that is still worn. 60 s, because a strap connected to an app advertises only about every 10 s (measured: HRM 200 connected to MyWhoosh on a phone, 2 advertisements in 20 s), and Garmin straps keep advertising for a while after being taken off.
- **The fan is turned on** (its first advertisement after more than 2 minutes of silence, or the first one since CF1 Profiles started or Bluetooth came back) while a known strap is worn → the automatic switch runs, with the same retries. This covers putting the strap on first and turning the fan on later. The fan advertises (`F1_E2C6`, service `0x0001`) only while it is on and nothing is connected to it. CF1 Profiles' own checks keep it silent for well under 2 minutes, so they do not count; a CYCplus phone app connected for longer does, and then the check finds nothing to change.
- Events less than 5 s apart are merged into one check; an event during a check runs another check right after it. A random 0–10 s is added to the 5 s, so two Macs hearing the same event rarely start at the same moment.
- If the fan is not found (off, or the other Mac or the phone app is connected to it), a check started by an event tries again every 30 s, 3 times in all (10 times after a strap was put on or the fan turned on). The menu says "Fan busy or off – retrying".
- The menu shows the straps being heard, with their signal strength.

#### How long a hand-over takes

Taking a strap off is noticed late. Measured on 6 Dec 2026 (HRM 200 connected to MyWhoosh on a phone, HRM-Pro Plus already worn by the next rider):

| Time | Event |
|---|---|
| 11:41:01 | the next rider's strap is heard; the fan is checked and **the riding strap is kept** |
| ~11:41–11:42 | the riding strap is taken off |
| ~11:44:22 | its last Bluetooth advertisement: a Garmin strap keeps advertising for **2–3 minutes** after being taken off, especially while an app is connected to it |
| 11:45:22 | 60 s without an advertisement: the strap counts as taken off |
| 11:45:54 | the fan is paired with the other strap and set to its rider's ranges (5 s merge delay, ~10 s to connect, 12 s search, pairing, ranges) |

So the fan follows the new rider **about 4–5 minutes** after the previous one takes the strap off. That is accepted: hand-overs are rare and the fan keeps blowing meanwhile. For an immediate hand-over use **Switch To → rider** (about 15–30 s).

Ways to make it faster, deliberately not implemented: check the fan every 30 s while two known straps are worn (the fan notices over ANT+ much sooner that a strap stopped sending heart rate, but the CYCplus phone app would be locked out for 1–2 s each time), and end the search early once a known strap has answered (the wanted strap answered after 2 s of the 12 s search).

Measured on 6 Dec 2026 with both straps worn and the HRM 200 connected to MyWhoosh on a phone: both straps kept advertising (the HRM 200 and the HRM-Pro Plus allow several Bluetooth connections at once). Straps that allow only one Bluetooth connection may stop advertising while an app is connected to them; for those, the fan trigger and **Detect Rider Now** still work.

### Keeping the Mac awake

The Mac has to be awake to hear the straps and to talk to the fan. While a strap that belongs to a profile is advertising, CF1 Profiles holds a *prevent idle sleep* power assertion (the display may still turn off); it is released 60 s after the last strap is taken off. Menu: *Keep the Mac Awake While a Strap Is Worn*, on by default. A closed MacBook lid still puts the Mac to sleep. Check with:

```bash
pmset -g assertions | grep -i "CF1"
```

## Profiles

*Profiles…* in the menu opens the rider list. Each profile has a name, the ANT+ ID of the rider's strap (the CYCplus app shows it as `ANT-204518`), a power range (W), a heart rate range (bpm) and a badge for the menu bar icon (heart, star, bolt, moon, sun, drop, flame, crown, paw, or none). Profiles saved before the heart rate range existed get 100–160 bpm. **Find Straps** asks the fan which straps are transmitting and offers to add a profile for each unknown one, so the ID does not have to be typed. Profiles are saved in the app's preferences (`~/Library/Preferences/local.CF1Profiles.plist`).

## Before the first run

- The fan must be on, and **no CYCplus app may be connected to it** (it accepts one Bluetooth connection). Close the CYCplus app on the Mac, and on the phone close the app or turn Bluetooth off.
- On first use macOS asks for Bluetooth access. If it was denied: System Settings → Privacy & Security → Bluetooth.
- In the fan, choose the heart rate mode once in the CYCplus app as usual. CF1 Profiles only changes the strap and the ranges.

## Building

Only the Command Line Tools are required (`xcode-select --install`). No Xcode, no SwiftPM, no paid Apple Developer account.

```bash
./scripts/build-app.sh
open build/CF1Profiles.app
```

The script compiles the sources with `swiftc` for `x86_64` and `arm64` (`-target …-apple-macosx14.0`), merges them with `lipo` and signs the bundle ad hoc (`codesign -s -`). It is the same script as in [ScreenDimmer](https://github.com/lrakoczy/mac-screen-dimmer), including the workaround for the Command Line Tools `SwiftBridging` module map issue.

The version is taken from git, not from `Resources/Info.plist` (which only holds placeholders): the build script writes the latest `v*` tag as the version, the commit count as the build number and `git describe` (e.g. `v1.0.0-3-gabc1234-dirty`) as the source revision into the built app. The launch log shows all three. `VERSION` and `BUILD_NUMBER` environment variables override the first two.

For Launch at Login, move the app to `/Applications` first.

### Two Macs

CF1 Profiles can run on both Macs at once, with the same profiles (same ANT+ IDs **and** ranges: otherwise each Mac sets its own ranges whenever it checks the fan).

- **A workout is never interrupted.** The fan accepts one Bluetooth connection at a time, so the two Macs never talk to it at once: while one is connected the fan is silent and the other waits for it to advertise again. And every check starts by reading what the fan has; whichever Mac comes second finds the strap the first one connected and keeps it.
- **Both Macs check the fan on the same events.** The second check finds nothing to change. Each event therefore keeps the fan busy twice for a few seconds (the CYCplus phone app cannot connect meanwhile).
- **The Mac that comes second** may not reach the fan while the first one hands it over (~30 s). It does not show a warning: "Fan not found" counts as a problem only while the fan advertises (on and free). It tries again after 30 s.
- **The badge** may be out of date on one Mac after **Switch To** on the other, until the next check.
- **Both Macs stay awake** while a known strap they can hear is worn. On a MacBook on battery in another room, turn off *Keep the Mac Awake While a Strap Is Worn* if that matters.
- A Mac far from the bike may hear a strap less well and think it was taken off; the check that follows keeps the connected strap.

### On a Raspberry Pi

[`pi/`](pi/README.md) has the same switcher as a Linux service with a web page, for a Raspberry Pi left on near the trainer.

### Running on another Mac

The app is ad-hoc signed, not notarized. On macOS 15 and later, try to open it once, then System Settings → Privacy & Security → **Open Anyway**. On macOS 14, right-click → **Open**. Or:

```bash
xattr -dr com.apple.quarantine CF1Profiles.app
```

Release builds are produced by [GitHub Actions](.github/workflows/release.yml) and are ad-hoc signed the same way. Every push also runs the tests and builds the app ([build workflow](.github/workflows/build.yml)); the zip is attached to the run as an artifact.

### Making a release

Push a version tag; the [release workflow](.github/workflows/release.yml) runs the tests, builds the universal app with the version taken from the tag and publishes a GitHub release with the zip and its SHA-256:

```bash
git tag v1.0.0
git push origin v1.0.0
```

## Testing

```bash
./scripts/test.sh
```

Runs the logic tests: frame encoding against bytes captured from the CYCplus app, reading ANT+ IDs from strap names, strap and fan presence and the triggers they start, read-only checks, and every session scenario (no change needed, switch, both straps transmitting with either rider connected, a strap that dropped out, no strap, unknown strap, forced switch, rejected pairing, ranges applied / already set / not confirmed, fan not found, retries) against a simulated fan that replays the captured behavior. Bluetooth is never touched.

### Manual checklist

1. After launch there is a fan icon in the menu bar and no Dock icon. With no profiles, the Profiles window opens.
2. Put on a strap, **Find Straps** → the strap is listed with its signal strength; *Add Profile* fills in its ID.
3. Put on a strap → within a few seconds the menu lists it under "Straps transmitting", and `pmset -g assertions` shows the CF1 Profiles assertion.
4. Strap A paired and worn → **Detect Rider Now** → "no change needed", within a few seconds.
5. Take off strap A, put on strap B → **Detect Rider Now** → "Fan switched to B" after ~15 s; the CYCplus app shows strap B.
6. A connected and worn, B put on → nothing changes; A stays connected the whole time. Take A off → about a minute later the fan switches to B by itself.
7. Both straps worn, A connected → **Detect Rider Now** → "no change needed" within a few seconds.
8. No strap worn → "No known strap is transmitting", and the CYCplus app still shows the previous strap.
9. **Switch To → A** while both are worn and B is connected → the fan is paired with A. **Switch To → A** with A not worn → "A's strap is not transmitting", no warning sign, the previous strap stays.
10. After a switch, the CYCplus app shows the rider's power and heart rate ranges. Change a range in the CYCplus app, then **Detect Rider Now** → the menu shows "Set …" for that range only.
11. CYCplus app connected on the phone → "Fan not found".
12. Fan off, strap B worn, fan paired with A → turn the fan on → within about a minute the fan switches to B by itself (log: "Fan F1_… turned on").
13. Icon: fan off → dimmed, no badge. Turn it on with no strap worn → within about 10–20 s the icon is no longer dimmed and shows the paired rider's badge ("Fan set to …" in the menu). Connect the CYCplus phone app → dimmed again within about 30 s.
14. App in `/Applications`, enable Launch at Login → it appears in Login Items and starts after logging in again.

## Diagnostics

```bash
log stream --level info --predicate 'subsystem == "local.CF1Profiles"'
```

The log shows every decision: the fan's settings block (hex) with its power and heart rate ranges, the paired strap, straps found with their RSSI, the pairing result and the outcome.

### Tools

- `tools/pklg_att.py` – dumps the Bluetooth connections and GATT traffic of a PacketLogger `.pklg` capture (Python 3, no dependencies). This is how the protocol was found.
- `tools/ble_scan.py` – lists the heart rate straps (and the fan) heard over Bluetooth with everything they advertise. Run it in Terminal (macOS asks Terminal for Bluetooth access): `.venv/bin/python tools/ble_scan.py 20`.
- `tools/cf1_cli.py` – the first prototype in Python (uses [bleak](https://github.com/hbldh/bleak)); handy for trying commands against the fan:

```bash
python3 -m venv .venv && .venv/bin/pip install --upgrade pip && .venv/bin/pip install bleak
.venv/bin/python tools/cf1_cli.py --status -v
```

### Capturing the CYCplus app

1. Install the Bluetooth logging profile for macOS from <https://developer.apple.com/bug-reporting/profiles-and-logs/> and PacketLogger from *Additional Tools for Xcode* (<https://developer.apple.com/download/all/>).
2. Turn off Bluetooth on the phone, start PacketLogger (File → New macOS Trace), then use the CYCplus app on the Mac and note the time of each change.
3. Save the trace into `packets/` (ignored by git: it holds all of the Mac's Bluetooth traffic) and run `python3 tools/pklg_att.py packets/<file>.pklg`. Publish only the fan's connection, as in `docs/captures/`.

## Project layout

```
Sources/CF1Profiles/
  main.swift                 NSApplication startup (.accessory)
  AppDelegate.swift          wiring, signals, launch log
  FanProtocol.swift          frames, checksum, decoding fan messages, settings block
  FanSession.swift           one connect → search → pair → power range → disconnect run
  BluetoothTransport.swift   CoreBluetooth: find the fan, Nordic UART, notifications
  SwitchController.swift     one session at a time, retries, merged requests, strap and fan triggers
  StrapWatcher.swift         passive Bluetooth listening to HR straps, sleep blocking
  Profiles.swift             Profile, ProfileStore, Preferences (UserDefaults)
  ProfilesWindow.swift       SwiftUI window for editing profiles and finding straps
  StatusMenuController.swift menu bar icon and menu
  MenuBarIcon.swift          the fan icon with a rider's badge
  LoginItem.swift            Launch at Login (SMAppService.mainApp)
  Localization.swift         L() – localized strings (en default, pl)
Resources/Info.plist         LSUIElement, LSMinimumSystemVersion 14.0, Bluetooth usage text
Resources/{en,pl}.lproj      Localizable.strings, InfoPlist.strings
Tests/main.swift             logic tests against a simulated fan
scripts/build-app.sh         universal build + ad-hoc signing
scripts/test.sh              compiles and runs the tests
.github/workflows/           build on every push, release on a v* tag
docs/SPEC.md                 functional specification
docs/PROTOCOL.md             the fan's Bluetooth protocol
docs/captures/               the fan's traffic from the PacketLogger captures of the CYCplus app
packets/                     raw captures (not in git)
tools/                       capture parser and Python prototype
pi/                          the Raspberry Pi service and web page (Python)
```

## License

Released into the public domain under [The Unlicense](LICENSE).

CYCplus and Garmin are trademarks of their owners. This project is not affiliated with or endorsed by them.
