#!/usr/bin/env bash
set -euo pipefail

if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then
  printf '\033[2J\033[H'
fi

# Rich (supplied with Textual) prints static panels without requesting terminal input.
message() {
  /usr/bin/python3 - "$@" <<'PYTHON'
import sys

from rich.console import Console
from rich.padding import Padding
from rich.panel import Panel
from rich.text import Text

body = "\n".join(sys.argv[1:])
console = Console()
if console.is_terminal and not console.is_dumb_terminal:
    panel = Panel(Text(body), title="RoySkill · OpenClaw", style="white on #17466a")
    console.print(Padding(panel, (1, 1)))
else:
    print(body)
PYTHON
}

# Feed Python its source on fd 3 so Textual can read keys and clicks from stdin.
confirm() {
  /usr/bin/python3 /dev/fd/3 "$@" 3<<'PYTHON'
import os
import select
import sys
import termios
import time
import tty

from textual.app import App
from textual.containers import Horizontal
from textual.widgets import Button, Static


class Confirmation(App[bool]):
    AUTO_FOCUS = "#no"
    BINDINGS = [
        ("left", "focus('yes')", "Yes"),
        ("right", "focus('no')", "No"),
        ("escape", "quit", "Cancel"),
        ("ctrl+c", "quit", "Cancel"),
    ]
    CSS = """
    Screen { height: auto; background: transparent; }
    Static { height: auto; padding: 1 2; margin: 0 1; background: #17466a; color: white; }
    Horizontal { dock: bottom; height: 3; margin: 0 1; }
    Button { width: 1fr; min-width: 0; }
    Button:focus { background: #17659a; text-style: bold reverse; }
    """

    def compose(self):
        yield Static("\n".join(sys.argv[1:]), markup=False)
        with Horizontal():
            yield Button("Set up", id="yes")
            yield Button("Cancel", id="no")

    def on_button_pressed(self, event: Button.Pressed):
        self.exit(event.button.id == "yes")


def finish_terminal_input(fd):
    # The terminal processes this status query after Textual's mouse-off sequence.
    # Its reply follows any in-flight input reports on the same SSH stream.
    sys.stderr.write("\x1b[5n")
    sys.stderr.flush()
    deadline = time.monotonic() + 2
    tail = b""
    while not tail.endswith(b"\x1b[0n"):
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            break
        byte = os.read(fd, 1)
        if not byte:
            break
        tail = tail[-3:] + byte


if not (sys.stdin.isatty() and sys.stdout.isatty() and sys.stderr.isatty()):
    sys.exit("Open this skill in an interactive terminal to confirm installation.")

fd = sys.stdin.fileno()
original = termios.tcgetattr(fd)
try:
    # Keep echo off across Textual's shutdown until the terminal has replied.
    tty.setcbreak(fd, termios.TCSANOW)
    app = Confirmation()
    answer = app.run(inline=True, inline_no_clear=True)
    finish_terminal_input(fd)
finally:
    termios.tcsetattr(fd, termios.TCSANOW, original)

if app.return_code:
    sys.exit(app.return_code)
if answer is not True:
    sys.exit(3)
PYTHON
}

fail() { message "Setup stopped" "$*" >&2; exit 1; }

