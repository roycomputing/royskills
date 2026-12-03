#!/usr/bin/env bash
set -euo pipefail
umask 022

fail() { printf '\n%s\n' "$*" >&2; exit 1; }
step() { printf '\n── %s ──\n' "$*"; }

[[ ${ROYCOMPUTING_IS_HOST:-} == true ]] || fail 'Open Hermes Agent from the workspace dashboard. Setup runs on the computer that owns the workspace.'
[[ $# == 1 ]] || fail 'The workspace name is missing. Reopen this skill from the workspace dashboard.'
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

if (( EUID != 0 )); then
  exec sudo --preserve-env=ROYCOMPUTING_IS_HOST,ROYCOMPUTING_IPV4 -- bash "$0" "$@"
fi
guest() { incus exec "$target" --project default -T --cwd /home/roy -- "$@"; }
guest true || fail "Could not reach $workspace. Start the workspace from the dashboard, then try again."

step 'Hermes Agent setup'
printf '%s\n' "Install Hermes in workspace $workspace on computer $ip?" \
  'You can choose a model provider and sign in with Hermes in this terminal.' \
  'Setup will configure Caddy on the computer for HTTPS and set a dashboard username and password.' \
  "Dashboard: $url" 'Anyone with the dashboard login can use your agent.'
read -r -p 'Continue? [y/N] ' answer || exit 1
case ${answer,,} in y|yes) ;; *) echo 'Setup cancelled.'; exit 0 ;; esac

exec 9>"/run/lock/roycomputing-hermes-$workspace.lock"
flock -n 9 || fail 'Hermes setup is already open for this workspace. Finish it in the other terminal.'
stage='installing Hermes in the workspace'
trap 'printf "\nSetup stopped while %s. Check the message above, then launch this skill again.\n" "$stage" >&2' ERR

step '1. Install Hermes in the workspace'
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

step '2. Connect your model subscription'
while true; do
  printf '%s\n' 'Choose your provider in the Hermes menu and follow its sign-in instructions.' \
    'If it gives you a link or device code, open the link in your own browser. Then choose a model.'
  if ! incus exec "$target" --project default -t --cwd /home/roy/workspace -- sudo -Hu roy "$hermes" model; then
    echo 'Hermes did not finish provider sign-in. You can try again or finish the dashboard without it.'
  fi
  # The picker can also return success after the user backs out of a provider flow.
  while read -r -p 'Press Enter to continue dashboard setup (even without signing in), or type R to retry sign-in: ' answer; do
    case ${answer,,} in
      r|retry) continue 2 ;;
      ''|c|continue) break 2 ;;
      *) echo 'Please choose Retry or Continue.' ;;
    esac
  done
  exit 1  # Terminal closed.
done

stage='configuring HTTPS on the computer'
step '3. Set up HTTPS on the computer'
socket_dir=/var/lib/roycomputing/hermes
socket="$socket_dir/$workspace.sock"
configure_caddy() (
  # Other workspaces on this computer share this package, config and certificate.
  exec 8>/run/lock/roycomputing-hermes-caddy.lock
  flock 8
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
  scratch=$(mktemp -d /etc/caddy/.hermes-XXXXXXXX)
  trap 'rm -rf -- "$scratch"' EXIT
  cat > "$scratch/site" <<EOF
# Managed by the RoyComputing Hermes Agent skill.
https://$ip {
	tls {
		issuer acme {
			dir https://acme-v02.api.letsencrypt.org/directory
			profile shortlived
		}
	}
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
  if [[ -e $site ]] && ! cmp -s "$scratch/site" "$site"; then
    fail "The Hermes site file $site already contains different settings. Review it before running setup again."
  fi
  cp -p "$main" "$scratch/original"
  new_site=false
  changed_main=false
  # shellcheck disable=SC2329 # Invoked by the EXIT trap on validation or reload failure.
  restore() {
    if [[ $changed_main == true ]]; then cp -p "$scratch/original" "$main"; fi
    if [[ $new_site == true ]]; then rm -f "$site"; fi
    rm -rf -- "$scratch"
  }
  trap 'restore' EXIT
  if [[ ! -e $site ]]; then
    new_site=true
    install -m 644 "$scratch/site" "$site"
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
configure_caddy

stage='starting the password-protected dashboard'
step '4. Start the dashboard and check its login'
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
echo 'Waiting for Hermes to require a password…'
guest curl --retry 30 --retry-connrefused --retry-delay 2 --max-time 5 -fsS \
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

stage='checking the public dashboard'
echo 'Checking HTTPS and your dashboard login. The first certificate may take a few minutes…'
ready=false
for ((attempt=0; attempt<60; attempt++)); do
  code=$(curl -s --max-time 4 -o /dev/null -w '%{http_code}' "${url}api/auth/me") || code=000
  if [[ $code == 401 ]]; then ready=true; break; fi
  sleep 2
done
[[ $ready == true ]] || fail "The protected dashboard did not answer at $url. Check that the computer accepts public connections on ports 80 and 443. For Caddy’s certificate messages, run: sudo journalctl -u caddy -n 40"
guest cat "$login" | curl -fsS --max-time 15 --json @- "${url}auth/password-login" | jq -e '.ok == true' >/dev/null ||
  fail 'HTTPS is ready, but Hermes did not accept the saved dashboard login. Check the dashboard credentials in the workspace.'

step 'Your Hermes dashboard is ready'
printf 'URL:      %s\n' "$url"
guest jq -r '"Username: " + .username, "Password: " + .password' "$login"
echo
printf '%s\n' 'Copy these details to your password manager and open the URL in your browser.' \
  'You can close this terminal. The dashboard starts again whenever the workspace starts.' \
  'To set up or change your model later, open the workspace terminal and run: hermes model' \
  "To stop the dashboard, run in the workspace: sudo systemctl disable --now $service"
