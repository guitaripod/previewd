# previewd

previewd runs on a Mac and shows you your iOS app running in a simulator from anywhere else. It builds the app with Xcode, runs it on a simulator of its own, streams the screen as a sequence of pictures, and rebuilds and reinstalls when your sources stop changing. It never touches the simulators you use yourself, because it keeps its devices in a private set.

## Requirements

- An Apple silicon Mac with Xcode installed and opened once, and at least one iOS simulator runtime.
- Swift 6 to build it (it comes with Xcode).
- Tailscale on the Mac if you want to reach it from your other devices without a password.

## Install

    scripts/install-mac.sh

That builds previewd, copies it to `~/Library/Application Support/previewd/bin`, and starts it as a launch agent that restarts if it stops. Options: `--port N` (default 4300), `--listen loopback|tailnet|ADDR` (default tailnet), `--password PW`, `--idle-minutes N`, `--dry-run` to see what it would do, and `--uninstall`. Logs go to `~/Library/Logs/previewd.log`.

The macOS firewall counts each build of an ad hoc signed program as a new program, and silently drops connections to one it has not been told about (the connection opens, nothing ever answers). When the firewall is on and previewd listens beyond this Mac, the installer allows the new build itself if `sudo` needs no password, and otherwise prints the one command to run.

## The doctor

`previewd doctor` checks what this Mac still needs (Xcode, a runtime, the streaming tool) and says what to do about each. Optional rows add instant updates, the screen inspector, and the host that makes a device session's touches immediate; none of them holds a Mac back. The same report is at `GET /doctor`, and `POST /fixes/:id` runs the fixes it offers.

## API

| Route | What it does |
| --- | --- |
| `GET /status` | Version, host, Xcode, runtimes, and how this request was let in (`access`, `accessLogin`) |
| `GET /doctor`, `POST /fixes/:id`, `GET /fixes/:id` | Run the checks, start a fix, follow a fix |
| `GET /projects?path=` | Find the apps under a folder |
| `GET /sessions`, `POST /sessions` | List sessions, start one |
| `GET /sessions/:id`, `DELETE /sessions/:id` | Read one, stop one |
| `POST /sessions/:id/rebuild`, `launch`, `appearance`, `contentsize`, `orientation`, `hinge` | Rebuild, relaunch with arguments, set light or dark, set the text size, turn the screen, fold an iPhone Duo |
| `GET /sessions/:id/frame.jpg` | The latest picture |
| `GET /sessions/:id/frames` | The live stream of pictures |
| `GET /sessions/:id/events` | Progress and build events as server-sent events |
| `GET /sessions/:id/replay?seconds=N` | The last N seconds of pictures (ten kept), as the same records as `/frames`, then the connection closes |
| `GET /sessions/:id/history`, `GET /sessions/:id/history/:n/picture.jpg` | Pictures kept when the app first showed and when each build landed (40 at most), and one of them |
| `GET /sessions/:id/diff?a=ID&b=ID\|live` | Where two kept pictures differ, as rectangles (macOS only; 501 elsewhere) |
| `POST /sessions/:id/variants`, `GET /variants/:job`, `GET /variants/:job/:n.jpg` | Show the screen in several appearances, text sizes or launch arguments (16 at most, one run per session) and fetch each picture, counting from 0 |
| `POST /sessions/:id/touch` | Operate the app on the picture: `{"action":"tap","x":0.5,"y":0.4}`, `{"action":"swipe","x":…,"y":…,"toX":…,"toY":…,"seconds":0.3}`, `{"action":"text","text":"hello"}`, `{"action":"key","key":"return"}` or `{"action":"button","button":"home"}`. Buttons are `home`, `switcher` (the double Home press), `lock`, `side`, `siri`, `volumeUp`, `volumeDown` and `playPause`. Positions are fractions of the picture from its top-left corner. Answers 204 when delivered; 400 for a position outside the picture or text that is not ASCII, 404 for an unknown session, 409 while the app is not showing, 501 on a Mac without the touch tool, 502 when the simulator refused it |
| `POST /sessions/:id/inspect/:operation` | Ask the running app about its own screen: `hello`, `tree`, `hit` (what is at a point) and `audit` (contrast, tap target size, truncated text, missing VoiceOver labels). Needs the inspector, which the doctor offers as an optional fix |

