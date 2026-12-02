"""Kasa light control for Studio Recorder.

usage: lights.py list | on <id>... | off <id>... | toggle <id>...
toggle: if any of them is on, turn them all off; if all are off, turn them all on.
An id is "<MAC>" for a single plug/bulb or "<MAC>/<outlet number>" for a power strip outlet.
Login comes from KASA_USERNAME / KASA_PASSWORD; known addresses from KASA_HOSTS ({"MAC": "ip"}).
Prints one JSON object.
"""
import asyncio
import json
import os
import sys

from kasa import Credentials, Discover
from kasa.exceptions import AuthenticationError


def creds():
    u, p = os.environ.get("KASA_USERNAME"), os.environ.get("KASA_PASSWORD")
    return Credentials(u, p) if u and p else None


async def real(d):
    """Refresh a device. Newer power strips are first reported as a single plug;
    when the device says it has outlets, reopen it as a strip."""
    await d.update()
    if "children" in d.sys_info and not d.children:
        from kasa.iot import IotStrip
        strip = IotStrip(d.host, config=d.config, protocol=d.protocol)
        await strip.update()
        return strip
    return d


def is_on(x):
    try:
        return bool(x.is_on)
    except Exception:
        return False


async def find_all(c):
    found = await Discover.discover(credentials=c, discovery_timeout=4)
    return list(found.values())


async def find(c, wanted_macs, hosts):
    """Return {mac: device}, trying remembered addresses before a full network search."""
    out = {}
    for mac in wanted_macs:
        ip = hosts.get(mac)
        if not ip:
            continue
        try:
            d = await Discover.discover_single(ip, credentials=c, timeout=4)
            if d and d.mac.upper().replace("-", ":") == mac:
                out[mac] = d
        except AuthenticationError:
            raise
        except Exception:
            pass
    if len(out) < len(wanted_macs):
        for d in await find_all(c):
            mac = d.mac.upper().replace("-", ":")
            if mac in wanted_macs and mac not in out:
                out[mac] = d
    return out


async def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "list"
    ids = sys.argv[2:]
    c = creds()
    hosts = json.loads(os.environ.get("KASA_HOSTS") or "{}")
    result = {"ok": True, "outlets": [], "hosts": {}}
    try:
        if cmd == "list":
            devices = await find_all(c)
            if not devices:
                result = {"ok": False, "error": "No Kasa devices found on this network."}
            for d in devices:
                d = await real(d)
                mac = d.mac.upper().replace("-", ":")
                result["hosts"][mac] = d.host
                if d.children:
                    for i, ch in enumerate(d.children):
                        result["outlets"].append({"id": f"{mac}/{i}", "name": ch.alias or f"Outlet {i + 1}", "device": d.alias or d.model, "on": is_on(ch)})
                else:
                    result["outlets"].append({"id": mac, "name": d.alias or d.model, "device": d.model, "on": is_on(d)})
                await d.disconnect()
        else:
            want = {}
            for i in ids:
                mac, _, idx = i.partition("/")
                want.setdefault(mac, []).append(idx)
            devs = await find(c, set(want), hosts)
            missing = [m for m in want if m not in devs]
            opened = {}
            for mac, d in devs.items():
                d = await real(d)
                result["hosts"][mac] = d.host
                opened[mac] = d
            targets = [d.children[int(idx)] if idx != "" else d for mac, d in opened.items() for idx in want[mac]]
            if cmd == "toggle":
                # Anything on -> everything off. Everything off -> everything on.
                # If part of the office can't be reached, change nothing.
                if missing:
                    targets = []
                turn_on = not any(is_on(t) for t in targets)
            else:
                turn_on = cmd == "on"
            result["on"] = turn_on
            for t in targets:
                await (t.turn_on() if turn_on else t.turn_off())
            for d in opened.values():
                await d.disconnect()
            if missing:
                result = {"ok": False, "error": "Could not reach the lights.", "hosts": result["hosts"]}
    except AuthenticationError:
        result = {"ok": False, "error": "Kasa login was not accepted. Check the email and password."}
    except Exception as e:  # noqa: BLE001
        result = {"ok": False, "error": f"{type(e).__name__}: {e}"}
    print(json.dumps(result))


asyncio.run(main())
