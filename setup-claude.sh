#!/usr/bin/env bash
# Setup di Claude Code dentro un container Podman.
# Uso: bash setup-harness.sh
# Sul sistema installa solo Podman; tutto il resto vive nel container.

set -euo pipefail

IMAGE="claude-box"
HARNESS_DIR="$HOME/harness/claude"
RUN_CMD='podman run -it --rm --security-opt label=disable -e CLAUDE_CONFIG_DIR=/root/.claude -e GIT_CONFIG_GLOBAL=/root/.claude/gitconfig -v "$PWD":/work -v claude-config:/root/.claude -v claude-ssh:/root/.ssh --network host claude-box'

# 1. Podman
if ! command -v podman >/dev/null 2>&1; then
  echo ">> Installo Podman..."
  if command -v pacman >/dev/null 2>&1; then
    sudo pacman -S --needed --noconfirm podman
  elif command -v apt-get >/dev/null 2>&1; then
    sudo apt-get update && sudo apt-get install -y podman
  elif command -v dnf >/dev/null 2>&1; then
    sudo dnf install -y podman
  else
    echo "Gestore pacchetti non riconosciuto: installa Podman a mano e rilancia." >&2
    exit 1
  fi
else
  echo ">> Podman già installato."
fi

# 2. Podman senza root ha bisogno di un intervallo di subuid/subgid per l'utente
if ! grep -q "^$(id -un):" /etc/subuid 2>/dev/null; then
  echo ">> Configuro subuid/subgid per $(id -un)..."
  sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$(id -un)"
  podman system migrate
fi

# 3. Containerfile
echo ">> Creo $HARNESS_DIR/Containerfile"
mkdir -p "$HARNESS_DIR"
cat > "$HARNESS_DIR/Containerfile" <<'EOF'
FROM node:22-slim
RUN apt-get update && apt-get install -y --no-install-recommends git openssh-client ca-certificates && rm -rf /var/lib/apt/lists/*
RUN npm install -g @anthropic-ai/claude-code pnpm
WORKDIR /work
ENTRYPOINT ["claude"]
EOF

# 4. Immagine
echo ">> Costruisco l'immagine $IMAGE..."
podman build -t "$IMAGE" "$HARNESS_DIR"

# 5. Chiave SSH nel volume claude-ssh (creata solo se manca)
echo ">> Controllo la chiave SSH..."
podman run --rm --security-opt label=disable --entrypoint sh \
  -e KEY_COMMENT="claude-box@$(uname -n)" \
  -v claude-ssh:/root/.ssh "$IMAGE" -c '
    set -e
    chmod 700 /root/.ssh
    if [ ! -f /root/.ssh/id_ed25519 ]; then
      ssh-keygen -q -t ed25519 -N "" -C "$KEY_COMMENT" -f /root/.ssh/id_ed25519
      echo ">> Chiave SSH nuova creata."
    else
      echo ">> Chiave SSH già presente, la tengo."
    fi
    if ! grep -q "^github.com " /root/.ssh/known_hosts 2>/dev/null; then
      ssh-keyscan -t ed25519 github.com >> /root/.ssh/known_hosts 2>/dev/null || true
    fi
  '
SSH_PUBKEY="$(podman run --rm --security-opt label=disable --entrypoint cat \
  -v claude-ssh:/root/.ssh "$IMAGE" /root/.ssh/id_ed25519.pub)"

# 6. Autore git (nome ed email dei commit), salvato nel volume claude-config
#    Si possono passare anche così: GIT_NAME="..." GIT_EMAIL="..." bash setup-harness.sh
if podman run --rm --security-opt label=disable --entrypoint test \
     -v claude-config:/root/.claude "$IMAGE" -f /root/.claude/gitconfig; then
  echo ">> Autore git già configurato, lo tengo."
else
  GIT_NAME="${GIT_NAME:-}"
  GIT_EMAIL="${GIT_EMAIL:-}"
  DEF_NAME="$(git config --global user.name 2>/dev/null || true)"
  DEF_EMAIL="$(git config --global user.email 2>/dev/null || true)"
  if [ -z "$GIT_NAME" ]; then
    read -r -p "Nome per i commit git [$DEF_NAME]: " GIT_NAME </dev/tty || true
    GIT_NAME="${GIT_NAME:-$DEF_NAME}"
  fi
  if [ -z "$GIT_EMAIL" ]; then
    read -r -p "Email per i commit git [$DEF_EMAIL]: " GIT_EMAIL </dev/tty || true
    GIT_EMAIL="${GIT_EMAIL:-$DEF_EMAIL}"
  fi
  if [ -n "$GIT_NAME" ] && [ -n "$GIT_EMAIL" ]; then
    podman run --rm --security-opt label=disable --entrypoint sh \
      -e GIT_CONFIG_GLOBAL=/root/.claude/gitconfig -e GIT_NAME="$GIT_NAME" -e GIT_EMAIL="$GIT_EMAIL" \
      -v claude-config:/root/.claude "$IMAGE" -c '
        git config --global user.name "$GIT_NAME"
        git config --global user.email "$GIT_EMAIL"
        git config --global init.defaultBranch main
      '
    echo ">> Autore git impostato: $GIT_NAME <$GIT_EMAIL>"
  else
    echo ">> Nome o email mancanti: autore git non impostato, rilancia lo script per farlo." >&2
  fi
fi

# 7. Comando "claude" per bash, zsh e fish
add_alias() {
  local rc="$1"
  [ -f "$rc" ] || return 0
  if ! grep -q "$IMAGE" "$rc"; then
    printf '\n# Claude Code in container Podman\nalias claude=%s\n' "'$RUN_CMD'" >> "$rc"
    echo ">> Alias aggiunto a $rc"
  fi
}
add_alias "$HOME/.bashrc"
add_alias "$HOME/.zshrc"

if command -v fish >/dev/null 2>&1; then
  mkdir -p "$HOME/.config/fish/functions"
  cat > "$HOME/.config/fish/functions/claude.fish" <<EOF
function claude --description 'Claude Code in container Podman'
    $RUN_CMD \$argv
end
EOF
  echo ">> Funzione fish creata"
fi

echo
echo "Fatto. Apri un nuovo terminale, vai nella cartella di un progetto e scrivi: claude"
echo "Al primo avvio su questo computer ti chiederà di fare il login."
echo
echo "Chiave SSH pubblica da aggiungere su GitHub (Settings > SSH and GPG keys):"
echo
echo "$SSH_PUBKEY"
