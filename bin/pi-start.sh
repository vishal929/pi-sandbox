#!/bin/bash
set -euo pipefail

# get script location
SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
ROOT_DIR=$(dirname "$SCRIPT_DIR")

TEMPLATE="$ROOT_DIR/podman-compose.agent.template.yml"
PROXY_FILE="$ROOT_DIR/podman-compose.proxy.yml"
SESSIONS_DIR="$ROOT_DIR/sessions"
LOCKFILE="/tmp/pi-proxy.lock"

sanitize() { echo "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed 's/^-*//;s/-*$//'; }
session_exists() { [[ -f "$SESSIONS_DIR/$1/mounts.txt" ]]; }

usage() {
  echo "Usage:"
  echo "  pi-start [--name <name>] <DIR...>  # ephemeral if --name omitted (cleaned up on exit)"
  echo "  pi-start --name <name> <DIR...>    # create/update named persistent session"
  echo "  pi-start --name <name>             # restart saved named session"
  echo "  pi-list                            # list saved sessions"
  echo "  pi-destroy --name <name>           # destroy a saved named session"
}

NAME=""
DIRS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --name|-n) [[ $# -ge 2 ]] || { echo "--name requires a value"; usage; exit 1; }; NAME="$2"; shift 2;;
    -h|--help) usage; exit 0;;
    --) shift; while [[ $# -gt 0 ]]; do DIRS+=("$1"); shift; done; break;;
    -*) echo "Unknown option: $1"; usage; exit 1;;
    *) DIRS+=("$1"); shift;;
  esac
done

PERSISTENT=0
INSTANCE=""
MOUNTS_UPDATED=0

