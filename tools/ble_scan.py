#!/usr/bin/env python3
"""Passive Bluetooth LE scan: lists heart rate straps (and the CYCplus fan) with everything they advertise.

Usage: .venv/bin/python tools/ble_scan.py [seconds]
Read-only: nothing is connected to.
"""
import asyncio
import sys
import time

from bleak import BleakScanner

HR_SERVICE = "0000180d-0000-1000-8000-00805f9b34fb"
GARMIN_COMPANY_ID = 0x0087


def interesting(device, adv):
    name = (adv.local_name or device.name or "").upper()
    return (HR_SERVICE in [u.lower() for u in adv.service_uuids]
            or "HRM" in name or name.startswith("F1_")
            or GARMIN_COMPANY_ID in adv.manufacturer_data)


async def main(seconds):
    seen = {}

    def on_adv(device, adv):
        if not interesting(device, adv):
            return
        entry = seen.setdefault(device.address, {"count": 0, "first": time.time()})
        entry.update(name=adv.local_name or device.name, rssi=adv.rssi,
                     services=sorted(adv.service_uuids),
                     manufacturer={k: v.hex(" ") for k, v in adv.manufacturer_data.items()},
                     service_data={k: v.hex(" ") for k, v in adv.service_data.items()},
                     last=time.time())
        entry["count"] += 1

    async with BleakScanner(on_adv):
        await asyncio.sleep(seconds)

    if not seen:
        print("No heart rate straps or fan found.")
    for address, e in sorted(seen.items(), key=lambda kv: kv[1]["rssi"], reverse=True):
        print(f"{e['name']!r}  rssi={e['rssi']} dBm  adverts={e['count']}  id={address}")
        print(f"    services: {', '.join(e['services']) or '-'}")
        for k, v in e["manufacturer"].items():
            print(f"    manufacturer 0x{k:04X}: {v}")
        for k, v in e["service_data"].items():
            print(f"    service data {k}: {v}")


if __name__ == "__main__":
    asyncio.run(main(float(sys.argv[1]) if len(sys.argv) > 1 else 20))
