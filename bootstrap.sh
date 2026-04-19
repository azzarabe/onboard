#!/usr/bin/env bash
# azzara-spirit bootstrap — onboard a new machine in one command.
# Usage: curl -fsSL <url> | bash
# Idempotent — safe to re-run. One browser login to GitHub is the only interactive step.
set -euo pipefail

# ── formatting ────────────────────────────────────────────────────────────────
BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; RED='\033[0;31m'; BOLD='\033[1m'; NC='\033[0m'
step()    { printf "\n${BLUE}${BOLD}[%s]${NC} %s\n" "$1" "$2"; }
ok()      { printf "  ${GREEN}✓${NC} %s\n" "$1"; }
warn()    { printf "  ${YELLOW}!${NC} %s\n" "$1"; }
die()     { printf "  ${RED}✗${NC} %s\n" "$1" >&2; exit 1; }

# ── constants ─────────────────────────────────────────────────────────────────
VPS_HOST="135.125.159.236"
VPS_USER="ubuntu"
VPS_ALIAS="azzara"
REPO_OWNER="azzarabe"
REPO_NAME="azzara-spirit"
REPO_SSH="git@github.com:${REPO_OWNER}/${REPO_NAME}.git"
CLONE_DEFAULT_PARENT="${HOME}/Projects"

# ── platform detect ───────────────────────────────────────────────────────────
step 1 "Detecting platform"
OS="$(uname -s)"
case "$OS" in
  Darwin)  PLATFORM=macos ;;
  Linux)   PLATFORM=linux ;;
  *)       die "Unsupported OS: $OS" ;;
esac
ok "Platform: $PLATFORM"

# ── prerequisites ─────────────────────────────────────────────────────────────
install_mac() {
  if ! command -v brew >/dev/null 2>&1; then
    warn "Homebrew not found — installing…"
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi
  for pkg in git gh jq; do
    command -v "$pkg" >/dev/null 2>&1 || { warn "installing $pkg…"; brew install "$pkg"; }
  done
}

install_linux() {
  if ! command -v gh >/dev/null 2>&1; then
    warn "installing gh via apt…"
    (type -p curl >/dev/null || sudo apt-get install -y curl)
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | sudo dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg
    sudo chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      | sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null
    sudo apt-get update
    sudo apt-get install -y gh jq git
  fi
}

step 2 "Installing prerequisites (git, gh, jq)"
case "$PLATFORM" in
  macos) install_mac ;;
  linux) install_linux ;;
esac
ok "prerequisites ready"

# ── github auth ───────────────────────────────────────────────────────────────
step 3 "Authenticating to GitHub"
if gh auth status -h github.com >/dev/null 2>&1; then
  ok "gh already authenticated as $(gh api /user --jq .login)"
else
  warn "opening browser for GitHub device flow — approve when prompted"
  gh auth login --hostname github.com --git-protocol ssh --web
  ok "gh authenticated as $(gh api /user --jq .login)"
fi

# Verify the authenticated account is azzarabe
WHO="$(gh api /user --jq .login)"
[ "$WHO" = "$REPO_OWNER" ] || die "Expected GitHub login '$REPO_OWNER', got '$WHO'. Log out and re-auth as the correct account."

# Wire gh into git for HTTPS pushes too, just in case
gh auth setup-git >/dev/null 2>&1 || true

# ── ssh key ───────────────────────────────────────────────────────────────────
step 4 "Ensuring SSH key exists"
SSH_KEY="$HOME/.ssh/id_ed25519"
if [ -f "${SSH_KEY}.pub" ]; then
  ok "SSH key already present: ${SSH_KEY}"
else
  warn "generating new ed25519 key…"
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  ssh-keygen -t ed25519 -N "" -C "$(whoami)@$(hostname)-$(date +%Y%m%d)" -f "$SSH_KEY"
  ok "generated $SSH_KEY"
fi

