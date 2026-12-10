#!/usr/bin/env bash
set -euo pipefail
umask 022

# Use plain prompts when the terminal cannot display the widgets.
widgets=false
if [[ -t 0 && -t 1 && -t 2 && ${TERM:-dumb} != dumb ]] &&
   /usr/bin/python3 -c 'from rich.panel import Panel; from textual.widgets import Button' 2>/dev/null; then
  widgets=true
fi

message() {
  if [[ $widgets == false ]]; then
    printf '\n%s\n' "$1"
    shift
    printf '%s\n' "$@"
    return
  fi
  /usr/bin/python3 - "$@" <<'PYTHON'
import sys

from rich.console import Console
from rich.padding import Padding
from rich.panel import Panel
from rich.text import Text

body = Text(sys.argv[1], style="bold")
for line in sys.argv[2:]:
    body.append("\n" + line, style="not bold")
panel = Panel(body, title="RoySkill · Hermes Agent", style="white on #17466a")
Console().print(Padding(panel, (1, 1)))
PYTHON
}

fail() { message 'Setup stopped' "$*" >&2; exit 1; }

# Return 0 for the first button, 3 for the second, and a distinct status on cancellation.
choose() {
  local first=$1 second=$2 default=$3 answer
  shift 3
  if [[ $widgets == false ]]; then
    printf '%s\n' "$@" >&2
    local first_key=${first,,} second_key=${second,,}
    first_key=${first_key%%[ ,]*}
    second_key=${second_key%%[ ,]*}
    while read -r -p "$first / $second [$default]: " answer; do
      answer=${answer,,}
      case ${answer:-$default} in
        "${first_key:0:1}"|"$first_key"|"${first,,}") return 0 ;;
        "${second_key:0:1}"|"$second_key"|"${second,,}") return 3 ;;
      esac
      printf 'Choose %s or %s.\n' "$first" "$second" >&2
    done
    return 1
  fi

  # Keep stdin attached to the terminal for Textual, then hand it back to Hermes.
  /usr/bin/python3 /dev/fd/3 "$first" "$second" "$default" "$@" 3<<'PYTHON'
import os
import select
import sys
import termios
import time
import tty

from textual.app import App
from textual.containers import Horizontal, Vertical
from textual.widgets import Button, Static

first, second, default, *lines = sys.argv[1:]


class Choice(App[str]):
    AUTO_FOCUS = "#first" if first.lower().startswith(default) else "#second"
    BINDINGS = [
        ("left", "focus('first')", first),
        ("right", "focus('second')", second),
        ("up", "focus('first')", first),
        ("down", "focus('second')", second),
        ("escape", "quit", "Cancel"),
        ("ctrl+c", "quit", "Cancel"),
    ]
    CSS = """
    Screen { height: auto; background: transparent; }
    Static { height: auto; padding: 1 2; margin: 0 1; background: #17466a; color: white; }
    #actions { dock: bottom; height: auto; margin: 0 1; }
    Button { width: 1fr; min-width: 0; }
    Vertical#actions Button { width: 100%; }
    Button:focus { background: #17659a; text-style: bold reverse; }
    """

    def compose(self):
        yield Static("\n".join([*lines, "", "Click a button, or use the arrow keys and press Enter."]), markup=False)
        # Stack the buttons if either label would be clipped side by side.
        layout = Vertical if os.get_terminal_size().columns < 2 * max(len(first), len(second)) + 8 else Horizontal
        with layout(id="actions"):
            yield Button(first, id="first")
            yield Button(second, id="second")

    def on_button_pressed(self, event: Button.Pressed):
        self.exit(event.button.id)


fd = sys.stdin.fileno()
original = termios.tcgetattr(fd)
try:
    tty.setcbreak(fd, termios.TCSANOW)
    app = Choice()
    answer = app.run(inline=True, inline_no_clear=True)
    # Wait for the terminal to process mouse-off. Pending click reports must not reach
    # the next interactive command. This is the same handoff used by the other skills.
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
finally:
    termios.tcsetattr(fd, termios.TCSANOW, original)
sys.exit(app.return_code or {"first": 0, "second": 3, None: 130}[answer])
PYTHON
}

