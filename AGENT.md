# AGENT.md — get an Apple T1 Touch Bar working on Omarchy (kernel 7.3.x)

This file is written for an AI agent (or a human) executing start-to-finish. Follow the
order. Every step has an expected result; if an expectation fails, stop and diagnose before
continuing. Read-only checks are marked **[read-only]**.

Scope: MacBookPro13,3 / 14,2 / other T1 (2016–2017 Touch Bar) running Omarchy (Arch).
Kernel here is 7.3.6-17-omarchy, but the steps apply to any kernel where the driver must be
built from source (the patched source handles the 7.3 `platform_driver` change).

Goal: a working Touch Bar (Esc + F1–F12, persists across reboot), with audio/webcam/etc.
not regressions.

---

## 0. Preconditions

- [read-only] Confirm hardware: `cat /sys/class/dmi/id/product_name` → a T1 model
  (`MacBookPro13,3`, `MacBookPro14,2`, ...).
- [read-only] Confirm the iBridge is alive and NOT in recovery:
  ```
  for d in /sys/bus/usb/devices/*/; do
    v=$(cat "$d/idVendor" 2>/dev/null); p=$(cat "$d/idProduct" 2>/dev/null)
    [ "$v" = 05ac ] && echo "$v:$p $(cat "$d/product" 2>/dev/null)"
  done
  ```
  Expect `05ac:8600`. If you see `05ac:1281`, the T1 ESP firmware is missing — **stop**;
  the Touch Bar cannot work until it is restored. (This is not a driver problem.)

If any precondition fails, stop and report; do not proceed to build.

## 1. What's already in the repo (do not rebuild from upstream)

The repo (`omarchy-macbookpro-t1`) contains the patched driver:
- `drivers/appleibridge/apple-ibridge.c` — includes the kernel-7.3 `platform_driver`
  conversion (matches `APP7777` via `acpi_match_table`). Use this file; do not replace it
  with upstream `F13-Kr1pt0n` source (that version no longer compiles on 7.3).
- `systemd/touchbar-enable.sh`, `systemd/touchbar.service` — the late oneshot.
- `scripts/install-touchbar.sh` — idempotent installer (build + modprobe config + service).
- `scripts/omarchy-verify-hardware.sh` — read-only hardware report.

Audio is a separate repo (`snd_hda_macbookpro`); this repo is the Touch Bar. If audio is
also broken, that is the other repo / the `snd_hda_macbookpro` DKMS (jacktbl linked-list fix
for 7.3). Do not try to fix audio here.

## 2. Install / bring up (the one command)

Prefer the idempotent installer:

```bash
sudo ./scripts/install-touchbar.sh
```

