# Outpost

A macOS menu bar app that shows live stats for your other computers: CPU, memory,
disks, network, temperature, NVIDIA GPUs, and disk I/O on a Synology NAS.

Nothing is installed on the machines it watches:

- **Linux and macOS** are read over one SSH connection per machine, with your existing keys.
- **Synology NAS** is read over SNMPv3 (SHA + AES), so SSH can stay off.

## Install

Needs macOS 15 on Apple silicon and the Xcode Command Line Tools.

    ./install.sh

## Machines

Click **Edit machines** in the panel, or edit `~/.config/outpost/hosts.json`, then click **Reload**.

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
3. Enter the same details on the NAS card in Outpost. They are kept in the macOS keychain.

## Menu bar

Click **Menu bar** in the panel to choose which graphs and machines are shown, whether they are
bars, line graphs of the last minute, or numbers, and how they are colored:
not at all, by graph (CPU blue, memory green, GPU purple, disk activity orange, disk space teal),
or by level (green, orange from 75%, red from 90%).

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
| `Sources/MenuBar.swift` | Menu bar icon and its options |
| `Sources/SNMP.swift` | SNMPv3 client |
| `Sources/Synology.swift` | Turns Synology counters into rates |
| `Sources/App.swift` | The panel |
