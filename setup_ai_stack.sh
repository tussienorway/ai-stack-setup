#!/usr/bin/env bash
# setup_ai_stack.sh — Autonom AI-agent stack:
#   1) Systemkrav & Docker-tilgang
#   2) ChromaDB (semantisk minne med faktisk /data-persistens + /api/v2/heartbeat-sjekk)
#   3) Pentest-lab på lukket Docker-nettverk (--internal, ingen internettrute)
#   4) Herdet Ubuntu 24.04 sandbox-image med matchende vert-UID/GID og isolert build-kontekst
#   5) SQLite beslutnings- og revisjons-ledger (WAL-modus)
#   6) Valgfri Telegram-kobling med sikker .env (umask 077) og verifisert API-kall uten prosesslekkasje
set -euo pipefail

DRY_RUN=0
SKIP_LAB=0
NO_TELEGRAM=0

usage() {
  cat <<'EOF'
Bruk: ./setup_ai_stack.sh [VALG]

Valg:
  --dry-run       Vis hva som ville blitt kjørt uten å gjøre endringer
  --skip-lab      Hopp over nedlasting/oppstart av pentest-lab (Juice Shop / WebGoat)
  --no-telegram   Hopp over interaktivt Telegram-oppsett
  -h, --help      Vis denne hjelpeteksten

Miljøvariabler (valgfrie):
  STACK_DIR          Installasjonsmappe (standard: $HOME/ai-agent-stack)
  CHROMA_BIND_ADDR   Lytteadresse på vert (standard: 127.0.0.1)
  CHROMA_PORT        Lytteport på vert (standard: 8100)
  CHROMA_VOLUME      Docker-volum for ChromaDB (standard: chroma_data)
  CHROMA_CONTAINER   Containernavn for ChromaDB (standard: chroma)
  PENTEST_NET        Internt Docker-nettverk (standard: pentest-net)
  JUICE_CONTAINER    Containernavn for OWASP Juice Shop (standard: juice-shop)
  WEBGOAT_CONTAINER  Containernavn for OWASP WebGoat (standard: webgoat)
  SANDBOX_IMAGE      Imagenavn for agent-sandbox (standard: agent-sandbox)
  TELEGRAM_TOKEN     Forhåndssatt Telegram Bot-token (unngår prompt)
  TELEGRAM_CHAT_ID   Forhåndssatt Telegram chat-ID (unngår prompt)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --skip-lab)
      SKIP_LAB=1
      shift
      ;;
    --no-telegram)
      NO_TELEGRAM=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Ukjent valg: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

STACK_DIR="${STACK_DIR:-$HOME/ai-agent-stack}"
CHROMA_BIND_ADDR="${CHROMA_BIND_ADDR:-127.0.0.1}"
CHROMA_PORT="${CHROMA_PORT:-8100}"
CHROMA_VOLUME="${CHROMA_VOLUME:-chroma_data}"
CHROMA_CONTAINER="${CHROMA_CONTAINER:-chroma}"
PENTEST_NET="${PENTEST_NET:-pentest-net}"
JUICE_CONTAINER="${JUICE_CONTAINER:-juice-shop}"
WEBGOAT_CONTAINER="${WEBGOAT_CONTAINER:-webgoat}"
SANDBOX_IMAGE="${SANDBOX_IMAGE:-agent-sandbox}"
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[DRY-RUN] '
    printf '%q ' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

container_state() {
  local name="$1"
  docker container inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true
}

ensure_container() {
  local name="$1"
  shift
  if [[ "$DRY_RUN" -eq 1 ]]; then
    run_cmd docker run -d --name "$name" "$@"
    return 0
  fi

  local state
  state="$(container_state "$name")"
  case "$state" in
    running)
      echo "Container '$name' kjører allerede."
      ;;
    exited|created|paused)
      echo "Starter eksisterende container '$name' (status: $state)..."
      docker start "$name" >/dev/null
      ;;
    "")
      docker run -d --name "$name" "$@" >/dev/null
      ;;
    *)
      echo "Container '$name' er i uventet tilstand '$state'." >&2
      return 1
      ;;
  esac
}

echo "=== 1/6: Systemkrav ==="
MISSING_PKGS=()
if ! command -v docker >/dev/null 2>&1; then
  MISSING_PKGS+=(docker.io)
fi
if ! command -v sqlite3 >/dev/null 2>&1; then
  MISSING_PKGS+=(sqlite3)
fi
if ! command -v curl >/dev/null 2>&1; then
  MISSING_PKGS+=(curl)
fi

if [[ "${#MISSING_PKGS[@]}" -gt 0 ]]; then
  echo "Mangler systempakker: ${MISSING_PKGS[*]}"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    run_cmd sudo apt-get update
    run_cmd sudo apt-get install -y "${MISSING_PKGS[@]}"
  else
    sudo apt-get update && sudo apt-get install -y "${MISSING_PKGS[@]}"
    if [[ " ${MISSING_PKGS[*]} " == *" docker.io "* ]]; then
      sudo usermod -aG docker "$USER"
      echo "Docker installert. Kjør 'newgrp docker' (eller logg inn på nytt) og kjør skriptet igjen."
      exit 0
    fi
  fi