It: installs `linux-headers`+`dkms`, stages the patched source to `/usr/src/appleibridge-0.1`,
DKMS build+installs for `$(uname -r)` (forces rebuild so the 7.3 patch is what's built),
writes `/etc/modprobe.d/apple-ibridge.conf` (options + blacklist), installs and enables
`touchbar.service`, and starts it.

Equivalent manual steps are in the repo root `README.md` → "Install" and in
`drivers/appleibridge/README.md` → "Build" + "Setup files the build does not create".

If you must do it manually, the two things the DKMS build does **not** create and the boot
path needs are:

1. `/etc/modprobe.d/apple-ibridge.conf`:
   ```
   options apple_ibridge tb_mode_param=keyboard
   options usbhid quirks=0x05ac:0x8600:0x0004
   blacklist apple_ibridge
   blacklist apple_ib_tb
   blacklist apple_ib_als
   ```
2. install + enable `systemd/touchbar-enable.sh` and `systemd/touchbar.service`.

## 3. Verify (read-only)

```bash
sudo ./scripts/omarchy-verify-hardware.sh
```

Expected key lines:
- `OK  apple_ibridge loaded`, `OK  apple_ib_tb loaded`, `OK  apple_ib_als loaded`
- `OK  usbhid quirk present`, `OK  autoload blacklist present`
- `OK  video device present` (webcam), `OK  cs8409 codec module loaded` (audio, separate repo)
- service `active`

Then confirm the Touch Bar itself — both interfaces bound and controls writable:

```bash
for d in /sys/bus/hid/devices/*05AC*8600*; do
  printf '%s -> %s\n' "$(basename "$d")" "$(basename "$(readlink -f "$d/driver" 2>/dev/null)")"
done
```

Expect **both** `0003:05AC:8600.0001` and `...0002` → `apple-ibridge-hid`.
If `.0002` is still `hid-sensor-hub`, the service's hand-off didn't run — see Troubleshooting.

Confirm writable controls exist (proof `appletb_probe()` completed):

```bash
D=$(readlink -f /sys/bus/hid/devices/0003:05AC:8600.0001)
ls "$D/fnmode" "$D/idle_timeout" "$D/dim_timeout"
```

And two input devices:

```bash
grep -A1 'Name="Apple Touch Bar' /proc/bus/input/devices
```

(touchbar-enable.sh logs `SUCCESS: fnmode=0 idle=-1 dim=-1`.)

## 4. Troubleshooting (check in this order)

- **Service failed / module not loaded**: `journalctl -u touchbar.service -n 80`. Common causes:
  - DKMS not built for the running kernel → `dkms status`; rebuild:
    `sudo dkms autoinstall` (or re-run the installer).
  - T1 in recovery (`05ac:1281`) → stop, restore ESP firmware (see repo docs section on ESP).
  - `macbook12-spi-driver-dkms` present → remove it; it collides and cannot build on modern
    kernels: `sudo dkms remove -m macbook12-spi-driver -v 0+git.315 --all && sudo pacman -R macbook12-spi-driver-dkms`.
  - usbmuxd enabled → it blocks iBridge HID init: mask it.
- **`.0002` still on hid-sensor-hub**: the hand-off didn't run. Run the enable script by hand
  and watch its output; it unbinds `.0002` from its current driver and binds it to
  `apple-ibridge-hid`, then reloads `apple_ib_tb` to re-probe.
- **Modules load but strip dark, no error, no writable fnmode**: `appletb_probe()` did not
  complete — usually `.0002` wasn't handed over, or `apple_ib_tb` wasn't reloaded after the
  device appeared. Re-run the enable script.
- **`refcount=0` on apple_ib_tb**: normal, not a failure (sub-driver mechanism).
- **Hang in D state / boot wedge**: something loaded the modules early (e.g. from
  `/etc/modules-load.d/` or an autoload despite the blacklist). Move the load to the late
  oneshot only; recovery is a forced power-off. Do not add these to modules-load.d.
- **Multiple `Apple Touch Bar (MBP14,3)` input devices**: from repeated `apple_ib_tb` reloads.
  Harmless (newest works); a clean boot should show one.

## 5. Persistence

`touchbar.service` is `WantedBy=multi-user.target` and runs after `multi-user.target`
(deliberately late; loading these from `/etc/modules-load.d/` can wedge `sysinit.target`).
It is enabled by the installer. Confirm: `systemctl is-enabled touchbar.service` → `enabled`.
It survives reboot and kernel updates as long as DKMS rebuilds on the new kernel (the
installer forces a rebuild; `dkms status` should show `appleibridge/0.1 ... installed` for
the new kernel). After a kernel update, re-run `sudo ./scripts/install-touchbar.sh` (or
`sudo dkms autoinstall`) to rebuild for the new kernel, then `sudo systemctl restart touchbar.service`.

## 6. Do not

- Do not put `apple_ibridge`/`apple_ib_tb`/`apple_ib_als` in `/etc/modules-load.d/`.
- Do not replace `drivers/appleibridge/apple-ibridge.c` with the upstream pre-7.3 version.
- Do not commit machine-specific data (MAC addresses, serials) to the repo.
- Do not claim a model/kernel verification you did not observe; record what you actually saw.

## 7. Report back

When done, report: kernel, model, whether the installer ran (or manual steps), the
`omarchy-verify-hardware.sh` result, the two-interface binding result, whether the strip is
lit, and any troubleshooting steps taken. Include the exact commands and their output for the
verification steps in §3.