#!/usr/bin/env python3
"""Przełącza pulsometr w wentylatorze CYCplus F1 na ten, który akurat nadaje.

Działanie:
  1. łączy się z wentylatorem przez Bluetooth (aplikacja CYCplus musi być wtedy rozłączona),
  2. jeśli sparowany pulsometr jest połączony, nic nie zmienia,
  3. w przeciwnym razie zleca wentylatorowi wyszukanie pasów ANT+ i paruje znany pas,
     który nadaje (gdy nadają oba, wybiera ten z silniejszym sygnałem),
  4. rozłącza się. Wentylator dalej sam steruje nawiewem w trybie tętna.

Użycie:
  .venv/bin/python tools/cf1_cli.py              # automatyczny wybór
  .venv/bin/python tools/cf1_cli.py --to zona    # wymuszenie konkretnego pasa
  .venv/bin/python tools/cf1_cli.py --status     # tylko pokaż, co jest sparowane
  .venv/bin/python tools/cf1_cli.py --selftest   # sprawdzenie ramek na danych z logu (bez Bluetooth)

Opis protokołu: docs/PROTOCOL.md. Narzędzie diagnostyczne; właściwa aplikacja to CF1Profiles.app.
"""
import argparse
import asyncio
import sys
import time

FAN_NAME = "F1_E2C6"
STRAPS = {               # nazwa -> numer ANT+
    "lukasz": 204518,
    "zona": 227435,
}

UART_TX = "6e400002-b5a3-f393-e0a9-e50e24dcca9e"   # zapis do wentylatora
UART_RX = "6e400003-b5a3-f393-e0a9-e50e24dcca9e"   # powiadomienia z wentylatora

HDR_APP = b"\x55\xa5"
HDR_FAN = b"\xaa\x5a"
CMD_ACK = 0xFF
CMD_STATUS = 0x06
CMD_FOUND = 0x07        # od wentylatora: znaleziony czujnik; od aplikacji: paruj czujnik
CMD_SEARCH = 0x09
CMD_PAIR_RESULT = 0x0A
SENSOR_HR = 0x02

SEARCH_SECONDS = 12
CONNECT_WAIT_SECONDS = 15


# ---------- ramki ----------

def checksum(body):
    return (~sum(body)) & 0xFFFF


def build_frame(cmd, seq, data=b"", header=HDR_APP):
    body = bytes([len(data), cmd, seq & 0xFF]) + bytes(data)
    return header + body + checksum(body).to_bytes(2, "big")


def ant_id_bytes(ant_id):
    return ant_id.to_bytes(3, "little")


def ant_id_from(b):
    return int.from_bytes(b[:3], "little")


class FrameParser:
    """Składa ramki z kolejnych powiadomień (odporny na sklejone i pocięte ramki)."""

    def __init__(self, header=HDR_FAN):
        self.header = header
        self.buf = bytearray()

    def feed(self, chunk):
        self.buf += chunk
        frames = []
        while True:
            i = self.buf.find(self.header)
            if i < 0:
                del self.buf[:-1]
                return frames
            del self.buf[:i]
            if len(self.buf) < 3:
                return frames
            total = 7 + self.buf[2]
            if len(self.buf) < total:
                return frames
            raw = bytes(self.buf[:total])
            body = raw[2:5 + raw[2]]
            if int.from_bytes(raw[-2:], "big") != checksum(body):
                del self.buf[:1]          # zły bajt startu, szukaj dalej
                continue
            del self.buf[:total]
            frames.append((raw[3], raw[4], raw[5:5 + raw[2]]))   # cmd, seq, dane


def strap_name(ant_id):
    for name, sid in STRAPS.items():
        if sid == ant_id:
            return name
    return str(ant_id)


# ---------- obsługa wentylatora ----------

class Fan:
    def __init__(self, client, verbose=False):
        self.client = client
        self.verbose = verbose
        self.seq = 0
        self.parser = FrameParser()
        self.hr_status = None          # (ant_id, connected)
        self.found = {}                # ant_id -> rssi
        self.pair_result = None
        self.status_event = asyncio.Event()

    def log(self, *a):
        if self.verbose:
            print("  ", *a)

    async def start(self):
        await self.client.start_notify(UART_RX, self._on_notify)

    def _on_notify(self, _char, data):
        for cmd, seq, payload in self.parser.feed(bytes(data)):
            self.log("<-", hex(cmd), seq, payload.hex(" "))
            if cmd != CMD_ACK:
                asyncio.ensure_future(self._write(build_frame(CMD_ACK, seq)))
            if cmd == CMD_STATUS and len(payload) >= 6 and payload[0] == SENSOR_HR:
                self.hr_status = (ant_id_from(payload[3:6]), payload[2] == 1)
                self.status_event.set()
            elif cmd == CMD_FOUND and len(payload) >= 6 and payload[0] == SENSOR_HR:
                rssi = payload[5] - 256 if payload[5] > 127 else payload[5]
                self.found[ant_id_from(payload[2:5])] = rssi
            elif cmd == CMD_PAIR_RESULT and len(payload) >= 2 and payload[0] == SENSOR_HR:
                self.pair_result = payload[1]

    async def _write(self, frame):
        self.log("->", frame.hex(" "))
        await self.client.write_gatt_char(UART_TX, frame, response=False)

    async def send(self, cmd, data=b""):
        self.seq = (self.seq % 255) + 1
        await self._write(build_frame(cmd, self.seq, data))

    async def wait_status(self, timeout):
        self.status_event.clear()
        try:
            await asyncio.wait_for(self.status_event.wait(), timeout)
        except asyncio.TimeoutError:
            pass
        return self.hr_status

    async def search(self, seconds):
        self.found.clear()
        await self.send(CMD_SEARCH, bytes([SENSOR_HR]))
        await asyncio.sleep(seconds)
        return dict(self.found)

    async def pair(self, ant_id):
        self.pair_result = None
        self.hr_status = None
        await self.send(CMD_FOUND, b"\x00" + ant_id_bytes(ant_id) + b"\x00")
        deadline = time.monotonic() + CONNECT_WAIT_SECONDS
        while time.monotonic() < deadline:
            st = await self.wait_status(deadline - time.monotonic())
            if st and st[0] == ant_id and st[1]:
                return True
        return False