[[ ${ROYCOMPUTING_IS_HOST:-} == true ]] || fail 'Open Hermes Agent from the workspace dashboard. Setup runs on the computer that owns the workspace.'
[[ $# == 1 || ( $# == 2 && $2 == --session ) ]] ||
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
label=hermes-${uuid##*-}
hostname=$label.$domain
url=https://$hostname

# Reattach to the installer if the workspace terminal is reopened during setup.
if [[ $# == 1 && -t 0 && -t 1 && -t 2 && ${TERM:-dumb} != dumb ]]; then
  exec env -u TMUX tmux -L roy-hermes-setup -f /dev/null new-session -A -s "$label" -c "$PWD" \
    -e "ROYCOMPUTING_IS_HOST=true" -e "ROYCOMPUTING_COMPUTER_DOMAIN=$domain" bash "$0" "$1" --session
fi
if [[ ${2:-} == --session ]]; then
  # Keep the result visible until the user presses Enter or closes the last tab.
  finish_session() {
    exec 9>&-
    tmux set-option -t "$label:" destroy-unattached on
    read -r -p 'Press Enter to return to the computer terminal. ' || true
  }
  trap finish_session EXIT
fi

if [[ $widgets == true ]]; then printf '\033[2J\033[H'; fi
choose 'Yes, set up Hermes' 'No, cancel' no "RoySkill · Hermes Agent" "" \
  "Set up Hermes in workspace $workspace on computer $domain?" \
  'Hermes will run as roy in the workspace. Caddy on the computer will publish the Webapp over HTTPS.' "" \
  "Webapp: $url" 'Register with your Nous Portal account to sign in from a browser and use the agent.' \
  'You can close this tab during setup. Open the Hermes Agent tile again to continue.' || {
  status=$?
  case $status in 3|130) message 'Setup cancelled.'; exit 0 ;; *) exit "$status" ;; esac
}

mkdir -p "$HOME/.cache/roycomputing"
exec 9>"$HOME/.cache/roycomputing/$label.lock"
flock -n 9 || fail "Hermes setup is already running for $workspace."

stage='installing Hermes in the workspace'
trap 'message "Setup stopped while $stage." "Check the message above, then launch this skill again." >&2' ERR

message "1. Install Hermes in $workspace" 'Setup will use your existing Hermes installation or install the stable release.'
hermes=/home/roy/.local/bin/hermes
build_env=()
memory_kib=$(guest cat /proc/meminfo | awk '/^MemTotal:/ {print $2}')
if [[ $memory_kib =~ ^[1-9][0-9]*$ ]] && (( memory_kib <= 4 * 1024 * 1024 )); then
  # Leave room for the desktop and host while uv installs packages and Vite builds the Webapp.
  build_env=(UV_CONCURRENT_DOWNLOADS=2 NODE_OPTIONS=--max-old-space-size=1536 RAYON_NUM_THREADS=1)
fi
as_roy() { guest sudo -Hu roy env "${build_env[@]}" "$hermes" --profile default "$@"; }
model_default=keep
if ! guest test -x "$hermes" || ! as_roy config get terminal.cwd >/dev/null; then
  model_default=choose
  guest sudo -Hu roy env "${build_env[@]}" bash -se <<'INSTALL'
set -eu
script=$(mktemp)
trap 'rm -f -- "$script"' EXIT
curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh -o "$script"
bash "$script" --channel stable --non-interactive
INSTALL
fi
interactive_hermes() {
  incus exec "$target" --project default -t --cwd /home/roy/workspace -- sudo -Hu roy env "${build_env[@]}" "$hermes" --profile default "$@"
}

stage='registering the Webapp with Nous Portal'
message '2. Set up browser sign-in' \
  "Hermes will register $url/auth/callback with Nous Portal. You can choose your model provider separately."
# Hermes reuses its saved OAuth client when the public callback already matches.
if ! as_roy webapp register --public-url "$url"; then
  choose 'Sign in to Nous Portal' 'Stop setup' sign 'Webapp registration did not finish.' \
    'To authorize registration, open the link Hermes gives you in your browser. You can also stop and retry setup later.' || exit 1
  interactive_hermes auth add nous --type oauth --no-browser
  as_roy webapp register --public-url "$url" || fail 'Webapp registration failed. Check the Nous Portal message above.'
fi

stage='selecting a model'
if choose 'Choose a model' 'Keep current settings' "$model_default" '3. Choose a model provider' \
  'Use an existing model configuration, connect a provider now, or run hermes model in the workspace later.'; then
  interactive_hermes model || message 'Model selection did not finish.' 'You can run hermes model in the workspace later.'
else
  status=$?
  [[ $status == 3 ]] || exit "$status"
fi

stage='configuring the gateway Webapp'
message '4. Start the gateway Webapp' 'Setup will prepare the browser interface and enable the Hermes gateway at workspace boot.'
service='hermes-gateway.service'
if ! guest systemctl is-active --quiet "$service" && [[ -n $(guest ss -H -ltn 'sport = :9120') ]]; then
  fail "Another program is using Webapp port 9120 in $workspace. Stop it before running setup again."
fi
# Caddy reaches the IPv4 listener from the Incus bridge address. Trust that
# single proxy so Hermes recognizes HTTPS and the browser's client address.
bridge=$(incus profile device get local:default eth0 network --project default)
bridge_cidr=$(incus network get "local:$bridge" ipv4.address --project default)
trusted_proxies=$(python3 -c 'import ipaddress, json, sys; print(json.dumps([str(ipaddress.IPv4Interface(sys.argv[1]).ip)]))' "$bridge_cidr") ||
  fail "Could not read the host IPv4 address for the Incus bridge $bridge."
as_roy config set dashboard.trusted_proxies "$trusted_proxies"
as_roy config set webapp.host 0.0.0.0
as_roy config set webapp.port 9120
# Use the workspace project directory when Hermes still has its default working directory.
terminal_cwd=$(as_roy config get terminal.cwd)
if [[ $terminal_cwd == "." ]]; then
  as_roy config set terminal.cwd /home/roy/workspace
fi
as_roy webapp --build-only

# Write the system unit as root. The Hermes launcher must always open its dependency store as roy.
guest bash -se -- "$service" "$hermes" <<'SERVICE'
set -eu
unit=/etc/systemd/system/$1
candidate=$(mktemp "${unit}.XXXXXX")
trap 'rm -f "$candidate"' EXIT
user_manager=user@$(id -u roy).service
cat > "$candidate" <<UNIT
[Unit]
Description=Hermes gateway for the workspace
After=network-online.target $user_manager
Wants=network-online.target $user_manager

[Service]
User=roy
WorkingDirectory=/home/roy/workspace
Environment=HOME=/home/roy
Environment=HERMES_HOME=/home/roy/.hermes
Environment=PATH=/home/roy/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=$2 --profile default gateway run --external-supervisor
Restart=always
RestartSec=5
SuccessExitStatus=75
RestartPreventExitStatus=78
KillMode=mixed

[Install]
WantedBy=multi-user.target
UNIT
chmod 644 "$candidate"
mv -fT "$candidate" "$unit"
SERVICE
guest systemctl daemon-reload
guest systemctl enable "$service"
guest systemctl restart "$service"
message 'Waiting for the Webapp to start…' 'Checking the sign-in gate before publishing the site.'
curl --noproxy '*' --retry 90 --retry-connrefused --retry-delay 2 --retry-max-time 180 --max-time 10 -fs \
  -H "Host: $hostname" "http://$workspace.incus:9120/api/status" |
  jq -e '.auth_required == true and (.auth_providers | index("nous") != null)' >/dev/null ||
  fail "Could not reach the Nous-protected Webapp at $workspace.incus:9120. In the workspace, check: sudo journalctl -u $service -n 40"

stage='publishing the Webapp on the computer'
message '5. Publish the Webapp' "Caddy will serve $url using the computer’s wildcard certificate."
sudo bash -se -- "$label" "$hostname" "$workspace" "$uuid" <<'CADDY'
set -euo pipefail
label=$1
hostname=$2
workspace=$3
uuid=$4
dir=/etc/caddy/roycomputing.d
site="$dir/$label.caddy"
owner="# Managed by the Hermes RoySkill for workspace $uuid"

# Use the same directory lock as workspace desktop provisioning.
exec 8<"$dir"
flock 8
scratch=$(mktemp -d "$dir/.hermes-XXXXXXXX")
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
    reverse_proxy $workspace.incus:9120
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

stage='checking public Webapp sign-in'
code=$(curl -sS --retry 5 --retry-connrefused --max-time 5 -o /dev/null -w '%{http_code}' "$url/api/auth/me") ||
  fail "Could not reach $url over HTTPS. On the computer, check: sudo journalctl -u caddy -n 40"
[[ $code == 401 ]] || fail "Expected HTTP 401 for a signed-out request to $url/api/auth/me, received HTTP $code."
# Start the OAuth flow without following it or collecting a browser credential.
curl -fsS --max-time 15 -o /dev/null -w '%{http_code} %{redirect_url}' "$url/auth/login?provider=nous" |
  python3 -c '
import sys
from urllib.parse import parse_qs, urlsplit
code, _, location = sys.stdin.read().partition(" ")
redirect = urlsplit(location)
callback = parse_qs(redirect.query).get("redirect_uri")
sys.exit(0 if code == "302" and redirect.scheme == "https" and redirect.hostname and callback == [sys.argv[1]] else 1)
' "$url/auth/callback" || fail 'The public Webapp did not start Nous sign-in with its registered callback.'

message 'Your Hermes Webapp is ready' "Open $url and sign in with the Nous Portal account you used to register it." \
  'The gateway starts again whenever the workspace starts. You can close this terminal.' \
  'To change your model, run hermes model in the workspace.' \
  "To stop the gateway, run in the workspace: sudo systemctl disable --now $service"
