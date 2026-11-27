# node-config-arch
Node configuration for ssh communication and running simple web applications

## Run

```bash
sudo bash config_node.sh "SSID" "password" "NODE2"
```

For a USB Wi-Fi adapter, an interface name can be supplied explicitly:

```bash
sudo bash config_node.sh "SSID" "password" "NODE2" "wlan1"
```

Find the interface with `nmcli device status` or `ip -br link`. The script
waits for the Wi-Fi device, enables `NetworkManager`, and configures
autoconnect for the Wi-Fi profile.
