#!/usr/bin/env bash
# =============================================================================
# bootstrap.sh - https://github.com/solival/dev-vm-bootstrap
#
# Turns a fresh Ubuntu Server 26.04 (Hyper-V guest) into an always-on
# Kubernetes dev box for you and your AI coding agents:
#
#   * Docker Engine + buildx, containerd image store, QEMU binfmt
#     -> multi-arch image builds (linux/amd64 + linux/arm64)
#   * kind (containerd-based throwaway clusters) + local registry on :5001
#   * kubectl, helm, k9s, yq, kubectx/kubens, skopeo, gh, AWS CLI v2
#   * Node.js LTS, Python 3 + uv (agents' helper scripts, no containers needed)
#   * Claude Code, pi, opencode, Herdr and Rex
#   * zsh + oh-my-zsh, neovim (LazyVim), fzf, bat, eza, lazygit, git aliases
#   * SSH hardened for key login, tuned for VS Code Remote-SSH
#   * Prometheus node exporter (scraped by an external Prometheus)
#   * Helper commands (files/bin):
#       devk8s     - create/delete kind clusters wired to the local registry
#       claude-rc  - git-worktree setup + always-on Claude Remote Control
#
# Usage, straight from GitHub (fetches its files/ itself):
#   curl -fsSL https://raw.githubusercontent.com/solival/dev-vm-bootstrap/main/bootstrap.sh \
#     | sudo env GITHUB_KEYS_USER=<your-github-login> bash
# or from a clone:
#   sudo env GITHUB_KEYS_USER=<your-github-login> bash bootstrap.sh
#
# Run it as your normal user via sudo (not from a root login). Safe to re-run:
# it skips what is done and refreshes managed files and tools.
#
# Options (environment variables):
#   DEV_USER              user to set up              (default: $SUDO_USER)
#   GITHUB_KEYS_USER      import SSH keys from github.com/<user>.keys
#   SSH_PUBKEY            one public key to add to authorized_keys
#   DISABLE_SSH_PASSWORD  auto|yes|no  (auto = only if a key is installed) [auto]
#   GIT_USER_NAME         git user.name  (unset = leave as is)
#   GIT_USER_EMAIL        git user.email (unset = leave as is)
#   DEV_SHELL             zsh|bash  login shell of DEV_USER               [zsh]
#   INSTALL_NVIM          1|0  LazyVim starter config for neovim           [1]
#   INSTALL_PI            1|0  pi coding agent (npm)                        [1]
#   INSTALL_OPENCODE      1|0  opencode coding agent                        [1]
#   INSTALL_AWSCLI        1|0  AWS CLI v2                                   [1]
#   INSTALL_NODE_EXPORTER 1|0  Prometheus node exporter on :9100           [1]
#   METRICS_ALLOW_FROM    IPs/CIDRs (space or comma separated) allowed to
#                         scrape :9100 through ufw (unset = port closed)
#   INSTALL_REX           1|0  Rex terminal server (Superlogical)          [1]
#   INSTALL_HERDR         1|0  Herdr agent multiplexer                     [1]
#   INSTALL_TAILSCALE     1|0  Tailscale (reach the VM from anywhere)      [0]
#   INSTALL_TILT          1|0  Tilt (live-rebuild into kind)               [0]
#   EXTEND_ROOT_LV        1|0  grow Ubuntu's root LVM volume to fill disk  [1]
#   TIMEZONE              e.g. Pacific/Auckland (unset = leave as is)
#   REGISTRY_PORT         host port of the local registry                 [5001]
#   BOOTSTRAP_REF         git ref to fetch files/ from when not run
#                         from a clone                                   [main]
#   FORCE                 1 = run on an OS other than Ubuntu 26.04         [0]
#
# The whole script is inside main(), called on the last line, so a partly
# downloaded copy piped into bash does nothing.
# main's stdin is /dev/null, so nothing in the run can wait on the terminal.
# =============================================================================
set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Config
# -----------------------------------------------------------------------------
REPO_SLUG=solival/dev-vm-bootstrap
DEV_USER="${DEV_USER:-${SUDO_USER:-}}"
GITHUB_KEYS_USER="${GITHUB_KEYS_USER:-}"
SSH_PUBKEY="${SSH_PUBKEY:-}"
DISABLE_SSH_PASSWORD="${DISABLE_SSH_PASSWORD:-auto}"
GIT_USER_NAME="${GIT_USER_NAME:-}"
GIT_USER_EMAIL="${GIT_USER_EMAIL:-}"
DEV_SHELL="${DEV_SHELL:-zsh}"
INSTALL_NVIM="${INSTALL_NVIM:-1}"
INSTALL_PI="${INSTALL_PI:-1}"
INSTALL_OPENCODE="${INSTALL_OPENCODE:-1}"
INSTALL_AWSCLI="${INSTALL_AWSCLI:-1}"
INSTALL_NODE_EXPORTER="${INSTALL_NODE_EXPORTER:-1}"
METRICS_ALLOW_FROM="${METRICS_ALLOW_FROM:-}"
INSTALL_REX="${INSTALL_REX:-1}"
INSTALL_HERDR="${INSTALL_HERDR:-1}"
INSTALL_TAILSCALE="${INSTALL_TAILSCALE:-0}"
INSTALL_TILT="${INSTALL_TILT:-0}"
EXTEND_ROOT_LV="${EXTEND_ROOT_LV:-1}"
TIMEZONE="${TIMEZONE:-}"
REGISTRY_PORT="${REGISTRY_PORT:-5001}"
BOOTSTRAP_REF="${BOOTSTRAP_REF:-main}"
FORCE="${FORCE:-0}"

