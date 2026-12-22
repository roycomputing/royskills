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

RoySkills that publish a workspace website should run **on the host**. From there, use `incus exec` to set up the web service inside the selected workspace and configure Caddy on the host to serve it over HTTPS.

The workspace’s `roy_unique_id` is the last group of its Incus `volatile.uuid`, a sequence of 12 lowercase hexadecimal digits. For example, if `volatile.uuid` is `a3f8c2e1-7b4d-4e9a-8c1f-2d6b5a9e0f3c`, the `roy_unique_id` is `2d6b5a9e0f3c`.

Use `<website-name>-<roy_unique_id>` as the website’s subdomain. Choose a distinct short name such as `openclaw` or `my-first-website` for each website in the workspace. Different workspaces can reuse the same website name because each has its own `roy_unique_id`. Renaming a workspace leaves its `roy_unique_id` and website URLs unchanged.

The website URL is `https://<website-name>-<roy_unique_id>.<computer-domain>`. Use the value of `ROYCOMPUTING_COMPUTER_DOMAIN` for `<computer-domain>`.

Manage one site file per website at `/etc/caddy/roycomputing.d/<website-name>-<roy_unique_id>.caddy`. The host Caddyfile already imports this directory and configures wildcard TLS for the computer domain. Use `reverse_proxy` with the workspace’s Incus DNS name and the port the service listens on inside the workspace.

For example, suppose `a-neat-workspace` has the `roy_unique_id` `2d6b5a9e0f3c` and serves `my-first-website` on port `8888`. Its site file is `my-first-website-2d6b5a9e0f3c.caddy`.

```caddyfile
my-first-website-2d6b5a9e0f3c.<computer-domain> {
    reverse_proxy a-neat-workspace.incus:8888
}
```

In RoyComputing, workspaces in the Incus network run with port isolation enabled, meaning a workspace cannot communicate to another workspace laterally. It is therefore OK to have the web services bound to 0.0.0.0 in the workspaces, which makes it easy to target them via workspace name (`<name>.incus`) in Caddy configuration files.

It's a good idea to validate the full configuration with `sudo caddy validate --config /etc/caddy/Caddyfile` before applying it with `sudo systemctl reload caddy`.

## Making a workspace website private

The example above lets anyone who knows the URL reach the application. For a personal dashboard or any other website intended only for the RoyComputing user assigned to the computer, **import `roy-private` before `reverse_proxy`**. RoyComputing already runs [roy-caddy-auth](https://github.com/roycomputing/roy-caddy-auth) on the host and defines this snippet in Caddy.

Keep the same hostname and site file as above. Pass the same `roy_unique_id` used in the hostname (`2d6b5a9e0f3c` in this example) as the snippet’s only argument.

```caddyfile
my-first-website-2d6b5a9e0f3c.<computer-domain> {
    import roy-private 2d6b5a9e0f3c
    reverse_proxy a-neat-workspace.incus:8888
}
```

The workspace dashboard identifies the website by its short name (`my-first-website`). Choose a stable name of 1–50 lowercase ASCII letters, digits or hyphens, starting and ending with a letter or digit. The login API checks that exactly one running Incus workspace matches the requested `roy_unique_id` and that `<website-name>-<roy_unique_id>.caddy` exists. It relies on the RoySkill to include the import that protects the site.

The user can open a link from the RoyComputing workspace dashboard or visit a private website directly. For a signed-out browser navigation, Caddy sends the user through RoyComputing with the original path and query string. Fragments stay out of the sign-in flow. After verifying the user’s access, RoyComputing issues a one-time ticket that the browser exchanges for a session cookie on the website. Caddy checks the session before forwarding requests to the application. The RoySkill only needs to configure the site. It can print a link to any page on the website, but must keep passwords and tickets out of URLs and terminal output. Sharing the link alone grants no access.

- Reserve the exact paths `/_roy/login` and `/_roy/logout` for `roy-caddy-auth`. All other paths, including other paths under `/_roy/`, remain available to the application.
- Leave browser sign-in to `roy-private`. If the application also requires a service password, see the [OpenCode RoySkill](install-opencode/index.sh) for an example of how Caddy supplies it to the upstream with `header_up` and how to restrict access to the site file. For an application that accepts an authenticated identity from a trusted proxy, see the [OpenClaw RoySkill](install-openclaw/index.sh). Caddy sets the identity header after the session check, and OpenClaw trusts only the host’s Incus bridge address.
- After validating and reloading Caddy, check the website’s HTTPS URL without cookies. A plain `curl` request should receive `401` without a `WWW-Authenticate` header. A browser navigation should reach the requested page after sign-in.
