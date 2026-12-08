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
    panel = Panel(Text(body), title="RoySkill · Claude Code remote", style="white on #17466a")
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
    AUTO_FOCUS = "#yes"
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

case "${ROYCOMPUTING_IS_HOST:-}" in
  true) kind="host computer" ;;
  false) kind="workspace" ;;
  *) kind="machine" ;;
esac
target="RoyComputing $kind '$(hostname)'"

# The native installer places claude here even if this shell predates the installation.
if ! command -v claude >/dev/null; then
  export PATH="$HOME/.local/bin:$PATH"
fi

confirm "Set up Claude Code Remote Control on the $target?" "" \
  "Use Claude from your browser or phone while it works in ~/workspace here. We'll install Claude Code if needed and help you sign in with your Claude subscription." "" \
  "Choosing Yes enables Remote Control and trusts ~/workspace for Claude Code, including project hooks that can run commands. New servers request Auto mode so Claude can handle routine actions without asking each time." "" \
  "The server keeps running when you close this terminal." "" \
  "Click Yes to continue or No to leave. You can also use Left and Right, then Enter." || {
  status=$?
  if (( status != 3 )); then exit "$status"; fi
  message 'Setup cancelled.'
  exit 0
}

if ! command -v tmux >/dev/null; then
  message 'Remote Control needs tmux to keep running. Install it with "sudo apt install tmux", then run this skill again.' >&2
  exit 1
fi

if ! command -v claude >/dev/null; then
  message 'Installing Claude Code. Keep this terminal open.'
  installer=$(mktemp)
  trap 'rm -f -- "$installer"' EXIT
  if ! curl -fsSL -o "$installer" https://claude.ai/install.sh; then
    message "Couldn't download Claude Code. Check your internet connection and run this skill again." >&2
    exit 1
  fi
  if ! bash "$installer" || ! command -v claude >/dev/null; then
    message "Claude Code didn't finish installing. Check the installer message above, then run this skill again." >&2
    exit 1
  fi
  rm -f -- "$installer"
  trap - EXIT
fi

subscription_signed_in() {
  # Check the CLI's active login without reading credentials or sending a paid prompt.
  claude auth status | /usr/bin/python3 -c '
import json
import sys
from datetime import datetime, timezone

try:
    status = json.load(sys.stdin)
    signed_in = status.get("loggedIn") is True and status.get("authMethod") in ("claude.ai", "oauth_token")
    expires = status.get("loginExpiresAt")
    if signed_in and expires:
        signed_in = datetime.fromisoformat(expires.replace("Z", "+00:00")) > datetime.now(timezone.utc)
except (AttributeError, TypeError, ValueError):
    signed_in = False
sys.exit(0 if signed_in else 1)
'
}

if ! subscription_signed_in; then
  message "Sign in to Claude Code on the $target." "" \
    "1. Open the sign-in link printed below in a browser on your own computer or phone." \
    "2. Use the Claude account that has your subscription and approve the sign-in." \
    "3. If the browser gives you a code, paste it back into this terminal and press Enter."
  if ! claude auth login --claudeai; then
    message "Sign-in didn't finish. You can run this skill again when you're ready." >&2
    exit 1
  fi
  if ! subscription_signed_in; then
    message "Claude Code still doesn't report an active Claude subscription login." \
      "Run 'claude auth status --text' to see which account or sign-in method is active. If it shows an API key or a cloud provider, check that configuration before trying this skill again." >&2
    exit 1
  fi
fi

# A private tmux server gives Claude a real terminal for its console.
# Use the same session on every launch, independently of the user's other tmux sessions.
mux=(tmux -L roy-claude-remote -f /dev/null)
project="$HOME/workspace"
name="RoyComputing · $(hostname)"
server=("$(command -v claude)" remote-control --name "$name" --permission-mode auto)
mkdir -p -- "$project"

# Record both choices from setup: Remote Control consent is per user, folder trust per project.
/usr/bin/python3 - "$project" "${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" <<'PYTHON'
import json
import os
from pathlib import Path
import sys
import tempfile
import time

project = str(Path(sys.argv[1]).resolve(strict=True))
config = Path(sys.argv[2]).resolve()
lock = config.with_name(config.name + ".lock")