# Fingerprint of the AWS CLI release signing key (files/aws/awscli.pub), as
# published in the AWS CLI install guide.
AWSCLI_KEY_FPR=FB5DB77FD5C118B80511ADA8A6310ACC4672475C

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
c_blue=$'\e[1;34m'; c_yel=$'\e[1;33m'; c_red=$'\e[1;31m'; c_grn=$'\e[1;32m'; c_off=$'\e[0m'
WARNINGS=()
step() { printf '\n%s==> %s%s\n' "$c_blue" "$*" "$c_off"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '%s[warn]%s %s\n' "$c_yel" "$c_off" "$*" >&2; WARNINGS+=("$*"); }
die()  { printf '%s[error]%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }

# Run a command as the dev user (argv, no shell). For pipelines use
#   as_user bash -c '...'
# runuser instead of sudo: works the same with sudo-rs (Ubuntu's default sudo).
# stdin is /dev/null: when the script runs from a terminal, an interactive
# program (zsh -i, an installer that prompts) would otherwise grab the terminal
# and get stopped by SIGTTOU/SIGTTIN, hanging the run.
as_user() {
  (cd "$DEV_HOME" && runuser -u "$DEV_USER" -- env \
    HOME="$DEV_HOME" USER="$DEV_USER" LOGNAME="$DEV_USER" SHELL=/bin/bash \
    PATH="$DEV_HOME/.local/bin:/usr/local/bin:/usr/bin:/bin" \
    "$@" </dev/null)
}

# Latest release tag of a GitHub repo, without the (rate-limited) API.
gh_latest() {
  local url
  url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest")"
  printf '%s\n' "${url##*/tag/}"
}

# Install packages one by one, warning instead of failing (for "nice to have").
apt_optional() {
  local p
  for p in "$@"; do
    apt-get install -y --no-install-recommends "$p" >/dev/null 2>&1 \
      || warn "optional package '$p' could not be installed"
  done
}

# Verify a file against a sha256.
verify_sha256() { # file expected_hash
  local got; got="$(sha256sum "$1" | awk '{print $1}')"
  [[ "$got" == "$2" ]] || die "checksum mismatch for $1"
}

# Install a repo file (relative to files/) as a system file. Managed: it is
# overwritten on every run.
put() { # src dest mode
  install -D -m "$3" -o root -g root "$FILES/$1" "$2"
}

# Install a repo file into the dev user's home. Managed unless "once" is given,
# in which case an existing file is left alone.
put_user() { # src dest mode [once]
  if [[ "${4:-}" == once && -e "$2" ]]; then info "$2 exists - left unchanged"; return; fi
  as_user mkdir -p "$(dirname "$2")"
  install -m "$3" -o "$DEV_USER" -g "$DEV_GROUP" "$FILES/$1" "$2"
}

# Replace (or append) the "# >>> devbox >>>" ... "# <<< devbox <<<" block in a
# user-owned file with the block from files/. Everything else is kept.
put_block() { # src dest
  local src="$FILES/$1" dest="$2" kept="$TMP/block.kept"
  : > "$kept"
  if [[ -f "$dest" ]]; then
    awk '/^# >>> devbox >>>/{skip=1} !skip{print} /^# <<< devbox <<</{skip=0}' "$dest" > "$kept"
  fi
  {
    cat "$kept"
    if [[ -s "$kept" && -n "$(tail -n 1 "$kept")" ]]; then echo; fi
    cat "$src"
  } > "$TMP/block.new"
  if [[ ! -f "$dest" ]]; then
    touch "$dest"; chown "$DEV_USER:$DEV_GROUP" "$dest"; chmod 644 "$dest"
  fi
  cat "$TMP/block.new" > "$dest"   # keeps the file's owner and mode
}

# Clone a repo into the dev user's home, or fast-forward it if it is there.
git_sync() { # url dir
  if [[ -d "$2/.git" ]]; then
    as_user git -C "$2" pull --ff-only -q || warn "could not update $2"
  else
    as_user git clone -q --depth 1 "$1" "$2" || warn "could not clone $1"
  fi
}

# Find files/ next to this script, or download it from GitHub when the script
# was piped into bash.
locate_files() {
  local self="${BASH_SOURCE[0]:-}" dir
  if [[ -n "$self" && -f "$self" ]]; then
    dir="$(cd "$(dirname "$self")" && pwd -P)"
    if [[ -d "$dir/files" ]]; then FILES="$dir/files"; info "files: $FILES"; return; fi
  fi
  info "files/ not found next to the script - fetching $REPO_SLUG@$BOOTSTRAP_REF"
  mkdir -p "$TMP/repo"
  curl -fsSL "https://codeload.github.com/$REPO_SLUG/tar.gz/$BOOTSTRAP_REF" \
    | tar -xz -C "$TMP/repo" --strip-components=1 \
    || die "could not download $REPO_SLUG@$BOOTSTRAP_REF"
  [[ -d "$TMP/repo/files" ]] || die "$REPO_SLUG@$BOOTSTRAP_REF has no files/ directory"
  FILES="$TMP/repo/files"
}

# =============================================================================
main() {
  trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR
  TMP="$(mktemp -d)"
  chmod 755 "$TMP"  # the dev user reads some files from here
  trap 'rm -rf "$TMP"' EXIT

  # ---------------------------------------------------------------------------
  # Preflight
  # ---------------------------------------------------------------------------
  step "Preflight"
  [[ $EUID -eq 0 ]] || die "run with sudo:  sudo bash bootstrap.sh"
  [[ -n "$DEV_USER" && "$DEV_USER" != root ]] \
    || die "run via sudo from your normal user, or set DEV_USER=<name>"
  id "$DEV_USER" >/dev/null 2>&1 || die "user '$DEV_USER' does not exist"
  DEV_HOME="$(getent passwd "$DEV_USER" | cut -d: -f6)"
  DEV_GROUP="$(id -gn "$DEV_USER")"
  case "$DEV_SHELL" in zsh|bash) ;; *) die "DEV_SHELL must be zsh or bash" ;; esac

  # shellcheck source=/dev/null
  . /etc/os-release
  if [[ "${ID:-}" != ubuntu || "${VERSION_ID:-}" != 26.04 ]]; then
    [[ "$FORCE" == 1 ]] || die "expected Ubuntu 26.04, found ${PRETTY_NAME:-unknown} (set FORCE=1 to try anyway)"
    warn "not Ubuntu 26.04 - continuing because FORCE=1"
  fi

  ARCH="$(dpkg --print-architecture)"
  case "$ARCH" in amd64|arm64) ;; *) die "unsupported architecture: $ARCH" ;; esac
  UARCH="$(uname -m)"   # x86_64 | aarch64
  VIRT="$(systemd-detect-virt 2>/dev/null || true)"
  info "user=$DEV_USER home=$DEV_HOME arch=$ARCH virt=${VIRT:-none} os=${PRETTY_NAME:-?}"
  locate_files

  # ---------------------------------------------------------------------------
  # Disk: Ubuntu's installer gives the root LV only part of the disk by default
  # ---------------------------------------------------------------------------
  if [[ "$EXTEND_ROOT_LV" == 1 ]] && command -v lvs >/dev/null 2>&1; then
    step "Root volume"
    local root_src vg vg_free
    root_src="$(findmnt -no SOURCE /)"
    if lvs "$root_src" >/dev/null 2>&1; then
      vg="$(lvs --noheadings -o vg_name "$root_src" | xargs)"
      vg_free="$(vgs --noheadings --units b --nosuffix -o vg_free "$vg" | xargs)"
      if (( ${vg_free%.*} > 1073741824 )); then
        info "growing $root_src by $(( ${vg_free%.*} / 1073741824 )) GiB"
        lvextend -r -l +100%FREE "$root_src"
      else
        info "root LV already uses the whole volume group"
      fi
    else
      info "root is not on LVM - skipping"
    fi
  fi

  if [[ -n "$TIMEZONE" ]]; then timedatectl set-timezone "$TIMEZONE"; fi

  # ---------------------------------------------------------------------------
  # Base packages
  # ---------------------------------------------------------------------------
  step "Base packages"
  apt-get update -y
  apt-get upgrade -y
  apt-get install -y --no-install-recommends \
    ca-certificates curl wget gnupg lsb-release apt-transport-https \
    git git-lfs jq unzip zip tar xz-utils rsync tree file less vim \
    tmux htop build-essential make pkg-config \
    python3 python3-venv python3-pip pipx \
    python3-requests python3-yaml python3-pytest \
    openssh-server ssh-import-id ufw bash-completion \
    zsh fzf ripgrep fd-find direnv shellcheck neovim \
    dnsutils iputils-ping net-tools socat conntrack \
    qemu-user-binfmt skopeo \
    unattended-upgrades
  apt_optional bat eza procs lazygit 7zip unp btop kubectx

  # Debian/Ubuntu rename these binaries; give them their usual names.
  [[ -x /usr/bin/batcat ]] && ln -sf /usr/bin/batcat /usr/local/bin/bat
  [[ -x /usr/bin/fdfind ]] && ln -sf /usr/bin/fdfind /usr/local/bin/fd

  # Hyper-V integration (reports IP to Hyper-V Manager, VSS backups, etc.)
  if [[ "$VIRT" == microsoft ]]; then
    step "Hyper-V integration services"
    apt_optional linux-tools-virtual linux-cloud-tools-virtual
    local s
    for s in hv-kvp-daemon hv-vss-daemon hv-fcopy-daemon; do
      systemctl enable --now "$s.service" >/dev/null 2>&1 || true
    done
  fi

  # ---------------------------------------------------------------------------
  # Kernel tuning for kind, VS Code file watchers, and many agents
  # ---------------------------------------------------------------------------
  step "Kernel settings"
  put sysctl/90-devbox.conf /etc/sysctl.d/90-devbox.conf 0644
  sysctl --system >/dev/null

  # ---------------------------------------------------------------------------
  # SSH
  # ---------------------------------------------------------------------------
  step "SSH"
  install -d -m 700 -o "$DEV_USER" -g "$DEV_GROUP" "$DEV_HOME/.ssh"
  local auth_keys="$DEV_HOME/.ssh/authorized_keys"
  touch "$auth_keys"; chown "$DEV_USER:$DEV_GROUP" "$auth_keys"; chmod 600 "$auth_keys"

  if [[ -n "$SSH_PUBKEY" ]] && ! grep -qxF "$SSH_PUBKEY" "$auth_keys"; then
    printf '%s\n' "$SSH_PUBKEY" >> "$auth_keys"
    info "added SSH_PUBKEY"
  fi
  if [[ -n "$GITHUB_KEYS_USER" ]]; then
    as_user ssh-import-id "gh:$GITHUB_KEYS_USER" >/dev/null \
      && info "imported keys from github.com/$GITHUB_KEYS_USER"
  fi

  local sshd_dropin=/etc/ssh/sshd_config.d/05-devbox.conf disable_pw=no
  put ssh/05-devbox.conf "$sshd_dropin" 0644
  case "$DISABLE_SSH_PASSWORD" in
    yes) disable_pw=yes ;;
    auto) grep -qE '^(ssh-|ecdsa-|sk-)' "$auth_keys" && disable_pw=yes ;;
  esac
  if [[ "$disable_pw" == yes ]]; then
    printf '%s\n' "PasswordAuthentication no" "KbdInteractiveAuthentication no" >> "$sshd_dropin"
  else
    warn "no SSH key installed - password login left ON. Re-run with GITHUB_KEYS_USER or SSH_PUBKEY to lock it down."
  fi
  sshd -t || die "sshd config test failed (see $sshd_dropin)"
  systemctl enable ssh >/dev/null 2>&1 || true
  systemctl restart ssh

  # ---------------------------------------------------------------------------
  # Firewall
  # ---------------------------------------------------------------------------
  step "Firewall (ufw)"
  ufw allow OpenSSH >/dev/null
  ufw --force enable >/dev/null
  info "inbound: SSH only (the registry and clusters listen on 127.0.0.1)"

  # ---------------------------------------------------------------------------
  # Monitoring: node exporter for an external Prometheus
  # ---------------------------------------------------------------------------
  if [[ "$INSTALL_NODE_EXPORTER" == 1 ]]; then
    step "Prometheus node exporter (:9100)"
    install_node_exporter
  fi

  # ---------------------------------------------------------------------------
  # Apt repositories: Docker, GitHub CLI
  # ---------------------------------------------------------------------------
  step "Docker Engine + GitHub CLI"
  install -m 0755 -d /etc/apt/keyrings

  # Docker publishes a repo per Ubuntu release; fail clearly if it lags behind.
  curl -fsSI "https://download.docker.com/linux/ubuntu/dists/${VERSION_CODENAME}/stable/binary-$ARCH/Packages" >/dev/null \
    || die "Docker has no apt repo for Ubuntu '${VERSION_CODENAME}' yet"

  # Remove distro packages that conflict with Docker's own.
  local p
  for p in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
    if dpkg -s "$p" >/dev/null 2>&1; then apt-get remove -y "$p"; fi
  done

  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list

  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
  chmod a+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list

  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin gh

  # containerd image store: lets the default builder build AND keep multi-arch
  # images locally (docker buildx build --platform linux/amd64,linux/arm64 --load).
  if [[ ! -f /etc/docker/daemon.json ]]; then
    put docker/daemon.json /etc/docker/daemon.json 0644
    info "wrote /etc/docker/daemon.json"
  else
    info "/etc/docker/daemon.json exists - left unchanged"
    grep -q containerd-snapshotter /etc/docker/daemon.json \
      || warn "daemon.json has no containerd-snapshotter feature; multi-arch --load may not work"
  fi
  systemctl enable docker containerd >/dev/null
  systemctl restart docker
  usermod -aG docker "$DEV_USER"

  # ---------------------------------------------------------------------------
  # Multi-arch: QEMU binfmt handlers (qemu-user-binfmt, via systemd-binfmt)
  # ---------------------------------------------------------------------------
  step "Multi-arch emulation (QEMU binfmt)"
  systemctl restart systemd-binfmt || true
  local foreign=qemu-aarch64
  [[ "$ARCH" == arm64 ]] && foreign=qemu-x86_64
  if [[ -f /proc/sys/fs/binfmt_misc/$foreign ]] && grep -q '^flags:.*F' "/proc/sys/fs/binfmt_misc/$foreign"; then
    info "$foreign registered with fix-binary flag (works inside containers)"
  else
    info "registering handlers with tonistiigi/binfmt and adding a boot-time unit"
    put systemd/binfmt-qemu-docker.service /etc/systemd/system/binfmt-qemu-docker.service 0644
    systemctl daemon-reload
    systemctl enable --now binfmt-qemu-docker.service
  fi

  # ---------------------------------------------------------------------------
  # Kubernetes tooling (latest stable releases, checksums verified)
  # ---------------------------------------------------------------------------
  step "Kubernetes tools"

  local kubectl_ver
  kubectl_ver="$(curl -fsSL https://dl.k8s.io/release/stable.txt)"
  curl -fsSLo "$TMP/kubectl" "https://dl.k8s.io/release/$kubectl_ver/bin/linux/$ARCH/kubectl"
  verify_sha256 "$TMP/kubectl" "$(curl -fsSL "https://dl.k8s.io/release/$kubectl_ver/bin/linux/$ARCH/kubectl.sha256")"
  install -m 0755 "$TMP/kubectl" /usr/local/bin/kubectl
  info "kubectl $kubectl_ver"

  local kind_ver kind_url
  kind_ver="$(gh_latest kubernetes-sigs/kind)"
  kind_url="https://github.com/kubernetes-sigs/kind/releases/download/$kind_ver/kind-linux-$ARCH"
  curl -fsSLo "$TMP/kind" "$kind_url"
  verify_sha256 "$TMP/kind" "$(curl -fsSL "$kind_url.sha256sum" | awk '{print $1}')"
  install -m 0755 "$TMP/kind" /usr/local/bin/kind
  info "kind $kind_ver"

  local helm_ver helm_tgz
  helm_ver="$(gh_latest helm/helm)"
  helm_tgz="helm-$helm_ver-linux-$ARCH.tar.gz"
  curl -fsSLo "$TMP/$helm_tgz" "https://get.helm.sh/$helm_tgz"
  verify_sha256 "$TMP/$helm_tgz" "$(curl -fsSL "https://get.helm.sh/$helm_tgz.sha256sum" | awk '{print $1}')"
  tar -xzf "$TMP/$helm_tgz" -C "$TMP"
  install -m 0755 "$TMP/linux-$ARCH/helm" /usr/local/bin/helm
  info "helm $helm_ver"

  local k9s_ver
  if k9s_ver="$(gh_latest derailed/k9s)" \
     && curl -fsSLo "$TMP/k9s.deb" "https://github.com/derailed/k9s/releases/download/$k9s_ver/k9s_linux_$ARCH.deb"; then
    apt-get install -y "$TMP/k9s.deb" >/dev/null && info "k9s $k9s_ver"
  else
    warn "k9s download failed - skipped"
  fi

  if curl -fsSLo "$TMP/yq" "https://github.com/mikefarah/yq/releases/latest/download/yq_linux_$ARCH"; then
    install -m 0755 "$TMP/yq" /usr/local/bin/yq && info "yq $(/usr/local/bin/yq --version | awk '{print $NF}')"
  else
    warn "yq download failed - skipped"
  fi

  if [[ "$INSTALL_TILT" == 1 ]]; then
    curl -fsSL https://raw.githubusercontent.com/tilt-dev/tilt/master/scripts/install.sh | bash \
      || warn "Tilt install failed"
  fi

  # Completions (zsh gets kubectl/helm/gh from oh-my-zsh plugins).
  kubectl completion bash > /etc/bash_completion.d/kubectl
  helm completion bash    > /etc/bash_completion.d/helm
  kind completion bash    > /etc/bash_completion.d/kind
  gh completion -s bash   > /etc/bash_completion.d/gh
  install -d /usr/local/share/zsh/site-functions
  kind completion zsh     > /usr/local/share/zsh/site-functions/_kind

  # ---------------------------------------------------------------------------
  # AWS CLI v2 (official build, PGP signature verified)
  # ---------------------------------------------------------------------------
  if [[ "$INSTALL_AWSCLI" == 1 ]]; then
    step "AWS CLI v2"
    install_awscli || warn "AWS CLI install failed - see https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  fi

  # ---------------------------------------------------------------------------
  # Languages: Node.js LTS, Python tooling (uv)
  # ---------------------------------------------------------------------------
  step "Node.js LTS"
  install_node

  step "uv (Python scripts with inline dependencies)"
  install_uv

  # ---------------------------------------------------------------------------
  # Local image registry shared by all kind clusters (localhost:$REGISTRY_PORT)
  # ---------------------------------------------------------------------------
  step "Local registry (localhost:$REGISTRY_PORT)"
  if ! docker inspect kind-registry >/dev/null 2>&1; then
    docker run -d --restart=always --name kind-registry \
      -p "127.0.0.1:${REGISTRY_PORT}:5000" registry:2 >/dev/null
    info "started kind-registry"
  else
    docker start kind-registry >/dev/null 2>&1 || true
    info "kind-registry already exists"
  fi

  # ---------------------------------------------------------------------------
  # Helper commands and the claude-rc user unit
  # ---------------------------------------------------------------------------
  step "Helper commands"
  put bin/devk8s    /usr/local/bin/devk8s    0755
  put bin/claude-rc /usr/local/bin/claude-rc 0755
  info "devk8s, claude-rc"

  # Installed but not enabled: enable after "claude-rc first-run" (see README).
  put_user systemd/claude-rc.service "$DEV_HOME/.config/systemd/user/claude-rc.service" 0644
  # Keep the user's services (Remote Control, Rex, Herdr sessions) alive without a login.
  loginctl enable-linger "$DEV_USER"

  # ---------------------------------------------------------------------------
  # AI agents and multiplexers
  # ---------------------------------------------------------------------------
  step "Claude Code"
  if as_user bash -c 'curl -fsSL https://claude.ai/install.sh | bash' >/dev/null; then
    info "$(as_user claude --version 2>/dev/null || echo installed)"
  else
    warn "Claude Code install failed - run: curl -fsSL https://claude.ai/install.sh | bash"
  fi

  if [[ "$INSTALL_PI" == 1 ]]; then
    step "pi"
    if as_user npm install -g --ignore-scripts --no-fund --no-audit @earendil-works/pi-coding-agent >/dev/null; then
      info "pi $(as_user pi --version 2>/dev/null || echo installed)"
    else
      warn "pi install failed - run: npm install -g --ignore-scripts @earendil-works/pi-coding-agent"
    fi
  fi

  if [[ "$INSTALL_OPENCODE" == 1 ]]; then
    step "opencode"
    # Its installer always uses ~/.opencode/bin; link it into ~/.local/bin
    # instead of letting it edit the shell rc files.
    # Quiet: its download progress bar would fill the log. Failures still warn.
    if as_user bash -c 'curl -fsSL https://opencode.ai/install | bash -s -- --no-modify-path' >/dev/null 2>&1; then
      as_user mkdir -p "$DEV_HOME/.local/bin"
      as_user ln -sf "$DEV_HOME/.opencode/bin/opencode" "$DEV_HOME/.local/bin/opencode"
      info "opencode $(as_user opencode --version 2>/dev/null || echo installed)"
    else
      warn "opencode install failed - see https://opencode.ai"
    fi
  fi

  if [[ "$INSTALL_HERDR" == 1 ]]; then
    step "Herdr"
    as_user bash -c 'curl -fsSL https://herdr.dev/install.sh | sh' \
      || warn "Herdr install failed - see https://herdr.dev"
  fi

  if [[ "$INSTALL_REX" == 1 ]]; then
    step "Rex"
    # Adds Superlogical's package repo, so Rex updates with apt.
    curl -fsSL https://pkgs.superlogical.com/rex/install.sh | sh \
      || warn "Rex install failed - see https://superlogical.com/rex/docs/installation"
  fi

  if [[ "$INSTALL_TAILSCALE" == 1 ]]; then
    step "Tailscale"
    if curl -fsSL https://tailscale.com/install.sh | sh; then
      ufw allow in on tailscale0 >/dev/null
    else
      warn "Tailscale install failed"
    fi
  fi

  # ---------------------------------------------------------------------------
  # Shell, git and editor setup for the dev user
  # ---------------------------------------------------------------------------
  step "Shell (bash, zsh + oh-my-zsh)"
  put_block shell/bashrc.block "$DEV_HOME/.bashrc"
  setup_zsh

  step "Git"
  put_user git/devbox.gitconfig "$DEV_HOME/.config/devbox/gitconfig" 0644
  # Literal "~": git expands it, so the include works for whoever owns the file.
  # shellcheck disable=SC2088
  local inc='~/.config/devbox/gitconfig'
  if ! as_user git config --global --get-all include.path 2>/dev/null | grep -xF "$inc" >/dev/null; then
    as_user git config --global --add include.path "$inc"
  fi
  if [[ -n "$GIT_USER_NAME" ]]; then as_user git config --global user.name "$GIT_USER_NAME"; fi
  if [[ -n "$GIT_USER_EMAIL" ]]; then as_user git config --global user.email "$GIT_USER_EMAIL"; fi
  as_user git lfs install --skip-repo >/dev/null 2>&1 || true
  install -d -o "$DEV_USER" -g "$DEV_GROUP" -m 700 "$DEV_HOME/.kube"

  if [[ "$INSTALL_NVIM" == 1 ]]; then
    step "Neovim (LazyVim starter)"
    if [[ -e "$DEV_HOME/.config/nvim" ]]; then
      info "$DEV_HOME/.config/nvim exists - left unchanged"
    else
      # The starter becomes your own config: drop its git history (LazyVim docs).
      if as_user git clone -q --depth 1 https://github.com/LazyVim/starter "$DEV_HOME/.config/nvim"; then
        rm -rf "$DEV_HOME/.config/nvim/.git"
        info "plugins install on the first start of nvim"
      else
        warn "could not clone the LazyVim starter"
      fi
    fi
  fi

  self_check
  summary
}