async def run(args):
    try:
        from bleak import BleakClient, BleakScanner
    except ImportError:
        sys.exit("Brak biblioteki bleak. Zainstaluj: python3 -m pip install bleak")

    print(f"Szukam wentylatora {FAN_NAME}…")
    device = await BleakScanner.find_device_by_name(FAN_NAME, timeout=15)
    if device is None:
        sys.exit("Nie znaleziono wentylatora. Czy jest włączony, a aplikacja CYCplus i iPhone rozłączone?")

    async with BleakClient(device) as client:
        fan = Fan(client, verbose=args.verbose)
        await fan.start()
        st = await fan.wait_status(6)
        if st:
            print(f"Sparowany pulsometr: {strap_name(st[0])} – {'połączony' if st[1] else 'nie nadaje'}")
        else:
            print("Wentylator nie podał stanu pulsometru.")
        if args.status:
            return

        if args.to:
            target = STRAPS[args.to]
            if st and st[0] == target and st[1]:
                print(f"{args.to} już jest połączony.")
                return
            # aplikacja CYCplus zawsze szuka przed parowaniem – robimy tak samo
            print(f"Szukam pasów ({SEARCH_SECONDS} s)…")
            await fan.search(SEARCH_SECONDS)
        else:
            if st and st[1] and st[0] in STRAPS.values():
                print("Nic do zmiany.")
                return
            print(f"Szukam pasów ({SEARCH_SECONDS} s)…")
            found = await fan.search(SEARCH_SECONDS)
            for sid, rssi in found.items():
                print(f"  nadaje: {strap_name(sid)} ({rssi} dBm)")
            known = {sid: rssi for sid, rssi in found.items() if sid in STRAPS.values()}
            if known:
                target = max(known, key=known.get)
            elif st:
                print("Żaden znany pas nie nadaje – przywracam poprzedni.")
                target = st[0]
            else:
                sys.exit("Żaden znany pas nie nadaje.")

        if st and st[0] == target and st[1]:
            print(f"{strap_name(target)} już jest połączony.")
            return
        print(f"Paruję: {strap_name(target)}…")
        if await fan.pair(target):
            print(f"Gotowe: wentylator połączony z pasem {strap_name(target)}.")
        else:
            print(f"Wysłano parowanie {strap_name(target)}, ale wentylator nie potwierdził połączenia "
                  f"(wynik parowania: {fan.pair_result}). Czy pas jest założony?")


# ---------- test na danych z logu ----------

def selftest():
    h = bytes.fromhex
    assert build_frame(CMD_SEARCH, 1, b"\x02") == h("55a5 0109 0102 fff2")
    assert build_frame(CMD_SEARCH, 3, b"\x02") == h("55a5 0109 0302 fff0")
    assert build_frame(CMD_FOUND, 2, b"\x00" + ant_id_bytes(227435) + b"\x00") == h("55a5 0507 02 006b780300 ff0b")
    assert build_frame(CMD_FOUND, 4, b"\x00" + ant_id_bytes(204518) + b"\x00") == h("55a5 0507 04 00e61e0300 fee8")
    assert build_frame(CMD_ACK, 5) == h("55a5 00ff 05 fefb")
    p = FrameParser()
    stream = h("aa5a0606040200 00e61e03 fee6") + h("aa5a 0607 09 02006b7803d3 fe2e")[:6]
    frames = p.feed(stream)
    frames += p.feed(h("aa5a 0607 09 02006b7803d3 fe2e")[6:] + h("aa5a 020a 10 0201 ffe0"))
    assert frames == [
        (0x06, 4, h("020000e61e03")),
        (0x07, 9, h("02006b7803d3")),
        (0x0A, 0x10, h("0201")),
    ], frames
    print("selftest OK")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--to", choices=sorted(STRAPS), help="wymuś konkretny pas")
    ap.add_argument("--status", action="store_true", help="tylko pokaż stan")
    ap.add_argument("--selftest", action="store_true", help="test ramek bez Bluetooth")
    ap.add_argument("-v", "--verbose", action="store_true", help="pokaż ramki")
    args = ap.parse_args()
    if args.selftest:
        selftest()
        return
    asyncio.run(run(args))


if __name__ == "__main__":
    main()
