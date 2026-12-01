# AI Agent Stack Setup (`setup_ai_stack.sh`)

Et herdet, idempotent oppsettsskript for Linux (VM eller WSL2) som ruller ut et lokalt kjøremiljø for autonome AI-agenter med isolert Docker-sandbox, persistent semantisk minne, beslutnings-ledger og et lukket sikkerhetslaboratorium.

## Hva skriptet setter opp

| Steg | Komponent | Detaljer |
|------|-----------|----------|
| **1/6** | **Systemkrav** | Verifiserer og installerer `docker.io`, `sqlite3` og `curl` ved behov, samt sjekker aktiv tilgang til Docker-daemonen. |
| **2/6** | **ChromaDB** | Starter `chromadb/chroma:latest` bundet til `127.0.0.1:8100` med persistent Docker-volum montert på `/data` og verifiserer `/api/v2/heartbeat`. |
| **3/6** | **Pentest-lab** | Oppretter et lukket Docker-nettverk (`--internal`, uten utgående internettrute) med OWASP Juice Shop (`:3000`) og OWASP WebGoat (`:8080` / `:9090`). Kan hoppes over med `--skip-lab`. |
| **4/6** | **Agent-sandbox** | Bygger et herdet `ubuntu:24.04`-basert image (`agent-sandbox`) i en isolert build-kontekst med bruker-UID/GID tilpasset verten, slik at `/workspace` er skrivbar selv under `--read-only` rotfilsystem. |
| **5/6** | **SQLite-minne** | Oppretter `memory/ledger.db` (`chmod 600`, `WAL`-modus) med tabellene `decisions` og `audit` for sporbar loggføring. |
| **6/6** | **Miljø & Telegram** | Genererer `.env` (`chmod 600` via `umask 077`), startskriptet `run-sandbox.sh` (`chmod 700`) og valgfri Telegram-varsling verifisert mot Telegram Bot API uten at token eksponeres i prosesslisten. |

## Hurtigstart

```bash
chmod +x setup_ai_stack.sh

# Forhåndsvis alle kommandoer uten endringer på systemet:
./setup_ai_stack.sh --dry-run

# Full installasjon (interaktivt Telegram-valg):
./setup_ai_stack.sh

# Kun kjernestabel uten nedlasting av pentest-containere og uten Telegram-prompt:
./setup_ai_stack.sh --skip-lab --no-telegram
```

## Bruke den herdede sandboxen

Etter kjøring genereres et ferdig startskript i `$STACK_DIR/run-sandbox.sh` (standard `~/ai-agent-stack/run-sandbox.sh`):

```bash
# Start interaktivt skall i herdet sandbox:
~/ai-agent-stack/run-sandbox.sh

# Kjør enkeltkommando ikke-interaktivt:
~/ai-agent-stack/run-sandbox.sh python3 --version
```

Sandboxen kjøres med følgende sikkerhetsbegrensninger:
- `--read-only` rotfilsystem
- `--tmpfs /tmp` og `--tmpfs /home/agent` (`nosuid,nodev`)
- `--cap-drop=ALL` og `--security-opt=no-new-privileges:true`
- `--pids-limit=100` og `--memory=2g`
- Kun `$STACK_DIR/workspace` er montert skrivbar til `/workspace`

For å koble en kjørende sandbox-container til det lukkede lab-nettverket:

```bash
docker network connect pentest-net <container-id>
```

## Konfigurasjon (miljøvariabler)

| Variabel | Standardverdi | Beskrivelse |
|----------|---------------|-------------|
| `STACK_DIR` | `$HOME/ai-agent-stack` | Katalog for arbeidsområde, SQLite-ledger og `.env` |
| `CHROMA_BIND_ADDR` | `127.0.0.1` | Vertsadresse for ChromaDB |
| `CHROMA_PORT` | `8100` | Vertsport for ChromaDB |
| `CHROMA_VOLUME` | `chroma_data` | Docker-volum for `/data` i ChromaDB |
| `PENTEST_NET` | `pentest-net` | Navn på `--internal` Docker-nettverk |
| `SANDBOX_IMAGE` | `agent-sandbox` | Navn på lokalt sandbox-image |
| `TELEGRAM_TOKEN` | *(tom)* | Valgfritt BotFather-token |
| `TELEGRAM_CHAT_ID` | *(tom)* | Valgfri mottaker-ID for statusmelding |

## Lisens

MIT — se [LICENSE](LICENSE).