# -----------------------------------------------------------------------------
# Install steps used by main
# -----------------------------------------------------------------------------
install_node_exporter() {
  # Debian's package: systemd unit, own "prometheus" user, security updates via
  # unattended-upgrades. --no-install-recommends skips the textfile collectors.
  apt-get install -y --no-install-recommends prometheus-node-exporter >/dev/null
  put node-exporter/prometheus-node-exporter.default /etc/default/prometheus-node-exporter 0644
  systemctl enable prometheus-node-exporter >/dev/null 2>&1
  systemctl restart prometheus-node-exporter
  info "$(prometheus-node-exporter --version 2>&1 | awk 'NR == 1')"

  # ufw keeps existing rules, so re-runs don't duplicate them. A source removed
  # from METRICS_ALLOW_FROM stays allowed: delete it with "ufw delete".
  local src
  if [[ -z "$METRICS_ALLOW_FROM" ]]; then
    warn "METRICS_ALLOW_FROM is unset - :9100 is closed in ufw, Prometheus can't scrape this VM"
    return
  fi
  for src in ${METRICS_ALLOW_FROM//,/ }; do
    ufw allow from "$src" to any port 9100 proto tcp comment node-exporter >/dev/null \
      || die "ufw rejected METRICS_ALLOW_FROM entry '$src'"
    info "ufw: allow $src -> :9100"
  done
}

install_awscli() {
  local zip="awscli-exe-linux-$UARCH.zip" gnupg="$TMP/gnupg" ok=0
  curl -fsSLo "$TMP/$zip"     "https://awscli.amazonaws.com/$zip"     || return 1
  curl -fsSLo "$TMP/$zip.sig" "https://awscli.amazonaws.com/$zip.sig" || return 1
  install -d -m 700 "$gnupg"
  verify_awscli_sig "$gnupg" "$TMP/$zip" && ok=1
  # gpg starts an agent for the temporary keyring; don't leave it running.
  gpgconf --homedir "$gnupg" --kill all >/dev/null 2>&1 || true
  ((ok)) || return 1
  unzip -q -o "$TMP/$zip" -d "$TMP/awscli" || return 1
  "$TMP/awscli/aws/install" -i /usr/local/aws-cli -b /usr/local/bin --update >/dev/null || return 1
  info "$(/usr/local/bin/aws --version)"
}

verify_awscli_sig() { # gnupg-home zip
  gpg --homedir "$1" --batch --quiet --import "$FILES/aws/awscli.pub" 2>/dev/null || return 1
  gpg --homedir "$1" --batch --with-colons --fingerprint 2>/dev/null \
    | grep "^fpr:::::::::$AWSCLI_KEY_FPR:" >/dev/null \
    || { warn "files/aws/awscli.pub has an unexpected fingerprint"; return 1; }
  gpg --homedir "$1" --batch --verify "$2.sig" "$2" 2>/dev/null \
    || { warn "AWS CLI signature check failed (key in files/aws/awscli.pub may need a refresh)"; return 1; }
}

install_node() {
  local narch ver tarball sum
  case "$ARCH" in amd64) narch=x64 ;; arm64) narch=arm64 ;; esac
  ver="$(curl -fsSL https://nodejs.org/dist/index.json \
    | jq -r '[.[] | select(.lts != false)][0].version')"
  [[ "$ver" == v* ]] || die "could not find the latest Node.js LTS version"
  if [[ "$(/opt/node/bin/node --version 2>/dev/null)" == "$ver" ]]; then
    info "node $ver already installed"
  else
    tarball="node-$ver-linux-$narch.tar.xz"
    curl -fsSLo "$TMP/$tarball" "https://nodejs.org/dist/$ver/$tarball"
    sum="$(curl -fsSL "https://nodejs.org/dist/$ver/SHASUMS256.txt" | awk -v f="$tarball" '$2 == f {print $1}')"
    verify_sha256 "$TMP/$tarball" "$sum"
    rm -rf "/opt/node-$ver"
    install -d "/opt/node-$ver"
    tar -xJf "$TMP/$tarball" -C "/opt/node-$ver" --strip-components=1 --no-same-owner
    ln -sfn "/opt/node-$ver" /opt/node
    find /opt -maxdepth 1 -name 'node-v*' ! -name "node-$ver" -exec rm -rf {} +
    info "node $ver"
  fi
  local b
  for b in node npm npx corepack; do ln -sf "/opt/node/bin/$b" "/usr/local/bin/$b"; done
  # Global npm packages (pi, ...) go to ~/.local, so they install without sudo.
  as_user npm config set prefix "$DEV_HOME/.local" >/dev/null
}

