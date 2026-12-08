#!/usr/bin/env bash
set -euo pipefail
umask 022

# Publish a workspace Openbox desktop through the host's Caddy and Incus.
# The dashboard downloads only this file, so the terminal UI lives here too.

# Use Textual for interactive SSH sessions and plain prompts for redirected input.
widgets=false
if [[ -t 0 && -t 1 && -t 2 && ${TERM:-dumb} != dumb ]] &&
   /usr/bin/python3 -c 'from rich.panel import Panel; from textual.widgets import Button' 2>/dev/null; then
  widgets=true
fi

# Rich panels mark each stage and leave the command output in the terminal.
message() {
  if [[ $widgets == false ]]; then
    printf '\n'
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
panel = Panel(body, title="RoySkill · KasmVNC", style="white on #17466a")
Console().print(Padding(panel, (1, 1)))
PYTHON
}

fail() {
  message 'Setup stopped' "$*" >&2
  exit 1
}

# Feed Python its source on fd 3 so Textual can read keys and clicks from stdin.
confirm() {
  local answer
  if [[ $widgets == false ]]; then
    printf '%s\n' "$@"
    read -r -p 'Continue? [y/N] ' answer || return 1
    case ${answer,,} in
      y|yes) return 0 ;;
      *) return 3 ;;
    esac
  fi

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
        lines = [*sys.argv[1:], "", "Click a button, or use Left and Right, then Enter. Escape cancels."]
        yield Static("\n".join(lines), markup=False)
        with Horizontal():
            yield Button("Yes", id="yes")
            yield Button("No", id="no")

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

# Identify the host and check that the selected workspace is running.
[[ ${ROYCOMPUTING_IS_HOST:-} == true ]] || fail 'Run this skill on the computer host.'

workspace=$(jq -er '.workspaceName | strings' <<< "${1:-}") &&
  [[ $workspace =~ ^[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] ||
  fail 'Pass a workspace name, for example: {"workspaceName":"lab"}'

domain=${ROYCOMPUTING_COMPUTER_DOMAIN:-}
[[ $domain =~ ^[a-z0-9]{7}\.(test\.)?roycomputing\.net$ ]] || fail 'Missing or invalid computer domain.'

target=local:$workspace
guest() {
  incus exec "$target" --project default -T -- "$@"
}
guest true || fail "Start workspace $workspace before running setup."

# Derive a stable public URL from the workspace's Incus UUID.
uuid=$(incus config get "$target" volatile.uuid --project default)
[[ $uuid =~ ^[a-f0-9]{8}- ]] || fail 'Could not read the workspace UUID.'
label=kasmvnc-${uuid%%-*}
url=https://$label.$domain/

# Confirm both the workspace installation and the host route before making changes.
confirm "Set up an Openbox desktop in $workspace?" "" \
  "KasmVNC and Openbox will start as roy whenever this workspace boots." \
  "Caddy on $domain will publish the desktop at $url" || {
  status=$?
  if (( status != 3 )); then exit "$status"; fi
  message 'Setup cancelled.'
  exit 0
}

# Keep two launches from configuring the same desktop at the same time.
exec 9>"/run/lock/roycomputing-$label.lock"
flock -n 9 || fail "Setup is already running for $workspace."

# Install and configure the desktop inside the workspace. The host resumes after WORKSPACE.
message "Setting up the desktop in $workspace" \
  'Installing KasmVNC and Openbox and enabling startup for roy.'
trap 'message "Setup stopped" "See the command output above for details." >&2' ERR

guest bash -se <<'WORKSPACE'
set -euo pipefail
umask 022

# Select the official Ubuntu 26.04 package and its published SHA-256 digest.
. /etc/os-release
if [[ $ID != ubuntu || $VERSION_CODENAME != resolute ]]; then
  echo 'Ubuntu 26.04 is required.' >&2
  exit 1
fi

arch=$(dpkg --print-architecture)
case $arch in
  amd64) sha=caaae8b563570cabed436914187b961f7b563f9e4473e3bb3b09d99e0fd3348d ;;
  arm64) sha=634f1e992ff625cb1245de206c7af96be67bea2aade89dfa5853f1c0a47c5fd1 ;;
  *)
    echo "Unsupported workspace architecture: $arch" >&2
    exit 1
    ;;
