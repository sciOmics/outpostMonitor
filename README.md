<img src="design/icon.svg" width="128" alt="">

# Outpost Monitor

A macOS menu bar app that shows live stats for your other computers: CPU, memory,
disks, network, temperature, NVIDIA GPUs, and disk I/O on a Synology NAS.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/panel-dark.png">
  <img src="docs/panel.png" width="788" alt="The panel, with live graphs and meters for a desktop, a web server, a NAS and a laptop">
</picture>

An early version: so far it has been used on one Mac, with a handful of machines.

Nothing is installed on the machines it watches:

- **Linux and macOS** are read over one SSH connection per machine, with your existing keys.
- **Synology NAS** is read over SNMPv3 (SHA + AES), so SSH can stay off.

## Install

Needs macOS 15 on Apple silicon and the Xcode Command Line Tools.

    ./install.sh

## Machines

Click the gear in the panel, then **Edit machine list**, or edit `~/.config/outpost-monitor/hosts.json`, then click **Reload**.

    [
      { "name": "My server", "ssh": ["-p", "2222", "user@server.example.com"] },
      { "name": "My NAS", "snmp": "192.168.1.10" }
    ]

`ssh` holds the arguments you would give the `ssh` command. Aliases from `~/.ssh/config` work.
The key must not need a passphrase prompt, and the host must already be in `known_hosts`.

### Synology setup

1. DSM > Control Panel > Terminal & SNMP > SNMP: enable **SNMPv3 only**, with SHA
   authentication and AES privacy, and passwords used nowhere else.
2. Allow UDP 161 in the DSM firewall from your Mac only.
3. Enter the same details on the NAS card in the panel. They are kept in the macOS keychain.

## Menu bar

| Bars | Lines | Numbers |
| --- | --- | --- |
| <img src="docs/menubar-bars.png" height="60" alt="Menu bar with bars"> | <img src="docs/menubar-lines.png" height="60" alt="Menu bar with line graphs"> | <img src="docs/menubar-numbers.png" height="60" alt="Menu bar with numbers"> |

Each machine has its initial and its own graphs. Click the gear in the panel to change them:

<img src="docs/settings.png" width="440" alt="The Settings window, with a table of machines and a checkbox for each reading">

- **Style:** bars, line graphs of the last minute, or numbers.
- **Color:** none, by graph (CPU blue, memory green, GPU purple, disk activity orange, disk space teal),
  or by level (green, orange from 75%, red from 90%). Click a color to pick your own.
- **Machines:** choose what each machine shows, separately for the menu bar and the panel. Click a column
  title to change it for every machine. The arrows change the order. A dash means the machine has no
  such reading.

## Offline alerts

You get a notification when a machine has not answered for a minute, and another when it is back.
Machines that drop out together are announced together, and nothing is sent while the Mac itself has no
network or has just woken up. Turn alerts off, or mute single machines, in Settings.

If notifications are not allowed for the app in System Settings, it shows alerts in the corner of the
screen instead, and they stay until you click them.

## Good to know

- A refused login is never retried automatically, so fail2ban and similar tools are not triggered.
- The app is signed locally, so after a rebuild macOS may ask again for keychain or
  local network access.

## Tests

    Tests/run.sh            # SNMP reader against a simulated NAS on localhost
    Tests/run.sh <folder> 18   # also saves pictures of the panel there

## Layout

| Path | What it is |
| --- | --- |
| `Resources/collector.sh` | Script run on Linux and macOS machines; read-only |
| `Sources/Monitor.swift` | Connections and retries |
| `design/make-icon.sh` | Redraws the icon from `design/icon.py` |
| `Sources/MenuBar.swift` | Menu bar icon, and what each machine shows |
| `Sources/Alerts.swift` | When to alert, and sending it |
| `Sources/Banner.swift` | The app's own on-screen alert |
| `Sources/SNMP.swift` | SNMPv3 client |
| `Sources/Synology.swift` | Turns Synology counters into rates |
| `Sources/App.swift` | The panel |
| `Sources/Settings.swift` | The Settings window |
| `Sources/Colors.swift` | Menu bar colors |
| `Sources/LoginItem.swift` | Opening at login, with a file in `~/Library/LaunchAgents` |
| `Sources/Demo.swift` | Made-up machines for the pictures |
| `docs/make-screenshots.sh` | Remakes the pictures on this page |

## License

Copyright (C) 2026 the Outpost Monitor authors. Free software under the
[GNU General Public License](LICENSE), version 3 or any later version. It comes with no warranty.
