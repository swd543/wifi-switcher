# Wifi Switcher

Native macOS Wi-Fi event watcher that switches Network Location when the Mac joins a configured home SSID.

It uses CoreWLAN events, so it does not poll. On each Wi-Fi SSID or link change:

- home SSID -> switch to `homeLocation`
- any other SSID or disconnected Wi-Fi -> switch to `defaultLocation`

## Configure macOS locations

Create a `Home` Network Location and set its DNS to your Pi-hole:

```sh
sudo networksetup -createlocation Home populate
sudo networksetup -switchtolocation Home
sudo networksetup -setdnsservers Wi-Fi 192.168.1.10
```

Make sure the default location uses DHCP DNS:

```sh
sudo networksetup -switchtolocation Automatic
sudo networksetup -setdnsservers Wi-Fi Empty
```

## Build

```sh
swift build -c release
```

## Test once

Copy the sample config and edit the SSID and location names:

```sh
cp examples/config.json wifi-switcher.json
swift run wifi-switcher --once --verbose
```

## Install as a LaunchDaemon

```sh
make config
sudo nano "/Library/Application Support/WifiSwitcher/config.json"
make install
```

Check status:

```sh
make status
make logs
networksetup -getcurrentlocation
networksetup -getdnsservers Wi-Fi
```

Unload:

```sh
make uninstall
```

## Config

```json
{
  "homeSSID": "MyHomeWifi",
  "homeLocation": "Home",
  "defaultLocation": "Automatic",
  "wifiService": "Wi-Fi",
  "settleDelaySeconds": 1.0
}
```

`wifiService` must match the macOS network service name shown by:

```sh
networksetup -listallhardwareports
```
