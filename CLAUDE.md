# CLAUDE.md

Bootstrap for an always-on Ubuntu Server 26.04 dev VM (Hyper-V guest) shared by
a human and AI coding agents. See README.md for what it installs and why.

## Layout

- `bootstrap.sh` — the only entry point. Runs as root via sudo, sets up
  `DEV_USER`. Everything is inside `main()`, called on the last line.
- `files/` — everything that gets installed as a file. `bootstrap.sh` finds it
  next to itself, or downloads `solival/dev-vm-bootstrap@$BOOTSTRAP_REF` from
  codeload.github.com when piped from curl.
  - `bin/` helper commands → `/usr/local/bin` (`devk8s`, `claude-rc`)
  - `systemd/`, `sysctl/`, `ssh/`, `docker/` system config
  - `shell/` zsh/bash config; `*.block` files are marked blocks
  - `git/devbox.gitconfig` git aliases and defaults (included, not copied)
  - `aws/awscli.pub` AWS CLI signing key (fingerprint pinned in `AWSCLI_KEY_FPR`)
  - `node-exporter/` flags for Debian's prometheus-node-exporter (`ARGS`;
    systemd splits it on whitespace, so no spaces or backslashes in values)

## Rules

- **The repo is public.** No secrets, tokens, hostnames, IPs, emails or personal
  names in any file. Identity and logins come from options or happen
  interactively after the bootstrap.
- **Re-runnable.** Every step must be safe to run again: check before creating.
  Pick one ownership model per file and keep to it:
  - managed (script owns it, overwritten every run): `put` / `put_user`
  - created once (user owns it afterwards): `put_user ... once`, or check `-e`
  - shared (user file with our section): `put_block`, markers
    `# >>> devbox >>>` / `# <<< devbox <<<`
- **Config goes in `files/`, not heredocs** in `bootstrap.sh`. Generated parts
  (like the SSH password lines) may be appended by the script.
- `die` for anything that must stop the run; `warn` (collected and printed at
  the end) for optional parts; `apt_optional` for packages that may be missing.
- `main` runs with stdin from /dev/null: never prompt, never read the
  terminal.
- Run user-level work with `as_user cmd args...` (argv, uses `runuser`, not
  sudo, so it works with sudo-rs). Pipelines: `as_user bash -c '...'`.
- Verify downloads: `verify_sha256` when upstream publishes sums, a pinned PGP
  key when it signs. Find latest versions with `gh_latest` (release redirect,
  not the rate-limited GitHub API).
- Prefer Ubuntu's apt package when its version is new enough; check with the
  Launchpad API (series `resolute`) before adding a download.
- Global npm packages install as the dev user into `~/.local` (npm prefix);
  user binaries go to `~/.local/bin`, system binaries to `/usr/local/bin`.
- `pipefail` is on: never end a pipeline with a reader that stops early
  (`grep -q`, `head`, `awk '{...; exit}'`). The writer gets SIGPIPE and the
  pipeline fails at random. Use `grep ... >/dev/null`, `awk 'NR == 1'`, or a
  flag (`!n++`) instead.
- Shell config must not change command output for agents: output-changing
  aliases go behind `[[ -z "${CLAUDECODE:-}" ]]`.
- New option → add it to the header comment of `bootstrap.sh`, the Config block,
  and the README options table.

## Checks before committing

```bash
bash -n bootstrap.sh files/bin/* \
  && shellcheck -S warning bootstrap.sh files/bin/* \
  && zsh -n files/shell/zshrc files/shell/zshrc.stub files/shell/zshenv.block \
  && bash -n files/shell/bashrc.block
```

The script can't run on macOS (needs root, apt, systemd). To unit-test a helper
function, source the script without its last line:
`sed '$d' bootstrap.sh > /tmp/lib.sh && bash -c 'source /tmp/lib.sh; ...'`.

## VM test checklist

First tested 2026-12-13 on Ubuntu 26.04.1 (Hyper-V Gen 2, x86_64, 16 GB).

- [x] Full run via the one-liner from GitHub, no clone (fetches `files/`)
- [x] Second run from a clone: managed blocks not duplicated, user files
      untouched, installed tools skipped
- [x] A run from a clone in a terminal completes (run 4). Run 2 failed in the
      self-check (SIGPIPE: `docker buildx inspect | awk '...exit'` under
      `pipefail`). Runs 3 and 5 hung: `zsh -i`, then `apt-get`, got the
      terminal on stdin and were stopped by SIGTTOU (fixed: `main </dev/null`)
- [x] `as_user` via `runuser`, and `sudo env ...` under sudo-rs
- [x] uutils coreutils: `install -D -o -g`, `sha256sum` behave
- [x] SSH key login works; password login refused
- [x] `qemu-user-binfmt` registers handlers with flag `F`; after a reboot
      buildx lists amd64 + arm64 and an arm64 container runs
- [x] Docker repo for `resolute` installs cleanly
- [x] `devk8s up`: a pod pulls a multi-arch image from `localhost:5001` (kind
      v0.33, containerd 2.3.4 — the `io.containerd.grpc.v1.cri` patch works).
      Fixed: `up` now waits for the default service account.
- [x] zsh is the login shell; `zsh -i` clean; with `CLAUDECODE=1` there are no
      `cat`/eza aliases
- [ ] Claude Code's Bash tool really sees no `cat`/`ls` aliases (needs a
      logged-in session)
- [ ] `claude-rc start` under `systemctl --user` after a reboot, nobody logged
      in (needs `claude /login` and `claude-rc first-run` first)
- [x] `pi`, `opencode`, `herdr`, `aws`, `node`, `uv` run as the dev user
- [x] opencode installer with `--no-modify-path` leaves rc files alone
- [x] Rex installer works as root, non-interactively (server not enabled;
      `rex -S ssh://host` starts one on demand)
- [x] Hyper-V kvp daemon active
- [x] Node exporter: target `up` in kube-prometheus-stack as `devbox:9100`
      (hostname resolved from pods; ufw allows only the k3s node), ~210 series

## Ideas not done yet

- PowerShell script for the Windows host to create the VM
- cloud-init / autoinstall for a hands-off first boot
- `~/.claude/settings.json` defaults; template `CLAUDE.md` / `REVIEW.md` per repo
- Container tools: trivy, hadolint, cosign, crane, dive, kustomize, stern, kubeconform
- Self-hosted GitHub Actions runner for multi-arch builds
- Run `claude-rc` servers in Herdr instead of tmux
