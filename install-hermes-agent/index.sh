#!/usr/bin/env bash
set -euo pipefail
umask 022

# Older hosts and redirected sessions can still use the original text prompts.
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
[[ $# == 1 || ( $# == 2 && ( $2 == --session || $2 == --setup ) ) ]] ||
  fail 'The workspace name is missing. Reopen this skill from the workspace dashboard.'
workspace=$(python3 -c '
import json, re, sys
name = json.loads(sys.argv[1])["workspaceName"]
if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", name):
    sys.exit(1)
print(name)
' "$1" 2>/dev/null) || fail 'The workspace name is invalid. Reopen this skill from the workspace dashboard.'
ip=$(python3 -c 'from ipaddress import IPv4Address; import sys; print(IPv4Address(sys.argv[1]))' "${ROYCOMPUTING_IPV4:-}" 2>/dev/null) ||
  fail 'The public IPv4 address is missing or invalid. Reopen the terminal from the dashboard.'
url="https://$ip/hermes/$workspace/"
target="local:$workspace"

# The SSH tab is disposable. Keep the installer and its interactive prompts in
# one host-side terminal per workspace, and reattach on the next tile launch.
if [[ $# == 1 && -t 0 && -t 1 && -t 2 && ${TERM:-dumb} != dumb ]]; then
  exec env -u TMUX tmux -L roy-hermes-setup -f /dev/null new-session -A -s "$workspace" -c "$PWD" \
    -e "ROYCOMPUTING_IS_HOST=true" -e "ROYCOMPUTING_IPV4=$ip" bash "$0" "$1" --session
fi

if [[ ${2:-} != --setup ]]; then
  lock=/run/lock/roycomputing-hermes-$workspace.lock
  # Older versions used the same file for workspace "caddy" and host configuration.
  if [[ $workspace == caddy ]]; then lock=/run/lock/roycomputing-hermes.workspace-caddy.lock; fi
  installer=(flock --nonblock --conflict-exit-code 75 --close "$lock" bash "$0" "$1" --setup)
  if (( EUID != 0 )); then
    installer=(sudo '--preserve-env=ROYCOMPUTING_IS_HOST,ROYCOMPUTING_IPV4' -- "${installer[@]}")
  fi
  status=0
  "${installer[@]}" || status=$?
  if (( status == 75 )); then
    message 'Setup is busy' "An earlier Hermes setup still holds this workspace’s lock. On the host, run: sudo fuser -v $lock" >&2
  fi
  if [[ ${2:-} == --session ]]; then
    # Keep the result readable until the last tab closes or the user presses Enter.
    tmux set-option -t "$workspace:" destroy-unattached on
    read -r -p 'Press Enter to return to the computer terminal. ' || true
  fi
  exit "$status"
fi
guest() { incus exec "$target" --project default -T --cwd /home/roy -- "$@"; }
guest true || fail "Could not reach $workspace. Start the workspace from the dashboard, then try again."

if [[ $widgets == true ]]; then printf '\033[2J\033[H'; fi
choose 'Yes, set up Hermes' 'No, cancel' no "RoySkill · Hermes Agent" "" \
  "Set up Hermes in workspace $workspace on computer $ip?" \
  'You can sign in to a model provider here. Caddy will serve your dashboard over HTTPS.' "" \
  "Dashboard: $url" 'Anyone with the dashboard login can use your agent.' \
  'You can close this tab during setup. Open the Hermes Agent tile again to continue.' || {
  status=$?
  case $status in 3|130) message 'Setup cancelled.'; exit 0 ;; *) exit "$status" ;; esac
}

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

stage='configuring HTTPS on the computer'
message "3. Set up HTTPS on $ip" 'Caddy will request a certificate for this computer and forward dashboard traffic to the workspace.'
socket_dir=/var/lib/roycomputing/hermes
socket="$socket_dir/$workspace.sock"
configure_caddy() (
  version=$(caddy version 2>/dev/null | awk '{print $1}') || version=''
  if [[ -z $version ]] || ! dpkg --compare-versions "${version#v}" ge 2.11.0; then
    echo 'Installing a current stable Caddy with support for public IP certificates…'
    export DEBIAN_FRONTEND=noninteractive
    if ! grep -qs 'dl.cloudsmith.io/public/caddy/stable' /etc/apt/sources.list /etc/apt/sources.list.d/*; then
      install -d -m 755 /etc/apt/keyrings
      local_key=$(mktemp)
      curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key -o "$local_key"
      install -m 644 "$local_key" /etc/apt/keyrings/roycomputing-caddy.asc
      rm -f "$local_key"
      echo 'deb [signed-by=/etc/apt/keyrings/roycomputing-caddy.asc] https://dl.cloudsmith.io/public/caddy/stable/deb/debian any-version main' > /etc/apt/sources.list.d/roycomputing-caddy.list
    fi
    apt-get update
    apt-get install -y -o Dpkg::Options::=--force-confold caddy
    version=$(caddy version | awk '{print $1}')
    dpkg --compare-versions "${version#v}" ge 2.11.0 ||
      fail 'Caddy 2.11 or newer is required for public IP certificates. Check which caddy binary the service uses.'
  fi

  main=$(realpath /etc/caddy/Caddyfile)
  site=/etc/caddy/roycomputing/hermes.caddy
  [[ -f $main ]] || fail "Could not find Caddy’s service configuration at $main."
  install -d -m 755 /etc/caddy/roycomputing "$socket_dir"
  # Host provisioning can create the parent as root:root 0700. Give only Caddy
  # permission to traverse it to reach its socket, without granting directory listing.
  # Ubuntu's external test -x can miss access granted by a named-user ACL.
  if ! sudo -u caddy sh -c 'cd "$1"' sh "${socket_dir%/*}" 2>/dev/null; then
    if ! command -v setfacl >/dev/null; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends acl
    fi
    setfacl -m u:caddy:--x "${socket_dir%/*}"
  fi
  scratch=$(mktemp -d /etc/caddy/.hermes-XXXXXXXX)
  trap 'rm -rf -- "$scratch"' EXIT
  cat > "$scratch/https" <<EOF
# Managed by the RoyComputing Hermes Agent skill.
https://$ip {
	tls {
		issuer acme {
			dir https://acme-v02.api.letsencrypt.org/directory
			profile shortlived
		}
	}
EOF
  # Hermes loads some Chat assets from /assets/ even when served under a prefix.
  cat > "$scratch/chat-assets" <<'EOF'
	@hermesAssets {
		method GET HEAD
		path_regexp asset ^/assets/([A-Za-z0-9_-][A-Za-z0-9._-]*[.](js|css))$
		header Referer https://{hostport}/hermes/*
		header_regexp dashboard Referer ^https://[^/]+/hermes/([A-Za-z][A-Za-z0-9-]{0,62})/
	}
	handle @hermesAssets {
		header Cache-Control no-store
		header Vary Referer
		redir * /hermes/{re.dashboard.1}/assets/{re.asset.1} 307
	}
EOF
  cat > "$scratch/workspace" <<EOF
	@workspace path_regexp workspace ^/hermes/([A-Za-z][A-Za-z0-9-]{0,62})/
	handle @workspace {
		uri strip_prefix /hermes/{re.workspace.1}
		reverse_proxy unix/$socket_dir/{re.workspace.1}.sock {
			header_up X-Forwarded-Prefix /hermes/{re.workspace.1}
		}
	}
	respond 404
}
EOF
  cat "$scratch/https" "$scratch/chat-assets" "$scratch/workspace" > "$scratch/site"
  if [[ -e $site ]] && ! cmp -s "$scratch/site" "$site"; then
    cat "$scratch/https" "$scratch/workspace" > "$scratch/previous-site"
    cmp -s "$scratch/previous-site" "$site" ||
      fail "The Hermes site file $site already contains different settings. Review it before running setup again."
    cp -p "$site" "$scratch/backup-site"
  fi
  cp -p "$main" "$scratch/original"
  new_site=false
  changed_main=false
  # shellcheck disable=SC2329 # Invoked by the EXIT trap on validation or reload failure.
  restore() {
    if [[ $changed_main == true ]]; then cp -p "$scratch/original" "$main"; fi
    if [[ -f $scratch/backup-site ]]; then mv -fT "$scratch/backup-site" "$site"; fi
    if [[ $new_site == true ]]; then rm -f "$site"; fi
    rm -rf -- "$scratch"
  }
  trap 'restore' EXIT
  if [[ ! -e $site || -f $scratch/backup-site ]]; then
    if [[ ! -e $site ]]; then new_site=true; fi
    chmod 644 "$scratch/site"
    mv -fT "$scratch/site" "$site"
  fi
  if ! grep -Fxq "import $site" "$main"; then
    # Place the candidate next to Caddyfile so existing relative imports still resolve.
    candidate=$(mktemp /etc/caddy/.hermes-candidate-XXXXXXXX)
    cp -p "$main" "$candidate"
    printf '\nimport %s\n' "$site" >> "$candidate"
    if ! caddy validate --config "$candidate" --adapter caddyfile; then
      rm -f "$candidate"
      fail "Caddy could not combine the Hermes site with $main. See the conflict above."
    fi
    changed_main=true
    mv -fT "$candidate" "$main"
  else
    caddy validate --config "$main" --adapter caddyfile
  fi
  systemctl enable caddy
  if systemctl is-active --quiet caddy; then
    systemctl reload caddy || fail 'Caddy could not reload. Check its messages with: sudo journalctl -u caddy -n 40'
  else
    systemctl start caddy || fail 'Caddy could not start. Check whether ports 80 or 443 are in use with: sudo ss -ltnp'
  fi
  trap 'rm -rf -- "$scratch"' EXIT
)
(
  # Serialize host configuration without passing its lock to package scripts or services.
  exec 8>/run/lock/roycomputing-hermes-caddy.lock
  flock 8
  configure_caddy 8>&-
)

stage='starting the password-protected dashboard'
message '4. Start the dashboard' 'Hermes will run as a workspace service. Setup checks the password and the public HTTPS address before showing your login.'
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
Environment=HERMES_DASHBOARD_PUBLIC_URL=${url%/}
ExecStart=$hermes dashboard --no-open --host 127.0.0.1 --port 9119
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
guest curl --retry 30 --retry-connrefused --retry-delay 2 --max-time 5 -fs \
  -H "Host: $ip" http://127.0.0.1:9119/api/status |
  jq -e '.auth_required == true and (.auth_providers | index("basic") != null)' >/dev/null ||
  fail "Hermes is not ready for password sign-in. In the workspace terminal, run: sudo journalctl -u $service -n 40"

# A host-only socket follows the Incus instance across reboots and DHCP changes.
device=roycomputing-hermes
gid=$(getent group caddy | cut -d: -f3)
devices=$(incus query "local:/1.0/instances/$workspace?project=default" | jq -e .expanded_devices)
existing=$(jq -r --arg d "$device" '.[$d].listen // empty' <<< "$devices")
if jq -e --arg d "$device" 'has($d)' <<< "$devices" >/dev/null; then
  jq -e --arg d "$device" --arg g "$gid" \
    '.[$d] | .type == "proxy" and .connect == "tcp:127.0.0.1:9119" and .bind == "host" and .gid == $g and .mode == "0660"' \
    <<< "$devices" >/dev/null && [[ $existing == "unix:$socket_dir/"*.sock ]] ||
    fail "The Incus device $device already has different settings. Review it on the computer before running setup again."
  if [[ $existing != "unix:$socket" ]]; then
    # Incus keeps the device on workspace rename. Move its managed socket to the new URL.
    [[ ! -e $socket ]] || fail "The host socket for $workspace is already in use."
    incus config device set "$target" "$device" --project default "listen=unix:$socket"
  fi
else
  [[ ! -e $socket ]] || fail "The host socket for $workspace is already in use."
  incus config device add "$target" "$device" proxy --project default \
    bind=host "listen=unix:$socket" connect=tcp:127.0.0.1:9119 "gid=$gid" mode=0660
fi

stage='checking the workspace connection from Caddy'
echo 'Hermes is ready inside your workspace. Checking that your computer can reach it…'
socket_code=$(sudo -u caddy curl -s --noproxy '*' --unix-socket "$socket" --max-time 4 \
  --retry 3 --retry-delay 1 --retry-connrefused -o /dev/null -w '%{http_code}' \
  -H "Host: $ip" http://localhost/api/auth/me) ||
  fail "Hermes answered inside $workspace, but the caddy user could not reach its socket. Check the path on the computer with: sudo namei -l $socket"
[[ $socket_code == 401 ]] || fail "The workspace socket returned HTTP $socket_code. Expected HTTP 401 from Hermes for a signed-out request."

stage='checking the public dashboard'
message 'Waiting for your secure dashboard connection…' \
  'The first HTTPS certificate can take a few minutes. You can leave this terminal open while setup checks.'
ready=false
for ((attempt=0; attempt<60; attempt++)); do
  code=$(curl -s --max-time 4 -o /dev/null -w '%{http_code}' "${url}api/auth/me") || code=000
  if [[ $code == 401 ]]; then ready=true; break; fi
  if (( attempt == 9 )); then echo 'Still waiting for the dashboard to answer over HTTPS. Setup is retrying automatically…'; fi
  sleep 2
done
if [[ $ready != true ]]; then
  if [[ $code == 000 ]]; then
    # Show curl's TLS or connection error once, after the quiet certificate retries.
    curl -sS --max-time 4 -o /dev/null "${url}api/auth/me" || true
    fail "The workspace socket is working, but HTTPS did not complete at $url. Check ports 80 and 443 and the certificate messages: sudo journalctl -u caddy -n 40"
  fi
  fail "The workspace socket is working, but Caddy returned HTTP $code at ${url}api/auth/me. Expected HTTP 401. Check: sudo journalctl -u caddy -n 40"
fi
guest cat "$login" | curl -fsS --max-time 15 --json @- "${url}auth/password-login" | jq -e '.ok == true' >/dev/null ||
  fail 'HTTPS is ready, but Hermes did not accept the saved dashboard login. Check the dashboard credentials in the workspace.'

message 'Your Hermes dashboard is ready' 'Open the URL below in your browser and sign in. Save these details in your password manager.'
printf 'URL:      %s\n' "$url"
guest jq -r '"Username: " + .username, "Password: " + .password' "$login"
message 'You can close this terminal.' 'The dashboard starts again whenever the workspace starts.' \
  'To set up or change your model later, open the workspace terminal and run: hermes model' \
  "To stop the dashboard, run in the workspace: sudo systemctl disable --now $service"