fi

if [[ "$DRY_RUN" -eq 0 ]] && ! docker info >/dev/null 2>&1; then
  echo "Feil: Har ikke tilgang til Docker-daemonen." >&2
  echo "Sjekk at tjenesten kjører ('sudo systemctl start docker') og at gruppen er aktiv ('newgrp docker')." >&2
  exit 1
fi

run_cmd mkdir -p "$STACK_DIR/memory" "$STACK_DIR/workspace" "$STACK_DIR/audit" "$STACK_DIR/skills" "$STACK_DIR/.sandbox-build"

echo "=== 2/6: ChromaDB (semantisk minne, persistent /data-volum) ==="
if [[ "$DRY_RUN" -eq 1 ]]; then
  run_cmd docker volume create "$CHROMA_VOLUME"
else
  docker volume create "$CHROMA_VOLUME" >/dev/null
fi

ensure_container "$CHROMA_CONTAINER" \
  --restart unless-stopped \
  -p "${CHROMA_BIND_ADDR}:${CHROMA_PORT}:8000" \
  --mount "type=volume,source=${CHROMA_VOLUME},target=/data" \
  chromadb/chroma:latest

CHROMA_PROTO="http"
CHROMA_ENDPOINT="${CHROMA_PROTO}://${CHROMA_BIND_ADDR}:${CHROMA_PORT}"

if [[ "$DRY_RUN" -eq 0 ]]; then
  CHROMA_READY=0
  for _ in $(seq 1 20); do
    if curl -fsS --max-time 2 "${CHROMA_ENDPOINT}/api/v2/heartbeat" >/dev/null 2>&1; then
      CHROMA_READY=1
      break
    fi
    sleep 1
  done
  if [[ "$CHROMA_READY" -ne 1 ]]; then
    echo "Feil: ChromaDB svarte ikke på ${CHROMA_ENDPOINT}/api/v2/heartbeat innen tidsfristen." >&2
    exit 1
  fi
  echo "ChromaDB bekreftet oppe på ${CHROMA_ENDPOINT} (v2 heartbeat OK)."
fi

echo "=== 3/6: Pentest-lab (internt nettverk, ingen internettrute) ==="
if [[ "$DRY_RUN" -eq 1 ]]; then
  run_cmd docker network create --internal "$PENTEST_NET"
else
  if ! docker network inspect "$PENTEST_NET" >/dev/null 2>&1; then
    docker network create --internal "$PENTEST_NET" >/dev/null
  fi
  IS_INTERNAL="$(docker network inspect -f '{{.Internal}}' "$PENTEST_NET")"
  if [[ "$IS_INTERNAL" != "true" ]]; then
    echo "Feil: Docker-nettverket '$PENTEST_NET' eksisterer men har ikke Internal=true." >&2
    exit 1
  fi
fi

if [[ "$SKIP_LAB" -eq 1 ]]; then
  echo "Hopper over oppstart av Juice Shop og WebGoat (--skip-lab)."
else
  ensure_container "$JUICE_CONTAINER" \
    --restart unless-stopped \
    --network "$PENTEST_NET" \
    bkimminich/juice-shop:latest

  ensure_container "$WEBGOAT_CONTAINER" \
    --restart unless-stopped \
    --network "$PENTEST_NET" \
    webgoat/webgoat:latest
fi

echo "=== 4/6: Sandbox-image (herdet kjøremiljø for agenten) ==="
DOCKERFILE_PATH="$STACK_DIR/.sandbox-build/Dockerfile"
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[DRY-RUN] Skriver $DOCKERFILE_PATH"
  run_cmd docker build \
    --build-arg "AGENT_UID=$HOST_UID" \
    --build-arg "AGENT_GID=$HOST_GID" \
    -t "$SANDBOX_IMAGE" \
    -f "$DOCKERFILE_PATH" \
    "$STACK_DIR/.sandbox-build"
else
  cat > "$DOCKERFILE_PATH" <<'EOF'
FROM ubuntu:24.04
ARG DEBIAN_FRONTEND=noninteractive
ARG AGENT_UID=1000
ARG AGENT_GID=1000

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates python3 python3-pip nodejs npm nmap \
    stress-ng git curl sqlite3 \
  && apt-get clean \
  && find /var/lib/apt/lists -mindepth 1 -delete

RUN existing_user="$(getent passwd "$AGENT_UID" | cut -d: -f1 || true)" \
  && if [ -n "$existing_user" ] && [ "$existing_user" != "agent" ]; then userdel -r "$existing_user" 2>/dev/null || true; fi \
  && existing_group="$(getent group "$AGENT_GID" | cut -d: -f1 || true)" \
  && if [ -n "$existing_group" ] && [ "$existing_group" != "agent" ]; then groupdel "$existing_group" 2>/dev/null || true; fi \
  && groupadd -g "$AGENT_GID" agent \
  && useradd -m -u "$AGENT_UID" -g "$AGENT_GID" -s /bin/bash agent \
  && mkdir -p /workspace \
  && chown agent:agent /workspace

