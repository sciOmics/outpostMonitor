<img src="design/icon.svg" width="128" alt="">

# Outpost Monitor

A menu bar app for macOS and Ubuntu that shows live stats for your computers: CPU, memory, disks, disk
activity, network, temperature, NVIDIA GPUs, top programs and containers. It alerts you when something is
wrong, and keeps a history.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/panel-dark.png">
  <img src="docs/panel.png" width="788" alt="The panel, with live graphs and meters for a desktop, a web server, a NAS and a laptop">
</picture>

An early version: so far it has been used on one Mac, with a handful of machines. The Ubuntu app is
newer still, and has been tested on one computer.

Two rules guide what it does:

1. **It only reads.** It never changes, restarts or stops anything on a machine.
2. **Nothing is installed** on the machines it watches.

It also collects nothing about you: see [Privacy](#privacy).

How it reads them:

- **Linux and macOS** are read over one SSH connection per machine, with your existing keys.
- **Synology NAS** is read over SNMPv3 (SHA + AES), so SSH can stay off.
- **This computer** can be watched too, without SSH.

## Install

### macOS

Needs macOS 15 on Apple silicon and the Xcode Command Line Tools.

    ./install.sh

### Ubuntu

Tested on Ubuntu 26.04 with its standard GNOME desktop. Install the libraries, then the app:

    sudo apt install python3-gi python3-gi-cairo python3-cryptography gir1.2-gtk-4.0 gir1.2-adw-1 gir1.2-secret-1
    linux/install.sh

The app goes into your home folder, needs no administrator rights, and appears in your list of apps.
Run `linux/install.sh` again to update it, or `linux/install.sh --remove` to remove it.

<img src="docs/ubuntu.png" width="700" alt="The panel on Ubuntu, with the graphs in the top bar">

It works like the Mac app, with these differences:

- The graphs in the top bar need the **Ubuntu AppIndicators** extension, which Ubuntu turns on by default.
  If yours is off: `gnome-extensions enable ubuntu-appindicators@ubuntu.com`. Without it, open the app from
  your list of apps; alerts still work.
- A click on the graphs opens a small menu, and a double click opens the panel. The panel is a window of its own;
  closing it leaves the app running. It has no pin or dragging of its own: GNOME moves it, and can keep it
  in front (right-click its title, **Always on Top**).
- Hold Alt instead of Option to collapse or expand all machines.
- NAS logins are kept in the desktop's keyring instead of the macOS keychain.

## Machines

Click **Add machine…** in the panel, or the gear and then **Add machine…**. **Test connection** tries it
without saving anything. If your computer has never connected to a server, it shows the server's key for you
to check first.

**Rename** in Settings gives a machine another name and keeps its settings and history.

The list is kept in `~/.config/outpost-monitor/hosts.json`, which you can also edit yourself. The file is the
same on macOS and Ubuntu:

    [
      { "name": "My server", "ssh": ["-p", "2222", "user@server.example.com"] },
      { "name": "My NAS", "snmp": "192.168.1.10" },
      { "name": "This Mac", "local": true }
    ]

`ssh` holds the arguments you would give the `ssh` command. Aliases from `~/.ssh/config` work.
The key must not need a passphrase prompt, and the host must already be in `known_hosts`.

### Synology setup

1. DSM > Control Panel > Terminal & SNMP > SNMP: enable **SNMPv3 only**, with SHA
   authentication and AES privacy, and passwords used nowhere else.
2. Allow UDP 161 in the DSM firewall from the computer that runs this app only.
3. Enter the same details in **Add machine…**, or on the NAS card in the panel. They are kept in the
   macOS keychain, or the keyring on Ubuntu.

## A closer look

Click a machine, or its **…**, to open its window. It lists the programs that use the most CPU, memory
or GPU memory, its Docker or Podman containers with the CPU and memory each uses, its health, and what
happened.

| Programs | Usage over time |
| --- | --- |
| <img src="docs/machine-programs.png" width="400" alt="A machine's window, with programs sorted by CPU"> | <img src="docs/machine-history.png" width="400" alt="A machine's window, with graphs of the last 24 hours, orange and red where usage was high"> |

**Usage over time:** the graph button shows how busy a machine was, for the last hour, 6 hours, 24 hours, 7 days or
30 days. The arrows go back and forward, and **Custom** shows any time you choose, such as last night. The lines
turn orange from 75% and red from 90%; temperatures turn orange at 80% of the machine's alert limit and red at the limit.

The terminal button opens a terminal connected to that machine, with the same SSH details. Outpost itself
still only reads: what you type there goes straight to the machine. On a Mac it uses the app that opens
`.command` files, which is Terminal unless you changed it; on Ubuntu, your default terminal.

A red triangle beside a name means something is wrong, such as a limit it is over or a failing drive. An
orange wrench means there is something to do, such as a restart. Point at one to see what.
The x beside a message hides it, only in Outpost, until it changes: another failed service, for example,
or a limit that is crossed again. A machine's window can show the hidden ones again. Alerts are not affected.

Temperatures are green, orange from 80% of the machine's alert limit, and red at the limit. For a CPU with
the usual limit of 95°C, orange starts at 76°C.

The arrow to the left of a machine collapses it to just its name, which still tells you if something is
wrong. Hold Option to collapse or expand all of them.

In Settings you can have a click expand the machine's card instead, and arrange the panel in one, two
or three columns.

**Health** shows what a machine says about itself. The panel mentions it too when something needs doing.

<img src="docs/machine-health.png" width="400" alt="A server's Health tab: a restart is needed, 14 updates are waiting and one service has failed">

- **Linux:** whether it needs a restart, how many updates are waiting, and which services and jobs have
  failed. Restarts and updates are read from files that Ubuntu keeps; other systems may not have them.
- **Synology NAS:** the health, temperature and bad sectors of each drive, its RAID volumes, and
  whether a DSM update is ready.

A reading is saved every minute, for 30 days unless you choose otherwise, as CSV files in
`~/Library/Application Support/Outpost Monitor/History`, or `~/.local/state/outpost-monitor/history` on Ubuntu.
Nothing leaves your computer. **Export CSV…** saves the range you are looking at as one file, with times in
your time zone.

Only the names of programs and services are read, never their arguments, which can hold passwords.

## Keep it open (macOS)

<img src="docs/pinned.png" width="300" alt="The pinned panel as a narrow window with one column">

Drag the panel by any empty part to move it out of the way. It opens under its icon again the next time,
unless you tick **Remember where I drag the panel** in Settings.

Click the pin in the panel to keep it open as a window beside your other programs. Make it narrower or
wider to change the number of columns. It stays in front of other windows unless you untick that, and
opens again in the same place with the app until you close it.

## Menu bar

| Bars | Lines | Numbers |
| --- | --- | --- |
| <img src="docs/menubar-bars.png" height="60" alt="Menu bar with bars"> | <img src="docs/menubar-lines.png" height="60" alt="Menu bar with line graphs"> | <img src="docs/menubar-numbers.png" height="60" alt="Menu bar with numbers"> |

Each machine has its initial, or a short name you choose, and its own graphs. Click the gear in the panel to change them:

<img src="docs/settings.png" width="440" alt="The Settings window, with a table of machines and a checkbox for each reading">

- **Style:** bars, line graphs of the last minute, or numbers.
- **Names:** beside or under the graphs. Type a name for a machine in the table.
- **Color names:** always, or only when a reading is high. Choose which one: CPU, memory, GPU, GPU memory, temperature,
  disk activity or disk space. Names are green, orange from 75% and red from 90%; for temperature, orange at 80% of the
  alert limit and red at the limit. Machines without that reading keep the usual color.
- **Show at most:** how many machines appear, for when space is short. The rest become a number, such as **+3**, which
  is orange when one of them has something to do and red when something is wrong. Scroll over the graphs to see them.
- **Graphs:** CPU, memory, GPU, GPU memory (VRAM), temperature, disk activity (I/O) and disk space (DSK).
  Temperature shows the CPU, GPU or drive that is closest to its own alert limit, and is full at that limit.
- **Color:** none, by graph (CPU blue, memory green, GPU purple, VRAM pink, temperature red, disk activity orange, disk space teal),
  or by level (green, orange from 75%, red from 90%; temperatures turn orange at 80% of the limit and red at the limit). Click a color to pick your own.
- **Machines:** choose what each machine shows, separately for the menu bar and the panel. Click a column
  title to change it for every machine. The arrows change the order. A dash means the machine has no
  such reading.
- **Update every:** 2, 5 or 10 seconds. Slower means less work for this computer and for the ones it watches.
  Processor use and speeds are then averages over that time, so short spikes look smaller.

## Alerts

<img src="docs/settings-alerts.png" width="440" alt="The alert settings, with limits for each machine">

- **Offline:** a machine has not answered for a minute, and when it is back. Machines that drop out
  together are announced together, and nothing is sent while your own computer has no network or has just
  woken up.
- **Limits:** the CPU, GPU or a NAS drive is too hot or memory is nearly full for 3 minutes, or a disk is
  nearly full.
  You can set limits for each machine. Some processors run at 95°C by design; raise or clear the limit
  for those.
- **Health:** a RAID volume is degraded, a NAS drive is no longer healthy, a service or job failed, or a
  container stopped with an error, keeps restarting or is unhealthy. Containers that finish normally are
  not reported, and neither are services that had failed before the app started.

If notifications are not allowed for the app in System Settings, it shows alerts in the corner of the
screen instead, and they stay until you click them. On Ubuntu they open in a small window.

## New versions

Tick **Check for new versions once a day** in Settings, or click **Check now**. If there is one, the panel says so, with a
link to what changed. Nothing is downloaded or installed for you: get the new code and run the install script again.

Versions are the year, the month and a count: 26.12.1 is the first version of December 2026.

## What it uses

Processor time, as a share of **one core**, measured over a minute on a handful of computers. Yours will differ.

| | Every 2 seconds | Every 10 seconds |
| --- | --- | --- |
| **A server being watched** (Linux, with containers) | about 3% | about 1% |
| **A workstation being watched** (Linux, with an NVIDIA GPU) | about 10% | about 3% |
| **A Mac being watched** | about 11% | about 5% |
| **Your Mac**, watching five machines, panel closed | 1.4% | less |

For a server with 16 cores, 3% of one core is 0.2% of the whole machine. The reader takes about 2 MB of memory on
a Linux machine, plus the small programs it starts for a moment. The app takes about 75 MB on your Mac, and more
processor time while its panel is open. On Ubuntu it used about 4% with the panel open, and 2% at 10 seconds.

A Synology NAS is asked once a second, or every 2 seconds at the slowest pace. What that costs the NAS has
not been measured.

To use less, choose a slower **Update every** in Settings.

## Privacy

**Nothing is collected.** There is no telemetry, no analytics, no crash reporting and no account.
The app connects only to the machines in your list, and to a server you are adding. The one exception is off unless you
turn it on, or click **Check now**: asking GitHub [whether there is a newer version](#new-versions). That request holds nothing
about you or your machines, but GitHub sees your IP address, as with any visit.

**On the machines it watches**

- It only reads. It changes no settings, saves no files, needs no administrator rights and never uses `sudo`.
  The NAS is only ever sent requests to read. Everything it runs over SSH is in [one script](Resources/collector.sh).
- Of programs, services and containers it reads the names, their state and what they use, never their arguments,
  logs or files.
- Your servers will show its SSH logins in their own logs, like any other login.
- Reading only is how the app behaves, not a limit on your SSH key. For a stricter setup, give it an account
  on the server that can do little else.
- The one exception is the terminal button: what you type in that terminal is up to you.

**On your computer**

| What | macOS | Ubuntu |
| --- | --- | --- |
| Machine list, with addresses and user names | `~/.config/outpost-monitor` | the same |
| History and events, for as long as you choose | `~/Library/Application Support/Outpost Monitor` | `~/.local/state/outpost-monitor` |
| Settings | `~/Library/Preferences/io.github.sciomics.outpost-monitor.plist` | `~/.config/outpost-monitor` |
| NAS logins | your keychain, as "Outpost SNMP" | your keyring |

- History holds numbers, such as CPU use. Events can name a machine, service or container. The programs you see in
  the app are not saved.
- These files are not encrypted by the app. Backups or syncing you have set up may copy them.
- Your SSH keys are used by the system's own `ssh`. The app never reads or copies them.
- When you add a server and choose to trust its key, that key is added to your `known_hosts` file.

To erase everything, turn off **Open at login** and remove your machines in Settings, which also deletes the NAS logins.
Then quit the app and delete the folders in the table. On a Mac, this deletes the settings:

    defaults delete io.github.sciomics.outpost-monitor

## Good to know

- A refused login is never retried automatically, so fail2ban and similar tools are not triggered.
- The app is signed locally, so after a rebuild macOS may ask again for keychain or
  local network access.

## Tests

    Tests/run.sh            # the app's parts, and SNMP against a simulated NAS on localhost
    Tests/collector.sh      # what the collector prints on this computer
    Tests/run.sh <folder> 18   # also saves pictures of the panel there
    linux/tests/run.sh      # the Ubuntu app; its NAS tests need snmpd (sudo apt install snmpd)

On Ubuntu, `linux/outpost-monitor --demo` runs the app from the repository with made-up machines.

## Contributing

`main` holds released versions, and new work goes to `develop`. See [CONTRIBUTING.md](CONTRIBUTING.md) for the branches,
tests and releases.

## Layout

| Path | What it is |
| --- | --- |
| `Resources/collector.sh` | Script run on Linux and macOS machines; read-only |
| `Sources/Monitor.swift` | Connections and retries |
| `Sources/Parser.swift` | Reads what the collector prints |
| `Sources/Machine.swift` | A machine's window |
| `Sources/History.swift` | Saved readings and events |
| `Sources/Problems.swift` | Limits, and rules for RAID, drives, containers and services |
| `Sources/AddMachine.swift`, `Sources/NewMachine.swift` | Adding and testing a machine |
| `Sources/Windows.swift` | Opens the app's windows |
| `.github/workflows/tests.yml` | Runs the tests on GitHub |
| `design/make-icon.sh` | Redraws the icon from `design/icon.py` |
| `Sources/MenuBar.swift` | Menu bar icon, and what each machine shows |
| `Sources/Alerts.swift` | When to alert, and sending it |
| `Sources/Banner.swift` | The app's own on-screen alert |
| `Sources/SNMP.swift` | SNMPv3 client |
| `Sources/Synology.swift` | Turns Synology counters into rates |
| `Sources/App.swift` | The panel |
| `Sources/PanelMover.swift` | Dragging the panel |
| `Sources/Settings.swift` | The Settings window |
| `Sources/Colors.swift` | Menu bar colors |
| `Sources/Releases.swift` | Checking for a new version |
| `Resources/VERSION` | The version of both apps. A release on GitHub has the same number as its tag |
| `Sources/LoginItem.swift` | Opening at login, with a file in `~/Library/LaunchAgents` |
| `Sources/Demo.swift` | Made-up machines for the pictures |
| `docs/make-screenshots.sh` | Remakes the macOS pictures on this page |
| `linux/outpost_monitor/` | The Ubuntu app, in Python; it uses the same collector and machine list |
| `linux/outpost_monitor/monitor.py` | Connections and retries |
| `linux/outpost_monitor/alerts.py`, `problems.py` | When to alert |
| `linux/outpost_monitor/history.py` | Saved readings and events |
| `linux/outpost_monitor/snmp.py`, `synology.py` | SNMPv3 client and NAS readings |
| `linux/outpost_monitor/tray.py`, `icon.py` | Top bar icon |
| `linux/outpost_monitor/panel.py`, `machine.py`, `options.py` | The panel, a machine's window, and Settings |
| `linux/outpost_monitor/addmachine.py`, `newmachine.py` | Adding and testing a machine |
| `linux/outpost_monitor/releases.py` | Checking for a new version |
| `linux/outpost_monitor/desktop.py` | Keyring, notifications, opening at login |

## License

Copyright (C) 2026 the Outpost Monitor authors. Free software under the
[GNU General Public License](LICENSE), version 3 or any later version. It comes with no warranty.