install_uv() {
  local ver triple tgz
  ver="$(gh_latest astral-sh/uv)"
  if [[ "$(/usr/local/bin/uv --version 2>/dev/null | awk '{print $2}')" == "$ver" ]]; then
    info "uv $ver already installed"; return
  fi
  triple="$UARCH-unknown-linux-gnu"
  tgz="uv-$triple.tar.gz"
  curl -fsSLo "$TMP/$tgz" "https://github.com/astral-sh/uv/releases/download/$ver/$tgz"
  verify_sha256 "$TMP/$tgz" "$(curl -fsSL "https://github.com/astral-sh/uv/releases/download/$ver/$tgz.sha256" | awk '{print $1}')"
  tar -xzf "$TMP/$tgz" -C "$TMP"
  install -m 0755 "$TMP/uv-$triple/uv" "$TMP/uv-$triple/uvx" /usr/local/bin/
  info "uv $ver"
}

setup_zsh() {
  local omz="$DEV_HOME/.oh-my-zsh" p
  git_sync https://github.com/ohmyzsh/ohmyzsh "$omz"
  for p in zsh-autosuggestions zsh-completions zsh-syntax-highlighting; do
    git_sync "https://github.com/zsh-users/$p" "$omz/custom/plugins/$p"
  done
  put_user shell/zshrc "$DEV_HOME/.config/devbox/zshrc" 0644
  put_user shell/zshrc.stub "$DEV_HOME/.zshrc" 0644 once
  if ! grep -q '.config/devbox/zshrc' "$DEV_HOME/.zshrc"; then
    warn "$DEV_HOME/.zshrc does not load the shared config - add: source \"\$HOME/.config/devbox/zshrc\""
  fi
  put_block shell/zshenv.block "$DEV_HOME/.zshenv"

  local want cur
  want="$(command -v "$DEV_SHELL")"
  cur="$(getent passwd "$DEV_USER" | cut -d: -f7)"
  if [[ "$cur" != "$want" ]]; then
    usermod -s "$want" "$DEV_USER"
    info "login shell: $cur -> $want (next login)"
  else
    info "login shell: $want"
  fi
}

