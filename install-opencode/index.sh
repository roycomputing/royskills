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
    panel = Panel(Text(body), title="RoySkill · OpenCode", style="white on #17466a")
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

[[ ${ROYCOMPUTING_IS_HOST:-} == true ]] || fail 'Launch OpenCode from the workspace dashboard. Setup runs on the computer that owns the workspace.'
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
roy_unique_id=${uuid##*-}
label=opencode-$roy_unique_id
hostname=$label.$domain
url=https://$hostname

confirm "Set up OpenCode in workspace $workspace?" '' \
  "We’ll install OpenCode if needed and start it with the workspace. Your computer will serve OpenCode over HTTPS." \
  '' "You’ll sign in through your RoyComputing workspace dashboard." \
  '' 'Click a button or use the arrow keys and press Enter.' || {
  status=$?
  [[ $status == 3 ]] || exit "$status"
  message 'Setup cancelled.'
  exit 0
}

mkdir -p "$HOME/.cache/roycomputing"
exec 9>"$HOME/.cache/roycomputing/$label.lock"
flock -n 9 || { message 'OpenCode setup is already running.'; exit 1; }
trap 'message "Could not finish setting up OpenCode." "Check the message above and try again." >&2' ERR

message "Starting OpenCode in $workspace…" 'Keep this tab open until your dashboard link appears.'
# Keep the dashboard installation separate from any CLI the user installed.
guest sudo -Hu roy bash -se <<'INSTALL'
set -eu
prefix="$HOME/.local/share/roycomputing/opencode"
if [[ ! -x $prefix/bin/opencode ]]; then
  npm install --global --prefix "$prefix" --no-fund --no-audit @opencode/cli@2
fi
"$prefix/bin/opencode" --version
INSTALL

# OpenCode requires its own password on the workspace network. Keep it stable
# across restarts so Caddy can authenticate to OpenCode on the browser's behalf.
service=roy-opencode.service
password=$(guest bash -se -- "$service" <<'SERVICE'
set -eu
umask 077
unit=/etc/systemd/system/$1
envfile=/etc/roy-opencode.env
if ! systemctl is-active --quiet "$1" && [[ -n $(ss -H -ltn 'sport = :4096') ]]; then
  echo 'Another app is using port 4096. Stop it and try again.' >&2
  exit 1
fi
if [[ ! -e $envfile ]]; then
  secret=$(openssl rand -hex 16)
  printf 'OPENCODE_PASSWORD=%s\n' "$secret" > "$envfile"
fi
candidate=$(mktemp "${unit}.XXXXXX")
trap 'rm -f -- "$candidate"' EXIT
cat > "$candidate" <<'UNIT'
[Unit]
Description=RoyComputing OpenCode dashboard
After=network-online.target
Wants=network-online.target

[Service]
User=roy
WorkingDirectory=/home/roy/workspace
Environment=HOME=/home/roy
Environment=PATH=/home/roy/.local/bin:/usr/local/bin:/usr/bin:/bin
EnvironmentFile=/etc/roy-opencode.env
ExecStart=/home/roy/.local/share/roycomputing/opencode/bin/opencode serve --hostname 0.0.0.0 --port 4096
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
if ! cmp -s "$candidate" "$unit"; then
  chmod 644 "$candidate"
  mv -fT "$candidate" "$unit"
  systemctl daemon-reload
fi
systemctl enable --now "$1" >&2
sed -n 's/^OPENCODE_PASSWORD=//p' "$envfile"
SERVICE
)
[[ $password =~ ^[a-f0-9]{32}$ ]] || { message 'Could not read the dashboard password.'; exit 1; }

api() {
  printf 'user = "opencode:%s"\n' "$password" |
    curl --noproxy '*' -fsS --max-time 15 --config - "$@"
}

# Check OpenCode directly before publishing the site.
private="http://$workspace.incus:4096"
code=$(curl --noproxy '*' -sS --retry 25 --retry-connrefused --retry-delay 1 --retry-max-time 45 \
  --max-time 8 -o /dev/null -w '%{http_code}' "$private/api/info")
[[ $code == 401 ]] || fail 'OpenCode did not require a password on the workspace network.'
api "$private/api/info" | jq -e '.version | startswith("2.")' >/dev/null

message 'Preparing your private dashboard link…'
# Pass the site on stdin to keep the encoded password out of command arguments
# and sudo logs. Only root and Caddy need to read the resulting file.
authorization=$(printf 'opencode:%s' "$password" | base64 -w0)
owner="# Managed by the OpenCode RoySkill for workspace $uuid"
sudo bash -c '
set -euo pipefail
label=$1
owner=$2
dir=/etc/caddy/roycomputing.d
site="$dir/$label.private.caddy"

# Use the same directory lock as workspace desktop provisioning.
exec 8<"$dir"
flock 8
if [[ -e "$dir/$label.caddy" ]]; then
  echo "Another site already uses this hostname." >&2
  exit 1
fi
scratch=$(mktemp -d "$dir/.opencode-XXXXXXXX")
cleanup() { rm -rf -- "$scratch"; }
trap cleanup EXIT
if [[ -e $site ]]; then
  if [[ $(head -n 1 "$site") != "$owner" ]]; then
    echo "Another site already uses $site." >&2
    exit 1
  fi
  cp -p "$site" "$scratch/original"
fi
install -m 640 -g caddy /dev/stdin "$scratch/site"
# Restore the previous route if validation or reload fails or setup is interrupted.
restore_site() {
  if [[ -f $scratch/original ]]; then
    mv -fT "$scratch/original" "$site"
  else
    rm -f "$site"
  fi
  cleanup
}
trap restore_site EXIT
mv -fT "$scratch/site" "$site"
caddy validate --config /etc/caddy/Caddyfile
systemctl reload caddy
trap cleanup EXIT
' bash "$label" "$owner" <<SITE
$owner
$hostname {
    import roy-private $roy_unique_id
    reverse_proxy $workspace.incus:4096 {
        header_up Authorization "Basic $authorization"
        header_down -WWW-Authenticate
    }
}
SITE

# Without a Roy session, Caddy must reject the request without
# prompting the browser for OpenCode credentials.
response=$(curl --noproxy '*' -sS --max-time 15 -o /dev/null \
  -w '%{http_code}%header{www-authenticate}' "$url/api/info")
[[ $response == 401 ]] || fail 'Could not verify RoyComputing sign-in for OpenCode.'

# Reuse the latest workspace conversation or create an empty one without sending a prompt.
session_url() {
  local sessions id
  sessions=$(api "$private/api/session?directory=/home/roy/workspace&archived=false&parentID=null&order=desc&limit=1") || return 1
  if jq -e '.data == []' <<<"$sessions" >/dev/null; then
    id=$(api "$private/api/session" --json '{"location":{"directory":"/home/roy/workspace"}}' |
      jq -er '.data.id') || return 1
  else
    id=$(jq -er '.data[0].id' <<<"$sessions") || return 1
  fi
  [[ $id =~ ^ses_[a-zA-Z0-9_-]+$ ]] || return 1
  printf '%s/?session=%s' "$url" "$id"
}
if link=$(session_url); then
  instructions='Use this link to open your workspace chat. Choose a model marked Free.'
else
  link=$url
  instructions='Open the link and add /home/roy/workspace as a project.'
fi
message 'Your OpenCode dashboard is ready' \
  'Sign in with RoyComputing if prompted.' \
  "$instructions"
printf '\n%s\n\n' "$link"
