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
  'Hermes will run as roy in the workspace. Caddy on the computer will publish the dashboard over HTTPS.' "" \
  "Dashboard: $url" 'Anyone with the dashboard login can use your agent.' \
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
if ! guest test -x "$hermes"; then
  guest sudo -Hu roy bash -se <<'INSTALL'
set -eu
script=$(mktemp)
trap 'rm -f -- "$script"' EXIT
curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh -o "$script"
bash "$script" --channel stable --non-interactive
INSTALL
fi
guest sudo -Hu roy "$hermes" dashboard password --help >/dev/null ||
  fail 'This Hermes installation needs an update. Run hermes update as roy in the workspace, then launch setup again.'

while true; do
  message '2. Connect your model subscription' \
    'Choose your provider in the Hermes menu. If it gives you a link or device code, open the link in your own browser. Then choose a model.'
  if incus exec "$target" --project default -t --cwd /home/roy/workspace -- sudo -Hu roy "$hermes" model; then
    # The picker can also return success after the user backs out of a provider flow.
    provider_message='You can finish setup now and change your provider later with hermes model.'
    continue_label='Continue to dashboard setup'
  else
    provider_message='Hermes did not finish signing in. You can try again now or connect your provider later.'
    continue_label='Continue without signing in'
  fi
  if choose "$continue_label" 'Retry sign-in' continue 'Model provider sign-in' "" "$provider_message"; then
    break
  else
    status=$?
    [[ $status == 3 ]] || exit "$status"
  fi
done

stage='starting the password-protected dashboard'
message '3. Start the dashboard' 'Hermes will run as a workspace service. Setup checks the password and the public HTTPS address before showing your login.'
service=roycomputing-hermes.service
if ! guest systemctl is-active --quiet "$service" && [[ -n $(guest ss -H -ltn 'sport = :9119') ]]; then
  fail "Another program is using dashboard port 9119 in $workspace. Stop it before running setup again."
fi
login=/var/lib/roycomputing/hermes/login.json
guest bash -se -- "$login" "$hermes" <<'GUEST'
set -euo pipefail
login=$1
hermes=$2
if [[ ! -f $login ]]; then
  umask 077
  install -d -m 700 "$(dirname "$login")"
  temp=$(mktemp "$login.XXXXXXXX")
  trap 'rm -f "$temp"' EXIT
  python3 -c 'import json, secrets; print(json.dumps({"provider": "basic", "username": "roy-" + secrets.token_hex(4), "password": secrets.token_urlsafe(24)}))' > "$temp"
  jq -r .password "$temp" | sudo -Hu roy "$hermes" dashboard password --username "$(jq -r .username "$temp")" --password-stdin
  mv "$temp" "$login"
fi
GUEST

guest tee "/etc/systemd/system/$service" >/dev/null <<EOF
[Unit]
Description=RoyComputing Hermes workspace dashboard
After=network.target

[Service]
User=roy
WorkingDirectory=/home/roy/workspace
Environment=HOME=/home/roy
Environment=PATH=/home/roy/.local/bin:/usr/local/bin:/usr/bin:/bin
Environment=HERMES_DASHBOARD_PUBLIC_URL=$url
ExecStart=$hermes dashboard --no-open --host 0.0.0.0 --port 9119
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
guest systemctl daemon-reload
guest systemctl enable "$service"
guest systemctl restart "$service"
message 'Waiting for Hermes to start…' \
  'Setup will keep checking until the dashboard is ready for you to sign in.'
curl --noproxy '*' --retry 30 --retry-connrefused --retry-delay 2 --max-time 5 -fsS \
  -H "Host: $hostname" "http://$workspace.incus:9119/api/status" |
  jq -e '.auth_required == true and (.auth_providers | index("basic") != null)' >/dev/null ||
  fail "Could not reach the password-protected dashboard at $workspace.incus:9119. In the workspace, check: sudo journalctl -u $service -n 40"

stage='publishing the dashboard on the computer'
message '4. Publish the dashboard' "Caddy will serve $url using the computer’s wildcard certificate."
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
    reverse_proxy $workspace.incus:9119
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

stage='checking the public dashboard'
code=$(curl -sS --retry 5 --retry-connrefused --max-time 5 -o /dev/null -w '%{http_code}' "$url/api/auth/me") ||
  fail "Could not reach $url over HTTPS. On the computer, check: sudo journalctl -u caddy -n 40"
[[ $code == 401 ]] || fail "Expected HTTP 401 for a signed-out request to $url/api/auth/me, received HTTP $code."
guest cat "$login" | curl -fsS --max-time 15 --json @- "$url/auth/password-login" | jq -e '.ok == true' >/dev/null ||
  fail 'HTTPS is ready, but Hermes did not accept the saved dashboard login. Check the dashboard credentials in the workspace.'

message 'Your Hermes dashboard is ready' 'Open the URL below in your browser and sign in. Save these details in your password manager.'
printf 'URL:      %s\n' "$url"
guest jq -r '"Username: " + .username, "Password: " + .password' "$login"
message 'You can close this terminal.' 'The dashboard starts again whenever the workspace starts.' \
  'To set up or change your model later, open the workspace terminal and run: hermes model' \
  "To stop the dashboard, run in the workspace: sudo systemctl disable --now $service"