# -----------------------------------------------------------------------------
# Self-check
# -----------------------------------------------------------------------------
self_check() {
  step "Self-check"
  docker buildx inspect --bootstrap >/dev/null 2>&1 || true
  local platforms other
  platforms="$(docker buildx inspect 2>/dev/null | awk -F': ' '/Platforms/ && !n++ {print $2}')"
  info "buildx platforms: ${platforms:-unknown}"
  [[ "$platforms" == *arm64* && "$platforms" == *amd64* ]] \
    || warn "buildx does not list both amd64 and arm64 yet - a reboot usually fixes it"
  other=amd64; [[ "$ARCH" == amd64 ]] && other=arm64
  if docker run --rm --platform "linux/$other" busybox uname -m >/dev/null 2>&1; then
    info "foreign-arch container runs: OK"
  else
    warn "could not run a foreign-arch container (check binfmt after reboot)"
  fi
  if [[ "$INSTALL_NODE_EXPORTER" == 1 ]]; then
    if curl -fsS http://127.0.0.1:9100/metrics 2>/dev/null | grep '^node_filesystem_avail_bytes' >/dev/null; then
      info "node exporter: OK"
    else
      warn "node exporter not answering on :9100 (systemctl status prometheus-node-exporter)"
    fi
  fi
  if curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null; then
    info "registry: OK"
  else
    warn "registry not answering on 127.0.0.1:${REGISTRY_PORT}"
  fi

  local t
  for t in node npm uv nvim fzf lazygit aws claude pi opencode herdr; do
    if as_user bash -c "command -v $t" >/dev/null 2>&1; then
      info "$t: $(as_user "$t" --version 2>/dev/null | awk 'NR == 1')"
    else
      case "$t" in
        aws)      [[ "$INSTALL_AWSCLI"   == 1 ]] || continue ;;
        pi)       [[ "$INSTALL_PI"       == 1 ]] || continue ;;
        opencode) [[ "$INSTALL_OPENCODE" == 1 ]] || continue ;;
        herdr)    [[ "$INSTALL_HERDR"    == 1 ]] || continue ;;
      esac
      warn "$t not found on the dev user's PATH"
    fi
  done

  # A helper script with an inline dependency, the way agents should write them.
  local py="$TMP/uv-check.py"
  printf '%s\n' '# /// script' '# dependencies = ["six"]' '# ///' 'import six; print("ok")' > "$py"
  chmod 644 "$py"
  if [[ "$(as_user uv run --quiet --script "$py" 2>/dev/null)" == ok ]]; then
    info "uv run --script with inline dependencies: OK"
  else
    warn "uv run --script failed (network? try: uv run --script <file>)"
  fi

  if as_user zsh -i -c 'exit 0' >/dev/null 2>&1; then
    info "zsh starts cleanly"
  else
    warn "zsh -i reported an error - run zsh and check the output"
  fi
  info "login shell: $(getent passwd "$DEV_USER" | cut -d: -f7)"
}

