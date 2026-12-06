# Functional specification

Requirements CF1 Profiles is built from (translated from the Polish conversation in which they were set). See the [README](../README.md) for how they are implemented.

## Problem

The CYCplus F1 smart fan can adjust its speed to the rider's heart rate, but it remembers only **one** HR strap. When the other person rides, someone has to open the CYCplus app, disconnect the strap and pair the other one in the HR sensor settings.

## Purpose

A lightweight macOS menu bar app that switches the fan to the HR strap of whoever is riding, and applies that rider's own fan settings.

## Requirements

1. **No extra hardware.** The app runs on whichever Mac is used for training (one of them is always on during a ride). The Macs have no ANT+ adapter, so the fan is controlled over its Bluetooth connection, the same way the CYCplus app does it.
2. **Automatic HR strap switching.** The app finds out which known strap is transmitting and pairs the fan with it. A strap that is not worn does not transmit.
3. **Rider profiles.** Each rider has a profile with:
   - a name,
   - their HR strap (ANT+ ID as shown in the CYCplus app, e.g. 204518),
   - their power range for the fan (e.g. Łukasz 200–370 W, wife 100–200 W),
   - their heart rate range for the fan.
   When a rider's strap is paired, the fan is also set to that rider's ranges.
4. **Profiles are edited and saved in the app.**
5. **Same runtime model as ScreenDimmer:** a menu bar app without a Dock icon, Launch at Login, macOS 14 Sonoma or later, one universal binary for Intel and Apple Silicon, built with the Command Line Tools only, ad-hoc signed, English and Polish UI.
6. **Lightweight:** the app does not keep a Bluetooth connection open during the ride. It connects, makes its changes and disconnects, so the CYCplus phone app can still be used.

## Decisions made while building it

- MyWhoosh usually runs on a phone, not on the Mac, so the main trigger is the straps themselves: the Mac listens to their Bluetooth advertisements (Garmin HRM 200 and HRM-Pro Plus put their ANT+ ID in the name) and runs the automatic switch when a known strap is put on, or taken off while another is worn.
- The fan's own advertisements are a second trigger: when the fan is turned on while a known strap is already worn, the automatic switch runs. This covers a rider who puts the strap on first and turns the fan on minutes later. An earlier trigger on MyWhoosh starting on the Mac was removed: MyWhoosh usually runs on a phone, and the strap and fan triggers cover the Mac case too.
- The menu bar icon shows whether the fan is on (from its advertisements) and which rider's strap is paired in it, as a small badge chosen in the profile (a name made the icon too wide). The fan does not advertise its pairing, so the rider is the one this Mac last saw; when the fan is turned on and no automatic switch is due, a read-only check (connect, read, disconnect, about 5 s) refreshes it.
- Both Macs may run the app at once. The fan's single Bluetooth connection serializes them and each check reads the fan first, so they cannot fight over the strap. "Fan not found" while the fan is silent (busy with the other Mac or the phone) is retried, not shown as a fault.
- While a known strap is worn, the Mac is kept from idle-sleeping, since a sleeping Mac can neither hear the straps nor reach the fan.
- The fan itself is asked which straps are transmitting (its ANT+ search reports each strap with its signal strength), so the Mac does not need to receive the straps itself.
- **A connected strap is never replaced automatically.** A workout must not be interrupted because someone else put on a strap. The app does not even search while the paired strap is connected, because searching makes the fan drop it. If the paired strap has dropped out but is still transmitting, it is paired again rather than a stronger strap.
- The signal strength decides only when no strap is connected and the paired one is not transmitting (before a ride).
- **Switch To** in the menu is the manual way to hand the fan to another rider, even while a strap is connected.
- An automatic hand-over taking 4–5 minutes after a strap is taken off is acceptable (measured, see the README); no extra polling of the fan to make it faster.
