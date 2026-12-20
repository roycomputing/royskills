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
| `ROYCOMPUTING_COMPUTER_DOMAIN` | Domain assigned to the owning computer, of the form `<computer-subdomain>.roycomputing.net`. The host and all its workspaces share this value. |

## Writing a RoySkill

Place the entry point at `<skill-name>/index.sh`. Use 1–64 lowercase ASCII letters, digits, hyphens, or underscores for the directory name. The dashboard downloads only that file from `main` to a temporary path on the target machine and runs it with Bash. Keep the script self-contained. Standard input stays connected to the terminal for prompts and sign-in.

The launcher passes either zero arguments or one JSON value as `$1`. Parse it with `jq` or Python and validate the fields your RoySkill needs. For example, a host-side RoySkill acting on one workspace can receive `{"workspaceName":"my-workspace"}`. Check that the RoySkill is on the host and that the named workspace exists before acting on it.

Before making changes, tell the user which machine and software the RoySkill will modify and ask for confirmation. Run user-level setup as `roy` and use `sudo` for the individual operations that need it.

## Using the workspace desktop

KasmVNC and Cua Driver start automatically as `roy`. The Openbox desktop on X11 display `:1` is the same desktop the user sees in the dashboard.

If the software you install could use the desktop, even indirectly through an agent or browser, run it as `roy` with `DISPLAY=:1` and `XAUTHORITY=/home/roy/.Xauthority`. For services, set both variables in the service configuration so they persist across restarts.

## Serving a website from a workspace

Royskills that publish a workspace website should run **on the host**. From there, use `incus exec` to set up the web service inside the selected workspace and configure Caddy on the host to serve it over HTTPS.

For each website the RoySkill wants to make available (typically just one), a website subdomain of the form `<website-name>-<workspace-roy-unique-id>` must be generated, where `<website-name>` is the chosen human-readable public identifier (like "openclaw" or "my-first-website") and `<workspace-roy-unique-id>` is the last random group of the workspace's Incus `volatile.uuid` property.

Therefore, each published website obtains a stable and unique subdomain that is unaffected by workspace name changes. The computer host can serve many different workspace websites because the `<workspace-roy-unique-id>` changes with each workspace, and within a single workspace many different services can be published because the `<website-name>` part changes with each service.

As a result, public URLs of published websites should be of the form `https://<chosen-subdomain>.<computer-domain>`, where `<computer-domain>` is equal to the `ROYCOMPUTING_COMPUTER_DOMAIN` env var, itself typically of the form `<computer-subdomain>.roycomputing.net`.

For each website the RoySkill wants to make available (typically just one), manage one site file at `/etc/caddy/roycomputing.d/<chosen-subdomain>.caddy`, where `<chosen-subdomain>` is of the form `<website-name>-<workspace-roy-unique-id>` like explained above. The host Caddyfile already imports this directory and configures wildcard TLS for the computer domain. Use `reverse_proxy` with the workspace’s Incus DNS name and the port the service listens on inside the workspace.

For example, for a workspace named `a-neat-workspace` with Incus `volatile.uuid` of `a3f8c2e1-7b4d-4e9a-8c1f-2d6b5a9e0f3c` serving a website named `my-first-website` on port `8888`, write `my-first-website-2d6b5a9e0f3c.caddy` with the following content, substituting the value of `ROYCOMPUTING_COMPUTER_DOMAIN` for `<computer-domain>` when generating the file:

```caddyfile
my-first-website-2d6b5a9e0f3c.<computer-domain> {
    reverse_proxy a-neat-workspace.incus:8888
}
```

In RoyComputing, workspaces in the Incus network run with port isolation enabled, meaning a workspace cannot communicate to another workspace laterally. It is therefore OK to have the web services bound to 0.0.0.0 in the workspaces, which makes it easy to target them via workspace name (`<name>.incus`) in Caddy configuration files.

It's a good idea to validate the full configuration with `sudo caddy validate --config /etc/caddy/Caddyfile` before applying it with `sudo systemctl reload caddy`.
