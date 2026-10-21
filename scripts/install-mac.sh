#!/usr/bin/env bash
set -euo pipefail

LABEL="com.guitaripod.previewd"
PORT=4300
LISTEN="tailnet"
PASSWORD=""
IDLE_MINUTES=""
DRY_RUN=0
UNINSTALL=0

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUPPORT_DIR="$HOME/Library/Application Support/previewd"
BIN_DIR="$SUPPORT_DIR/bin"
BIN="$BIN_DIR/previewd"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/previewd.log"
SEARCH_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

say() { printf '%s\n' "$*"; }
fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<USAGE
Usage: scripts/install-mac.sh [--port N] [--listen loopback|tailnet|ADDR] [--password PW]
                              [--idle-minutes N] [--dry-run] [--uninstall]
USAGE
}

parse_arguments() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --port) PORT="${2:?--port needs a number}"; shift 2 ;;
      --listen) LISTEN="${2:?--listen needs loopback, tailnet or an address}"; shift 2 ;;
      --password) PASSWORD="${2:?--password needs a value}"; shift 2 ;;
      --idle-minutes) IDLE_MINUTES="${2:?--idle-minutes needs a number}"; shift 2 ;;
      --dry-run) DRY_RUN=1; shift ;;
      --uninstall) UNINSTALL=1; shift ;;
      -h | --help) usage; exit 0 ;;
      *) usage >&2; fail "Unknown option $1." ;;
    esac
  done
  case "$PORT" in '' | *[!0-9]*) fail "--port must be a number." ;; esac
  case "$IDLE_MINUTES" in *[!0-9]*) fail "--idle-minutes must be a number." ;; esac
}

forced_for_dry_run() {
  [ "$DRY_RUN" = 1 ] && [ -n "${PREVIEWD_FORCE_DARWIN:-}" ]
}

check_machine() {
  forced_for_dry_run && return 0
  [ "$(uname -s)" = "Darwin" ] || fail "previewd runs on a Mac, because it needs Xcode and the iOS simulator."
  [ "$(uname -m)" = "arm64" ] || fail "previewd needs an Apple silicon Mac."
}

check_xcode() {
  forced_for_dry_run && return 0
  xcodebuild -version >/dev/null 2>&1 ||
    fail "Xcode is not installed, so install it from the App Store, open it once, and run this again."
}

find_tailscale() {
  local candidate
  for candidate in /usr/local/bin/tailscale /opt/homebrew/bin/tailscale /usr/bin/tailscale \
    /Applications/Tailscale.app/Contents/MacOS/Tailscale; do
    if [ -x "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  command -v tailscale 2>/dev/null || true
}

check_door() {
  [ "$LISTEN" = "loopback" ] && return 0
  [ -n "$PASSWORD" ] && return 0
  [ -n "$(find_tailscale)" ] && return 0
  fail "previewd will not listen beyond this Mac with no password and no Tailscale, so pass --password, install Tailscale and sign in, or use --listen loopback."
}

xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

program_arguments() {
  printf '    <string>%s</string>\n' "$(xml_escape "$BIN")"
  printf '    <string>--port</string>\n    <string>%s</string>\n' "$PORT"
  printf '    <string>--listen</string>\n    <string>%s</string>\n' "$(xml_escape "$LISTEN")"
  if [ -n "$IDLE_MINUTES" ]; then
    printf '    <string>--idle-minutes</string>\n    <string>%s</string>\n' "$IDLE_MINUTES"
  fi
}

environment_variables() {
  printf '    <key>PATH</key><string>%s</string>\n' "$SEARCH_PATH"
  if [ -n "$PASSWORD" ]; then
    printf '    <key>PREVIEWD_PASSWORD</key><string>%s</string>\n' "$(xml_escape "$PASSWORD")"
  fi
}

render_plist() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
$(program_arguments)
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$(xml_escape "$LOG")</string>
  <key>StandardErrorPath</key><string>$(xml_escape "$LOG")</string>
  <key>EnvironmentVariables</key>
  <dict>
$(environment_variables)
  </dict>
</dict>
</plist>
PLIST
}

redacted_plist() {
  render_plist | sed -e 's|\(<key>PREVIEWD_PASSWORD</key><string>\).*\(</string>\)|\1(hidden)\2|'
}

health_host() {
  local cli address
  case "$LISTEN" in
    loopback) printf '127.0.0.1' ;;
    tailnet)
      cli="$(find_tailscale)"
      address=""
      [ -n "$cli" ] && address="$("$cli" ip -4 2>/dev/null | head -n 1 || true)"
      printf '%s' "${address:-127.0.0.1}"
      ;;
    0.0.0.0 | "::") printf '127.0.0.1' ;;
    *) printf '%s' "$LISTEN" ;;
  esac
}

