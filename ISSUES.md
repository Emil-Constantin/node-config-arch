# Arch Linux USB Wi-Fi Dongle Setup & Reboot Fix

## 1. Problem Summary

When running `config_node.sh` on a node equipped with a USB Wi-Fi adapter (such as the **Realtek RTL8188GU**, USB ID `0bda:1a2b`), the wireless interface works during the initial run but disappears completely after a reboot. `nmcli device status` shows no `wifi` device, and `dkms status` returns nothing.

### Root Cause
Many USB Wi-Fi and cellular dongles ship with an onboard virtual flash chip containing Windows drivers. When powered on or rebooted, the adapter initially enumerates as a **USB Mass Storage / Virtual CD-ROM** device (`Driver CDROM Mode`):

```text
Bus 001 Device 002: ID 0bda:1a2b Realtek Semiconductor Corp. RTL8188GU 802.11n WLAN Adapter (Driver CDROM Mode)
```

In kernel logs (`dmesg`), the Linux kernel binds `usb-storage` to the device and ignores it rather than binding a wireless network driver:

```text
usb-storage 1-2:1.0: USB Mass Storage device detected
usb-storage 1-2:1.0: device ignored
```

Because the adapter never receives the control command to eject/switch out of CD-ROM mode upon reboot, the wireless chipset never initializes and `NetworkManager` never sees a Wi-Fi interface.

---

## 2. Required Packages

Install the following packages so Arch Linux can automatically detect and switch USB adapters out of CD-ROM mode, inspect USB devices, and load wireless firmware:

| Package | Purpose |
| :--- | :--- |
| **`usb_modeswitch`** | Sends the USB control/eject command to switch multi-mode USB dongles from virtual CD-ROM/storage mode into WLAN/modem mode. Ships with `udev` rules (`/usr/lib/udev/rules.d/40-usb_modeswitch.rules`) for automatic hotplug and boot handling. |
| **`usbutils`** | Provides `lsusb` and USB hardware ID databases used to identify adapters still stuck in CD-ROM/storage mode. |
| **`linux-firmware`** | Provides standard firmware blobs required by Realtek, MediaTek, Atheros, and Intel wireless chipsets once switched to WLAN mode. |

### Manual Installation Command
```bash
sudo pacman -S --needed --noconfirm usb_modeswitch usbutils linux-firmware
```

---

## 3. Boot Persistence (Vendor-Agnostic Service)

While `usb_modeswitch` includes built-in `udev` rules, some USB controllers or dongles enumerate before the root filesystem rules are processed during early boot. Adding a vendor-agnostic `systemd` oneshot service guarantees that any USB adapter reported in `CDROM` or `Storage` mode is switched automatically on every reboot without hardcoding vendor/product IDs.

```ini
[Unit]
Description=Switch USB CD-ROM mode adapters to network/modem mode
After=systemd-udevd.service local-fs.target
Wants=systemd-udevd.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'udevadm trigger --action=add --subsystem-match=usb; lsusb | grep -iE "cdrom|cd-rom|storage" | awk "{print \$6}" | while IFS=: read -r vid pid; do [ -n "$vid" ] && [ -n "$pid" ] && usb_modeswitch -KW -v "$vid" -p "$pid" 2>/dev/null || true; done'

[Install]
WantedBy=multi-user.target
```

---

## 4. How `config_node.sh` Should Be Modified

To ensure `config_node.sh` works out of the box on nodes with USB Wi-Fi dongles—both during initial provisioning and across subsequent reboots—make the following three changes to the script:

### Change A: Install `usb_modeswitch`, `usbutils`, and `linux-firmware`
Update the `pacman -S --needed --noconfirm` block to include the USB mode-switching and firmware packages:

```bash
echo "==> Installing required packages"

sudo pacman -S --needed --noconfirm \
    openssh \
    avahi \
    nss-mdns \
    sudo \
    usb_modeswitch \
    usbutils \
    linux-firmware
```

### Change B: Trigger a Vendor-Agnostic Mode Switch Before Waiting for Wi-Fi
Right before the `==> Waiting for a Wi-Fi device` loop (or inside the retry loop if `usb_modeswitch` is already installed on the live/base image), scan `lsusb` for any device advertising `cdrom` or `storage` mode and switch it:

```bash
switch_usb_wifi_cdrom() {
    if command -v usb_modeswitch >/dev/null 2>&1 && command -v lsusb >/dev/null 2>&1; then
        sudo udevadm trigger --action=add --subsystem-match=usb 2>/dev/null || true
        lsusb | grep -iE "cdrom|cd-rom|storage" | awk '{print $6}' | while IFS=: read -r vid pid; do
            if [[ -n "$vid" && -n "$pid" ]]; then
                sudo usb_modeswitch -KW -v "$vid" -p "$pid" >/dev/null 2>&1 || true
            fi
        done
    fi
}
```
Call `switch_usb_wifi_cdrom` immediately before searching for `$WIFI_IFACE` so the kernel re-enumerates the adapter as a wireless device before the 30-second timeout expires.

### Change C: Create and Enable `usb-modeswitch-cdrom.service`
In the `==> Enabling services` section of `config_node.sh`, write and enable `/etc/systemd/system/usb-modeswitch-cdrom.service` so the mode switch runs automatically on every future reboot:

```bash
echo "==> Configuring USB Wi-Fi mode-switch service"

sudo tee /etc/systemd/system/usb-modeswitch-cdrom.service >/dev/null <<'EOF'
[Unit]
Description=Switch USB CD-ROM mode adapters to network/modem mode
After=systemd-udevd.service local-fs.target
Wants=systemd-udevd.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'udevadm trigger --action=add --subsystem-match=usb; lsusb | grep -iE "cdrom|cd-rom|storage" | awk "{print \$6}" | while IFS=: read -r vid pid; do [ -n "$vid" ] && [ -n "$pid" ] && usb_modeswitch -KW -v "$vid" -p "$pid" 2>/dev/null || true; done'

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now usb-modeswitch-cdrom.service
```

---

## 5. Post-Reboot Verification

After rebooting the node, confirm that the dongle switched modes and `NetworkManager` connected automatically:

1. **Verify USB device mode (`lsusb`):**
   ```bash
   lsusb
   ```
   The adapter should no longer display `(Driver CDROM Mode)` and should show its wireless product ID instead.

2. **Verify wireless interface (`nmcli`):**
   ```bash
   nmcli device status
   ```
   The `wifi` device should appear in the `connected` state.

3. **Verify boot service status:**
   ```bash
   systemctl status usb-modeswitch-cdrom.service
   ```