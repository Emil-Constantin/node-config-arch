#!/usr/bin/env bash

set -euo pipefail

SSID="${1:?SSID required}"
PASSWORD="${2:?Password required}"
HOSTNAME="${3:?Hostname required}"
WIFI_IFACE="${4:-}"

USERNAME="${HOSTNAME//-/_}_root"

switch_usb_cdrom_adapters() {
    command -v udevadm >/dev/null 2>&1 &&
        sudo udevadm trigger --action=add --subsystem-match=usb 2>/dev/null || true

    command -v usb_modeswitch >/dev/null 2>&1 &&
        command -v lsusb >/dev/null 2>&1 || return 0

    local pass
    for pass in 1 2 3; do
        lsusb 2>/dev/null |
            grep -iE "cd.?rom|storage" |
            awk '{print $6}' |
            while IFS=: read -r vid pid; do
                [[ -n "$vid" && -n "$pid" ]] ||
                    continue
                sudo usb_modeswitch -KW -v "$vid" -p "$pid" >/dev/null 2>&1 || true
            done

        sudo udevadm trigger --action=add --subsystem-match=usb 2>/dev/null || true
        sleep 2
    done
}

echo "==> Installing USB mode-switch and wireless firmware packages"

sudo pacman -Sy --noconfirm archlinux-keyring
sudo pacman -S --needed --noconfirm \
    usb_modeswitch \
    usbutils \
    linux-firmware \
    base-devel \
    dkms \
    linux-headers

echo "==> Switching USB adapters out of CD-ROM/storage mode"
switch_usb_cdrom_adapters
sudo udevadm settle --timeout=30 2>/dev/null || true
sleep 3

echo "==> Ensuring NetworkManager is running"

sudo systemctl enable --now NetworkManager
sudo systemctl start NetworkManager

echo "==> Waiting for a Wi-Fi device"

nmcli radio wifi on || true
sudo rfkill unblock wifi 2>/dev/null || true

if [[ -n "$WIFI_IFACE" ]]; then
    for _ in {1..30}; do
        switch_usb_cdrom_adapters
        [[ -e "/sys/class/net/$WIFI_IFACE" ]] && break
        sleep 1
    done
    [[ -e "/sys/class/net/$WIFI_IFACE" ]] ||
        { echo "Wi-Fi interface $WIFI_IFACE was not found" >&2; exit 1; }
else
    WIFI_IFACE=""
    for _ in {1..30}; do
        switch_usb_cdrom_adapters
        WIFI_IFACE="$(nmcli -t -f DEVICE,TYPE device status |
            awk -F: '$2 == "wifi" { print $1; exit }')"
        [[ -n "$WIFI_IFACE" ]] && break
        sleep 1
    done
    [[ -n "$WIFI_IFACE" ]] ||
        { echo "No Wi-Fi device found after 30 seconds" >&2; exit 1; }
fi

sudo nmcli device set "$WIFI_IFACE" managed yes
sudo rfkill unblock wifi 2>/dev/null || true

echo "==> Connecting to Wi-Fi"

if nmcli -t -f NAME connection show | grep -Fxq "$SSID"; then
    echo "Connection profile already exists"

    nmcli connection modify "$SSID" \
        connection.autoconnect yes \
        connection.autoconnect-priority 100 \
        connection.autoconnect-retries 0 \
        802-11-wireless.powersave 2

    nmcli connection up "$SSID" ifname "$WIFI_IFACE" || true
else
    nmcli device wifi connect "$SSID" \
        password "$PASSWORD" \
        name "$SSID" \
        ifname "$WIFI_IFACE"

    nmcli connection modify "$SSID" \
        connection.autoconnect yes \
        connection.autoconnect-priority 100 \
        connection.autoconnect-retries 0 \
        802-11-wireless.powersave 2
fi

echo "==> Waiting for network connectivity"

for _ in {1..30}; do
    nmcli -t -f DEVICE,TYPE,STATE device status |
        awk -F: '$1 == wifi_interface && $2 == "wifi" && $3 == "connected" { found=1 } END { exit !found }' wifi_interface="$WIFI_IFACE" &&
        break
    sleep 1
done

nmcli -t -f DEVICE,TYPE,STATE device status |
    awk -F: '$1 == wifi_interface && $2 == "wifi" && $3 == "connected" { found=1 } END { exit !found }' wifi_interface="$WIFI_IFACE" ||
    { echo "Wi-Fi did not connect on $WIFI_IFACE" >&2; exit 1; }

until ping -c1 archlinux.org >/dev/null 2>&1; do
    sleep 2