FIREWALL="/usr/libexec/ApplicationFirewall/socketfilterfw"

firewall_is_on() {
  [ -x "$FIREWALL" ] && "$FIREWALL" --getglobalstate 2>/dev/null | grep -qi "enabled"
}

firewall_command() {
  printf 'sudo %s --add "%s" && sudo %s --unblockapp "%s"' "$FIREWALL" "$BIN" "$FIREWALL" "$BIN"
}

allow_through_firewall() {
  [ "$LISTEN" = "loopback" ] && return 0
  firewall_is_on || return 0
  if sudo -n true 2>/dev/null &&
    sudo -n "$FIREWALL" --add "$BIN" >/dev/null 2>&1 &&
    sudo -n "$FIREWALL" --unblockapp "$BIN" >/dev/null 2>&1; then
    say "macOS firewall: previewd is allowed to accept incoming connections"
    return 0
  fi
  say "macOS firewall: previewd cannot accept connections from other devices until it is allowed. Run this once (the build is signed under a fixed identity, so an update keeps the permission):"
  say "  $(firewall_command)"
}

service_target() { printf 'gui/%s/%s' "$(id -u)" "$LABEL"; }

boot_out() {
  launchctl bootout "$(service_target)" 2>/dev/null || true
}

build_binary() {
  say "building previewd (release)"
  (cd "$REPO" && swift build -c release)
}

sign_binary() {
  codesign --force --sign - --identifier "$LABEL" \
    --requirements "=designated => identifier \"$LABEL\"" "$1" >/dev/null 2>&1 ||
    say "could not re-sign the build; macOS will ask to allow it through the firewall again after each update"
}

install_binary() {
  mkdir -p "$BIN_DIR"
  cp "$REPO/.build/release/previewd" "$BIN.new"
  sign_binary "$BIN.new"
  mv -f "$BIN.new" "$BIN"
}

write_plist() {
  mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
  render_plist >"$PLIST"
  chmod 600 "$PLIST"
}

load_service() {
  local attempt
  boot_out
  for attempt in 1 2 3 4 5; do
    if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then
      launchctl kickstart -k "$(service_target)"
      return 0
    fi
    sleep 1
  done
  fail "launchd would not load $LABEL; see $LOG."
}

wait_until_answering() {
  local url="http://$(health_host):$PORT/status" code="" waited=0 credentials=()
  [ -n "$PASSWORD" ] && credentials=(-u "previewd:$PASSWORD")
  while [ "$waited" -lt 20 ]; do
    code="$(curl -sS -o /dev/null -w '%{http_code}' ${credentials[@]+"${credentials[@]}"} "$url" 2>/dev/null || true)"
    case "$code" in 2?? | 401) return 0 ;; esac
    sleep 1
    waited=$((waited + 1))
  done
  fail "previewd did not answer within 20 seconds; the log is $LOG."
}

report_running() {
  "$BIN" version | sed -e 's/$/ is running/'
}

describe_install() {
  say "would build previewd in $REPO (swift build -c release)"
  say "would copy .build/release/previewd to $BIN"
  if [ "$LISTEN" != "loopback" ] && firewall_is_on; then
    say "would allow $BIN through the macOS firewall: $(firewall_command)"
  fi
  say "would write $PLIST:"
  redacted_plist
  say "would run: launchctl bootout $(service_target) (errors ignored)"
  say "would run: launchctl bootstrap gui/$(id -u) $PLIST"
  say "would run: launchctl kickstart -k $(service_target)"
  say "would wait up to 20 s for http://$(health_host):$PORT/status"
}

describe_uninstall() {
  say "would run: launchctl bootout $(service_target) (errors ignored)"
  say "would remove $PLIST"
  say "would remove $BIN"
  say "would leave $SUPPORT_DIR (sessions, tools and caches) in place"
}

uninstall() {
  boot_out
  rm -f "$PLIST" "$BIN"
  say "previewd is uninstalled; $SUPPORT_DIR is left in place."
}

install() {
  build_binary
  install_binary
  allow_through_firewall
  write_plist
  load_service
  wait_until_answering
  report_running
}

main() {
  parse_arguments "$@"
  check_machine
  if [ "$UNINSTALL" = 1 ]; then
    if [ "$DRY_RUN" = 1 ]; then describe_uninstall; else uninstall; fi
    return 0
  fi
  check_xcode
  check_door
  if [ "$DRY_RUN" = 1 ]; then describe_install; else install; fi
}

main "$@"