if [[ -n "$NAME" ]]; then
  INSTANCE=$(sanitize "$NAME")
  if [[ -z "$INSTANCE" ]]; then echo "Invalid session name: $NAME"; exit 1; fi
  PERSISTENT=1
  if [[ ${#DIRS[@]} -gt 0 ]]; then
    # create/update named session
    MOUNTS_UPDATED=1
    mkdir -p "$SESSIONS_DIR/$INSTANCE"
    : > "$SESSIONS_DIR/$INSTANCE/mounts.txt"
    for path in "${DIRS[@]}"; do
      realpath "$path" >> "$SESSIONS_DIR/$INSTANCE/mounts.txt"
    done
  elif session_exists "$INSTANCE"; then
    # restart saved session (no dirs given)
    mapfile -t DIRS < "$SESSIONS_DIR/$INSTANCE/mounts.txt"
  else
    echo "No saved session named '$NAME'."
    echo "Create it with: pi-start --name \"$NAME\" <DIR...>"
    echo ""
    echo "Saved sessions (pi-list):"
    ls -1 "$SESSIONS_DIR" 2>/dev/null || echo "  (none)"
    exit 1
  fi
else
  # ephemeral: no --name given
  if [[ ${#DIRS[@]} -eq 0 ]]; then usage; exit 1; fi
  RAND=$(cat /proc/sys/kernel/random/uuid 2>/dev/null | cut -c1-4 || echo $RANDOM)
  INSTANCE="i$(date +%s)-$$-${RAND}"
  INSTANCE=$(sanitize "$INSTANCE")
  PERSISTENT=0
fi

COMPOSE_FILE="$ROOT_DIR/podman-compose.${INSTANCE}.generated.yml"
PROJECT="pi-${INSTANCE}"
AGENT_CONTAINER="pi-agent-${INSTANCE}"
AGENT_VOLUME="pi-volume-${INSTANCE}"

# Cleanup must be registered BEFORE any `up` so ephemeral sessions never leak
# a container/volume when `up` fails or the script is interrupted.
# On session end: ephemeral => full cleanup (down -v + rm container/volume + rm compose).
# Named/persistent => stop only, keep container + volume + compose + mounts.txt for resume.
cleanup() {
  if [[ "$PERSISTENT" -eq 1 ]]; then
    if [[ -f "$COMPOSE_FILE" ]]; then
      podman compose -p "$PROJECT" -f "$COMPOSE_FILE" stop 2>/dev/null || true
    fi
    # Fallback when the generated compose file is missing.
    podman stop "$AGENT_CONTAINER" 2>/dev/null || true
    echo "Stopped ${AGENT_CONTAINER} (session '$INSTANCE' saved, restart with: pi-start --name \"$INSTANCE\")"
  else
    if [[ -f "$COMPOSE_FILE" ]]; then
      podman compose -p "$PROJECT" -f "$COMPOSE_FILE" down -v 2>/dev/null || true
    fi
    # Belt-and-suspenders: `down -v` should have removed the volume, but if
    # it failed (partial start, missing compose file, naming drift) make sure
    # no trace of this ephemeral instance survives. Unnamed sessions must
    # NEVER persist a volume.
    podman rm -f "$AGENT_CONTAINER" 2>/dev/null || true
    # Pinned `name:` volume plus legacy project-prefixed variants.
    podman volume rm "$AGENT_VOLUME" 2>/dev/null || true
    podman volume rm "${PROJECT}_${AGENT_VOLUME}" 2>/dev/null || true
    podman volume rm "${PROJECT}-${AGENT_VOLUME}" 2>/dev/null || true
    rm -f "$COMPOSE_FILE"
    echo "cleaned up ${AGENT_CONTAINER}"
  fi
  ( flock -x 200
    remaining=$(podman ps --format '{{.Names}}' 2>/dev/null | grep -c '^pi-agent-' || true)
    if [[ "$remaining" -eq 0 ]]; then
      echo "Last agent exited, stopping shared pi-proxy..."
      podman compose -p pi-proxy -f "$PROXY_FILE" down 2>/dev/null || true
    else
      echo "(${remaining} agent(s) still running, proxy left up)"
    fi
  ) 200>"$LOCKFILE"
}
trap cleanup EXIT INT TERM

# Shared network for agents -> shared proxy DNS (http://pi-proxy:3128)
podman network exists pi-shared-net || podman network create pi-shared-net

# Start shared proxy once (lock so two concurrent pi-starts don't race).
( flock -x 200
  if [[ "$(podman inspect -f '{{.State.Running}}' pi-proxy 2>/dev/null || echo false)" != "true" ]]; then
    echo "Starting shared pi-proxy..."
    podman compose -p pi-proxy -f "$PROXY_FILE" up -d
  fi
) 200>"$LOCKFILE"

# Build the volumes string from saved or supplied mounts
VOL_LINES="      - $ROOT_DIR/extensions/pi-permission-system/pi-permissions.jsonc:/home/node/.pi/agent/extensions/pi-permission-system/pi-permissions.jsonc:ro
"
VOL_LINES="${VOL_LINES}      - $ROOT_DIR/skills:/home/node/.pi/agent/skills:Z
"
VOL_LINES="${VOL_LINES}      - $ROOT_DIR/system/APPEND_SYSTEM.md:/home/node/.pi/agent/APPEND_SYSTEM.md:ro
"
VOL_LINES="${VOL_LINES}      - $ROOT_DIR/extensions/subagent:/home/node/.pi/agent/extensions/subagent:ro
"
VOL_LINES="${VOL_LINES}      - $ROOT_DIR/extensions/subagent/agents:/home/node/.pi/agent/agents:ro
"

for path in "${DIRS[@]}"; do
    abs_path=$(realpath "$path")
    dir_name=$(basename "$abs_path")
    VOL_LINES="${VOL_LINES}      - ${abs_path}:/home/workspace/${dir_name}:Z
"
done

export INSTANCE DYNAMIC_VOLUMES="${VOL_LINES}"
awk '{gsub(/\$\{INSTANCE\}/, ENVIRON["INSTANCE"]); gsub(/\$\{DYNAMIC_VOLUMES\}/, ENVIRON["DYNAMIC_VOLUMES"]); print}' "$TEMPLATE" > "$COMPOSE_FILE"

# Launch: named sessions reuse the SAME container + volume so every change
# inside the container (installed packages, files outside bind mounts, shell
# history, agent state in pi-volume-<name>) survives a stop/resume cycle.
# `up` may recreate the container (e.g. pull_policy:newer fetching a new image
# or a mounts change), which wipes the container overlay filesystem, so a
# pure resume must `start` the existing container instead of `up`.
if [[ "$PERSISTENT" -eq 1 ]] && podman container exists "$AGENT_CONTAINER" 2>/dev/null; then
  if [[ "$MOUNTS_UPDATED" -eq 1 ]]; then
    echo "Updating mounts for saved session '$INSTANCE'..."
    echo "Note: changing mounts recreates the container. The state volume"
    echo "(${AGENT_VOLUME}) is kept, but other container filesystem changes"
    echo "(e.g. packages installed outside the volume) will be reset."
    echo "Use 'pi-destroy --name \"$INSTANCE\"' for a full reset including the volume."
    # down WITHOUT -v: remove the container to apply the new mounts but KEEP the volume.
    podman compose -p "$PROJECT" -f "$COMPOSE_FILE" down 2>/dev/null || podman rm -f "$AGENT_CONTAINER" 2>/dev/null || true
    echo "Launching ${AGENT_CONTAINER}..."
    podman compose -p "$PROJECT" -f "$COMPOSE_FILE" up -d
  else
    # Pure resume: keep the exact same container (overlay FS) and volume.
    if [[ "$(podman inspect -f '{{.State.Running}}' "$AGENT_CONTAINER" 2>/dev/null || echo false)" == "true" ]]; then
      echo "${AGENT_CONTAINER} is already running. Attaching..."
    else
      echo "Resuming saved session '$INSTANCE' (${AGENT_CONTAINER})..."
      podman start "$AGENT_CONTAINER"
    fi
  fi
else
  echo "Launching ${AGENT_CONTAINER}..."
  podman compose -p "$PROJECT" -f "$COMPOSE_FILE" up -d
fi

echo "Container is running. Attaching to ${AGENT_CONTAINER}..."
podman attach "$AGENT_CONTAINER"