esac

# Verify the downloaded package before APT installs it alongside Openbox.
deb=$(mktemp --suffix=.deb)
trap 'rm -f "$deb"' EXIT
release=https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2
curl -fsSL --retry 3 "$release/kasmvncserver_ubuntu_resolute_1.5.2_$arch.deb" -o "$deb"
echo "$sha  $deb" | sha256sum -c -
chmod 644 "$deb"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends "$deb" openbox
usermod -aG ssl-cert roy

# KasmVNC 1.5.2 bundles base.css into a hashed UI stylesheet. Hide its logos once.
stylesheet=$(dpkg-query -L kasmvncserver | grep -E '/www/assets/ui-[^/]+\.css$')
if ! grep -Fxq '/* RoySkill: hide KasmVNC logos */' "$stylesheet"; then
  cat >> "$stylesheet" <<'CSS'

/* RoySkill: hide KasmVNC logos */
#noVNC_logo,
.noVNC_logo,
.kasm_logo,
#noVNC_kasm_banner,
#noVNC_control_bar_anchor .kasm-logo,
#noVNC_loading .kasm_logo,
#noVNC_loading_logo {
    display: none !important;
}
CSS
fi

# The loading and reconnecting screens draw their logo as a CSS background.
if ! grep -Fxq '#noVNC_transition { background-image: none; }' "$stylesheet"; then
  printf '\n%s\n' '#noVNC_transition { background-image: none; }' >> "$stylesheet"
fi

# Fix the display size and serve the web client on workspace loopback.
as_roy() {
  sudo -Hu roy -- "$@"
}

vnc=/home/roy/.vnc
as_roy mkdir -p "$vnc"

as_roy tee "$vnc/kasmvnc.yaml" >/dev/null <<'YAML'
desktop:
  resolution:
    width: 1280
    height: 800
  allow_resize: false
network:
  interface: 127.0.0.1
  websocket_port: 8444
  use_ipv6: false
  ssl:
    require_ssl: false
command_line:
  prompt: false
YAML

# Run Openbox as the window manager for this X session.
as_roy tee "$vnc/xstartup" >/dev/null <<'XSTARTUP'
#!/bin/sh
exec openbox
XSTARTUP
as_roy chmod 755 "$vnc/xstartup"

# Keep the generated password in the workspace so a rerun can show the same login.
login=/var/lib/roycomputing/kasmvnc/password
install -d -m 700 "${login%/*}"
if [[ ! -s $login ]]; then
  (
    umask 077
    python3 -c 'import secrets; print(secrets.token_urlsafe(24))' > "$login"
  )
fi

# kasmvncpasswd reads the password and its confirmation from stdin.
{ cat "$login"; cat "$login"; } | as_roy kasmvncpasswd -u roy -r -w

# Start the virtual X server with its optional UDP port reserved on loopback.
install -d /usr/local/libexec
cat > /usr/local/libexec/roycomputing-kasmvnc.py <<'PYTHON'
import socket
import subprocess

# KasmVNC 1.5.2 tries to bind its optional UDP transport on all interfaces.
# Reserve that port exclusively on loopback. The web client uses TCP.
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
    udp.bind(("127.0.0.1", 8444))
    command = ["/usr/bin/kasmvncserver", ":1", "-fg", "-select-de", "manual", "-nolisten", "tcp"]
    raise SystemExit(subprocess.call(command))
PYTHON

# Let workspace systemd start the desktop at boot and restart it if it exits.
cat > /etc/systemd/system/roycomputing-kasmvnc.service <<'SERVICE'
[Unit]
Description=KasmVNC Openbox desktop for roy

[Service]
User=roy
WorkingDirectory=/home/roy
Environment=HOME=/home/roy
ExecStart=/usr/bin/python3 /usr/local/libexec/roycomputing-kasmvnc.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload
systemctl enable roycomputing-kasmvnc.service
systemctl restart roycomputing-kasmvnc.service
WORKSPACE