[[ ${ROYCOMPUTING_IS_HOST:-} == true ]] || fail 'Launch OpenClaw from the workspace dashboard. Setup runs on the computer that owns the workspace.'
[[ $# == 1 ]] ||
  fail 'The workspace name is missing. Reopen this skill from the workspace dashboard.'
workspace=$(python3 -c '
import json, re, sys
name = json.loads(sys.argv[1])["workspaceName"]
if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", name):
    sys.exit(1)
print(name)
' "$1" 2>/dev/null) || fail 'The workspace name is invalid. Reopen this skill from the workspace dashboard.'
domain=${ROYCOMPUTING_COMPUTER_DOMAIN:-}
[[ $domain =~ ^[a-z0-9]{7}\.(test\.)?roycomputing\.net$ ]] || fail 'The computer domain is missing or invalid. Reopen the terminal from the dashboard.'
target="local:$workspace"
guest() { incus exec "$target" --project default -T --cwd /home/roy -- "$@"; }
guest true || fail "Could not reach $workspace. Start the workspace from the dashboard, then try again."
uuid=$(incus config get "$target" volatile.uuid --project default)
[[ $uuid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || fail "Could not read a valid Incus UUID for $workspace."
label=openclaw-${uuid##*-}
hostname=$label.$domain
url=https://$hostname

confirm "Set up OpenClaw in workspace $workspace?" '' \
  "OpenClaw will start with this workspace and can see and control its desktop. Your computer will share the dashboard over HTTPS." \
  '' "Anyone with access can control your workspace. Keep the link and login private." \
  '' 'Click a button or use the arrow keys and press Enter.' || {
  status=$?
  [[ $status == 3 ]] || exit "$status"
  message 'Setup cancelled.'
  exit 0
}

mkdir -p "$HOME/.cache/roycomputing"
exec 9>"$HOME/.cache/roycomputing/$label.lock"
flock -n 9 || fail "OpenClaw setup is already running for $workspace."
trap 'message "Could not finish setting up OpenClaw." "Check the message above and try again." >&2' ERR

message "Preparing OpenClaw in $workspace…" 'Keep this tab open until your dashboard link appears.'
# The workspace starts roy's systemd user manager at boot. Incus exec needs its bus address.
runtime=/run/user/$(guest id -u roy)
as_roy=(sudo -Hu roy env "XDG_RUNTIME_DIR=$runtime" "DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus"
  PATH=/home/roy/.local/bin:/usr/local/bin:/usr/bin:/bin)
claw() { guest "${as_roy[@]}" openclaw "$@"; }
user_service() { guest "${as_roy[@]}" systemctl --user "$@"; }
# Ubuntu's sh returns 127 for a missing command, which Incus reports as an execution error.
if ! guest "${as_roy[@]}" sh -c 'command -v openclaw || exit 1' >/dev/null; then
  message 'Installing OpenClaw…' 'This can take a few minutes.'
  guest "${as_roy[@]}" npm install --global --prefix /home/roy/.local --no-fund --no-audit openclaw@latest
fi

active=false
if user_service is-active --quiet openclaw-gateway.service; then
  active=true
elif [[ -n $(guest ss -H -ltn 'sport = :18789') ]]; then
  fail "Another app is using port 18789 in $workspace. Stop it and try again."
fi
if ! guest test -s /home/roy/.openclaw/openclaw.json; then
  message 'Choose a model in OpenClaw' 'Choose one that understands images to ask about your screen.'
  incus exec "$target" --project default -t --cwd /home/roy -- "${as_roy[@]}" openclaw onboard \
    --flow quickstart --no-install-daemon --skip-health --skip-ui --skip-hooks --skip-skills --skip-search
fi

message 'Connecting your workspace desktop…'
if ! guest test -x /usr/bin/X0tigervnc || ! guest test -x /usr/bin/tigervncpasswd; then
  guest apt-get update -qq
  guest env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends tigervnc-scraping-server tigervnc-tools
fi

# Share the existing KasmVNC display over authenticated, loopback-only RFB.
# The viewer cannot inject input or exchange clipboard data. CUA handles actions.
guest "${as_roy[@]}" bash -se <<'DESKTOP'
set -euo pipefail
umask 077
units=$HOME/.config/systemd/user
dropin=$units/openclaw-gateway.service.d
private=$HOME/.local/share/roycomputing/openclaw-desktop
mkdir -p "$dropin" "$private"
# Classic VNC authentication uses exactly eight characters. OpenClaw reads
# plain text and TigerVNC reads the encoded form of the same password.
if [[ ! -s $private/password ]]; then
  openssl rand -base64 6 > "$private/password"
fi
tigervncpasswd -f < "$private/password" > "$private/passwd.tmp"
mv -fT "$private/passwd.tmp" "$private/passwd"

cat > "$dropin/roy-desktop.conf" <<'UNIT'
[Unit]
Wants=openclaw-desktop.service
After=kasmvncserver@:1.service

[Service]
Environment=DISPLAY=:1
Environment=XAUTHORITY=%h/.Xauthority
Environment=XDG_SESSION_TYPE=x11
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=%t/bus
UNIT

# Only the gateway pulls in this unit. Stop it on loss of either service,
# including a gateway crash, and propagate explicit restart jobs.
cat > "$units/openclaw-desktop.service" <<'UNIT'
[Unit]
Description=OpenClaw view of the workspace desktop
BindsTo=openclaw-gateway.service kasmvncserver@:1.service
PartOf=openclaw-gateway.service kasmvncserver@:1.service
After=openclaw-gateway.service kasmvncserver@:1.service

[Service]
Type=exec
Environment=XAUTHORITY=%h/.Xauthority
ExecStart=/usr/bin/X0tigervnc -display :1 -localhost -interface 127.0.0.1 -rfbport 15901 \
    -SecurityTypes VncAuth -PasswordFile %h/.local/share/roycomputing/openclaw-desktop/passwd \
    -AcceptKeyEvents=0 -AcceptPointerEvents=0 -AcceptSetDesktopSize=0 -AcceptCutText=0 -SendCutText=0
Restart=always
RestartSec=3
UNIT
systemctl --user daemon-reload

# OpenClaw loads local tool conventions from the agent's default workspace.
notes=$HOME/.openclaw/workspace/AGENTS.md
note='This RoyComputing workspace has a desktop on DISPLAY=:1.'
if ! grep -Fqx "$note" "$notes"; then
  printf '\n%s\n' "$note" >> "$notes"
fi
DESKTOP

message 'Starting your dashboard…' 'This can take a few minutes.'
# Caddy connects from the Incus bridge. Trust that address alone for forwarded client IPs.
bridge=$(incus profile device get local:default eth0 network --project default)
cidr=$(incus network get "local:$bridge" ipv4.address --project default)
proxy=$(python3 -c 'import ipaddress, sys; print(ipaddress.IPv4Interface(sys.argv[1]).ip)' "$cidr")
settings=$(jq -n --arg url "$url" --arg proxy "$proxy" '{
  mode: "local", bind: "lan", port: 18789, publicOrigin: $url, trustedProxies: [$proxy],
  auth: {mode: "token", allowTailscale: false, rateLimit: {maxAttempts: 10, windowMs: 60000, lockoutMs: 300000}},
  controlUi: {enabled: true, allowedOrigins: [$url], dangerouslyAllowHostHeaderOriginFallback: false,
              dangerouslyDisableDeviceAuth: false}
}')
current=$(claw config get gateway --json)
jq -e '(.mode // "local") == "local" and (.auth.mode // "token") == "token" and
  (.port // 18789) == 18789 and (.tls.enabled != true) and (.tailscale.mode // "off") == "off"' \
  <<<"$current" >/dev/null || fail 'This workspace has custom OpenClaw gateway settings. Use a workspace with the default local gateway.'
# OpenClaw skips the write when the effective settings already match.
jq -n --argjson gateway "$settings" '{
  gateway: $gateway,
  desktop: {host: {enabled: true, managed: false, port: 15901,
    passwordFile: "/home/roy/.local/share/roycomputing/openclaw-desktop/password"}},
  plugins: {entries: {"cua-computer": {enabled: true}}}
}' | claw config patch --stdin
if [[ $active == false ]]; then
  claw gateway install
  claw gateway start
elif ! jq -e --argjson settings "$settings" '. == (. * $settings)' <<<"$current" >/dev/null; then
  claw gateway restart
fi
curl --noproxy '*' -fsS --retry 90 --retry-connrefused --retry-delay 2 --retry-max-time 180 --max-time 10 \
  "http://$workspace.incus:18789/readyz" | jq -e '.ready == true' >/dev/null ||
  fail 'OpenClaw did not start. Run openclaw gateway status in your workspace to check it.'

message 'Checking your desktop connection…'
user_service start openclaw-desktop.service ||
  fail 'The desktop viewer could not start. Check that the workspace desktop is running and try again.'
claw doctor --lint --only core/doctor/host-desktop --only cua-computer/driver-artifacts |
  jq -e '.ok and .checksRun >= 2' >/dev/null ||
  fail 'OpenClaw could not connect to the desktop. Check the workspace desktop and try again.'
claw gateway call computer.status --params '{"probe":true}' --timeout 70000 --json |
  jq -e '.available and (.computerUse.actions | index("screenshot") != null)' >/dev/null ||
  fail 'OpenClaw could not see the screen. Try again after the workspace desktop starts.'

message 'Preparing your private dashboard link…'
# Keep the computer's login independent of OpenClaw's per-browser pairing.
login_dir=$HOME/.local/share/roycomputing
(umask 077; mkdir -p "$login_dir")
login=$login_dir/$label.password
if [[ ! -e $login ]]; then
  (umask 077; openssl rand -hex 16 > "$login")
fi
password=$(<"$login")
[[ $password =~ ^[a-f0-9]{32}$ ]] || fail 'Could not read the dashboard password.'
hash=$(printf '%s\n' "$password" | caddy hash-password)
sudo bash -se -- "$label" "$hostname" "$workspace" "$uuid" "$hash" <<'CADDY'
set -euo pipefail
label=$1
hostname=$2
workspace=$3
uuid=$4
dir=/etc/caddy/roycomputing.d
site="$dir/$label.caddy"
owner="# Managed by the OpenClaw RoySkill for workspace $uuid"

# Use the same directory lock as workspace desktop provisioning.
exec 8<"$dir"
flock 8
scratch=$(mktemp -d "$dir/.openclaw-XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
if [[ -e $site ]]; then
  if [[ $(head -n 1 "$site") != "$owner" ]]; then
    echo "Another site already uses $site." >&2
    exit 1
  fi
  cp -p "$site" "$scratch/original"
fi
cat > "$scratch/site" <<SITE
$owner
$hostname {
    basic_auth {
        openclaw $5
    }
    reverse_proxy $workspace.incus:18789 {
        header_up -Authorization
    }
}
SITE
chmod 644 "$scratch/site"
# Restore the previous route if validation or reload fails or setup is interrupted.
restore_site() {
  if [[ -f $scratch/original ]]; then
    mv -fT "$scratch/original" "$site"
  else
    rm -f "$site"
  fi
  rm -rf -- "$scratch"
}
trap restore_site EXIT
mv -fT "$scratch/site" "$site"
caddy validate --config /etc/caddy/Caddyfile
systemctl reload caddy
trap 'rm -rf -- "$scratch"' EXIT
CADDY

code=$(curl --noproxy '*' -sS --max-time 10 -o /dev/null -w '%{http_code}' "$url/")
[[ $code == 401 ]] || fail 'The dashboard did not ask for a login. Setup stopped.'
printf 'user = "openclaw:%s"\n' "$password" |
  curl --noproxy '*' -fsS --max-time 15 --config - "$url/readyz" |
  jq -e '.ready == true' >/dev/null || fail 'The dashboard is still starting. Try again in a moment.'

# Retarget only the two loopback destinations in OpenClaw's single-use browser handoff.
# Keep credentials out of process arguments, HTTP requests and proxy logs.
link=$(claw dashboard --json --browser-only | python3 -c '
import json, sys
from urllib.parse import parse_qs, urlencode, urlsplit

data = json.load(sys.stdin)
local = urlsplit(data["browserUrl"])
fragment = parse_qs(local.fragment, keep_blank_values=True)
if data.get("tokenIncluded") is not False or not fragment.get("bootstrapToken"):
    sys.exit("OpenClaw did not provide a one-time link.")
host = sys.argv[1]
fragment["gatewayUrl"] = ["wss://" + host]
print("https://" + host + local.path + "#" + urlencode(fragment, doseq=True))
' "$hostname")

message 'Your OpenClaw dashboard is ready' \
  'Open the private link within 10 minutes and sign in. Bookmark the page after it opens.' \
  'To see your screen, open Panels → Desktop and choose This computer.' \
  'For a new link, run this setup again.'
printf '\n%s\n\nUsername: openclaw\nPassword: %s\n\n' "$link" "$password"