# -----------------------------------------------------------------------------
# Done
# -----------------------------------------------------------------------------
summary() {
  local ip
  ip="$(hostname -I | awk '{print $1}')"
  printf '\n%s==> Done%s\n' "$c_grn" "$c_off"
  cat <<EOF

Next steps (as $DEV_USER, after a reboot: sudo reboot):

  1. Connect:   ssh $DEV_USER@$ip          (VS Code: Remote-SSH -> same host)
  2. Sign in:   claude   then  /login
                gh auth login  &&  gh auth setup-git   (git uses gh's token)
                aws configure sso                       (dev account only)
                pi  /  opencode                         (log in on first start)
  3. Git:       git config --global user.name  "..."   (if not set via GIT_USER_NAME)
                git config --global user.email "..."
  4. Clusters:  devk8s up dev              (yours)
                devk8s up claude           (the agents' own cluster)
  5. Project:   git clone <repo> ~/projects/<repo>
                claude-rc init ~/projects/<repo>
                claude-rc first-run ~/projects/<repo>-claude   (answer prompts, Ctrl-C)
                claude-rc start
                systemctl --user enable claude-rc           (start on every boot)
  6. Agents:    rex skill setup --agent claude                 (Rex integration)
                herdr                                          (agent multiplexer)

  Multi-arch build + push to the local registry:
    docker buildx build --platform linux/amd64,linux/arm64 \\
      -t localhost:${REGISTRY_PORT}/myapp:dev --push .

EOF
  if ((${#WARNINGS[@]})); then
    printf '%sWarnings:%s\n' "$c_yel" "$c_off"
    printf '  - %s\n' "${WARNINGS[@]}"
  fi
}

# stdin from /dev/null: run from a terminal, apt/dpkg helpers, installers and
# "zsh -i" would otherwise try to use it and get stopped by SIGTTOU/SIGTTIN,
# hanging the run. (sudo has already read the password by now.)
main "$@" </dev/null
