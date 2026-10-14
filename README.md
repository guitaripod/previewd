# previewd

previewd runs on a Mac and shows you your iOS app running in a simulator from anywhere else. It builds the app with Xcode, runs it on a simulator of its own, streams the screen as a sequence of pictures, and rebuilds and reinstalls when your sources stop changing. It never touches the simulators you use yourself, because it keeps its devices in a private set.

## Requirements

- An Apple silicon Mac with Xcode installed and opened once, and at least one iOS simulator runtime.
- Swift 6 to build it (it comes with Xcode).
- Tailscale on the Mac if you want to reach it from your other devices without a password.

## Install

    scripts/install-mac.sh

That builds previewd, copies it to `~/Library/Application Support/previewd/bin`, and starts it as a launch agent that restarts if it stops. Options: `--port N` (default 4300), `--listen loopback|tailnet|ADDR` (default tailnet), `--password PW`, `--idle-minutes N`, `--dry-run` to see what it would do, and `--uninstall`. Logs go to `~/Library/Logs/previewd.log`.

## The doctor

`previewd doctor` checks what this Mac still needs (Xcode, a runtime, the streaming tool) and says what to do about each. The same report is at `GET /doctor`, and `POST /fixes/:id` runs the fixes it offers.

## API

| Route | What it does |
| --- | --- |
| `GET /status` | Version, host, Xcode, runtimes, and how this request was let in (`access`, `accessLogin`) |
| `GET /doctor`, `POST /fixes/:id`, `GET /fixes/:id` | Run the checks, start a fix, follow a fix |
| `GET /projects?path=` | Find the apps under a folder |
| `GET /sessions`, `POST /sessions` | List sessions, start one |
| `GET /sessions/:id`, `DELETE /sessions/:id` | Read one, stop one |
| `POST /sessions/:id/rebuild`, `launch`, `appearance`, `contentsize` | Rebuild, relaunch with arguments, set light or dark, set the text size |
| `GET /sessions/:id/frame.jpg` | The latest picture |
| `GET /sessions/:id/frames` | The live stream of pictures |
| `GET /sessions/:id/events` | Progress and build events as server-sent events |

## Safety

- A request is let in if it carries the password, comes from this Mac itself, or comes from a device signed into the same Tailscale account as the Mac. `PREVIEWD_TAILNET_AUTH` changes that: `off`, or a list of logins and `tag:` names.
- A refusal that is the tailnet's says so (`{"error":"tailnet-only"}`), so a client can tell you to sign in to Tailscale instead of asking for a password.
- previewd refuses to start on any address other than this Mac's own unless a password is set or Tailscale is installed and tailnet access is on. It says what to do and exits with status 2.
- A session nobody has watched for 20 minutes is stopped so it does not hold a simulator; change that with `--idle-minutes`, or use 0 to turn it off.

## Licence

GPL-3.0. See `LICENSE`.