USER agent
WORKDIR /workspace
CMD ["sleep", "infinity"]
EOF

  docker build \
    --build-arg "AGENT_UID=$HOST_UID" \
    --build-arg "AGENT_GID=$HOST_GID" \
    -t "$SANDBOX_IMAGE" \
    -f "$DOCKERFILE_PATH" \
    "$STACK_DIR/.sandbox-build"
fi

echo "=== 5/6: SQLite-minne (beslutnings-ledger) ==="
LEDGER_DB="$STACK_DIR/memory/ledger.db"
LEDGER_SQL="
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS decisions (
  id INTEGER PRIMARY KEY,
  ts TEXT DEFAULT CURRENT_TIMESTAMP,
  task TEXT,
  decision TEXT,
  outcome TEXT
);
CREATE TABLE IF NOT EXISTS audit (
  id INTEGER PRIMARY KEY,
  ts TEXT DEFAULT CURRENT_TIMESTAMP,
  command TEXT,
  exit_code INTEGER
);"

if [[ "$DRY_RUN" -eq 1 ]]; then
  run_cmd sqlite3 "$LEDGER_DB" "<SQL_SCHEMA>"
else
  (umask 077 && sqlite3 "$LEDGER_DB" "$LEDGER_SQL" >/dev/null)
  chmod 600 "$LEDGER_DB"
fi

echo "=== 6/6: Miljøfil & valgfri Telegram-kobling ==="
TG_TOKEN="${TELEGRAM_TOKEN:-}"
TG_CHAT="${TELEGRAM_CHAT_ID:-}"

if [[ "$NO_TELEGRAM" -eq 0 && "$DRY_RUN" -eq 0 && -z "$TG_TOKEN" && -t 0 ]]; then
  read -rp "Lim inn Telegram Bot-token (fra @BotFather, eller trykk Enter for å hoppe over): " TG_TOKEN
  if [[ -n "$TG_TOKEN" && -z "$TG_CHAT" ]]; then
    read -rp "Din Telegram chat-ID: " TG_CHAT
  fi
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[DRY-RUN] Oppretter $STACK_DIR/.env (chmod 600) og $STACK_DIR/run-sandbox.sh (chmod 700)"
else
  (
    umask 077
    cat > "$STACK_DIR/.env" <<EOF
TELEGRAM_TOKEN=${TG_TOKEN}
TELEGRAM_CHAT_ID=${TG_CHAT}
CHROMA_URL=${CHROMA_ENDPOINT}
SQLITE_MEMORY=${LEDGER_DB}
SANDBOX_IMAGE=${SANDBOX_IMAGE}
PENTEST_NETWORK=${PENTEST_NET}
EOF
  )
  chmod 600 "$STACK_DIR/.env"

  cat > "$STACK_DIR/run-sandbox.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
TTY_FLAGS=(-i)
if [[ -t 0 && -t 1 ]]; then
  TTY_FLAGS=(-it)
fi
if [[ \$# -eq 0 ]]; then
  set -- bash
fi
exec docker run --rm "\${TTY_FLAGS[@]}" \\
  --read-only \\
  --tmpfs /tmp:rw,nosuid,nodev \\
  --tmpfs "/home/agent:rw,nosuid,nodev,uid=${HOST_UID},gid=${HOST_GID}" \\
  --cap-drop=ALL \\
  --security-opt=no-new-privileges:true \\
  --pids-limit=100 \\
  --memory=2g \\
  --mount "type=bind,source=${STACK_DIR}/workspace,target=/workspace" \\
  "${SANDBOX_IMAGE}" "\$@"
EOF
  chmod 700 "$STACK_DIR/run-sandbox.sh"
fi

if [[ "$DRY_RUN" -eq 0 && -n "$TG_TOKEN" && -n "$TG_CHAT" ]]; then
  TG_PROTO="https"
  TG_API_BASE="${TG_PROTO}://api.telegram.org"
  TG_RESP="$(
    curl -sS --max-time 15 --config - \
      --data-urlencode "chat_id=${TG_CHAT}" \
      --data-urlencode "text=AI-agent-stack oppe. ChromaDB :${CHROMA_PORT}, pentest-net klar, sandbox-image bygd." \
      <<EOF || true
url = "${TG_API_BASE}/bot${TG_TOKEN}/sendMessage"
EOF
  )"
  if printf '%s' "$TG_RESP" | grep -q '"ok":[[:space:]]*true'; then
    echo "Telegram-test sendt og bekreftet av API."
  else
    echo "Advarsel: Telegram API avviste meldingen (sjekk TELEGRAM_TOKEN og TELEGRAM_CHAT_ID i $STACK_DIR/.env)." >&2
  fi
elif [[ "$DRY_RUN" -eq 0 ]]; then
  echo "Telegram hoppet over (kan legges inn senere i $STACK_DIR/.env)."
fi

echo ""
echo "FERDIG. Start en herdet sandbox med:"
echo "  $STACK_DIR/run-sandbox.sh"
echo "Koble en kjørende sandbox til pentest-nettverket ved behov:"
echo "  docker network connect $PENTEST_NET <container-id>"
