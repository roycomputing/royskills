# RoySkills

RoySkills are AI-generated Bash scripts that automate setup tasks on RoyComputing computers. A skill runs either on the computer host or inside a particular workspace.

## Machine state

Write skills against the provisioned environment. Both the host and its workspaces run Ubuntu 26.04 with APT and systemd. In either environment, the skill starts as `roy` in an interactive SSH terminal. This account uses Bash, has passwordless `sudo`, and owns the project directory `$HOME/workspace` (`/home/roy/workspace`). Change to that directory explicitly if your skill needs it.

Both environments include `curl`, `wget`, `git`, `jq`, `rg`, `rsync`, `tmux`, `build-essential`, and CMake. System Python at `/usr/bin/python3` has Textual and Rich for terminal interfaces, and `python3-venv` is installed. Use these tools directly. Install only the additional dependencies your skill needs.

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
| `ROYCOMPUTING_COMPUTER_DOMAIN` | Domain assigned to the owning computer, of the form `<computer-label>.roycomputing.net`. The host and all its workspaces share this value. |

## Writing a skill

Place the entry point at `<skill-name>/index.sh`. Use 1–64 lowercase ASCII letters, digits, hyphens, or underscores for the directory name. The dashboard downloads only that file from `main` to a temporary path on the target machine and runs it with Bash. Keep the script self-contained. Standard input stays connected to the terminal for prompts and sign-in.

The launcher passes either zero arguments or one JSON value as `$1`. Parse it with `jq` or Python and validate the fields your skill needs. For example, a host-side skill acting on one workspace can receive `{"workspaceName":"my-workspace"}`. Check that the skill is on the host and that the named workspace exists before acting on it.

Before making changes, tell the user which machine and software the skill will modify and ask for confirmation. Run user-level setup as `roy` and use `sudo` for the individual operations that need it.

## Serving a website from a workspace

Run any skill that publishes a workspace website **on the host**. From there, use `incus exec` to set up the web service inside the selected workspace and configure Caddy on the host to serve it over HTTPS. Bind the service to the workspace’s network interface so Caddy can reach its listening port.

Choose a public subdomain label from the service name and a random suffix, such as `notebook-7f3c2a`. This identifies the service and lets several workspaces on the same computer publish their own copies. Generate the label on first setup and reuse it on subsequent runs so the URL stays stable. The workspace name belongs in the config filename and proxy target. The public URL is `https://<chosen-subdomain>.<computer-domain>`.

For each workspace your skill publishes, write one site file at `/etc/caddy/roycomputing.d/<workspace-name>.<chosen-subdomain>.caddy`. The host Caddyfile already imports this directory and configures wildcard TLS for the computer domain. Use `reverse_proxy` with the workspace’s Incus DNS name and the port the service listens on inside the workspace.

For example, for a workspace named `lab` serving a notebook on port `8888`, write `lab.notebook-7f3c2a.caddy` with the following content, substituting the value of `ROYCOMPUTING_COMPUTER_DOMAIN` for `<computer-domain>` when generating the file.

```caddyfile
notebook-7f3c2a.<computer-domain> {
    reverse_proxy lab.incus:8888
}
```

If the host resolver needs the Incus bridge’s DNS server to resolve workspace names, configure Caddy’s upstream resolver to use it. Validate the full configuration with `sudo caddy validate --config /etc/caddy/Caddyfile` before applying it with `sudo systemctl reload caddy`.
