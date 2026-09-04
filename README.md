# printstream

A live camera wall for Bambu Lab 3D printers. Puts every printer's chamber camera on one
screen so an audience can watch machines they can't see directly.

```
./printstream start     # streams are up, prints the URL
./printstream stop      # overnight shutdown
```

---

## What this is

[go2rtc](https://github.com/AlexxIT/go2rtc) (one ~18MB binary) connects to each printer's LAN
RTSPS camera stream, holds the single camera connection each printer allows, and re-serves it to
the browser over WebRTC. It also serves the wall page itself, so there is no second web server and
no CORS to configure.

The video is passed through untouched — no transcoding — so several 1080p30 streams cost the
machine almost nothing.

**Nothing is installed system-wide.** `setup` drops one binary in `./bin`. No Docker, no npm, no
launch agents, no changes to your network or laptop settings. Delete the folder and it's gone.

## First run

```bash
./printstream setup            # downloads go2rtc into ./bin
cp go2rtc.yaml.example go2rtc.yaml
# edit go2rtc.yaml with your printers' IPs and access codes
./printstream start
```

Then open the URL it prints. Press `f` or double-click for fullscreen.

### Windows

Everything above works the same on Windows via `printstream.ps1` — no install required beyond
what Windows already ships with (PowerShell 5.1+; PowerShell 7 if you have it will be used
automatically and is slightly faster for `discover`).

```powershell
.\printstream.ps1 setup
copy go2rtc.yaml.example go2rtc.yaml
# edit go2rtc.yaml with your printers' IPs and access codes
.\printstream.ps1 start
```

A `printstream.cmd` wrapper is included too, so `.\printstream start` (no `.ps1`) also works from
`cmd.exe` or PowerShell.

`discover`'s printer-identification step (matching a found IP to a name via `ffprobe`) is skipped
on Windows unless `ffprobe`/`ffmpeg` is already on your `PATH` — the scan itself still finds every
printer's IP, just without a name attached. Install ffmpeg (e.g. `winget install ffmpeg`) if you
want identification.

## Commands

| Command | What it does |
|---|---|
| `./printstream setup` | One-time: download go2rtc and the player assets |
| `./printstream discover` | Scan this subnet for Bambu printers and identify each one |
| `./printstream start` | Start streaming, print the wall URL |
| `./printstream stop` | Stop streaming — **use this overnight** |
| `./printstream restart` | After editing `go2rtc.yaml` |
| `./printstream status` | Pulls a live frame from each printer to prove it's really working |

On Windows, run the same commands as `.\printstream.ps1 <command>` (or `.\printstream <command>`
via the `.cmd` wrapper).

## Configuration

`go2rtc.yaml` is the single source of truth. The wall page reads its stream list from go2rtc at
load time, so **adding or removing a printer means editing this file and nothing else.**

```yaml
streams:
  x1c: rtsps://bblp:ACCESS_CODE@192.168.1.50:322/streaming/live/1
  h2c: rtsps://bblp:ACCESS_CODE@192.168.1.51:322/streaming/live/1
```

The layout follows the printer count automatically: 1 fullscreen, 2 side by side, 3–4 as a 2×2 grid.

`go2rtc.yaml` is gitignored because it contains access codes.

### Who can see the wall

By default (`api.listen`/`rtsp.listen` set to `127.0.0.1:...` in `go2rtc.yaml.example`), only the
machine running `printstream` can view the wall — nobody else on the same LAN/Wi-Fi/hotspot can
reach it, even if they know the port. This matters if you're running this on a network you don't
fully control (office/hotel Wi-Fi, a phone hotspot).

To let other devices on your LAN watch too (e.g. casting to a TV from another machine), change
both `127.0.0.1:1984` and `127.0.0.1:8554` in `go2rtc.yaml` to `:1984`/`:8554` — only do this on a
network you trust.

### Wall page options

| URL | Effect |
|---|---|
| `/wall.html` | All configured printers, alphabetical |
| `/wall.html?src=x1c&src=h2c` | Explicit set and order |
| `/wall.html?fit=contain` | Show the whole frame instead of filling the screen (adds black bars) |
| `/wall.html?debug` | Show each tile's connection state and transport |

## Printer setup

### Which printers work

| Model | Camera | Works here |
|---|---|---|
| X1, X1C, X1E, X2D, P2S, H2C, H2D, H2S | RTSPS on port 322, 1080p @ 30fps | **Yes** |
| A1, A1 mini, P1P, P1S | Proprietary protocol on port 6000, ~1 frame every 1–2s | No — see below |

The A1/P1 family has no RTSP support and their camera runs off an ESP32 that tops out around
0.5–5 fps. That's a hardware limit, not a software one. They're excluded deliberately: on a
showcase wall they look like frozen slideshows next to a 30fps tile. If you want them on the wall,
point a cheap USB or IP webcam at them and add that camera as another go2rtc stream instead.

### Enabling the camera

On the printer's touchscreen, turn on **LAN Mode Liveview** (X1 series) or **LAN Only Live View**
(H2 series). This is **not** the same as "LAN Only Mode" — the printer keeps working with Bambu
Cloud and the Handy app.

The H2 series additionally needs an **SD card inserted and formatted**, and the camera resolution
set to **1080p**, or it won't stream.

Read the printer's **IP address** and 8-character **access code** from the same settings screen
(gear → WLAN).

If the access code gives `401 Unauthorized`, try the printer's **serial number** as the password
instead — firmware differs on which one it accepts.

## Keeping IPs stable

Printers move around when DHCP leases rotate, and a wall display that dies overnight because of
that is useless. `./printstream discover` finds them again in a few seconds:

```
$ ./printstream discover
This machine: 192.168.X.X (interface en0)
Scanning 192.168.X.X/24 for Bambu printers on port 322...
```

**The durable fix is a DHCP reservation for each printer on your router**, which pins its address
permanently. Worth doing if this becomes a permanent display.

In production, did this through Unify by adding a static IP to the devices. 

## Troubleshooting

**A tile is black or says error.** Run `./printstream status` — it pulls a real frame from each
printer and will tell you which one is down. Then `./printstream discover` in case the IP moved.

**Bambu Studio or Handy can't show the camera while this is running.** Expected. The printers allow
only one camera connection at a time and go2rtc is holding it. `./printstream stop` gives it back.

**`Port 1984 is already in use`.** Something else is on that port, or a previous go2rtc is orphaned:
`lsof -nP -iTCP:1984 -sTCP:LISTEN` (mac/Linux) or `Get-NetTCPConnection -LocalPort 1984 -State Listen` (Windows).

**Nothing loads at all.** Check `logs/go2rtc.log`.

**Video is choppy over Wi-Fi.** Each 1080p30 stream is a few Mbps. Put the display machine on
Ethernet if you can.

## Layout of this repo

```
printstream          the control script (mac/Linux)
printstream.ps1      the control script (Windows)
printstream.cmd      lets Windows users run `.\printstream <command>` without typing .ps1
go2rtc.yaml          your printers (gitignored — contains access codes)
go2rtc.yaml.example  template
www/wall.html        the wall page
bin/go2rtc           downloaded by setup (gitignored) — go2rtc.exe on Windows
logs/go2rtc.log      runtime log (gitignored)
```
