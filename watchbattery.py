#!/usr/bin/env python3
"""Read Apple Watch battery via the iPhone's com.apple.companion_proxy lockdown service.

Requires: brew install libimobiledevice, and an iPhone paired/trusted with this Mac
(USB once, or WiFi sync). Each companion_proxy request needs a fresh client because
the service closes the connection after every reply.
"""
import ctypes as C
import glob
import json
import os
import plistlib
import shutil
import subprocess
import sys


def _first(paths):
    for p in paths:
        if p and os.path.exists(p):
            return p
    return None


_PREFIXES = ("/opt/homebrew", "/usr/local", "/opt/local")
IMD = os.environ.get("IMD_LIB") or _first(
    [f"{p}/lib/libimobiledevice-1.0.dylib" for p in _PREFIXES]
    + glob.glob("/opt/homebrew/Cellar/libimobiledevice/*/lib/libimobiledevice-1.0.dylib")
    + glob.glob("/usr/local/Cellar/libimobiledevice/*/lib/libimobiledevice-1.0.dylib"))
PLIST = os.environ.get("PLIST_LIB") or _first(
    [f"{p}/lib/libplist-2.0.dylib" for p in _PREFIXES]
    + glob.glob("/opt/homebrew/Cellar/libplist/*/lib/libplist-2.0.dylib")
    + glob.glob("/usr/local/Cellar/libplist/*/lib/libplist-2.0.dylib"))
IDEVICE_ID = shutil.which("idevice_id") or _first([f"{p}/bin/idevice_id" for p in _PREFIXES])

if not IMD or not PLIST or not IDEVICE_ID:
    print("libimobiledevice not found; install it (e.g. brew install libimobiledevice)", file=sys.stderr)
    print("[]")
    sys.exit(0)

imd = C.CDLL(IMD)
pl = C.CDLL(PLIST)

VP = C.c_void_p
CP = C.c_char_p

imd.idevice_new_with_options.argtypes = [C.POINTER(VP), CP, C.c_int]
imd.idevice_new_with_options.restype = C.c_int
imd.idevice_free.argtypes = [VP]
imd.idevice_free.restype = C.c_int

imd.companion_proxy_client_start_service.argtypes = [VP, C.POINTER(VP), CP]
imd.companion_proxy_client_start_service.restype = C.c_int
imd.companion_proxy_client_free.argtypes = [VP]
imd.companion_proxy_client_free.restype = C.c_int
imd.companion_proxy_get_device_registry.argtypes = [VP, C.POINTER(VP)]
imd.companion_proxy_get_device_registry.restype = C.c_int
imd.companion_proxy_get_value_from_registry.argtypes = [VP, CP, CP, C.POINTER(VP)]
imd.companion_proxy_get_value_from_registry.restype = C.c_int

pl.plist_to_xml.argtypes = [VP, C.POINTER(CP), C.POINTER(C.c_uint32)]
pl.plist_to_xml.restype = None
pl.plist_free.argtypes = [VP]
pl.plist_free.restype = None
pl.plist_mem_free.argtypes = [VP]
pl.plist_mem_free.restype = None

LOOKUP_USBMUX_NETWORK = 2 | 4  # IDEVICE_LOOKUP_USBMUX = 1<<1, NETWORK = 1<<2


def plist_to_obj(node):
    if not node:
        return None
    buf = CP()
    n = C.c_uint32(0)
    pl.plist_to_xml(node, C.byref(buf), C.byref(n))
    if not buf.value:
        return None
    try:
        return plistlib.loads(buf.value[: n.value])
    finally:
        pl.plist_mem_free(buf)


def idevice_list():
    udids = []
    for flag in ("-l", "-n"):
        try:
            r = subprocess.run([IDEVICE_ID, flag],
                               capture_output=True, text=True, timeout=15)
            if r.returncode != 0:
                print(f"idevice_id {flag} rc={r.returncode}: {r.stderr.strip()[:200]}", file=sys.stderr)
            for line in r.stdout.split():
                line = line.strip()
                if line and line not in udids:
                    udids.append(line)
        except Exception:
            pass
    return udids


class Companion:
    """One short-lived companion_proxy client."""

    def __init__(self, device):
        self.client = VP()
        self.err = imd.companion_proxy_client_start_service(
            device, C.byref(self.client), b"watch-reminder")

    def __enter__(self):
        return self if self.err == 0 and self.client else None

    def __exit__(self, *a):
        if self.client:
            imd.companion_proxy_client_free(self.client)

    def registry(self):
        node = VP()
        if imd.companion_proxy_get_device_registry(self.client, C.byref(node)) != 0:
            return None
        try:
            return plist_to_obj(node)
        finally:
            pl.plist_free(node)

    def value(self, watch_udid, key):
        node = VP()
        rc = imd.companion_proxy_get_value_from_registry(
            self.client, watch_udid.encode(), key.encode(), C.byref(node))
        if rc != 0:
            return None, rc
        try:
            obj = plist_to_obj(node)
            # service wraps the answer in a one-entry dict keyed by the requested key
            if isinstance(obj, dict) and key in obj:
                return obj[key], 0
            return obj, 0
        finally:
            pl.plist_free(node)


def read_watches(verbose=False, brief=False):
    out = []
    udids = idevice_list()
    if verbose:
        print(f"iOS devices seen: {udids}", file=sys.stderr)
    keys = (("BatteryCurrentCapacity", "percent"), ("BatteryIsCharging", "charging"))
    if not brief:
        keys += (("ProductType", "model"), ("DeviceName", "name"))
    for udid in udids:
        dev = VP()
        rc = imd.idevice_new_with_options(C.byref(dev), udid.encode(), LOOKUP_USBMUX_NETWORK)
        if rc != 0 or not dev:
            if verbose:
                print(f"  {udid}: idevice_new failed rc={rc}", file=sys.stderr)
            continue
        try:
            with Companion(dev) as c:
                if c is None:
                    if verbose:
                        print(f"  {udid}: companion_proxy unavailable", file=sys.stderr)
                    continue
                watches = c.registry()
            if verbose:
                print(f"  {udid}: paired registry = {watches}", file=sys.stderr)
            if not isinstance(watches, list):
                continue
            for w in watches:
                if not isinstance(w, str):
                    continue
                info = {"watch_udid": w, "iphone_udid": udid}
                for key, field in keys:
                    with Companion(dev) as c:
                        if c is None:
                            continue
                        val, rc = c.value(w, key)
                    if val is not None:
                        info[field] = val
                    elif verbose:
                        print(f"    {w} {key}: rc={rc}", file=sys.stderr)
                out.append(info)
        finally:
            imd.idevice_free(dev)
    return out


if __name__ == "__main__":
    verbose = "-v" in sys.argv
    brief = "--brief" in sys.argv
    watches = read_watches(verbose, brief)
    print(json.dumps(watches, ensure_ascii=False, indent=2))
    if not watches and not brief:
        sys.exit(1)