## Instant updates

When the doctor's optional "Instant updates" row is on, a saved change to a Swift file reaches the running app without a rebuild: previewd compiles and links the changed file from the build's own recorded compiler command, and a small library inside the app swaps the new code in (InjectionNext, pinned to a release and a checksum, run on this Mac only). A change it cannot carry safely — a new stored property, a changed layout of a class, a new file, a resource — is caught beforehand and takes the ordinary build, so a picture is never left running half the old code. Each build report names the road it took (`first`, `injected`, `rebuilt`, `scratch`).

## The inspector

The optional "Screen inspector" row builds a small library on this Mac with its own Xcode and loads it into the preview app only. It listens on `127.0.0.1` and answers one line of JSON per request; the daemon is the only caller. `previewd mcp` exposes the same facts to a coding agent as `preview_tree` and `preview_audit`, next to `preview_look`, `preview_rebuild` and `preview_status`.

## Touch

A picture you cannot operate only shows the first screen, so `POST /sessions/:id/touch` taps, swipes, types and presses Home on the simulator the way a hand would, and `previewd mcp` offers the same to a coding agent as `preview_tap`, `preview_swipe` and `preview_type`, each answering with the screen afterwards. `preview_tap` takes either a position or the text of what to tap (a button's title, a label, a field's placeholder, an accessibility label or identifier), which it finds in the inspector's tree.

The touches are real HID events, not calls into the app, so scroll views fling, text fields take the keyboard and system gestures work. A device session sends them to `simhost`, a small host on a Unix socket that hands them straight to the simulator's input, so a tap is one write to an open socket instead of a process for every call. simhost is built once on this Mac from a pinned revision and offered as an optional doctor row; without it the session keeps the road below. App previews, and the buttons the host could not prove on this Xcode (home, the switcher, Siri and play/pause), are delivered by `idb_companion`, which is in the same release archive as the screen streamer and is installed with it. The daemon starts one companion per session that needs it, starts it on the first touch, with the session's own device set, and ends it with the session. Companions are written down in `companions/` under the home, so a daemon that died without ending them finds and ends them at its next start (only a process whose recorded id still runs `idb_companion` on that session's own socket is ended, and never by name). `status` reports `streaming.touch` when the companion is installed. The companion talks gRPC over a unix socket; the daemon speaks it through `curl`, with the few messages written by hand.

Positions are converted to points on the device's screen, which the companion reports. Text is typed with the US keyboard layout, so only ASCII is accepted, and a request that contains anything else is refused whole rather than half typed.

## Disk

The doctor asks for 8 GB free before it calls a Mac ready: Xcode, the simulator and the build cache all write while a preview runs, and a full disk fails in ways that look like other problems (a simulator that cannot be deleted, a build that stops halfway). A Mac that knows it needs less can lower the number with `PREVIEWD_MIN_FREE_GB`.

## Safety

- A request is let in if it carries the password, comes from this Mac itself, or comes from a device signed into the same Tailscale account as the Mac. `PREVIEWD_TAILNET_AUTH` changes that: `off`, or a list of logins and `tag:` names.
- A refusal that is the tailnet's says so (`{"error":"tailnet-only"}`), so a client can tell you to sign in to Tailscale instead of asking for a password.
- previewd refuses to start on any address other than this Mac's own unless a password is set or Tailscale is installed and tailnet access is on. It says what to do and exits with status 2.
- A session nobody has watched for 20 minutes is stopped so it does not hold a simulator; change that with `--idle-minutes`, or use 0 to turn it off.

## Licence

GPL-3.0. See `LICENSE`.
