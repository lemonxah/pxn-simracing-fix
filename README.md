# pxn-linux — PXN VD6 on Linux without Windows

Configure the **wheelbase settings** and **update the firmware** of a PXN VD6
direct-drive base entirely from Linux — no Windows install, not even for
firmware. This is achieved by running PXN's official **PXN SimRacing** app under
**Wine**, made to actually see the wheel by a small set of Wine fixes plus a udev
rule.

> Status: **working.** Settings and in-app firmware updates both function on
> Linux (developed on CachyOS, Wine 11.11).

---

## What works

| Goal | How |
|------|-----|
| Force feedback | Kernel driver `hid-universal-pidff` (nothing here needed) |
| Wheelbase settings (rotation, Sense+, torque, soft-lock, pedal cal, …) | **PXN SimRacing under Wine** |
| Firmware update | **PXN SimRacing → Update tab**, in-app |

There is no separate Linux settings/firmware tool — the official app does it all
once the pieces below are in place.

---

## Quick start

```bash
cd pxn-cli

# 1. one-time Wine prefix + runtime deps, and force-hidraw for the wheel
./pxn-wine.sh setup

# 2. install the udev rule (grants your user access to the wheel's HID nodes,
#    including programming mode — required for firmware updates)
./pxn-wine.sh install-udev

# 3. install PXN SimRacing into the prefix (downloads the official installer)
./pxn-wine.sh install-sim

# 4. (wheel powered ON) launch the configurator
./pxn-wine.sh settings
```

Then, in the app: change settings on the Devices screen, or flash firmware from
the Update tab. Handy extras: `./pxn-wine.sh doctor` (diagnostics),
`./pxn-wine.sh joy` (Wine's Game Controllers panel).

The repo ships the prebuilt patched Wine drivers, so `settings` works out of the
box — `pxn-wine.sh` auto-deploys them when needed (see *Durability*).

---

## Why this is necessary (the four Wine fixes)

The wheel enumerates fine and PXN SimRacing launches under Wine, but stock Wine
mis-describes the device so the app's HID layer (hidapi) can't recognise it and
shows **"Disconnected."** Four Wine bugs had to be fixed (`winebus.sys` /
`hidclass.sys`); all are in `wine-patches/pxn-vd6-wine-hid.patch`:

1. **Serial mangling** (`winebus.sys` `make_unique_serial`) — Wine rewrites the
   serial of a device's second+ HID interface to keep serials unique (for a
   specific game). The VD6's interfaces ended up with mismatched serials, so the
   app couldn't pair them. Fix: keep one serial across interfaces of the same
   composite device.
2. **Per-interface ContainerId** (`winebus.sys` `make_unique_container_id`) — same
   idea: Wine gave each interface a different container id. Fix: interfaces of one
   physical device share one container id (as on Windows).
3. **HID hardware-ids missing `&MI_`** (`hidclass.sys` `query_hardware_ids`) —
   emit the interface-qualified id (kept for correctness; not strictly required).
4. **No `USB` compatible-id on the bus PDO** (`winebus.sys` `get_compatible_ids`)
   — the decisive one. hidapi only reads a device's USB interface number after it
   sees a `USB` compatible id on the parent; Wine advertised only
   `WINEBUS\WINE_COMP_HID`. Fix: USB devices also advertise `USB\VID_xxxx&PID_yyyy`.
   With this, hidapi returns the right interface number and the app connects.

Plus a runtime registry flag set by `setup`: `EnableHidraw = 36E6:400F` under
`HKLM\System\CurrentControlSet\Services\WineBus`, so Wine exposes the wheel via
the raw **hidraw** backend instead of mapping it to a virtual gamepad (which
hides the vendor interface entirely).

### The udev rule

The VD6's `/dev/hidrawN` nodes are root-only by default, so a non-root app can't
open them. Crucially, in **programming mode the base re-enumerates as USB id
`36e6:400e`** (instead of the normal `400f`) — a fresh, root-only node — which is
why firmware updates failed until covered. `udev/70-pxn-vd6.rules` grants the
`input` group + uaccess to the whole PXN vendor (`36e6`, any product), covering
both `400f` and `400e`. Install it with `./pxn-wine.sh install-udev`.

---

## Repo layout

```
pxn-cli/
  pxn-wine.sh                  launcher: setup|install-udev|doctor|install-sim|settings|joy
  winebus.sys.{x86_64,i386}    prebuilt patched Wine drivers (bundled for runtime)
  hidclass.sys.{x86_64,i386}
  BUILT_FOR_WINE               the Wine version the drivers were built against
udev/
  70-pxn-vd6.rules             HID node access (normal 36e6:400f + programming 36e6:400e)
wine-patches/
  pxn-vd6-wine-hid.patch       the four Wine source patches (for rebuilding / upstreaming)
  drivers/                     copy of the prebuilt drivers + BUILT_FOR_WINE
```

---

## Durability & rebuilding

The patched `winebus.sys`/`hidclass.sys` are installed over the pacman-owned
`wine` package, so a `wine` upgrade reverts them. `pxn-wine.sh` self-heals: before
launching it compares the system drivers to the bundled ones and redeploys (via
`sudo`) when they're stock — **but only if `wine --version` still matches
`BUILT_FOR_WINE`** (deploying mismatched drivers crashes wineserver). On a Wine
version bump, rebuild:

```bash
# 1. get the Wine source at the version you now run, e.g.:
git clone https://gitlab.winehq.org/wine/wine && cd wine && git checkout wine-<your-version>
# 2. apply the patches
git apply /path/to/pxn/wine-patches/pxn-vd6-wine-hid.patch
# 3. build the two drivers (needs mingw-w64-gcc, mingw-w64-tools)
mkdir build && cd build && ../configure --enable-archs=i386,x86_64
make -j"$(nproc)" \
  dlls/winebus.sys/{x86_64,i386}-windows/winebus.sys \
  dlls/hidclass.sys/{x86_64,i386}-windows/hidclass.sys
# 4. copy the resulting .sys files into pxn/pxn-cli/ (and update BUILT_FOR_WINE)
```

The four fixes are general (they help any composite USB HID device that an app
pairs by serial/container or that relies on hidapi's interface number), so they're
worth submitting upstream to WineHQ.

---

## Known issue

Stock **wineserver** segfaults (offset `0x296dd`) when the wheel hot-unplugs /
re-enumerates — which a firmware update does repeatedly. It did **not** block the
firmware update in practice, but it's a Wine device-teardown bug worth fixing for
cleanliness. Not the wheel, not the patched drivers.

---

## Device facts

| Item | Value |
|------|-------|
| USB ID (normal) | `36e6:400f` (VID `36e6` = PXN, PID `400f` = VD6) |
| USB ID (programming mode) | `36e6:400e` |
| FFB driver | `hid-universal-pidff` (mainline 6.15+, AUR `universal-pidff-dkms-git`), quirk `HID_PIDFF_QUIRK_PERIODIC_SINE_ONLY` |
| HID interfaces | 0 = joystick/FFB, 1 = keyboard+mouse, 2 = vendor (Usage Page `0xFF00`, Report ID `0x01`) |
| Firmware | STM32-based; flashed in-app over the vendor channel (no separate offline blob needed) |