# On the host, connect Caddy's private Unix socket to the workspace's TCP listener.
message 'Connecting Caddy to the desktop' \
  "The Incus proxy forwards the host socket to port 8444 inside $workspace."

socket_dir=/var/lib/roycomputing-kasmvnc
socket=$socket_dir/$label.sock
sudo install -d -m 750 -o root -g caddy "$socket_dir"

device=roycomputing-kasmvnc
devices=$(incus query "local:/1.0/instances/$workspace?project=default" | jq -e .expanded_devices)
gid=$(getent group caddy | cut -d: -f3)

# A repeat installation can reuse a device with the same endpoints and permissions.
if jq -e --arg d "$device" 'has($d)' <<< "$devices" >/dev/null; then
  jq -e --arg d "$device" --arg listen "unix:$socket" --arg gid "$gid" \
    '.[$d] | .type == "proxy" and .listen == $listen and .bind == "host"
     and .connect == "tcp:127.0.0.1:8444" and .gid == $gid and .mode == "0660"' \
    <<< "$devices" >/dev/null || fail "Conflicting Incus device: $device"
else
  incus config device add "$target" "$device" proxy --project default \
    bind=host "listen=unix:$socket" connect=tcp:127.0.0.1:8444 "gid=$gid" mode=0660
fi

# Check that the Caddy user can sign in through the socket before publishing it.
password=$(guest cat /var/lib/roycomputing/kasmvnc/password)
[[ $password =~ ^[a-zA-Z0-9_-]{32}$ ]] || fail 'Invalid saved KasmVNC password.'

check_login() {
  local code
  code=$(printf 'user = "roy:%s"\n' "$password" | sudo -u caddy curl -q --config - -sS \
    --max-time 10 "$@" -o /dev/null -w '%{http_code}') && [[ $code == 200 ]]
}

ready=false
for ((i=0; i<20; i++)); do
  if check_login --unix-socket "$socket" http://localhost/ 2>/dev/null; then
    ready=true
    break
  fi
  sleep 1
done
[[ $ready == true ]] ||
  fail "Desktop did not start. In $workspace check ~/.vnc/*.log and sudo journalctl -u roycomputing-kasmvnc."

# Publish the workspace using the computer's existing wildcard HTTPS certificate.
message 'Publishing the desktop over HTTPS' "$url"

site=/etc/caddy/roycomputing.d/$workspace.$label.caddy
candidate=$(mktemp)
trap 'rm -f "$candidate"' EXIT

cat > "$candidate" <<CADDY
$label.$domain {
    reverse_proxy unix/$socket
}
CADDY

new_site=false
for existing in /etc/caddy/roycomputing.d/*."$label".caddy; do
  [[ -e $existing ]] || continue
  cmp -s "$candidate" "$existing" || fail "Conflicting Caddy configuration: $existing"

  # The workspace may have been renamed since setup.
  if [[ $existing != "$site" ]]; then
    [[ ! -e $site ]] || fail "Conflicting Caddy configuration: $site"
    sudo mv -T "$existing" "$site"
  fi
done

if [[ ! -e $site ]]; then
  sudo install -m 644 "$candidate" "$site"
  new_site=true
fi

# Validate the full Caddy configuration before reloading the service.
if ! sudo caddy validate --config /etc/caddy/Caddyfile; then
  if [[ $new_site == true ]]; then sudo rm -- "$site"; fi
  fail 'Caddy validation failed.'
fi
sudo systemctl reload caddy

# Verify that the public route challenges anonymous requests and accepts roy's login.
code=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "$url")
[[ $code == 401 ]] || fail "Expected KasmVNC to request a login at $url (received HTTP $code)."
check_login "$url" || fail "KasmVNC did not accept the saved login at $url."

# Keep the login details on plain, copyable lines below the completion panel.
message 'Your Openbox desktop is ready' 'Open the URL in your browser and sign in with these credentials.'
printf 'URL:      %s\nUsername: roy\nPassword: %s\n' "$url" "$password"
