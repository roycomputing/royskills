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
    panel = Panel(Text(body), title="RoySkill · Workspace", style="white on #17466a")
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

[[ ${ROYCOMPUTING_IS_HOST:-} == false && $# == 1 ]] || {
  message 'Open this setup from your workspace dashboard.'
  exit 1
}
app=$(jq -er '.app | select(type == "string")' <<<"$1") || exit 1
case "$app" in
  codex) name=Codex; action='Sign in to use Codex with ChatGPT Desktop or in your terminal.' ;;
  claude) name='Claude Code'; action='Sign in to start a terminal session.' ;;
  agy) name=Antigravity; action='Sign in with Google to start a terminal session.' ;;
  antigravity) name=Antigravity; action='Sign in with Google to control this workspace from a browser.' ;;
  grok) name='Grok Build'; action='Sign in to let Grok Build run tasks in this workspace while you are away.' ;;
  copilot) name='GitHub Copilot'; action='Sign in and enter /remote on to continue from your browser or phone.' ;;
  openclaw) name=OpenClaw; action='Choose a model and a chat app. Your assistant will start with this workspace.' ;;
  paseo) name=Paseo; action='Start Paseo and choose whether to pair a phone.' ;;
  *) message 'Choose an app on your workspace dashboard.'; exit 1 ;;
esac

confirm "Set up $name in workspace $(hostname)?" "" \
  "We’ll install $name if needed. $action" "" \
  'Click a button or use the arrow keys and press Enter.' || {
  status=$?
  [[ $status == 3 ]] || exit "$status"
  message 'Setup cancelled.'
  exit 0
}

export PATH="$HOME/.local/bin:$PATH"
trap 'message "Could not finish setting up $name." "Check the message above and open this tile again to retry." >&2' ERR
cd "$HOME/workspace"

install_package() {
  if ! command -v "$1" >/dev/null; then
    message "Installing $name…" 'Keep this tab open.'
    npm install --global --prefix "$HOME/.local" --no-fund --no-audit "$2"
  fi
}

install_cli() {
  if ! command -v "$1" >/dev/null; then
    message "Installing $name…" 'Keep this tab open.'
    installer=$(mktemp)
    trap 'rm -f -- "$installer"' EXIT
    curl -fsSL --retry 3 "$2" -o "$installer"
    bash "$installer"
    rm -f -- "$installer"
    trap - EXIT
    command -v "$1" >/dev/null
  fi
}

case "$app" in
  codex)
    install_package codex @openai/codex
    if ! codex login status >/dev/null 2>&1; then
      message 'Sign in to ChatGPT' 'Open the link and enter the code shown below.'
      codex login --device-auth
    fi
    message 'Codex is ready' 'Return to ChatGPT Desktop to connect, or type codex in this terminal.'
    ;;
  claude)
    install_cli claude https://claude.ai/install.sh
    claude
    ;;
  agy|antigravity)
    install_cli agy https://antigravity.google/cli/install.sh
    if ! agy login --status >/dev/null 2>&1; then
      message 'Sign in to Google' 'Open the link and paste the code back here.'
      agy login --no-browser
    fi
    if [[ $app == agy ]]; then
      agy
    else
      agy remote-control start
      message 'Antigravity is ready' 'Open https://antigravity.google.com with the same account and select this workspace.' \
        'To turn off access, run agy remote-control stop.'
    fi
    ;;
  grok)
    install_cli cursor-agent https://cursor.com/install
    if ! tmux -L roy-grok has-session -t worker 2>/dev/null; then
      message 'Sign in to Grok Build' 'Open the link below and approve this workspace.'
      NO_OPEN_BROWSER=1 cursor-agent login
    fi
    message 'Choose this workspace under My Machines in Grok Build.' \
      'Once connected, you can close this tab. Reopen it and press Ctrl+C to stop sharing.'
    tmux -L roy-grok -f /dev/null new-session -A -s worker -c "$PWD" cursor-agent worker start --name "$(hostname)"
    ;;
  copilot)
    install_package copilot @github/copilot
    message 'In Copilot, enter /remote on' 'Follow the prompts and open the link on your other device.'
    tmux -L roy-copilot -f /dev/null new-session -A -s copilot -c "$PWD" copilot
    ;;
  openclaw)
    install_package openclaw openclaw
    openclaw onboard --flow quickstart --install-daemon
    ;;
  paseo)
    install_package paseo @getpaseo/cli
    message 'For a phone, enable pairing and scan the code.' 'For desktop, use the SSH address on the Paseo tile.'
    paseo
    ;;
esac
