# dev-vm-bootstrap

One script that turns a fresh **Ubuntu Server 26.04** VM into an always-on
development box. **AI coding agents** (Claude Code, pi, opencode) work there
around the clock, and **you** work on the same code at the same time. The
target is projects that ship as **Linux containers on Kubernetes**.

- Drive agents from your phone or browser with **Claude Code Remote Control**,
  or over SSH with **Herdr** / **Rex**.
- Edit and review code yourself with **VS Code Remote-SSH**. Git worktrees keep
  you and the agents out of each other's files.
- Build **multi-arch images** (linux/amd64 + linux/arm64) and test them on
  throwaway **kind** clusters that pull from a local registry.

Written for a Hyper-V guest on an always-on Windows PC, but nothing besides the
Hyper-V integration step depends on that.

## Quick start

Create the VM (see [VM settings](#vm-settings)), install Ubuntu Server 26.04
with OpenSSH, log in as your normal user and run — **no clone needed**:

```bash
curl -fsSL https://raw.githubusercontent.com/solival/dev-vm-bootstrap/main/bootstrap.sh \
  | sudo env GITHUB_KEYS_USER=<your-github-login> TIMEZONE=Pacific/Auckland bash
sudo reboot
```

The script downloads the rest of this repo (`files/`) by itself. To pin a
version, use the same tag or commit in both places:

```bash
REF=v1.0.0
curl -fsSL "https://raw.githubusercontent.com/solival/dev-vm-bootstrap/$REF/bootstrap.sh" \
  | sudo env BOOTSTRAP_REF=$REF GITHUB_KEYS_USER=<your-github-login> bash
```

Or from a clone (uses the local `files/`):

```bash
git clone https://github.com/solival/dev-vm-bootstrap.git && cd dev-vm-bootstrap
sudo env GITHUB_KEYS_USER=<your-github-login> bash bootstrap.sh
```

Use `sudo env VAR=... bash`, not `sudo VAR=... bash`: Ubuntu 26.04's default
`sudo` is sudo-rs, and `env` passes the variables the same way with either sudo.

The script is safe to re-run. It skips what is done, refreshes the files it
manages and updates tools to their latest release. The whole script sits inside
a `main` function called on its last line, so a download cut off half-way runs
nothing.

## What you get

| Area | Contents |
|---|---|
| Containers | Docker Engine (Docker's apt repo) with buildx + compose, **containerd image store**, QEMU binfmt for foreign-arch builds |
| Kubernetes | kind, kubectl, helm, k9s, yq, kubectx/kubens, skopeo; local registry `localhost:5001`; `devk8s` helper |
| Agents | Claude Code, pi, opencode, Herdr, Rex; `claude-rc` helper for always-on Remote Control |
| Languages | Node.js LTS (nodejs.org), Python 3 with `requests`/`yaml`/`pytest` + **uv** |
| Cloud | GitHub CLI, AWS CLI v2 |
| Shell | **zsh** (default) + oh-my-zsh, autosuggestions/completions/syntax-highlighting; bash kept working |
| CLI tools | neovim + LazyVim, fzf, bat, eza, fd, ripgrep, lazygit, procs, btop, htop, direnv, jq, 7zip, unp, shellcheck |
| Git | your aliases (`st`, `co`, `hist`, `bl`, ...), `pull.ff only`, `init.defaultBranch main` |
| Monitoring | Prometheus node exporter on `:9100`, for a Prometheus elsewhere (see [Monitoring](#monitoring)) |
| System | SSH key login only, ufw (SSH in only), inotify/`max_map_count` tuning, root LV grown to the full disk, Hyper-V integration services |

Download checks: kubectl, kind, helm, Node.js and uv are verified against their
published SHA-256 sums, the AWS CLI against its PGP signature
(`files/aws/awscli.pub`).

## How the pieces fit

```mermaid
flowchart LR
  subgraph clients[Your devices]
    laptop[Laptop<br/>VS Code Remote-SSH]
    phone[Phone / browser<br/>claude.ai/code]
  end
  subgraph vm[Ubuntu 26.04 VM]
    mine["~/projects/app<br/>(your checkout)"]
    rc["~/projects/app-claude<br/>claude remote-control"]
    wt["per-session worktrees<br/>claude/* branches"]
    herdr[Herdr / Rex<br/>pi, opencode, claude]
    dev[(kind: dev)]
    cl[(kind: claude)]
    reg[(registry<br/>localhost:5001)]
  end
  laptop -- SSH --> mine
  laptop -- SSH --> herdr
  phone -- HTTPS via Anthropic --> rc
  rc --> wt
  mine --> dev
  rc --> cl
  dev --> reg
  cl --> reg
```

- **You** edit `~/projects/<repo>`.
- **Claude's Remote Control server** runs from a second worktree,
  `~/projects/<repo>-claude`, with `--spawn worktree`. Each session gets its
  own worktree and branch. You review its branches or PRs and merge them.
- **Two kind clusters:** `dev` is yours. `claude` is for agents. The agents'
  `KUBECONFIG` contains only the `claude` cluster.
- **No production access on the VM:** no staging/prod kubeconfigs, no broad
  tokens. Deploy through CI/CD. Give `gh` a token scoped to the repos agents
  work on and use `aws configure sso` for the dev account only.

## After the first run

```bash
ssh you@<vm-ip>                              # VS Code: Remote-SSH to the same host
claude                  # then /login (claude.ai account, needed for Remote Control)
gh auth login && gh auth setup-git           # git pushes with gh's token
aws configure sso                            # dev account
git config --global user.name  "Your Name"   # unless GIT_USER_NAME was set
git config --global user.email "you@example.com"

devk8s up dev && devk8s up claude
git clone <repo> ~/projects/<repo>
claude-rc init ~/projects/<repo>
claude-rc first-run ~/projects/<repo>-claude   # answer the prompts once, Ctrl-C
claude-rc start && systemctl --user enable claude-rc
rex skill setup --agent claude

docker buildx build --platform linux/amd64,linux/arm64 \
  -t localhost:5001/app:dev --push .
```

## Options

Pass as environment variables (`sudo env NAME=value ... bash`).

| Variable | Default | Meaning |
|---|---|---|
| `DEV_USER` | `$SUDO_USER` | user to set up (not root) |
| `GITHUB_KEYS_USER` | – | import SSH keys from `github.com/<user>.keys` |
| `SSH_PUBKEY` | – | add one public key |
| `DISABLE_SSH_PASSWORD` | `auto` | `auto` = turn password login off only once a key is installed; `yes` / `no` |
| `GIT_USER_NAME`, `GIT_USER_EMAIL` | – | set git identity |
| `DEV_SHELL` | `zsh` | login shell: `zsh` or `bash` |
| `INSTALL_NVIM` | `1` | LazyVim starter config |
| `INSTALL_PI` / `INSTALL_OPENCODE` | `1` | agent CLIs |
| `INSTALL_AWSCLI` | `1` | AWS CLI v2 |
| `INSTALL_NODE_EXPORTER` | `1` | Prometheus node exporter on `:9100` |
| `METRICS_ALLOW_FROM` | – | IPs/CIDRs allowed to reach `:9100` (space or comma separated); unset = port stays closed |
| `INSTALL_REX` / `INSTALL_HERDR` | `1` | agent multiplexers |
| `INSTALL_TAILSCALE` / `INSTALL_TILT` | `0` | optional extras |
| `EXTEND_ROOT_LV` | `1` | grow the root LVM volume to fill the disk |
| `TIMEZONE` | – | e.g. `Pacific/Auckland` |
| `REGISTRY_PORT` | `5001` | host port of the local registry |
| `BOOTSTRAP_REF` | `main` | branch/tag/commit to fetch `files/` from when not run from a clone |
| `FORCE` | `0` | `1` = run on something other than Ubuntu 26.04 |

## Helper commands

### `devk8s` — kind clusters wired to the local registry

```
devk8s up [name] [workers]    # default: name "dev", 0 workers
devk8s down [name]
devk8s ls
devk8s kubeconfig [name]      # path of ~/.kube/kind-<name>.config
```

Each node maps `localhost:5001` to the `kind-registry` container (kind's
[local registry recipe](https://kind.sigs.k8s.io/docs/user/local-registry/)),
and each cluster gets its own kubeconfig file. In zsh, `chcl` switches
`KUBECONFIG` between them and `ns` picks a namespace for `kk`.

### `claude-rc` — always-on Claude Code Remote Control

```
claude-rc init <repo>         # worktree <repo>-claude on branch claude/base, registered
claude-rc first-run [dir]     # once, interactively: trust + "Enable Remote Control?"
claude-rc start [dir...]      # restart loop per project (default: all registered)
claude-rc stop [dir...] | attach <dir> | ls
systemctl --user enable claude-rc   # start all registered servers at boot
```

- Remote Control needs a claude.ai login (Pro/Max/Team/Enterprise); API keys do
  not work. On Team/Enterprise an admin must turn it on.
- It is disabled when `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` or
  `DISABLE_GROWTHBOOK` is set, or `ANTHROPIC_BASE_URL` points at a proxy.
- Outbound HTTPS only — no inbound ports. Connect at claude.ai/code or in the
  Claude app. `/config` → "Push when actions required" sends permission prompts
  to your phone.
- After a long network outage the server exits; the restart loop brings it back
  and running it again within ~4 hours restores the sessions.
- Env overrides: `CLAUDE_BIN`, `CLAUDE_KUBECONFIG`
  (default `~/.kube/kind-claude.config`), `CLAUDE_RC_SPAWN` (default `worktree`).

Docs: [Remote Control](https://code.claude.com/docs/en/remote-control) ·
[local code review](https://code.claude.com/docs/en/code-review-local)

## Shell and dotfiles

| File | Owner | On re-run |
|---|---|---|
| `~/.config/devbox/zshrc` | script | overwritten |
| `~/.zshrc` | **you** | created once (sources the file above; add `devbox_plugins=(...)` before it for extra oh-my-zsh plugins) |
| `~/.zshenv`, `~/.bashrc` | you | only the `# >>> devbox >>>` block is replaced |
| `~/.config/devbox/gitconfig` | script | overwritten; included from your `~/.gitconfig` |
| `~/.config/nvim` | you | created once from the LazyVim starter |
| `/etc/docker/daemon.json` | you | created once |

oh-my-zsh and its plugins update on every run (`git pull`), so the oh-my-zsh
self-update prompt is off.

**Agents and aliases:** Claude Code copies your shell's aliases into the shell it
runs commands in. Aliases that change output — `cat`→`bat`, `ls`→`eza`, `tree` —
are only defined when `CLAUDECODE` is unset, so agents get plain `cat` and `ls`.

**Python for agents:** helper scripts should declare their dependencies inline
and run with `uv run --script`, so nothing is installed into the system Python:

```python
# /// script
# dependencies = ["httpx"]
# ///
import httpx
```

## Monitoring

The VM runs Debian's `prometheus-node-exporter` on port 9100. It uses a small
set of collectors (`files/node-exporter/`), and the interfaces and mounts of
Docker and kind are excluded. ufw blocks the port unless you allow the
Prometheus host:

```bash
curl -fsSL https://raw.githubusercontent.com/solival/dev-vm-bootstrap/main/bootstrap.sh \
  | sudo env METRICS_ALLOW_FROM=<prometheus-node-ip-or-cidr> bash
```

Pods leave a k3s cluster with their node's IP, so for a Prometheus in k3s that
means the node IP(s). Removing an address from `METRICS_ALLOW_FROM` does not
remove its ufw rule; use `sudo ufw status numbered` and `sudo ufw delete <n>`.

For kube-prometheus-stack, add a `ScrapeConfig` that matches the chart's
selector (`release: <helm release name>`):

```yaml
apiVersion: monitoring.coreos.com/v1alpha1
kind: ScrapeConfig
metadata:
  name: devbox
  namespace: prometheus
  labels:
    release: prometheus
spec:
  staticConfigs:
    - targets: ["devbox:9100"]       # hostname; the cluster's DNS must resolve it
  relabelings:
    - targetLabel: job
      replacement: node-exporter     # reuse the stack's node dashboards and alerts
    - targetLabel: instance
      replacement: devbox
```

## VM settings

Hyper-V, on the Windows host:

- Generation 2, Secure Boot template **Microsoft UEFI Certificate Authority**
- 6–8 vCPU, 16 GB RAM (static or a high minimum), 150 GB+ disk
- External virtual switch
- Start automatically: `Set-VM -Name <vm> -AutomaticStartAction Start -AutomaticStopAction ShutDown`
- Take a checkpoint after the bootstrap: `Checkpoint-VM -Name <vm> -SnapshotName bootstrapped`

Hyper-V rather than WSL2 because the VM starts at boot with nobody logged in;
WSL2 is tied to a Windows user session.

## Security notes

- The repo is public: no secrets in it. SSH keys come from GitHub's public key
  endpoint; all logins happen interactively after the bootstrap.
- Ports published by Docker bypass ufw. Bind them to `127.0.0.1` unless they are
  meant to be reachable.
- Membership in the `docker` group is effectively root on the VM. Accepted —
  the VM is the sandbox; roll back with a Hyper-V checkpoint.
- Installers piped from `curl` (Claude Code, opencode, Herdr, Rex, Tailscale,
  Tilt) and oh-my-zsh run unpinned.

## Troubleshooting

- **Pods can't pull `localhost:5001/...`** — newer kind node images use
  containerd 2.x. Check `docker exec dev-control-plane cat /etc/containerd/config.toml`
  and that `/etc/containerd/certs.d/localhost:5001/hosts.toml` exists in the node.
- **buildx lists only one platform** — reboot; then check
  `cat /proc/sys/fs/binfmt_misc/qemu-aarch64` (or `qemu-x86_64`) shows flag `F`.
- **`claude-rc first-run` says "Workspace not trusted"** — it needs a terminal;
  run it in an interactive SSH session.
- **AWS CLI signature check fails** — AWS rotated or extended its key. Replace
  `files/aws/awscli.pub` with the key from the
  [install guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
  and update `AWSCLI_KEY_FPR` in `bootstrap.sh`.

## Status

Tested on Ubuntu 26.04.1 under Hyper-V (x86_64). The remaining open checks
are listed in [CLAUDE.md](CLAUDE.md#vm-test-checklist).