# ── upload key to github (this auto-propagates to VPS via AuthorizedKeysCommand) ──
step 5 "Publishing SSH public key to GitHub"
PUB="$(awk '{print $2}' "${SSH_KEY}.pub")"
if gh api /user/keys --jq '.[].key' | awk '{print $2}' | grep -qF "$PUB"; then
  ok "this public key is already on the GitHub account"
else
  TITLE="$(whoami)@$(hostname) ($(date +%Y-%m-%d))"
  gh ssh-key add "${SSH_KEY}.pub" --title "$TITLE" >/dev/null
  ok "added to GitHub as: $TITLE"
fi

# ── ssh alias ─────────────────────────────────────────────────────────────────
step 6 "Configuring SSH alias '$VPS_ALIAS'"
SSH_CFG="$HOME/.ssh/config"
touch "$SSH_CFG"; chmod 600 "$SSH_CFG"
if grep -qE "^Host[[:space:]]+${VPS_ALIAS}\b" "$SSH_CFG"; then
  ok "SSH config already has Host $VPS_ALIAS"
else
  cat >> "$SSH_CFG" <<EOF

Host $VPS_ALIAS
    HostName $VPS_HOST
    User $VPS_USER
EOF
  ok "appended Host $VPS_ALIAS to $SSH_CFG"
fi

# ── test VPS SSH ──────────────────────────────────────────────────────────────
step 7 "Verifying VPS access"
# Trust the host on first connection; the VPS publishes keys live from GitHub so this should work instantly.
SSH_OUT="$(ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$VPS_ALIAS" 'hostname' 2>&1)" || SSH_OUT="FAIL: $SSH_OUT"
if [[ "$SSH_OUT" == vps-* ]]; then
  ok "SSH to '$VPS_ALIAS' works — hostname: $SSH_OUT"
else
  die "SSH to VPS failed: $SSH_OUT"
fi

# ── clone repo ────────────────────────────────────────────────────────────────
step 8 "Cloning $REPO_OWNER/$REPO_NAME locally"
# If any parent dir already has a clone, skip
EXISTING="$(find "$HOME" -maxdepth 4 -type d -name "$REPO_NAME" 2>/dev/null | head -1 || true)"
if [ -n "$EXISTING" ]; then
  ok "repo already cloned at: $EXISTING"
  CLONE_DIR="$EXISTING"
else
  mkdir -p "$CLONE_DEFAULT_PARENT"
  CLONE_DIR="$CLONE_DEFAULT_PARENT/$REPO_NAME"
  gh repo clone "$REPO_OWNER/$REPO_NAME" "$CLONE_DIR"
  ok "cloned to $CLONE_DIR"
fi

# ── install ~/.claude/CLAUDE.md ──────────────────────────────────────────────
step 9 "Installing global ~/.claude/CLAUDE.md"
mkdir -p "$HOME/.claude"
CANON="$CLONE_DIR/docs/onboarding/global-claude-md.md"
if [ -f "$CANON" ]; then
  if [ -f "$HOME/.claude/CLAUDE.md" ] && ! diff -q "$CANON" "$HOME/.claude/CLAUDE.md" >/dev/null; then
    cp "$HOME/.claude/CLAUDE.md" "$HOME/.claude/CLAUDE.md.bak.$(date +%Y%m%d%H%M%S)"
    warn "backed up existing ~/.claude/CLAUDE.md"
  fi
  cp "$CANON" "$HOME/.claude/CLAUDE.md"
  ok "installed global CLAUDE.md"
else
  warn "$CANON not found in the repo — skipping"
fi

# ── summary ───────────────────────────────────────────────────────────────────
printf "\n${GREEN}${BOLD}✓ Onboarding complete.${NC}\n\n"
printf "  Repo:           ${BOLD}%s${NC}\n" "$CLONE_DIR"
printf "  VPS alias:      ${BOLD}ssh %s${NC}\n" "$VPS_ALIAS"
printf "  Global stanza:  ${BOLD}~/.claude/CLAUDE.md${NC}\n\n"
printf "Next: open Claude Code on this machine and ask:\n"
printf "  ${BOLD}\"Where does Azzara DNS live?\"${NC}\n"
printf "If the answer is Cloudflare, you're fully wired.\n"