done

echo "==> Setting hostname"

CURRENT_HOSTNAME="$(hostnamectl --static)"

if [[ "$CURRENT_HOSTNAME" != "$HOSTNAME" ]]; then
    sudo hostnamectl set-hostname "$HOSTNAME"
fi

echo "==> Updating keyring"

sudo pacman -Sy --noconfirm archlinux-keyring

echo "==> Updating system"

sudo pacman -Syu --noconfirm

echo "==> Installing required packages"

sudo pacman -S --needed --noconfirm \
    openssh \
    avahi \
    nss-mdns \
    sudo \
    usb_modeswitch \
    usbutils \
    linux-firmware \
    base-devel \
    dkms \
    linux-headers

echo "==> Creating sudo user"

if ! id "$USERNAME" &>/dev/null; then
    sudo useradd -m -G wheel -s /bin/bash "$USERNAME"

    echo "${USERNAME}:${HOSTNAME}" | sudo chpasswd
fi

echo "==> Configuring sudo"

if [[ ! -f /etc/sudoers.d/wheel ]]; then
    echo '%wheel ALL=(ALL:ALL) ALL' | sudo tee /etc/sudoers.d/wheel >/dev/null
    sudo chmod 440 /etc/sudoers.d/wheel
fi

echo "==> Configuring mDNS"

if ! grep -q "mdns_minimal" /etc/nsswitch.conf; then
    sudo sed -i \
        's/^hosts:.*/hosts: files mymachines mdns_minimal [NOTFOUND=return] resolve dns/' \
        /etc/nsswitch.conf
fi

echo "==> Disabling SSH root login"

if grep -qE '^[[:space:]#]*PermitRootLogin[[:space:]]' /etc/ssh/sshd_config; then
    sudo sed -i \
        's/^#\?[[:space:]]*PermitRootLogin.*/PermitRootLogin no/' \
        /etc/ssh/sshd_config
else
    echo 'PermitRootLogin no' | sudo tee -a /etc/ssh/sshd_config >/dev/null
fi

echo "==> Enabling services"

echo "==> Configuring USB CD-ROM mode-switch service"

sudo install -d -m 0755 /usr/local/libexec
sudo tee /usr/local/libexec/usb-modeswitch-cdrom >/dev/null <<'EOF'
#!/usr/bin/env bash

set -u

udevadm settle --timeout=30 2>/dev/null || true
udevadm trigger --action=add --subsystem-match=usb 2>/dev/null || true

for pass in 1 2 3; do
    lsusb 2>/dev/null |
        grep -iE "cd.?rom|storage" |
        awk '{print $6}' |
        while IFS=: read -r vid pid; do
            [[ -n "$vid" && -n "$pid" ]] &&
                usb_modeswitch -KW -v "$vid" -p "$pid" >/dev/null 2>&1 || true
        done

    udevadm trigger --action=add --subsystem-match=usb 2>/dev/null || true
    sleep 2
done
EOF
sudo chmod 0755 /usr/local/libexec/usb-modeswitch-cdrom

sudo tee /etc/systemd/system/usb-modeswitch-cdrom.service >/dev/null <<'EOF'
[Unit]
Description=Switch USB CD-ROM mode adapters to network/modem mode
After=systemd-udevd.service local-fs.target
Wants=systemd-udevd.service
Before=NetworkManager.service

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/usb-modeswitch-cdrom

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now usb-modeswitch-cdrom.service

sudo systemctl enable --now avahi-daemon.service
sudo systemctl enable --now sshd.service

echo "==> Configuring Wi-Fi autoconnect"

nmcli connection modify "$SSID" \
    connection.autoconnect yes \
    connection.autoconnect-priority 100

echo "==> Validating services"

systemctl is-active --quiet avahi-daemon
systemctl is-active --quiet sshd
systemctl is-active --quiet usb-modeswitch-cdrom.service

echo
echo "========================================="
echo "           SETUP COMPLETE"
echo "========================================="
echo
echo "Hostname : $HOSTNAME"
echo "Username : $USERNAME"
echo "Password : $HOSTNAME"
echo
echo "SSH:"
echo "  ssh ${USERNAME}@${HOSTNAME}.local"
echo
echo "Checks:"
echo "  ping ${HOSTNAME}.local"
echo "  systemctl status avahi-daemon"
echo "  systemctl status sshd"
echo

if command -v avahi-resolve-host-name >/dev/null 2>&1; then
    avahi-resolve-host-name "${HOSTNAME}.local" || true
fi