def record_setup_choices():
    try:
        state = json.loads(config.read_text(encoding="utf-8"))
    except FileNotFoundError:
        state = {}
    entry = state.setdefault("projects", {}).setdefault(project, {})
    if entry.get("hasTrustDialogAccepted") is True and state.get("remoteDialogSeen") is True:
        return
    entry["hasTrustDialogAccepted"] = True
    state["remoteDialogSeen"] = True
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=config.parent, delete=False) as f:
        tmp = Path(f.name)
        try:
            json.dump(state, f, indent=2, ensure_ascii=True)
            f.write("\n")
            f.flush()
            os.replace(tmp, config)
        finally:
            tmp.unlink(missing_ok=True)

try:
    config.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    # Claude takes this directory lock when updating the same configuration file.
    deadline = time.monotonic() + 5
    while True:
        try:
            lock.mkdir(mode=0o700)
            break
        except FileExistsError:
            if time.monotonic() >= deadline:
                sys.exit("Claude's configuration is busy. Run setup again.")
            time.sleep(0.1)
    try:
        record_setup_choices()
    finally:
        lock.rmdir()
except (OSError, ValueError, AttributeError) as error:
    sys.exit(f"Couldn't save Remote Control setup in {config}: {error}")
PYTHON

if "${mux[@]}" has-session -t remote 2>/dev/null; then
  if [[ $("${mux[@]}" display-message -p -t remote '#{pane_dead}') == 1 ]]; then
    message 'Retrying the Remote Control server.'
    "${mux[@]}" respawn-pane -t remote -c "$project" "${server[@]}"
  else
    message 'Found your existing Remote Control console.'
  fi
else
  message "Starting Remote Control in $project."
  if ! "${mux[@]}" new-session -d -s remote -c "$project" "${server[@]}" \; \
      set-option -w -t remote remain-on-exit on \; \
      set-option -t remote 'status-format[0]' ' Ctrl+B then D: leave running | Ctrl+C: stop Claude'; then
    # Another launch may have created the named session first.
    "${mux[@]}" has-session -t remote 2>/dev/null || {
      message "Couldn't start the Remote Control console. Check the tmux error above and try again." >&2
      exit 1
    }
  fi
fi

check_server() {
  local dead
  if ! dead=$("${mux[@]}" display-message -p -t remote '#{pane_dead}') || [[ -z $dead ]]; then
    message 'The Remote Control console has closed. Run this skill again to start it.'
    exit 1
  fi
  if [[ $dead == 1 ]]; then
    "${mux[@]}" capture-pane -pJ -S -100 -t remote | awk 'NF' >&2
    message 'Claude Code Remote Control stopped. Check its message above, then run this skill again.' >&2
    exit 1
  fi
}

session_url() {
  "${mux[@]}" capture-pane -pJ -t remote |
    sed -nE 's#.*(https://claude\.ai/code[/?][a-zA-Z0-9_?&=./%-]+).*#\1#p' | tail -n 1
}

# Claude prints its session link once registered. Give it a moment before opening
# the console for any remaining first-run questions.
for ((attempt=0; attempt<12; attempt++)); do
  check_server
  url=$(session_url)
  if [[ -n $url ]]; then break; fi
  sleep 0.25
done

if [[ -z $url ]]; then
  message "Opening Claude's console. Answer any setup questions there and open the session link when it appears." \
    'You can then close this tab, or press Ctrl+B, release, then D to return to the shell and leave Claude running.'
  TMUX= "${mux[@]}" attach-session -t remote
  check_server
  url=$(session_url)
fi

if [[ -n $url ]]; then
  message 'Remote Control is ready. Open this link on your computer or phone:'
  printf '%s\n' "$url"
else
  message 'You left the console running in the background. If setup is still waiting for an answer, run this skill again to reopen it.'
fi
message "Find the session at https://claude.ai/code or under Code in the Claude mobile app. Sign in with the same account and select $name." \
  "You can close this terminal. After the $kind restarts, run this skill again." \
  'To stop the server, run: tmux -L roy-claude-remote kill-session -t remote'
