# RoySkills

RoySkills are AI-generated Bash scripts that automate setup tasks on RoyComputing computers or workspaces.

A RoySkill runs either inside a particular workspace, or on the computer host directly (in which case it can manipulate any workspace using the `incus` command).

## Machine state

Write skills against the provisioned environment. Both the host and its workspaces run Ubuntu 26.04 with APT and systemd. In either environment, the skill starts as `roy` in an interactive SSH terminal. This account uses Bash, has passwordless `sudo`, and owns the project directory `$HOME/workspace` (`/home/roy/workspace`). Change to that directory explicitly if your skill needs it.

Both environments include `curl`, `wget`, `git`, `jq`, `rg`, `rsync`, `tmux`, `build-essential`, and CMake. System Python at `/usr/bin/python3` has Textual and Rich for terminal interfaces, and `python3-venv` is installed. Use these tools directly. Install only the additional dependencies your skill needs.

Every workspace also includes Google Chrome Stable, Node.js 26, npm, and a global installation of `playwright-cli`. The `roy` account has `cua-driver` in `~/.local/bin` and agent skills for both tools.

| | Computer host | Workspace |
| --- | --- | --- |
| Scope | Manages the computer and its workspaces. The `roy` account can manage local containers with `incus`. | A persistent Incus system container with its own filesystem, packages, users, and systemd services. Use this target for software that belongs to one workspace. |
| Networking | Has the computer’s public IPv4 address. Host SSH listens on port `2999`. Caddy is configured for HTTPS on subdomains of the computer’s domain. | SSH listens on port `22` inside the container. For external SSH connections, use the computer’s public IPv4 address and the port assigned to this workspace. |

Provisioned login sessions supply these environment variables.

| Variable | Meaning |
| --- | --- |
| `ROYCOMPUTING_IS_HOST` | The string `true` on the host and `false` inside a workspace. Compare the value explicitly because both strings are nonempty. |
| `ROYCOMPUTING_COMPUTER_ID` | ID of the owning computer, shared by its host and workspaces. |
| `ROYCOMPUTING_IPV4` | Public IPv4 address of the owning computer, including when read inside a workspace. |
| `ROYCOMPUTING_COMPUTER_DOMAIN` | Domain shared by the host and its workspaces. Use this value for `<computer-domain>` in the Caddy examples below. |

## Writing a RoySkill

Place the entry point at `<skill-name>/index.sh`. Use 1–64 lowercase ASCII letters, digits, hyphens, or underscores for the directory name. The dashboard downloads only that file from `main` to a temporary path on the target machine and runs it with Bash. Keep the script self-contained. Standard input stays connected to the terminal for prompts and sign-in.

The launcher passes either zero arguments or one JSON value as `$1`. Parse it with `jq` or Python and validate the fields your RoySkill needs. For example, a host-side RoySkill acting on one workspace can receive `{"workspaceName":"my-workspace"}`. Check that the RoySkill is on the host and that the named workspace exists before acting on it.

Before making changes, tell the user which machine and software the RoySkill will modify and ask for confirmation. Run user-level setup as `roy` and use `sudo` for the individual operations that need it.

## Using the workspace desktop

KasmVNC and Cua Driver start automatically as `roy`. The Openbox desktop on X11 display `:1` is the same desktop the user sees in the dashboard.

If the software you install could use the desktop, even indirectly through an agent or browser, run it as `roy` with `DISPLAY=:1` and `XAUTHORITY=/home/roy/.Xauthority`. For services, set both variables in the service configuration so they persist across restarts.

## Serving a website from a workspace

Run the RoySkill **on the host**. Use `incus exec` to set up the service inside the workspace. Configure it to listen on the workspace’s network interface (for example, on `0.0.0.0:8888`) so Caddy can reach it at `<workspace-name>.incus:8888`.

Choose a stable website name unique within the workspace. Use 1–50 lowercase ASCII letters, digits or hyphens, starting and ending with a letter or digit. On the host, build the hostname using the workspace’s `roy_unique_id`, the last group of its Incus `volatile.uuid`.

```bash
workspace=a-neat-workspace
website_name=my-first-website
uuid=$(incus config get "local:$workspace" volatile.uuid --project default)
roy_unique_id=${uuid##*-}
label="$website_name-$roy_unique_id"
hostname="$label.$ROYCOMPUTING_COMPUTER_DOMAIN"
```

Write one regular file per website in `/etc/caddy/roycomputing.d/`. The host Caddyfile imports this directory and handles HTTPS. Use `$label.caddy` for a public website or `$label.private.caddy` for a private one. Never create both.

Suppose the workspace’s `roy_unique_id` is `2d6b5a9e0f3c`. To make the website public, write this block to `my-first-website-2d6b5a9e0f3c.caddy`.

```caddyfile
my-first-website-2d6b5a9e0f3c.<computer-domain> {
    reverse_proxy a-neat-workspace.incus:8888
}
```

Validate the configuration with `sudo caddy validate --config /etc/caddy/Caddyfile` before applying it with `sudo systemctl reload caddy`.

## Making a workspace website private

For personal dashboards, use the `.private.caddy` filename **and** put `import roy-private <roy_unique_id>` before `reverse_proxy`. The host already runs [roy-caddy-auth](https://github.com/roycomputing/roy-caddy-auth) to handle browser sign-in.

For the private version of the example, write this block to `my-first-website-2d6b5a9e0f3c.private.caddy`.

```caddyfile
my-first-website-2d6b5a9e0f3c.<computer-domain> {
    import roy-private 2d6b5a9e0f3c
    reverse_proxy a-neat-workspace.incus:8888
}
```

If the application also requires authentication, see how the [OpenCode RoySkill](install-opencode/index.sh) configures Caddy to send a password or how the [OpenClaw RoySkill](install-openclaw/index.sh) configures Caddy to send a username.

After reloading Caddy, run `curl -i "https://$hostname/"` to check that anonymous access is blocked. Expect `401` without a `WWW-Authenticate` header. Print the HTTPS link for the user and keep credentials out of URLs and terminal output.
