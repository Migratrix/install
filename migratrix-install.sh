#!/usr/bin/env bash
#
# migratrix-install — one-shot local setup for the Migratrix agent (macOS / Linux).
#
# Prepares the working directory for `docker compose up`, tailored to a TLS mode:
#   localhost  mkcert-trusted cert for agent.localhost   (default on a machine with a desktop: the agent is
#              reached by a browser on this same machine only)
#   managed    Migratrix issues a subdomain + cert when the agent registers
#   custom     your domain; cert uploaded in Settings → Agents → Configure Agent, pushed on register
#   ip         direct IP;  cert uploaded in Settings → Agents → Configure Agent, pushed on register
#
# On a server without a desktop there is no default: choose --mode managed, custom or ip.
#
# Every mode lays down ./certs, ./traefik/dynamic/tls.yml (a bootstrap cert so
# Traefik serves TLS immediately) and .env. For non-localhost modes the agent
# hot-swaps the real certificate in after it connects to the orchestrator.
#
# Usage:
#   migratrix-install.sh [--api-key <KEY>] [--mode <MODE>] [--host <HOST>] [--orchestrator-url <URL>] \
#                        [--github-token <TOKEN>] [--github-user <USER>] [--no-pull] \
#                        [--proxy <URL>] [--no-proxy <LIST>] [--ca-file <PEM>] \
#                        [--https-port <PORT>] [--agent-port <PORT>] [--replace]
#   migratrix-install.sh --upgrade [--unattended] [--github-token <TOKEN>] [--github-user <USER>] [--no-pull] \
#                        [--proxy <URL>] [--no-proxy <LIST>] [--ca-file <PEM>] [--replace]
#   migratrix-install.sh --upgrade-schedule on|off
#
# Exit codes: 0 done (with --upgrade also: nothing to upgrade, or the upgrade was refused or postponed - the
# reason is printed and nothing changed); 1 an error (the message says which); 3 the files are prepared but Docker
# is not installed or not running, so nothing was pulled or started (with --upgrade: nothing changed); 4 a port the
# agent publishes is already in use on this machine (nothing was written); 5 --upgrade: the new version failed its
# start checks and the previous one runs again (rolled back); 6 --upgrade: the rollback failed too (both errors are
# printed; the agent's work waits in the queue until an agent runs).
#
# Agent upgrade by drain in place (PD-9a design 4.2, decisions O-U1..O-U12): --upgrade pulls the new images with
# the new tags in a temporary env file (.env is not touched), hands the new agent image's engines lock to the
# running agent so it fetches the engines ahead (prefetch), asks the agent to begin (the orchestrator grants it:
# window, idle, one upgrade at a time), waits while the agent finishes its work (drain), then swaps: the previous
# tags are kept in .env as <KEY>_PREVIOUS, the new ones written, and the containers recreated. The new agent must
# answer "active" within 5 minutes (15 when the orchestrator cannot be reached, O-U7), or the previous versions
# are put back (rollback). A database change is never cut by the installer: at the drain limit a manual upgrade
# waits for the person's choice in the Platform (wait longer / cancel / force).
#
# --unattended is the scheduled runner's run (--upgrade-schedule on): every minute it asks the local agent whether
# someone pressed Upgrade in Settings > Agents, and every 15 minutes it fetches the released set (checked against
# SHA256SUMS). Whether it upgrades on its own is the customer's choice in Settings > Agents > Updates: manual by
# default; automatic only in the customer's window. Its output goes to logs/upgrade.log.
#
# Outgoing proxy: --proxy, or HTTPS_PROXY / HTTP_PROXY / NO_PROXY of the environment the installer runs in, are
# written to .env (MIGRATRIX_HTTPS_PROXY, MIGRATRIX_HTTP_PROXY, MIGRATRIX_NO_PROXY) and given to the containers
# that call out (the agent and the Risk Assessment API). The names of the other containers are always added to
# the no-proxy list. Image pulls are made by the Docker daemon, which has its own proxy setting.
#
# A proxy that inspects TLS: --ca-file <PEM> (or MIGRATRIX_EXTRA_CA_FILE) adds the proxy's CA to what the agent
# and the Risk Assessment API trust (certs/extra-ca.pem, joined with the image's own CA list in
# certs/ca-bundle.pem).
#
# A second agent on a key whose agent is connected is refused and keeps trying. --replace makes this
# installation take over from the one that is connected, once (MIGRATRIX_AGENT_REPLACE in .env).
#
# SQL engines: the SQL analyser (mgx-sql-analyser) always runs. Nothing is chosen at install:
# the parser of an engine the analyser does not read itself (Oracle, PostgreSQL, BigQuery, ...) is a signed engine
# package that the agent downloads when the engine is picked in a connection form, into the volume
# mgx-engine-packages (ENGINE-DELIVERY-DESIGN). The agent reaches the registry through the proxy below, if any.
#
# Image versions: the installer writes the released image tags (the defaults of the image tags in docker-compose.yml,
# downloaded and checked by the bootstrap) into .env. They are fixed tags - nothing here follows "latest" - so the machine stays on them until
# the installer is run again with --upgrade, which keeps the key, the mode and the host of the install, writes
# the newly released tags, pulls them and restarts the containers.
#
# The agent key: --api-key, or the MIGRATRIX_API_KEY environment variable, or - with neither - the installer asks
# for it without echoing it (nothing in the shell history or the process list).
#
# Images: the installer gets a registry login for the download from Migratrix with the agent API key, while the
# organisation's licence is active, and pulls the images with it from a throw-away Docker config: no `docker login`,
# nothing stored on this machine. --github-token (or MIGRATRIX_GITHUB_TOKEN) remains an override. An orchestrator
# that hands out no login (self-hosted) leaves the pull to a login already stored here, or anonymous.
#
# No signing key is needed: the agent validates sign-in tokens with the public keys its orchestrator
# publishes at <orchestrator-url>/.well-known/jwks.json.
#
set -euo pipefail

MODE=""
HOST=""
API_KEY=""
ORCHESTRATOR_URL=""
GITHUB_TOKEN=""
GITHUB_USER="migratrix-bot"
PULL=1
UPGRADE=0
PROXY=""
NO_PROXY_OPT=""
NO_PROXY_GIVEN=0
CA_FILE=""
HTTPS_PORT_OPT=""
AGENT_PORT_OPT=""
REPLACE=0
UNATTENDED=0
UPGRADE_SCHEDULE=""
# Kept for the unattended run, which runs the freshly downloaded installer with the same options.
ORIGINAL_ARGS=("$@")

usage() {
  cat >&2 <<EOF
Usage: $0 [--api-key <KEY>] [--mode <MODE>] [--host <HOST>] [--orchestrator-url <URL>] [--github-token <TOKEN>] [--github-user <USER>] [--no-pull]
          [--proxy <URL>] [--no-proxy <LIST>] [--ca-file <PEM>] [--https-port <PORT>] [--agent-port <PORT>] [--replace]
       $0 --upgrade [--unattended] [--github-token <TOKEN>] [--github-user <USER>] [--no-pull] [--proxy <URL>] [--no-proxy <LIST>] [--ca-file <PEM>] [--replace]
       $0 --upgrade-schedule on|off

  --api-key       Migratrix agent API key, from Settings → Agents in the Platform. Without it the installer
                  reads MIGRATRIX_API_KEY from the environment, or asks for the key without echoing it.
  --mode          How the agent is reached: localhost | managed | custom | ip
                    localhost: a browser on this same machine only (default on a machine with a desktop)
                    a server without a desktop has no default: choose managed, custom or ip
  --host          Hostname Traefik serves the agent on
                    localhost: defaults to agent.localhost
                    custom/ip: required (your domain / public IP)
                    managed:   ignored (assigned by Migratrix at registration)
  --orchestrator-url  The orchestrator the agent connects to (default: https://api.migratrix.com;
                  on-premise: your own orchestrator's URL)
  --github-token  Override: a registry read token for ghcr.io to pull with instead of the login the installer
                  gets from Migratrix with the agent key (also MIGRATRIX_GITHUB_TOKEN). Never stored.
  --github-user   User for that token (default: migratrix-bot)
  --no-pull       Do not pull the images now (local builds, or Docker not running yet)
  --upgrade       Move an installed agent to the released image versions: keeps its key, mode and host,
                  pulls the new images, lets the running agent finish its work (drain), then swaps to the
                  new versions; rolls back when the new agent does not start
  --unattended    With --upgrade: the scheduled runner's run (no questions; output to logs/upgrade.log)
  --upgrade-schedule on|off
                  Install or remove the runner that lets the Platform's Upgrade button and an automatic
                  update window work (a systemd timer, cron, or a launchd job on macOS). On its own.
  --proxy         The outgoing proxy the agent and the Risk Assessment API use to reach Migratrix, for example
                  http://proxy.example.com:3128. Without it the installer takes HTTPS_PROXY / HTTP_PROXY /
                  NO_PROXY from the environment, or keeps what .env already holds. "--proxy none" removes it.
                  Image pulls are made by the Docker daemon: give it the proxy in its own settings.
  --no-proxy      Hosts reached without the proxy, comma separated (your database servers, for example).
                  The names of the other Migratrix containers are always added.
  --ca-file       A PEM file with the CA of a proxy that inspects TLS: added to what the agent and the Risk
                  Assessment API trust. Also MIGRATRIX_EXTRA_CA_FILE. "--ca-file none" removes it.
  --https-port    The host port for HTTPS (HTTPS_PORT in .env, 443 by default)
  --agent-port    The host port for the agent's direct entry (AGENT_PORT in .env, 4002 by default)
  --replace       Take over from another installation that is connected with the same key. Without it a second
                  agent on a key is refused while the first is connected, and keeps trying: stop the other
                  agent, or run the installer again with --replace, or regenerate the key in Settings → Agents.
                  The takeover happens once: the agent remembers that it used it.

Exit codes: 0 done; 1 error; 3 prepared, but Docker is not installed or not running (nothing pulled or started);
            4 a published port is already in use (nothing written); 5 upgrade rolled back; 6 rollback failed.
EOF
  exit "${1:-1}"
}

# A refused command line ends with its one-line reason and this pointer, not with the whole usage text, which
# pushed the reason off the screen (INST-5).
hint() {
  echo "       Add --help to the command to list every option. Nothing was installed." >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --mode)         MODE="${2:-}"; shift 2 ;;
    --host)         HOST="${2:-}"; shift 2 ;;
    --api-key)      API_KEY="${2:-}"; shift 2 ;;
    --orchestrator-url) ORCHESTRATOR_URL="${2:-}"; shift 2 ;;
    --github-token) GITHUB_TOKEN="${2:-}"; shift 2 ;;
    --github-user)  GITHUB_USER="${2:-}"; shift 2 ;;
    --no-pull)      PULL=0; shift ;;
    --upgrade)      UPGRADE=1; shift ;;
    --proxy)        PROXY="${2:-}"; shift 2 ;;
    --no-proxy)     NO_PROXY_OPT="${2:-}"; NO_PROXY_GIVEN=1; shift 2 ;;
    --ca-file)      CA_FILE="${2:-}"; shift 2 ;;
    --https-port)   HTTPS_PORT_OPT="${2:-}"; shift 2 ;;
    --agent-port)   AGENT_PORT_OPT="${2:-}"; shift 2 ;;
    --replace)      REPLACE=1; shift ;;
    --unattended)   UNATTENDED=1; shift ;;
    --upgrade-schedule) UPGRADE_SCHEDULE="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
    --readers|--add-reader)
      # The reader images are gone: engine parsers are packages the agent downloads on demand.
      echo "error: $1 is no longer an option: the SQL readers are engine packages now, downloaded by the agent when an engine is picked in a connection form" >&2; hint ;;
    -h|--help) usage 0 ;;
    *) echo "error: unknown argument: $1" >&2; hint ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CERTS_DIR="$REPO_ROOT/certs"
DYNAMIC_DIR="$REPO_ROOT/traefik/dynamic"
TLS_FILE="$DYNAMIC_DIR/tls.yml"
ENV_FILE="$REPO_ROOT/.env"
COMPOSE_FILE="$REPO_ROOT/docker-compose.yml"

# The released tag of an image: the default of its tag in the compose file (${AGENT_TAG:-1.0.0} -> 1.0.0); empty
# when the file, the tag or its default is not there (a compose file of before has ${AGENT_TAG:?...}).
released_tag() { # released_tag <key>
  [ -f "$COMPOSE_FILE" ] || return 0
  sed -n "s/.*[\$]{$1:-\([^}]*\)}.*/\1/p" "$COMPOSE_FILE" | head -n1 | tr -d '\r '
}

# The last value of a key in a KEY=value file; empty when the file or the key is not there.
value_of() { # value_of <file> <key>
  [ -f "$1" ] || return 0
  grep -E "^$2=" "$1" | tail -n1 | cut -d= -f2- | tr -d '\r' || true
}

# A key of .env (or of the file given third) set to a value / removed.
set_env() {
  local key="$1" val="$2" file="${3:-$ENV_FILE}" tmp
  if grep -qE "^${key}=" "$file"; then
    tmp="$(mktemp)"; grep -vE "^${key}=" "$file" > "$tmp" || true; cat "$tmp" > "$file"; rm -f "$tmp"
  fi
  printf '%s=%s\n' "$key" "$val" >> "$file"
}
unset_env() {
  local key="$1" file="${2:-$ENV_FILE}" tmp
  if grep -qE "^${key}=" "$file"; then
    tmp="$(mktemp)"; grep -vE "^${key}=" "$file" > "$tmp" || true; cat "$tmp" > "$file"; rm -f "$tmp"
  fi
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1
  else echo ""; fi
}

# --- agent upgrade by drain in place (PD-9a design 4.2-4.4, PD-9b lane U-3) ------------------------------------------
# The running agent answers `upgrade begin|status|health` and `engines prefetch` (lane U-2) through its own binary in
# its container. Its control file exists only while an agent that has these verbs runs: it is checked before every
# verb, because an agent image without them would take the verb for its arguments and start a second agent process.
AGENT_CONTAINER="mgx-agent"
AGENT_CLI="/app/agent/migratrix-agent"
AGENT_CONTROL_FILE="/data/migratrix/upgrade-control.json"
AGENT_LOCK_IN_IMAGE="/app/agent/engines.lock.json"
LOG_DIR="$REPO_ROOT/logs"
UPGRADE_LOG="$LOG_DIR/upgrade.log"
UPGRADE_LOCK="$REPO_ROOT/.upgrade.lock"
UPGRADE_STAMP="$REPO_ROOT/.upgrade-last-check"
UPGRADE_ENV="$REPO_ROOT/.env.upgrade"
PREVIOUS_COMPOSE="$REPO_ROOT/docker-compose.previous.yml"
TIMER_DIR="$REPO_ROOT/upgrade-timer"
INSTALLER_PATH="$REPO_ROOT/scripts/migratrix-install.sh"
RELEASE_BASE="${MIGRATRIX_BASE_URL:-https://get.migratrix.com}"
# The released files the unattended run refreshes, as published (SHA256SUMS names them so).
RELEASE_FILES="docker-compose.yml .env.example migratrix-install.sh upgrade-timer/migratrix-upgrade.service upgrade-timer/migratrix-upgrade.timer upgrade-timer/com.migratrix.upgrade.plist upgrade-timer/migratrix-upgrade.cron"
TIMER_FILES="upgrade-timer/migratrix-upgrade.service upgrade-timer/migratrix-upgrade.timer upgrade-timer/com.migratrix.upgrade.plist upgrade-timer/migratrix-upgrade.cron"
# How often the unattended run looks for a new release (design 4.4); the Upgrade button is seen within a minute.
RELEASE_CHECK_SECONDS=900
LOCK_TAKEN=0

on_exit() {
  rm -f "$UPGRADE_ENV"
  # The throw-away Docker config of the image pulls, with the registry login in it (see "registry login and pull").
  if [ -n "${PULL_CONFIG:-}" ]; then rm -rf "$PULL_CONFIG"; fi
  if [ "$LOCK_TAKEN" = "1" ]; then rm -rf "$UPGRADE_LOCK"; fi
  return 0
}

# One upgrade at a time on this machine (the runner and a person's --upgrade). Kept across the unattended run's
# re-run of the refreshed installer, which is the same process (exec).
take_upgrade_lock() {
  local holder
  if mkdir "$UPGRADE_LOCK" 2>/dev/null; then
    echo "$$" > "$UPGRADE_LOCK/pid"
  else
    holder="$(cat "$UPGRADE_LOCK/pid" 2>/dev/null || true)"
    if [ "$holder" != "$$" ]; then
      if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then return 1; fi
      rm -rf "$UPGRADE_LOCK"
      mkdir "$UPGRADE_LOCK" 2>/dev/null || return 1
      echo "$$" > "$UPGRADE_LOCK/pid"
    fi
  fi
  LOCK_TAKEN=1
  trap on_exit EXIT
  return 0
}

agent_has_verbs() {
  AGENT_CONTAINER="$(container_named agent)"   # upgrade-only: mtx-agent of an earlier release (see below)
  docker exec "$AGENT_CONTAINER" test -f "$AGENT_CONTROL_FILE" >/dev/null 2>&1
}

# agent_verb <verb> <args...>: the agent's answer on stdout; exit 0/1 as the verb answers, 2 when no agent answers.
agent_verb() {
  if ! agent_has_verbs; then echo "unreachable"; return 2; fi
  docker exec "$AGENT_CONTAINER" "$AGENT_CLI" "$@" 2>&1
}

# The first line of `upgrade status`: idle, requested, draining, at-drain-limit, ready-to-swap, aborted, refused,
# or unreachable.
agent_upgrade_state() {
  local out rc=0
  out="$(agent_verb upgrade status)" || rc=$?
  if [ "$rc" = "2" ] || [ -z "$out" ]; then echo "unreachable"; return 0; fi
  printf '%s\n' "$out" | head -n1 | tr -d '\r'
}

# --- UPGRADE-ONLY: installs of the releases before the mgx- names (remove once no install runs them) ---------------
# Until 2026-12 the containers and volumes were named mtx-* (mtx-agent, mtx-traefik, <project>_mtx-data,
# <project>_mtx-engine-packages). This block is the only place that knows those names. It lets --upgrade, the
# scheduled runner and a re-run in the same folder take such an install over: the old container names are
# recognised, and the data volumes are copied once into the mgx-* ones before the new containers start. The engine
# packages are copied too, not downloaded again: the new agent's start check wants its engines, and a copy needs
# neither the registry nor the time a download takes. The old volumes are never deleted: a rollback starts the
# earlier release's compose file, which names them, on its untouched data.
OLD_VOLUMES="mtx-data:mgx-data mtx-engine-packages:mgx-engine-packages"
COPY_MARK=".mgx-copy-incomplete"
VOLUMES_COPIED=0

# container_named <base>: the running mgx-<base>, else a running mtx-<base>, else whichever of the two exists, else
# mgx-<base>.
container_named() {
  local base="$1" running all n
  running="$(docker ps --format '{{.Names}}' 2>/dev/null || true)"
  for n in "mgx-$base" "mtx-$base"; do
    case "
$running
" in *"
$n
"*) printf '%s' "$n"; return 0 ;; esac
  done
  all="$(docker ps -a --format '{{.Names}}' 2>/dev/null || true)"
  for n in "mgx-$base" "mtx-$base"; do
    case "
$all
" in *"
$n
"*) printf '%s' "$n"; return 0 ;; esac
  done
  printf 'mgx-%s' "$base"
}

# The Compose project of this folder: its volumes are <project>_<name>.
compose_project() {
  local p
  p="$(cd "$REPO_ROOT" && docker compose config --format json 2>/dev/null | json_field name || true)"
  [ -n "$p" ] || p="$(value_of "$ENV_FILE" COMPOSE_PROJECT_NAME)"
  [ -n "$p" ] || p="$(basename "$REPO_ROOT" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
  printf '%s' "$p"
}

volume_exists() { docker volume inspect "$1" >/dev/null 2>&1; }

# volume_copy_unfinished <volume> <image>: 0 when the volume holds the mark of a copy that did not finish.
volume_copy_unfinished() {
  docker run --rm --network none --user 0 --entrypoint sh -v "$1:/to" "$2" -c "test -f /to/$COPY_MARK" >/dev/null 2>&1
}

# old_volumes_present: 0 when this folder has an old volume at all (whether its copy is done is migrate_old_volumes'
# question). old_volumes_waiting: 0 when an old volume has no mgx-* volume yet (no image needed to ask).
old_volumes_present() {
  local project pair
  project="$(compose_project)"
  for pair in $OLD_VOLUMES; do volume_exists "${project}_${pair%%:*}" && return 0; done
  return 1
}
old_volumes_waiting() {
  local project pair
  project="$(compose_project)"
  for pair in $OLD_VOLUMES; do
    volume_exists "${project}_${pair%%:*}" && ! volume_exists "${project}_${pair#*:}" && return 0
  done
  return 1
}

# migrate_old_volumes <image>: copies each old volume of this folder into its mgx-* volume, once. 0 when there was
# nothing to copy or every copy finished; 1 (said) otherwise, with the earlier release's containers started again.
# Safe to run again: a copy that did not finish leaves its mark, and the next run empties that volume and copies
# afresh; a finished copy (no mark) is never copied over.
migrate_old_volumes() {
  local image="$1" project pair old new todo="" stopped="" id
  project="$(compose_project)"
  for pair in $OLD_VOLUMES; do
    old="${project}_${pair%%:*}"; new="${project}_${pair#*:}"
    volume_exists "$old" || continue
    if volume_exists "$new" && ! volume_copy_unfinished "$new" "$image"; then continue; fi
    todo="$todo $old:$new"
  done
  [ -n "$todo" ] || return 0
  echo ""
  echo "This installation was set up by an earlier release, whose containers and volumes are named mtx-*."
  echo "Copying its data into the new volumes (once; the old volumes stay as they are)..."
  # Nothing may write to an old volume while it is copied: the containers that use one are stopped first.
  for pair in $todo; do
    for id in $(docker ps -q --filter "volume=${pair%%:*}" 2>/dev/null || true); do
      case " $stopped " in *" $id "*) ;; *) stopped="$stopped $id" ;; esac
    done
  done
  if [ -n "$stopped" ]; then
    echo "   Stopping the containers of the earlier release that use them..."
    # shellcheck disable=SC2086
    if ! docker stop -t 60 $stopped >/dev/null; then
      echo "" >&2
      echo "❌ The containers of the earlier release could not be stopped, so their data was not copied." >&2
      # shellcheck disable=SC2086
      docker start $stopped >/dev/null 2>&1 || true
      echo "   Nothing was started on an empty volume, and the earlier release keeps running on its own data." >&2
      return 1
    fi
  fi
  for pair in $todo; do
    old="${pair%%:*}"; new="${pair#*:}"
    echo "   $old -> $new"
    if ! { volume_exists "$new" || docker volume create --label "com.docker.compose.project=$project" \
             --label "com.docker.compose.volume=${new#"${project}"_}" "$new" >/dev/null; } \
       || ! docker run --rm --network none --user 0 --entrypoint sh -v "$old:/from:ro" -v "$new:/to" "$image" -c \
             "set -e; touch /to/$COPY_MARK; find /to -mindepth 1 -maxdepth 1 ! -name $COPY_MARK -exec rm -rf {} +; cp -a /from/. /to/; rm -f /to/$COPY_MARK"; then
      echo "" >&2
      echo "❌ The data of the earlier release could not be copied into $new (see the message above)." >&2
      echo "   Nothing was started on an empty volume. The earlier release's data is untouched in $old, and its" >&2
      echo "   containers are started again on it. Free space or fix the cause, then run the installer again: the" >&2
      echo "   copy starts over." >&2
      # shellcheck disable=SC2086
      [ -z "$stopped" ] || docker start $stopped >/dev/null 2>&1 || true
      return 1
    fi
  done
  VOLUMES_COPIED=1
  echo "   Copied. The old volumes are kept; once the new version runs well you may remove them:"
  for pair in $todo; do echo "      docker volume rm ${pair%%:*}"; done
  return 0
}

# mark_copies_stale <image>: after a rollback onto the earlier release (whose compose file names the old volumes) the
# copies are out of date as soon as its agent writes again. They get the mark, so the next upgrade copies afresh.
mark_copies_stale() {
  local image="$1" project pair new
  project="$(compose_project)"
  for pair in $OLD_VOLUMES; do
    new="${project}_${pair#*:}"
    volume_exists "$new" || continue
    docker run --rm --network none --user 0 --entrypoint sh -v "$new:/to" "$image" -c "touch /to/$COPY_MARK" \
      >/dev/null 2>&1 || true
  done
}
# --- end of UPGRADE-ONLY ------------------------------------------------------------------------------------------

# The file a published name is kept under in this directory.
local_path_of() {
  case "$1" in
    migratrix-install.sh) printf '%s' "$INSTALLER_PATH" ;;
    *) printf '%s' "$REPO_ROOT/$1" ;;
  esac
}

# fetch_release_files <published name>...: downloaded from the release address into a temporary folder, checked
# against SHA256SUMS, then moved in. The compose file of the running install is kept for a rollback.
fetch_release_files() {
  local stage name want got dest proxy
  # The runner has no shell environment: the install's own outgoing proxy, if it has one.
  proxy="$(value_of "$ENV_FILE" MIGRATRIX_HTTPS_PROXY)"
  if [ -n "$proxy" ] && [ -z "${HTTPS_PROXY:-}${https_proxy:-}" ]; then export HTTPS_PROXY="$proxy" https_proxy="$proxy"; fi
  stage="$(mktemp -d "${TMPDIR:-/tmp}/migratrix-release.XXXXXX")"
  if ! curl -fsSL "$RELEASE_BASE/SHA256SUMS" -o "$stage/SHA256SUMS"; then
    echo "error: could not download $RELEASE_BASE/SHA256SUMS; nothing was changed." >&2
    rm -rf "$stage"; return 1
  fi
  # 0 bytes with 200 is the release site while GitHub Pages publishes (2026-12-13): said as such, not as a mismatch.
  if [ ! -s "$stage/SHA256SUMS" ]; then
    echo "error: $RELEASE_BASE/SHA256SUMS came back empty: the release site returned an empty file, try again in a few minutes; nothing was changed." >&2
    rm -rf "$stage"; return 1
  fi
  for name in "$@"; do
    mkdir -p "$stage/$(dirname "$name")"
    if ! curl -fsSL "$RELEASE_BASE/$name" -o "$stage/$name"; then
      echo "error: could not download $RELEASE_BASE/$name; nothing was changed." >&2
      rm -rf "$stage"; return 1
    fi
    if [ ! -s "$stage/$name" ]; then
      echo "error: $RELEASE_BASE/$name came back empty: the release site returned an empty file, try again in a few minutes; nothing was changed." >&2
      rm -rf "$stage"; return 1
    fi
    want="$(awk -v n="$name" '$2 == n || $2 == "*" n { print $1 }' "$stage/SHA256SUMS" | head -n1)"
    got="$(sha256_of "$stage/$name")"
    if [ -z "$want" ]; then
      echo "error: $name has no line in the published checksum list ($RELEASE_BASE/SHA256SUMS): the release is incomplete; nothing was changed." >&2
      rm -rf "$stage"; return 1
    fi
    if [ -z "$got" ] || [ "$want" != "$got" ]; then
      echo "error: $name does not match its published checksum (download damaged or changed); nothing was changed." >&2
      rm -rf "$stage"; return 1
    fi
  done
  for name in "$@"; do
    dest="$(local_path_of "$name")"
    if [ "$name" = "docker-compose.yml" ] && [ -f "$dest" ] && [ ! -f "$PREVIOUS_COMPOSE" ] && ! cmp -s "$dest" "$stage/$name"; then
      cp "$dest" "$PREVIOUS_COMPOSE"
    fi
    mkdir -p "$(dirname "$dest")"
    mv -f "$stage/$name" "$dest"
  done
  [ -f "$INSTALLER_PATH" ] && chmod +x "$INSTALLER_PATH"
  rm -rf "$stage"
  return 0
}

# --- --upgrade-schedule on|off: the runner of the Upgrade button and the update window --------------------------------
schedule_kind() {
  if [ "$(uname -s)" = "Darwin" ]; then echo launchd
  elif command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then echo systemd
  else echo cron; fi
}

# fill_timer_template <template> <destination>: the placeholders of installer/upgrade-timer/ filled for this install.
fill_timer_template() {
  sed -e "s#@MIGRATRIX_DIR@#$REPO_ROOT#g" \
      -e "s#@INSTALLER@#$INSTALLER_PATH#g" \
      -e "s#@BASE_URL@#$RELEASE_BASE#g" \
      -e "s#@LOG@#$UPGRADE_LOG#g" "$1" > "$2"
}

set_upgrade_schedule() { # set_upgrade_schedule on|off
  local kind unit_dir user_flag owner
  kind="$(schedule_kind)"
  if [ "$1" = "on" ]; then
    if [ ! -f "$TIMER_DIR/migratrix-upgrade.timer" ]; then
      # Installed by a bootstrap of before the runner: its templates come from the release, checked.
      fetch_release_files $TIMER_FILES || exit 1
    fi
    mkdir -p "$LOG_DIR"
  fi
  case "$kind" in
    systemd)
      if [ "$(id -u)" = "0" ]; then unit_dir="/etc/systemd/system"; user_flag=""
      else unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"; user_flag="--user"; fi
      if [ "$1" = "on" ]; then
        mkdir -p "$unit_dir"
        fill_timer_template "$TIMER_DIR/migratrix-upgrade.service" "$unit_dir/migratrix-upgrade.service"
        fill_timer_template "$TIMER_DIR/migratrix-upgrade.timer" "$unit_dir/migratrix-upgrade.timer"
        if [ -z "$user_flag" ]; then
          # A system unit runs as the owner of .env, so the files it writes stay readable by that owner.
          owner="$(stat -c %U "$ENV_FILE" 2>/dev/null || echo root)"
          sed -i "s#^\[Service\]#[Service]\nUser=$owner#" "$unit_dir/migratrix-upgrade.service"
        fi
        systemctl $user_flag daemon-reload
        systemctl $user_flag enable --now migratrix-upgrade.timer
        if [ -n "$user_flag" ] && ! loginctl enable-linger "$(id -un)" >/dev/null 2>&1; then
          echo "warning: the timer runs only while $(id -un) is logged in: 'loginctl enable-linger $(id -un)' (as root) lets it run always." >&2
        fi
        echo "Upgrade runner on: systemd timer migratrix-upgrade.timer ($unit_dir), every minute."
      else
        systemctl $user_flag disable --now migratrix-upgrade.timer >/dev/null 2>&1 || true
        rm -f "$unit_dir/migratrix-upgrade.service" "$unit_dir/migratrix-upgrade.timer"
        systemctl $user_flag daemon-reload >/dev/null 2>&1 || true
        echo "Upgrade runner off: the systemd timer migratrix-upgrade.timer is removed."
      fi ;;
    launchd)
      unit_dir="$HOME/Library/LaunchAgents"
      launchctl unload "$unit_dir/com.migratrix.upgrade.plist" >/dev/null 2>&1 || true
      if [ "$1" = "on" ]; then
        mkdir -p "$unit_dir"
        fill_timer_template "$TIMER_DIR/com.migratrix.upgrade.plist" "$unit_dir/com.migratrix.upgrade.plist"
        launchctl load -w "$unit_dir/com.migratrix.upgrade.plist"
        echo "Upgrade runner on: launchd job com.migratrix.upgrade ($unit_dir), every minute while you are logged in."
      else
        rm -f "$unit_dir/com.migratrix.upgrade.plist"
        echo "Upgrade runner off: the launchd job com.migratrix.upgrade is removed."
      fi ;;
    cron)
      command -v crontab >/dev/null 2>&1 || { echo "error: neither systemd nor cron is on this machine: the upgrade runner cannot be set up. Run --upgrade by hand." >&2; exit 1; }
      local line=""
      if [ "$1" = "on" ]; then
        line="$(fill_timer_template "$TIMER_DIR/migratrix-upgrade.cron" /dev/stdout | grep -v '^#' | grep -v '^$')"
      fi
      { crontab -l 2>/dev/null | grep -v '# migratrix-upgrade$' || true; [ -n "$line" ] && printf '%s\n' "$line"; } | crontab -
      if [ "$1" = "on" ]; then echo "Upgrade runner on: a crontab line of $(id -un), every minute."
      else echo "Upgrade runner off: the crontab line is removed."; fi ;;
  esac
  set_env MIGRATRIX_UPGRADE_SCHEDULE "$1"
  chmod 600 "$ENV_FILE"
  if [ "$1" = "on" ]; then
    echo "   It looks every minute whether someone pressed Upgrade in Settings > Agents, and every 15 minutes whether a"
    echo "   new release is out (then it pulls it ahead, so an upgrade takes seconds). Whether it upgrades on its own is"
    echo "   your choice in Settings > Agents > Updates: manual by default; automatic only in the window you set there."
    echo "   Its log: $UPGRADE_LOG.   Off again: $INSTALLER_PATH --upgrade-schedule off"
  fi
}

if [ -n "$UPGRADE_SCHEDULE" ]; then
  case "$UPGRADE_SCHEDULE" in
    on|off) : ;;
    *) echo "error: --upgrade-schedule takes on or off" >&2; hint ;;
  esac
  if [ "$UPGRADE$UNATTENDED$REPLACE" != "000" ] || [ -n "$MODE$HOST$API_KEY$ORCHESTRATOR_URL$PROXY$CA_FILE$HTTPS_PORT_OPT$AGENT_PORT_OPT" ]; then
    echo "error: --upgrade-schedule is used on its own (it changes nothing else of the install)" >&2; hint
  fi
  if [ -z "$(value_of "$ENV_FILE" MIGRATRIX_API_KEY)" ]; then
    echo "error: there is no installed agent in $REPO_ROOT (no .env with a key): install it first." >&2; exit 1
  fi
  set_upgrade_schedule "$UPGRADE_SCHEDULE"
  exit 0
fi

# --- --unattended: the runner's run ------------------------------------------------------------------------------------
# Every minute: nothing to do unless the agent says someone pressed Upgrade (requested), an upgrade is under way, or
# the release check is due. Then the released files are fetched (checked), and the fresh installer is run on.
if [ "$UNATTENDED" = "1" ]; then
  if [ "$UPGRADE" != "1" ]; then echo "error: --unattended goes with --upgrade" >&2; hint; fi
  if [ "$PULL" != "1" ]; then echo "error: --unattended pulls the images; leave out --no-pull" >&2; hint; fi
  # Docker down, or another upgrade run going on: nothing to do this time.
  command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 || exit 0
  take_upgrade_lock || exit 0
  if [ "${MIGRATRIX_UPGRADE_REFRESHED:-}" != "1" ]; then
    RUNNER_STATE="$(agent_upgrade_state)"
    due=0
    case "$RUNNER_STATE" in requested|draining|at-drain-limit|ready-to-swap) due=1 ;; esac
    last="$(cat "$UPGRADE_STAMP" 2>/dev/null || echo 0)"
    case "$last" in ""|*[!0-9]*) last=0 ;; esac
    [ $(( $(date +%s) - last )) -ge "$RELEASE_CHECK_SECONDS" ] && due=1
    [ "$due" = "1" ] || exit 0
    mkdir -p "$LOG_DIR"
    exec >>"$UPGRADE_LOG" 2>&1
    echo ""
    echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) unattended upgrade run (agent: $RUNNER_STATE)"
    date +%s > "$UPGRADE_STAMP"
    # shellcheck disable=SC2086
    fetch_release_files $RELEASE_FILES || exit 1
    MIGRATRIX_UPGRADE_REFRESHED=1 exec /bin/bash "$INSTALLER_PATH" ${ORIGINAL_ARGS[@]+"${ORIGINAL_ARGS[@]}"}
  fi
fi

# --- --upgrade run by hand: the published release first ------------------------------------------------------------
# The released set is the defaults of docker-compose.yml, so an upgrade must look at the PUBLISHED compose file, not
# the one in this folder: run as "scripts/migratrix-install.sh --upgrade" from the install it used to compare the
# install with itself, say "Already on the released versions" and stay on the old version (installer tests,
# 2026-12-14), also after a rollback, which puts the previous compose file back. So, as the unattended run does: the
# released files are fetched (each checked against SHA256SUMS, an empty one refused, see fetch_release_files) and the
# fresh installer runs on. The bootstrap (install.sh) has fetched them already and says so with
# MIGRATRIX_UPGRADE_REFRESHED=1. Taken before anything is fetched: the lock (the runner may be fetching too).
if [ "$UPGRADE" = "1" ] && [ "$UNATTENDED" != "1" ] && [ "${MIGRATRIX_UPGRADE_REFRESHED:-}" != "1" ]; then
  if [ -n "$MODE$HOST$API_KEY$ORCHESTRATOR_URL" ]; then
    echo "error: --upgrade keeps the settings of the install; leave out --mode, --host, --api-key and --orchestrator-url" >&2
    exit 1
  fi
  if [ -z "$(value_of "$ENV_FILE" MIGRATRIX_API_KEY)" ] || [ -z "$(value_of "$ENV_FILE" MIGRATRIX_MODE)" ]; then
    echo "error: there is no installed agent in $REPO_ROOT to upgrade (no .env with a key and a mode)." >&2
    echo "       Run the installer without --upgrade to install one." >&2
    exit 1
  fi
  if ! take_upgrade_lock; then
    echo "error: another upgrade of this install is running (process $(cat "$UPGRADE_LOCK/pid" 2>/dev/null || echo '?')):" >&2
    echo "       wait for it, or follow it in $UPGRADE_LOG when it is the scheduled runner." >&2
    exit 1
  fi
  echo "Fetching the published release from $RELEASE_BASE..."
  # shellcheck disable=SC2086
  if ! fetch_release_files $RELEASE_FILES; then
    echo "       Nothing was upgraded: the install runs on as it was. Run the same command again later." >&2
    exit 1
  fi
  echo "  release files checked against $RELEASE_BASE/SHA256SUMS"
  MIGRATRIX_UPGRADE_REFRESHED=1 exec /bin/bash "$INSTALLER_PATH" ${ORIGINAL_ARGS[@]+"${ORIGINAL_ARGS[@]}"}
fi

# --- the released image versions --------------------------------------------
# Read before anything is written: a set that is missing or not made of fixed tags stops the install.
IMAGE_KEYS="AGENT_TAG RISK_TAG SQL_ANALYSER_TAG JAVA_ANALYZER_TAG PYTHON_ANALYZER_TAG"
if [ ! -f "$COMPOSE_FILE" ]; then
  echo "error: $COMPOSE_FILE (it names the released image versions) is missing. Run the install command again:" >&2
  echo "       curl -fsSL https://get.migratrix.com/install.sh | bash -s -- ..." >&2
  exit 1
fi
for key in $IMAGE_KEYS; do
  value="$(released_tag "$key")"
  # A version X.Y.Z, or the commit an image was built from. Never a tag that moves.
  if ! printf '%s' "$value" | grep -Eq '^(v?[0-9]+\.[0-9]+\.[0-9]+|[0-9a-f]{40})$'; then
    echo "error: the default of $key in $COMPOSE_FILE is '${value}', not a released version. Run the install command again;" >&2
    echo "       if it repeats, contact Migratrix support. Nothing was installed." >&2
    exit 1
  fi
done

# --- upgrade: the settings of the install that is already here -----------------
if [ "$UPGRADE" = "1" ]; then
  if [ -n "$MODE$HOST$API_KEY$ORCHESTRATOR_URL" ]; then
    echo "error: --upgrade keeps the settings of the install; leave out --mode, --host, --api-key and --orchestrator-url" >&2
    exit 1
  fi
  API_KEY="$(value_of "$ENV_FILE" MIGRATRIX_API_KEY)"
  MODE="$(value_of "$ENV_FILE" MIGRATRIX_MODE)"
  HOST="$(value_of "$ENV_FILE" AGENT_HOST)"
  if [ -z "$API_KEY" ] || [ -z "$MODE" ]; then
    echo "error: there is no installed agent in $REPO_ROOT to upgrade (no .env with a key and a mode)." >&2
    echo "       Run the installer without --upgrade to install one." >&2
    exit 1
  fi
  if [ "$UNATTENDED" != "1" ] && ! take_upgrade_lock; then
    echo "error: another upgrade of this install is running (process $(cat "$UPGRADE_LOCK/pid" 2>/dev/null || echo '?')):" >&2
    echo "       wait for it, or follow it in $UPGRADE_LOG when it is the scheduled runner." >&2
    exit 1
  fi
fi

# --replace on a machine that already holds an install is about that install: what the command leaves out (the
# mode with its host, the key) is read from it, as --upgrade does. Without this a bare --replace on a server
# stopped at "choose a mode" although the mode was already chosen (onboarding trials, round 5).
if [ "$REPLACE" = "1" ] && [ "$UPGRADE" != "1" ] && [ -f "$ENV_FILE" ]; then
  if [ -z "$MODE" ]; then
    MODE="$(value_of "$ENV_FILE" MIGRATRIX_MODE)"
    [ -n "$HOST" ] || [ -z "$MODE" ] || HOST="$(value_of "$ENV_FILE" AGENT_HOST)"
  fi
  [ -n "$API_KEY" ] || [ -n "${MIGRATRIX_API_KEY:-}" ] || API_KEY="$(value_of "$ENV_FILE" MIGRATRIX_API_KEY)"
fi

# A Linux machine without a graphical session: nobody will open a browser on it, so https://agent.localhost and a
# certificate trusted only by this machine are of no use (onboarding trials AGI-03).
is_headless() {
  [ "$(uname -s)" = "Linux" ] || return 1
  [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ] && [ -z "${XDG_CURRENT_DESKTOP:-}" ]
}

if [ -z "$MODE" ]; then
  if is_headless; then
    cat >&2 <<EOF
error: this machine has no desktop, so the default mode (localhost) would give an agent that only a browser on
       this machine could reach. Choose how the agent is reached:
         --mode managed                      Migratrix assigns a public name and certificate
         --mode custom --host <your domain>  your own name; upload its certificate in Settings → Agents
         --mode ip --host <address>          this machine's address; upload its certificate in Settings → Agents
       (--mode localhost still installs the local-only setup, if that is what you want.)
EOF
    exit 1
  fi
  MODE="localhost"
fi

case "$MODE" in
  localhost) [ -n "$HOST" ] || HOST="agent.localhost" ;;
  custom|ip) [ -n "$HOST" ] || { echo "error: --host is required for --mode $MODE (your domain, or this machine's address)" >&2; hint; } ;;
  managed)   : ;; # hostname is assigned by Migratrix when the agent registers
  *) echo "error: invalid --mode '$MODE' (localhost|managed|custom|ip)" >&2; hint ;;
esac

# The agent key: the option, the environment, or a prompt that does not echo.
[ -n "$API_KEY" ] || [ "$UPGRADE" = "1" ] || API_KEY="${MIGRATRIX_API_KEY:-}"
[ -n "$GITHUB_TOKEN" ] || GITHUB_TOKEN="${MIGRATRIX_GITHUB_TOKEN:-}"
if [ -z "$API_KEY" ] && ( : > /dev/tty ) 2>/dev/null; then
  printf 'Migratrix agent API key (Settings → Agents in the Platform; input is hidden): ' > /dev/tty
  IFS= read -rs API_KEY < /dev/tty || API_KEY=""
  printf '\n' > /dev/tty
fi
[ -n "$API_KEY" ] || { echo "error: no agent API key: pass --api-key <key>, or set MIGRATRIX_API_KEY (the key is in Settings → Agents in the Platform)" >&2; hint; }

# Placeholders copied from an example are refused before anything is installed or written.
case "$API_KEY" in
  *xxxx*|"<"*">"|mgx_xxx) echo "error: the API key is a placeholder; copy the real key from Settings → Agents in the Platform" >&2; exit 1 ;;
esac
case "$GITHUB_TOKEN" in
  *xxxx*|"<"*">") echo "error: --github-token is a placeholder; leave it out (the installer gets the registry login from Migratrix with the agent key), or pass the token Migratrix gave you" >&2; exit 1 ;;
esac

# --- outgoing proxy -----------------------------------------------------------
# The option, then the environment the installer runs in, then what an earlier run wrote to .env.
# Never shown with its user name and password.
mask_url() { printf '%s' "$1" | sed -E 's#(://)[^/@]*@#\1***@#'; }
check_proxy_url() { # check_proxy_url <what> <value>
  [ -z "$2" ] && return 0
  case "$2" in
    http://*|https://*) : ;;
    *) echo "error: $1 must be a URL that starts with http:// or https:// (for example http://proxy.example.com:3128)" >&2; exit 1 ;;
  esac
  case "$2" in
    *[[:space:]\$\'\"\`]*) echo "error: $1 holds a space, a quote or a \$ sign; write such characters of the user name or password percent-encoded (%24 for \$)" >&2; exit 1 ;;
  esac
}
HTTPS_PROXY_VAL=""; HTTP_PROXY_VAL=""; NO_PROXY_VAL=""
if [ "$PROXY" = "none" ]; then
  : # no proxy: also drops what .env held
elif [ -n "$PROXY" ]; then
  HTTPS_PROXY_VAL="$PROXY"; HTTP_PROXY_VAL="$PROXY"
else
  HTTPS_PROXY_VAL="${HTTPS_PROXY:-${https_proxy:-}}"
  HTTP_PROXY_VAL="${HTTP_PROXY:-${http_proxy:-}}"
  if [ -z "$HTTPS_PROXY_VAL$HTTP_PROXY_VAL" ]; then
    HTTPS_PROXY_VAL="$(value_of "$ENV_FILE" MIGRATRIX_HTTPS_PROXY)"
    HTTP_PROXY_VAL="$(value_of "$ENV_FILE" MIGRATRIX_HTTP_PROXY)"
  fi
fi
check_proxy_url "the HTTPS proxy" "$HTTPS_PROXY_VAL"
check_proxy_url "the HTTP proxy" "$HTTP_PROXY_VAL"
if [ -n "$HTTPS_PROXY_VAL$HTTP_PROXY_VAL" ]; then
  if [ "$NO_PROXY_GIVEN" = "1" ]; then NO_PROXY_VAL="$NO_PROXY_OPT"
  else
    NO_PROXY_VAL="${NO_PROXY:-${no_proxy:-}}"
    [ -n "$NO_PROXY_VAL" ] || NO_PROXY_VAL="$(value_of "$ENV_FILE" MIGRATRIX_NO_PROXY)"
  fi
  case "$NO_PROXY_VAL" in
    *[[:space:]\$\'\"\`]*) NO_PROXY_VAL="$(printf '%s' "$NO_PROXY_VAL" | tr -d " \t\$'\"\`")" ;;
  esac
  # The other containers are reached by name, never through the proxy.
  merged=""
  for name in $(printf '%s' "$NO_PROXY_VAL" | tr ',' ' ') localhost 127.0.0.1 risk-assessment mgx-sql-analyser java-analyzer python-analyzer host.docker.internal; do
    # "sqlglot": the analyser's container name before mgx-sql-analyser, kept by a .env of an earlier install.
    [ "$name" = "sqlglot" ] && continue
    case ",$merged," in *",$name,"*) : ;; *) merged="${merged:+$merged,}$name" ;; esac
  done
  NO_PROXY_VAL="$merged"
fi

# --- extra CA (a proxy that inspects TLS) ---------------------------------------
[ -n "$CA_FILE" ] || CA_FILE="${MIGRATRIX_EXTRA_CA_FILE:-}"
if [ -n "$CA_FILE" ] && [ "$CA_FILE" != "none" ]; then
  [ -f "$CA_FILE" ] || { echo "error: --ca-file: $CA_FILE does not exist" >&2; exit 1; }
  grep -q -- '-----BEGIN CERTIFICATE-----' "$CA_FILE" || {
    echo "error: --ca-file: $CA_FILE is not a PEM certificate file (no '-----BEGIN CERTIFICATE-----' line)." >&2
    echo "       A .cer / .der file can be converted with: openssl x509 -inform der -in <file> -out ca.pem" >&2
    exit 1; }
fi

# --- the published ports must be free -------------------------------------------
# Checked before anything is written. A port held by this installation's own proxy container is fine.
for pair in "HTTPS_PORT:$HTTPS_PORT_OPT:--https-port" "AGENT_PORT:$AGENT_PORT_OPT:--agent-port"; do
  opt="${pair#*:}"; opt="${opt%%:*}"
  case "$opt" in
    "") : ;;
    *[!0-9]*) echo "error: ${pair##*:} must be a port number" >&2; exit 1 ;;
    *) if [ "$opt" -lt 1 ] || [ "$opt" -gt 65535 ]; then echo "error: ${pair##*:} must be between 1 and 65535" >&2; exit 1; fi ;;
  esac
done
HTTPS_PORT_VAL="${HTTPS_PORT_OPT:-$(value_of "$ENV_FILE" HTTPS_PORT)}"; HTTPS_PORT_VAL="${HTTPS_PORT_VAL:-443}"
AGENT_PORT_VAL="${AGENT_PORT_OPT:-$(value_of "$ENV_FILE" AGENT_PORT)}"; AGENT_PORT_VAL="${AGENT_PORT_VAL:-4002}"
if [ "$HTTPS_PORT_VAL" = "$AGENT_PORT_VAL" ]; then
  echo "error: HTTPS_PORT and AGENT_PORT are both $HTTPS_PORT_VAL; they must differ" >&2; exit 1
fi

DOCKER_UP=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then DOCKER_UP=1; fi

# 0 when something listens on TCP port $1 of this machine. The first tool that is there decides.
port_in_use() {
  local p="$1" out
  if command -v ss >/dev/null 2>&1 && out="$(ss -ltn 2>/dev/null)"; then
    printf '%s\n' "$out" | awk -v p="$p" '$4 ~ ("[:.]" p "$") { found = 1 } END { exit found ? 0 : 1 }'; return $?
  fi
  if command -v netstat >/dev/null 2>&1 && out="$(netstat -an 2>/dev/null)"; then
    printf '%s\n' "$out" | awk -v p="$p" 'toupper($0) ~ /LISTEN/ && $4 ~ ("[:.]" p "$") { found = 1 } END { exit found ? 0 : 1 }'; return $?
  fi
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; return $?
  fi
  if command -v nc >/dev/null 2>&1; then
    nc -z 127.0.0.1 "$p" >/dev/null 2>&1; return $?
  fi
  (exec 3<>"/dev/tcp/127.0.0.1/$p") >/dev/null 2>&1
}
# Ports this installation's own proxy container already publishes (a re-run or an upgrade). "Own" is the
# container Docker Compose started from THIS folder: a running mgx-traefik of another installation folder
# holds its ports against this one (INST-3; the check used to exempt any container of that name, and the install
# then failed later, at "docker compose up", on the container name). A container that does not say which folder
# it belongs to is taken as this installation's, as before.
physical_dir() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }
OWN_PORTS=""
OTHER_INSTALL_DIR=""
if [ "$DOCKER_UP" = "1" ]; then
  TRAEFIK_CONTAINER="$(container_named traefik)"   # upgrade-only: mtx-traefik of an earlier release counts too
  traefik_dir="$(docker ps --filter "name=^${TRAEFIK_CONTAINER}\$" --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null | head -n1 || true)"
  if [ -n "$traefik_dir" ] && [ "$(physical_dir "$traefik_dir")" != "$(physical_dir "$REPO_ROOT")" ]; then
    OTHER_INSTALL_DIR="$traefik_dir"
  else
    OWN_PORTS="$(docker ps --filter "name=^${TRAEFIK_CONTAINER}\$" --format '{{.Ports}}' 2>/dev/null || true)"
  fi
fi
port_holder() { # best effort: who holds port $1
  local p="$1" who=""
  if [ "$DOCKER_UP" = "1" ]; then
    who="$(docker ps --filter "publish=$p" --format '{{.Names}}' 2>/dev/null | head -n1 || true)"
    [ -n "$who" ] && { printf 'the Docker container %s' "$who"; return 0; }
  fi
  if command -v lsof >/dev/null 2>&1; then
    who="$(lsof -nP -iTCP:"$p" -sTCP:LISTEN 2>/dev/null | awk 'NR==2 {print $1 " (pid " $2 ")"}' || true)"
    [ -n "$who" ] && printf '%s' "$who"
  fi
  return 0
}
PORT_TAKEN=0
for pair in "HTTPS_PORT:$HTTPS_PORT_VAL:--https-port" "AGENT_PORT:$AGENT_PORT_VAL:--agent-port"; do
  key="${pair%%:*}"; opt="${pair##*:}"; port="${pair#*:}"; port="${port%%:*}"
  case "$OWN_PORTS" in *":$port->"*) continue ;; esac
  if port_in_use "$port"; then
    PORT_TAKEN=1
    holder="$(port_holder "$port")"
    echo "error: port $port on this machine is already in use${holder:+ by $holder}. The agent's proxy publishes it ($key)." >&2
    echo "       Free the port, or choose another one: run the installer again with $opt <port>" >&2
    echo "       (it writes $key to $ENV_FILE)." >&2
    if [ "$key" = "HTTPS_PORT" ]; then
      echo "       With another HTTPS port the agent's address carries it: https://<host>:<port>." >&2
    fi
  fi
done
if [ "$PORT_TAKEN" = "1" ] && [ -n "$OTHER_INSTALL_DIR" ]; then
  echo "       Another Migratrix installation on this machine is running, from $OTHER_INSTALL_DIR." >&2
  echo "       To work on that one, run the installer there (MIGRATRIX_DIR=$OTHER_INSTALL_DIR). To replace it with" >&2
  echo "       this one, stop it first:  (cd \"$OTHER_INSTALL_DIR\" && docker compose down)" >&2
fi
if [ "$PORT_TAKEN" = "1" ]; then
  echo "       Nothing was installed or started." >&2
  exit 4
fi

mkdir -p "$CERTS_DIR" "$DYNAMIC_DIR"
# Where an operator puts the vendor drivers Migratrix does not ship; mounted read-only into the agent.
mkdir -p "$REPO_ROOT/drivers/db2" "$REPO_ROOT/drivers/hana" "$REPO_ROOT/drivers/teradata"

# Point Traefik's file provider at /certs/<basename> (+ matching -key.pem).
write_tls() {
  cat > "$TLS_FILE" <<EOF
tls:
  certificates:
    - certFile: /certs/$1
      keyFile: /certs/${1%.pem}-key.pem
  # Also the default certificate: a client that connects by address sends no server name, and Traefik would
  # answer it with its own "TRAEFIK DEFAULT CERT" (onboarding trials round 2, N-R2A-1). The agent writes the
  # same block when it publishes its certificate.
  stores:
    default:
      defaultCertificate:
        certFile: /certs/$1
        keyFile: /certs/${1%.pem}-key.pem
EOF
}

ensure_mkcert() {
  command -v mkcert >/dev/null 2>&1 && return 0
  echo "mkcert not found — attempting to install…"
  case "$(uname -s)" in
    Darwin)
      command -v brew >/dev/null 2>&1 || { echo "error: Homebrew not found. Install mkcert: https://github.com/FiloSottile/mkcert#installation" >&2; exit 1; }
      brew install mkcert nss ;;
    Linux)
      if command -v apt-get >/dev/null 2>&1; then sudo apt-get update && sudo apt-get install -y libnss3-tools mkcert
      elif command -v dnf >/dev/null 2>&1; then sudo dnf install -y nss-tools mkcert
      elif command -v pacman >/dev/null 2>&1; then sudo pacman -Sy --noconfirm nss mkcert
      else echo "error: no supported package manager. Install mkcert: https://github.com/FiloSottile/mkcert#installation" >&2; exit 1; fi ;;
    *) echo "error: unsupported OS '$(uname -s)'. Install mkcert manually." >&2; exit 1 ;;
  esac
  command -v mkcert >/dev/null 2>&1 || { echo "error: mkcert still not on PATH after install" >&2; exit 1; }
}

# --- TLS bootstrap (mode-specific) -----------------------------------------
if [ "$UPGRADE" = "1" ]; then
  echo "Upgrade: the certificate and the settings of the install (mode: $MODE) are kept."
elif [ "$MODE" = "localhost" ]; then
  ensure_mkcert
  mkcert -install
  # The real cert. Written as agent.crt/agent.key so the agent adopts it.
  mkcert -cert-file "$CERTS_DIR/agent.crt" -key-file "$CERTS_DIR/agent.key" \
    "$HOST" "*.localhost" localhost 127.0.0.1 ::1
  # Seed Traefik with the same cert so it serves immediately.
  cp "$CERTS_DIR/agent.crt" "$CERTS_DIR/live-bootstrap.pem"
  cp "$CERTS_DIR/agent.key" "$CERTS_DIR/live-bootstrap-key.pem"
  write_tls live-bootstrap.pem
  echo "Generated mkcert certificate for $HOST; wrote $TLS_FILE"
else
  # managed/custom/ip: the agent generates a temporary self-signed cert on first
  # boot and hot-swaps the real one (orchestrator-issued / uploaded) after it
  # connects. Traefik serves its built-in default cert until then.
  echo "No local certificate for mode '$MODE' — the agent provisions it after it connects."
fi

# No /etc/hosts entry needed on macOS/Linux: *.localhost auto-resolves to
# loopback, and custom/managed hosts use real DNS (an IP, or your domain).

# --- env -------------------------------------------------------------------
if [ ! -f "$ENV_FILE" ] && [ -f "$REPO_ROOT/.env.example" ]; then
  cp "$REPO_ROOT/.env.example" "$ENV_FILE"
  echo "Seeded $ENV_FILE from .env.example"
fi
# .env holds the agent key: its owner only (SEC-06).
( umask 077; touch "$ENV_FILE" )
chmod 600 "$ENV_FILE"
set_env MIGRATRIX_MODE "$MODE"
[ -n "$HTTPS_PORT_OPT" ] && set_env HTTPS_PORT "$HTTPS_PORT_OPT"
[ -n "$AGENT_PORT_OPT" ] && set_env AGENT_PORT "$AGENT_PORT_OPT"
# The outgoing proxy of the agent and the Risk Assessment API. Under their own names: docker compose prefers
# the shell's variables to .env, and a NO_PROXY of the shell would drop the container names added here.
PROXY_NOTE=""
if [ -n "$HTTPS_PROXY_VAL$HTTP_PROXY_VAL" ]; then
  if [ -n "$HTTPS_PROXY_VAL" ]; then set_env MIGRATRIX_HTTPS_PROXY "$HTTPS_PROXY_VAL"; else unset_env MIGRATRIX_HTTPS_PROXY; fi
  if [ -n "$HTTP_PROXY_VAL" ]; then set_env MIGRATRIX_HTTP_PROXY "$HTTP_PROXY_VAL"; else unset_env MIGRATRIX_HTTP_PROXY; fi
  set_env MIGRATRIX_NO_PROXY "$NO_PROXY_VAL"
  PROXY_NOTE="$(mask_url "${HTTPS_PROXY_VAL:-$HTTP_PROXY_VAL}")"
  echo "Outgoing proxy for the agent and the Risk Assessment API: $PROXY_NOTE"
  echo "   not through the proxy: $NO_PROXY_VAL"
  echo "   Image pulls are made by the Docker daemon, which does not read this: if the pull below cannot reach the"
  echo "   registry, give Docker the proxy (Docker Desktop: Settings > Resources > Proxies; Linux: a systemd drop-in"
  echo "   with HTTPS_PROXY for docker.service, then restart Docker)."
else
  unset_env MIGRATRIX_HTTPS_PROXY; unset_env MIGRATRIX_HTTP_PROXY; unset_env MIGRATRIX_NO_PROXY
fi
# The extra CA: kept as certs/extra-ca.pem; the list the containers read is built after the images are here.
EXTRA_CA="$CERTS_DIR/extra-ca.pem"
CA_BUNDLE="$CERTS_DIR/ca-bundle.pem"
if [ "$CA_FILE" = "none" ]; then
  rm -f "$EXTRA_CA" "$CA_BUNDLE"
  unset_env MIGRATRIX_SSL_CERT_FILE
  echo "Extra CA removed: the containers trust their own CA list only."
elif [ -n "$CA_FILE" ]; then
  # Not the same file (a re-run with --ca-file certs/extra-ca.pem).
  if [ ! "$CA_FILE" -ef "$EXTRA_CA" ]; then cp "$CA_FILE" "$EXTRA_CA"; fi
  chmod 644 "$EXTRA_CA"
  echo "Extra CA copied to $EXTRA_CA"
fi
# Take over from another installation on the same key: only for the start that asked for it.
if [ "$REPLACE" = "1" ]; then
  set_env MIGRATRIX_AGENT_REPLACE "$(date +%s)"
  echo "--replace: this agent takes over from the installation that is connected with the same key (once)."
else
  unset_env MIGRATRIX_AGENT_REPLACE
fi
[ -n "$HOST" ] && set_env AGENT_HOST "$HOST"
set_env MIGRATRIX_API_KEY "$API_KEY"
[ -n "$ORCHESTRATOR_URL" ] && set_env MIGRATRIX_ORCHESTRATOR_URL "${ORCHESTRATOR_URL%/}"
# The Risk Assessment API's GitHub webhook secret: generated once, kept on later runs (GitHub holds the same value).
if ! grep -qE "^MIGRATRIX_GITHUB_WEBHOOK_SECRET=.+" "$ENV_FILE"; then
  set_env MIGRATRIX_GITHUB_WEBHOOK_SECRET "$(LC_ALL=C od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
  echo "Generated MIGRATRIX_GITHUB_WEBHOOK_SECRET in $ENV_FILE (use it as the GitHub webhook secret)"
fi
# Left over from installs that required a shared signing key; the agent no longer reads it.
if grep -qE "^MIGRATRIX_JWT_KEY=" "$ENV_FILE"; then
  tmp="$(mktemp)"; grep -vE "^MIGRATRIX_JWT_KEY=" "$ENV_FILE" > "$tmp"; mv "$tmp" "$ENV_FILE"
fi
# The released image versions. What ran before is kept for the summary of an upgrade.
VERSION_SUMMARY=""
VERSIONS_CHANGED=0
# An install made by the installer of before fixed versions has one line for all five images, TAG=latest. Nothing
# reads it any more: it is removed, and the summary says what the images ran on ("was latest").
LEGACY_TAG="$(value_of "$ENV_FILE" TAG)"
if grep -qE '^TAG=' "$ENV_FILE"; then
  tmp="$(mktemp)"; grep -vE '^TAG=' "$ENV_FILE" > "$tmp" || true; cat "$tmp" > "$ENV_FILE"; rm -f "$tmp"
fi
for key in $IMAGE_KEYS; do
  new="$(released_tag "$key")"
  old="$(value_of "$ENV_FILE" "$key")"
  [ -z "$old" ] && old="$LEGACY_TAG"
  if [ "$old" = "$new" ]; then
    VERSION_SUMMARY="$VERSION_SUMMARY   $key=$new (unchanged)
"
  else
    VERSIONS_CHANGED=1
    VERSION_SUMMARY="$VERSION_SUMMARY   $key=$new${old:+ (was $old)}
"
    if [ "$UPGRADE" = "1" ]; then
      # Not into .env yet: the running containers keep their versions until the swap (design 4.2 step 5).
      NEW_TAGS="${NEW_TAGS:-} $key=$new"
    else
      set_env "$key" "$new"
    fi
  fi
done
# The analyser's tag before it had its own image name and the readers their own images; nothing reads it.
unset_env SQLGLOT_TAG
# The released set of before it moved into the compose file's defaults: nothing reads it any more, and a copy left
# here would only mislead whoever looks for the versions. .env above names the tags the machine runs.
rm -f "$REPO_ROOT/versions.env"
# The reader images of before engine packages, and the sqlglot reader (gone with code SQL lane AZ): their tags and
# their compose profiles. Nothing reads them; the containers they started are removed by
# `docker compose up --remove-orphans` (their services are gone).
for key in READER_ORACLE_TAG READER_POSTGRESQL_TAG READER_BIGQUERY_TAG READER_CLICKHOUSE_TAG READER_TIDB_TAG READER_COCKROACHDB_TAG READER_SQLGLOT_TAG COMPOSE_PROFILES; do
  unset_env "$key"
done
chmod 600 "$ENV_FILE"
echo "Updated $ENV_FILE (MIGRATRIX_MODE=$MODE${HOST:+, AGENT_HOST=$HOST}; readable by its owner only)"
echo "Image versions:"
printf '%s' "$VERSION_SUMMARY"
# The tags the images are pulled and checked with. An upgrade pulls with the new tags in a temporary env file
# (design 4.2 step 1): .env, and so the running containers, keep the versions they run until the swap.
TAGS_FILE="$ENV_FILE"
if [ "$UPGRADE" = "1" ]; then
  ( umask 077; cp "$ENV_FILE" "$UPGRADE_ENV" )
  trap on_exit EXIT
  for pair in ${NEW_TAGS:-}; do set_env "${pair%%=*}" "${pair#*=}" "$UPGRADE_ENV"; done
  TAGS_FILE="$UPGRADE_ENV"
  UPGRADE_TARGET="$(value_of "$UPGRADE_ENV" AGENT_TAG)"; UPGRADE_TARGET="${UPGRADE_TARGET#v}"
  if [ "$UNATTENDED" = "1" ] && [ "$VERSIONS_CHANGED" != "1" ] && [ -z "$(value_of "$ENV_FILE" AGENT_TAG_PREVIOUS)" ]; then
    echo "Nothing to upgrade: the released versions run already."
    exit 0
  fi
  # A version that failed its start checks here is not tried again by the runner, unless someone pressed Upgrade.
  if [ "$UNATTENDED" = "1" ] && [ "$(value_of "$ENV_FILE" MIGRATRIX_UPGRADE_FAILED)" = "$UPGRADE_TARGET" ] \
     && [ "$(agent_upgrade_state)" != "requested" ]; then
    echo "Not upgrading: $UPGRADE_TARGET failed its start checks on this machine before and was rolled back."
    echo "   Press Upgrade in Settings > Agents, or run --upgrade by hand, to try it again."
    exit 0
  fi
fi

# --- registry login and pull --------------------------------------------------
# The private images are pulled with a registry login that never lands on this machine for good: no `docker login`,
# and the login lives only in a throw-away Docker config folder (mode 700, removed right after the pulls and on exit).
# Where the login comes from, first that applies:
#   1. --github-token / MIGRATRIX_GITHUB_TOKEN (an override for self-hosted orchestrators, support and staff);
#   2. Migratrix, for the agent API key, while the organisation's licence lets it (POST
#      /api/agent-install/registry-credential; the key goes in the request body through stdin, never in argv);
#   3. only when the orchestrator answers that it hands out no login (a self-hosted one): the login Docker already
#      holds on this machine, or anonymous - the plain `docker compose pull` of before.
# The registry the compose file pulls from (REGISTRY in .env, e.g. ghcr.io/migratrix/).
REGISTRY_PREFIX="$(grep -E '^REGISTRY=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
REGISTRY_HOST="${REGISTRY_PREFIX%%/*}"
[ -n "$REGISTRY_HOST" ] || REGISTRY_HOST="ghcr.io"
REGISTRY_CREDENTIAL_ROUTE="/api/agent-install/registry-credential"
# Released together with the images: the agent's version names the installer that pulls it.
INSTALLER_VERSION="$(released_tag AGENT_TAG)"; INSTALLER_VERSION="${INSTALLER_VERSION:-unknown}"
if [ "$UPGRADE" = "1" ]; then
  NOTHING_DONE="Nothing changed (.env still names the versions that run)."
else
  NOTHING_DONE="Nothing was started."
fi

image_repo_of() {
  case "$1" in
    AGENT_TAG) echo mgx-agent ;;
    RISK_TAG) echo mgx-risk-assessment ;;
    SQL_ANALYSER_TAG) echo mgx-sql-analyser ;;
    JAVA_ANALYZER_TAG) echo mgx-java-analyzer ;;
    PYTHON_ANALYZER_TAG) echo mgx-python-analyzer ;;
  esac
}

# json_field <name>: a string field of the JSON answer on stdin, empty when absent or null. Safe because the
# orchestrator never hands out a value with a quote, a backslash or a line break in it.
json_field() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n1; }
json_number() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n1; }

# The Docker config folder of this run's pulls; removed by remove_pull_config and by on_exit.
PULL_CONFIG=""
remove_pull_config() {
  if [ -n "${PULL_CONFIG:-}" ]; then rm -rf "$PULL_CONFIG"; fi
  PULL_CONFIG=""
}

# write_pull_config <registry> <user> <password>: the throw-away config with that one login in it.
write_pull_config() {
  local auth
  PULL_CONFIG="$(mktemp -d "${TMPDIR:-/tmp}/migratrix-pull.XXXXXX")"
  chmod 700 "$PULL_CONFIG"
  trap on_exit EXIT
  auth="$(printf '%s:%s' "$2" "$3" | base64 | tr -d '\n')"
  ( umask 077; printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$1" "$auth" > "$PULL_CONFIG/config.json" )
  auth=""
}

# The Docker endpoint the pulls go to. A temporary config has no contexts (Docker Desktop's desktop-linux among
# them), so the endpoint of the current context is resolved first and given as DOCKER_HOST.
docker_endpoint() {
  if [ -n "${DOCKER_HOST:-}" ]; then printf '%s' "$DOCKER_HOST"; return 0; fi
  docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null | head -n1 || true
}

# pull_private_images: each private image with core `docker --config <throw-away> pull` (the compose plugin is not
# found under a temporary DOCKER_CONFIG on a user-level Docker install), then Traefik, which is public, with the
# normal config. `docker compose up` then finds every image on this machine.
pull_private_images() {
  local key image endpoint
  endpoint="$(docker_endpoint)"
  for key in $IMAGE_KEYS; do
    image="${REGISTRY_PREFIX}$(image_repo_of "$key"):$(value_of "$TAGS_FILE" "$key")"
    echo "Pulling $image"
    if [ -n "$endpoint" ]; then
      DOCKER_HOST="$endpoint" docker --config "$PULL_CONFIG" pull "$image" || return 1
    else
      docker --config "$PULL_CONFIG" pull "$image" || return 1
    fi
  done
  return 0
}

pull_traefik() {
  (cd "$REPO_ROOT" && docker compose --env-file "$TAGS_FILE" pull traefik)
}

# The CA list curl uses when an extra CA is configured: the system's list followed by the extra CA. Never --cacert
# with the extra CA alone, which would replace the system list instead of adding to it.
curl_ca_bundle() {
  local system candidate bundle
  [ -f "$EXTRA_CA" ] || return 0
  system=""
  for candidate in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/ssl/cert.pem /usr/local/etc/openssl/cert.pem /opt/homebrew/etc/openssl@3/cert.pem; do
    if [ -s "$candidate" ]; then system="$candidate"; break; fi
  done
  [ -n "$system" ] || return 0
  bundle="$(mktemp "${TMPDIR:-/tmp}/migratrix-ca.XXXXXX")"
  { cat "$system"; printf '\n'; cat "$EXTRA_CA"; printf '\n'; } > "$bundle"
  printf '%s' "$bundle"
}

# registry_credential: asks the orchestrator for the registry login with the agent API key. Sets RC_STATUS (the HTTP
# status, 000 when the orchestrator was not reached) and RC_BODY. Neither the key nor the answer is ever printed.
registry_credential() {
  local orch purpose os via_proxy skip_proxy bundle out
  orch="${ORCHESTRATOR_URL:-$(value_of "$ENV_FILE" MIGRATRIX_ORCHESTRATOR_URL)}"
  orch="${orch:-https://api.migratrix.com}"; RC_ORCH="${orch%/}"
  if [ "$UPGRADE" != "1" ]; then purpose="install"
  elif [ "$UNATTENDED" = "1" ]; then purpose="unattended-upgrade"
  else purpose="upgrade"; fi
  case "$(uname -s)" in Darwin) os="macos" ;; *) os="linux" ;; esac
  # As fetch_release_files: the install's own outgoing proxy when the environment names none (the runner has none).
  via_proxy="${HTTPS_PROXY:-${https_proxy:-$(value_of "$ENV_FILE" MIGRATRIX_HTTPS_PROXY)}}"
  skip_proxy="${NO_PROXY:-${no_proxy:-$(value_of "$ENV_FILE" MIGRATRIX_NO_PROXY)}}"
  bundle="$(curl_ca_bundle)"
  out="$(printf '{"apiKey":"%s","purpose":"%s","installerVersion":"%s","os":"%s","registry":"%s"}' \
           "$API_KEY" "$purpose" "$INSTALLER_VERSION" "$os" "$REGISTRY_HOST" \
         | HTTPS_PROXY="$via_proxy" https_proxy="$via_proxy" NO_PROXY="$skip_proxy" no_proxy="$skip_proxy" \
           curl -sS --max-time 30 ${bundle:+--cacert "$bundle"} -H 'Content-Type: application/json' \
                --data-binary @- -w '\n%{http_code}' "$RC_ORCH$REGISTRY_CREDENTIAL_ROUTE" 2>/dev/null)" || true
  [ -z "$bundle" ] || rm -f "$bundle"
  RC_STATUS="$(printf '%s' "$out" | tail -n1 | tr -dc '0-9')"
  [ -n "$RC_STATUS" ] || RC_STATUS="000"
  RC_BODY="$(printf '%s' "$out" | sed '$d')"
}

# refuse_pull <message lines...>: the error, then what did not happen; exit 1 (an upgrade changed nothing).
refuse_pull() {
  echo "" >&2
  local line
  for line in "$@"; do echo "$line" >&2; done
  echo "       $NOTHING_DONE" >&2
  exit 1
}

DOCKER_DOWN=0
if [ "$PULL" = "1" ]; then
  if [ "$DOCKER_UP" != "1" ]; then
    if [ "$UPGRADE" = "1" ]; then
      # Exit code 3, as for an install: prepared, not started (the table in the header).
      echo "" >&2
      echo "⚠️  NOT upgraded: Docker is not installed or not running, so the new images were not pulled and nothing" >&2
      echo "   changed (.env still names the versions that run). Start Docker and run the upgrade again." >&2
      exit 3
    fi
    DOCKER_DOWN=1
    echo "Docker is not installed or not running: no image was pulled."
  else
    LOGIN_FROM=""
    if [ -n "$GITHUB_TOKEN" ]; then
      write_pull_config "$REGISTRY_HOST" "$GITHUB_USER" "$GITHUB_TOKEN"
      LOGIN_FROM="token"
      echo "Registry login for this download: the token given with --github-token (not stored on this machine)."
    else
      registry_credential
      RC_CODE="$(printf '%s' "$RC_BODY" | json_field code)"
      case "$RC_STATUS" in
        200)
          rc_registry="$(printf '%s' "$RC_BODY" | json_field registry)"
          rc_prefix="$(printf '%s' "$RC_BODY" | json_field imagePrefix)"
          rc_user="$(printf '%s' "$RC_BODY" | json_field username)"
          rc_pass="$(printf '%s' "$RC_BODY" | json_field password)"
          rc_notice="$(printf '%s' "$RC_BODY" | json_field notice)"
          RC_BODY=""
          if [ -z "$rc_registry" ] || [ -z "$rc_user" ] || [ -z "$rc_pass" ]; then
            rc_pass=""
            refuse_pull "error: $RC_ORCH answered without a usable registry login. Try again in a few minutes; if it repeats, contact Migratrix support."
          fi
          # Where the images are is the orchestrator's to say: a new prefix is written to .env (and the upgrade's
          # tag file) before the pull, so the containers start from the same images.
          if [ -n "$rc_prefix" ] && [ "$rc_prefix" != "$REGISTRY_PREFIX" ]; then
            set_env REGISTRY "$rc_prefix"
            [ "$TAGS_FILE" = "$ENV_FILE" ] || set_env REGISTRY "$rc_prefix" "$TAGS_FILE"
            chmod 600 "$ENV_FILE"
            REGISTRY_PREFIX="$rc_prefix"
            echo "Image registry set to $REGISTRY_PREFIX (as Migratrix names it)"
          fi
          REGISTRY_HOST="$rc_registry"
          write_pull_config "$REGISTRY_HOST" "$rc_user" "$rc_pass"
          rc_pass=""; rc_user=""
          LOGIN_FROM="migratrix"
          echo "Registry login for this download received from Migratrix (not stored on this machine)."
          [ -z "$rc_notice" ] || echo "Notice: $rc_notice"
          ;;
        401)
          refuse_pull "error: Migratrix did not accept the agent API key for downloading the images. Copy the key again from Settings → Agents (Agent API key), or generate a new one there, and run the command again."
          ;;
        403)
          rc_message="$(printf '%s' "$RC_BODY" | json_field message)"
          rc_message="${rc_message%.}"
          [ -n "$rc_message" ] || rc_message="Your organisation cannot download the images now"
          refuse_pull "error: $rc_message. The agent's images cannot be downloaded until it is resolved; contact your Migratrix account manager."
          ;;
        429)
          rc_wait="$(printf '%s' "$RC_BODY" | json_number retryAfterSeconds)"
          rc_wait="${rc_wait:-600}"
          refuse_pull "error: too many attempts from this address; wait $(( (rc_wait + 59) / 60 )) minutes and run the command again."
          ;;
        503)
          if [ "$RC_CODE" != "NOT_CONFIGURED" ]; then
            rc_message="$(printf '%s' "$RC_BODY" | json_field message)"
            refuse_pull "error: ${rc_message:-Migratrix could not hand out the registry login just now. Try again in a few minutes.}"
          fi
          echo "This Migratrix server does not hand out a registry login."
          ;;
        000)
          refuse_pull "error: could not reach $RC_ORCH to get the registry login (behind a proxy? use --proxy)."
          ;;
        *)
          refuse_pull "error: $RC_ORCH answered HTTP $RC_STATUS when asked for the registry login. Try again in a few minutes; if it repeats, contact Migratrix support."
          ;;
      esac
      RC_BODY=""
    fi

    if [ -n "$LOGIN_FROM" ]; then
      if ! pull_private_images; then
        remove_pull_config
        if [ "$LOGIN_FROM" = "token" ]; then
          refuse_pull "error: $REGISTRY_HOST refused the token given with --github-token (expired or wrong?), or the images do not exist there." \
                      "       Run the command again with a valid token, or without --github-token to get the login from Migratrix."
        fi
        refuse_pull "error: $REGISTRY_HOST refused the registry login Migratrix gave (it may be being renewed). Try again in a few minutes; if it repeats, contact Migratrix support."
      fi
      remove_pull_config
      if ! pull_traefik; then
        refuse_pull "error: could not pull the Traefik image (traefik) from Docker Hub. Check this machine's access to it, and run the command again."
      fi
    else
      # A self-hosted orchestrator: the login Docker already holds on this machine, or anonymous, as before.
      STORED_LOGIN=0
      DOCKER_CONFIG_FILE="${DOCKER_CONFIG:-$HOME/.docker}/config.json"
      if [ -f "$DOCKER_CONFIG_FILE" ] && grep -q "\"$REGISTRY_HOST\"" "$DOCKER_CONFIG_FILE" 2>/dev/null; then
        STORED_LOGIN=1
        echo "The images are pulled with the $REGISTRY_HOST login already stored on this machine."
      else
        echo "The images are pulled from $REGISTRY_HOST anonymously."
      fi
      if ! (cd "$REPO_ROOT" && docker compose --env-file "$TAGS_FILE" pull); then
        if [ "$STORED_LOGIN" = "1" ]; then
          refuse_pull "error: could not pull the Migratrix images from ${REGISTRY_PREFIX:-$REGISTRY_HOST}: the registry refused the login stored on this machine, or the images do not exist there." \
                      "       If Migratrix gave you a registry token, set MIGRATRIX_GITHUB_TOKEN and run the command again."
        fi
        refuse_pull "error: could not pull the Migratrix images from ${REGISTRY_PREFIX:-$REGISTRY_HOST}: the registry refused anonymous access." \
                    "       If Migratrix gave you a registry token, set MIGRATRIX_GITHUB_TOKEN and run the command again."
      fi
    fi
  fi
fi

# --- the engine packages' key: checked before anything starts ---------------------
# The analyser image carries the public key the engine packages are signed with; the packages themselves are not in
# the image (the agent downloads them on demand into mgx-engine-packages, empty at install), so only the trust key is
# checked here (packages verify --key-only): present, and a key. Each package is verified when the agent writes it and
# again when the analyser loads it.
ANALYSER_IMAGE="${REGISTRY_PREFIX}mgx-sql-analyser:$(value_of "$TAGS_FILE" SQL_ANALYSER_TAG)"
if [ "$DOCKER_UP" = "1" ] && docker image inspect "$ANALYSER_IMAGE" >/dev/null 2>&1; then
  if ! docker run --rm --network none --entrypoint /app/analyser/Migratrix.SqlAnalyser "$ANALYSER_IMAGE" packages verify --key-only; then
    echo "" >&2
    echo "error: $ANALYSER_IMAGE failed its engine-package key check (see above): its trust key is missing or unreadable." >&2
    echo "       The image is not the one Migratrix built, or it was changed. Nothing was started." >&2
    echo "       Pull it again; if it repeats, contact Migratrix support." >&2
    exit 1
  fi
elif [ "$DOCKER_UP" = "1" ]; then
  echo "warning: $ANALYSER_IMAGE is not on this machine, so its engine-package key was not checked; the analyser checks it when it starts." >&2
fi

# --- extra CA: the list the containers read --------------------------------------
# SSL_CERT_FILE replaces the image's CA list, it does not add to it: the file given to the containers is the
# image's own list followed by the extra CA. Rebuilt on every run (a new image may carry a newer list).
CA_NOTE=""
if [ -f "$EXTRA_CA" ]; then
  AGENT_IMAGE="${REGISTRY_PREFIX}mgx-agent:$(value_of "$TAGS_FILE" AGENT_TAG)"
  tmp_bundle="$(mktemp)"
  if [ "$DOCKER_UP" = "1" ] && docker image inspect "$AGENT_IMAGE" >/dev/null 2>&1 \
     && docker run --rm --network none --entrypoint cat "$AGENT_IMAGE" /etc/ssl/certs/ca-certificates.crt > "$tmp_bundle" 2>/dev/null \
     && grep -q -- '-----BEGIN CERTIFICATE-----' "$tmp_bundle"; then
    { cat "$tmp_bundle"; printf '\n'; cat "$EXTRA_CA"; printf '\n'; } > "$CA_BUNDLE"
    chmod 644 "$CA_BUNDLE"
    set_env MIGRATRIX_SSL_CERT_FILE /certs/ca-bundle.pem
    chmod 600 "$ENV_FILE"
    echo "Extra CA: the agent and the Risk Assessment API trust $EXTRA_CA in addition to their own CA list ($CA_BUNDLE)"
  elif [ -f "$CA_BUNDLE" ] && [ -n "$(value_of "$ENV_FILE" MIGRATRIX_SSL_CERT_FILE)" ] && [ -z "$CA_FILE" ]; then
    echo "Extra CA: the CA list built by an earlier run is kept ($CA_BUNDLE)"
  else
    CA_NOTE="The extra CA is saved ($EXTRA_CA) but NOT in use yet: the CA list is built from the agent image, which is not on this machine. Run the installer again, with Docker running and without --no-pull."
    echo "warning: $CA_NOTE" >&2
  fi
  rm -f "$tmp_bundle"
fi

# --- upgrade: prefetch, drain, swap, health wait, rollback (PD-9a design 4.2-4.3) -----------------------------------
# (image_repo_of is defined with the pull, above.)

has_previous_tags() {
  local key
  for key in $IMAGE_KEYS; do [ -n "$(value_of "$ENV_FILE" "${key}_PREVIOUS")" ] && return 0; done
  return 1
}

# Every container on the versions .env names. Traefik and the Risk Assessment API restart plainly in the same step
# (O-U12); the agent waits for a healthy analyser (depends_on), so the new analyser is up before the new agent.
compose_up() {
  (cd "$REPO_ROOT" && docker compose up -d --remove-orphans)
}

# Step 5: the versions that run are kept as <KEY>_PREVIOUS, the new ones written, the containers recreated.
swap_to_new() {
  local pair key old
  # Upgrade-only: an install of an earlier release keeps its data in mtx-* volumes; they are copied first, while
  # .env still names the running versions. A failed copy ends here with nothing changed.
  if ! migrate_old_volumes "${REGISTRY_PREFIX}mgx-agent:$(value_of "$TAGS_FILE" AGENT_TAG)"; then
    echo "   The upgrade to $UPGRADE_TARGET was not made; the earlier version runs again." >&2
    exit 1
  fi
  for pair in ${NEW_TAGS:-}; do
    key="${pair%%=*}"
    old="$(value_of "$ENV_FILE" "$key")"
    [ -n "$old" ] && set_env "${key}_PREVIOUS" "$old"
    set_env "$key" "${pair#*=}"
  done
  chmod 600 "$ENV_FILE"
  compose_up
}

# Step 6: health_wait <version>; 0 once the agent answers `active` (crash recovery ran, engines synced, analyser
# contract, registered). 5 minutes; 15 when only the orchestrator is missing (O-U7), and it says so.
# HEALTH_FAILING holds what was still missing. With "previous" second (a rollback): a previous version from before the
# drain has no health verb, so its container running for 2 minutes is taken as started.
health_wait() {
  local want="$1" previous="${2:-}" limit=300 waited=0 out rc others active said=0
  HEALTH_FAILING="no answer"
  while [ "$waited" -lt "$limit" ]; do
    rc=0; out="$(agent_verb upgrade health)" || rc=$?
    if [ "$rc" = "0" ]; then
      active="$(printf '%s\n' "$out" | head -n1 | tr -d '\r' | sed -n 's/^active //p')"; active="${active#v}"
      case "$active" in "$want"|"$want".*|"$want"-*|"$want"+*) return 0 ;; esac
      # A build tagged with its commit has no version to compare; any other difference is said, not fatal: the
      # container runs the image the tag names.
      printf '%s' "$want" | grep -Eq '^[0-9a-f]{40}$' \
        || echo "warning: the agent reports version '${active:-?}' and its image tag is $want; taken as started." >&2
      return 0
    fi
    if [ "$rc" = "2" ]; then
      HEALTH_FAILING="the agent is not up yet"
      if [ "$previous" = "previous" ] && [ "$waited" -ge 120 ] \
         && [ "$(docker inspect -f '{{.State.Running}}' "$AGENT_CONTAINER" 2>/dev/null)" = "true" ]; then
        echo "   The previous agent runs (a version without the health check: taken as started)." >&2
        return 0
      fi
    else
      HEALTH_FAILING="$(printf '%s\n' "$out" | sed -n 's/^- //p' | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
      others="$(printf '%s\n' "$out" | grep '^- ' | grep -v '^- registered:' || true)"
      if [ "$said" = "0" ] && [ -z "$others" ] && printf '%s\n' "$out" | grep -q '^- registered:'; then
        said=1; limit=900
        echo "   The new agent is up but has not reached the orchestrator yet: waiting up to 15 minutes before rolling back."
      fi
    fi
    sleep 5; waited=$((waited + 5))
  done
  return 1
}

# Step 7: the previous tags leave .env, their images leave the machine. Engine versions only the previous lock used
# are deleted by the new agent's own cleanup.
finish_upgrade() {
  local key prev cur
  for key in $IMAGE_KEYS; do
    prev="$(value_of "$ENV_FILE" "${key}_PREVIOUS")"
    [ -n "$prev" ] || continue
    unset_env "${key}_PREVIOUS"
    cur="$(value_of "$ENV_FILE" "$key")"
    if [ "$prev" != "$cur" ]; then
      docker image rm "${REGISTRY_PREFIX}$(image_repo_of "$key"):$prev" >/dev/null 2>&1 || true
    fi
  done
  unset_env MIGRATRIX_UPGRADE_FAILED
  rm -f "$PREVIOUS_COMPOSE"
  chmod 600 "$ENV_FILE"
}

# Design 4.3: the previous versions back (their images are still here: no registry needed), then their health.
roll_back() { # roll_back <why the new version failed>
  local why="$1" key prev previous_agent new_agent_image
  new_agent_image="${REGISTRY_PREFIX}mgx-agent:$(value_of "$ENV_FILE" AGENT_TAG)"
  echo "" >&2
  echo "The new version did not pass its start checks: $why" >&2
  echo "Rolling back to the previous versions..." >&2
  for key in $IMAGE_KEYS; do
    prev="$(value_of "$ENV_FILE" "${key}_PREVIOUS")"
    [ -n "$prev" ] && set_env "$key" "$prev"
  done
  [ -f "$PREVIOUS_COMPOSE" ] && cp "$PREVIOUS_COMPOSE" "$REPO_ROOT/docker-compose.yml"
  # Upgrade-only: back onto an earlier release that names the mtx-* volumes, the mgx-* copies go out of date.
  if grep -q 'mtx-data:' "$REPO_ROOT/docker-compose.yml" 2>/dev/null; then mark_copies_stale "$new_agent_image"; fi
  set_env MIGRATRIX_UPGRADE_FAILED "$UPGRADE_TARGET"
  chmod 600 "$ENV_FILE"
  previous_agent="$(value_of "$ENV_FILE" AGENT_TAG)"; previous_agent="${previous_agent#v}"
  if compose_up && health_wait "$previous_agent" previous; then
    for key in $IMAGE_KEYS; do unset_env "${key}_PREVIOUS"; done
    rm -f "$PREVIOUS_COMPOSE"
    chmod 600 "$ENV_FILE"
    echo "" >&2
    echo "❌ The upgrade to $UPGRADE_TARGET failed and was rolled back: $why" >&2
    echo "   The previous version $previous_agent runs again and takes up the waiting work. The scheduled runner does not" >&2
    echo "   try $UPGRADE_TARGET again; to try it once more, press Upgrade in Settings > Agents or run" >&2
    echo "     \"$INSTALLER_PATH\" --upgrade" >&2
    echo "   (it fetches the published release again first)." >&2
    echo "   docker compose logs agent   in $REPO_ROOT shows why the new agent did not start." >&2
    exit 5
  fi
  echo "" >&2
  echo "❌ The upgrade to $UPGRADE_TARGET failed ($why), and the rollback failed too ($HEALTH_FAILING)." >&2
  echo "   The agent's work waits in the queue until an agent runs. The containers of this installation now:" >&2
  (cd "$REPO_ROOT" && docker compose ps --all --format 'table {{.Name}}\t{{.Status}}' >&2) || true
  echo "   docker compose logs agent   in $REPO_ROOT shows why; contact Migratrix support with it." >&2
  exit 6
}

swap_failed() {
  roll_back "the containers could not be started on the new versions (see the message above)"
}

if [ "$UPGRADE" = "1" ]; then
  if [ "$PULL" = "0" ]; then
    # --no-pull keeps its meaning: .env names the new versions, nothing is pulled or restarted (and nothing drained).
    for pair in ${NEW_TAGS:-}; do set_env "${pair%%=*}" "${pair#*=}"; done
    chmod 600 "$ENV_FILE"
    echo ""
    echo "✅ .env names the released versions (--no-pull: nothing was pulled or restarted). To move the containers to them:"
    echo "   cd \"$REPO_ROOT\""
    echo "   scripts/migratrix-install.sh --upgrade"
    echo "   (It gets the registry login from Migratrix, pulls the images, and lets the agent finish its work first.)"
    exit 0
  fi

  if [ "$VERSIONS_CHANGED" != "1" ]; then
    if has_previous_tags; then
      # An upgrade stopped after its swap (the machine or this command was stopped): finished here.
      echo "An upgrade to $UPGRADE_TARGET was swapped but not finished: checking the agent..."
      health_wait "$UPGRADE_TARGET" || roll_back "$HEALTH_FAILING"
      finish_upgrade
      echo "✅ Upgraded to $UPGRADE_TARGET; the previous images are removed."
      exit 0
    fi
    echo ""
    # Said only after a look at the published release: fetched above, by the bootstrap or by the unattended run.
    echo "✅ Already on the released versions of $RELEASE_BASE (agent $UPGRADE_TARGET); nothing to upgrade."
    exit 0
  fi

  AGENT_CHANGED=0
  case " ${NEW_TAGS:-} " in *" AGENT_TAG="*) AGENT_CHANGED=1 ;; esac
  AGENT_STATE="$(agent_upgrade_state)"
  AGENT_RUNNING=0
  AGENT_CONTAINER="$(container_named agent)"   # upgrade-only: mtx-agent of an earlier release
  docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CONTAINER" && AGENT_RUNNING=1

  if [ "$AGENT_CHANGED" = "1" ] && [ "$AGENT_STATE" != "unreachable" ]; then
    # --- 2. prefetch: the new image's lock to the running agent, which fetches its engines ahead (not fatal) ----
    NEW_AGENT_IMAGE="${REGISTRY_PREFIX}mgx-agent:$(value_of "$UPGRADE_ENV" AGENT_TAG)"
    echo ""
    echo "Fetching the engines of $UPGRADE_TARGET ahead; the agent keeps working meanwhile..."
    LOCK_JSON="$(docker run --rm --network none --entrypoint cat "$NEW_AGENT_IMAGE" "$AGENT_LOCK_IN_IMAGE" 2>/dev/null || true)"
    if [ -n "$LOCK_JSON" ] && agent_has_verbs; then
      rc=0
      out="$(printf '%s' "$LOCK_JSON" | docker exec -i "$AGENT_CONTAINER" "$AGENT_CLI" engines prefetch \
               --target "$UPGRADE_TARGET" --images-ready --lock - 2>&1)" || rc=$?
      printf '%s\n' "$out" | sed 's/^/   /'
    else
      echo "   The new image's engines lock could not be read: the new agent fetches its engines when it starts (slower)."
    fi

    # --- 3. begin: the orchestrator grants it (window, idle, one at a time) ---------------------------------------
    case "$AGENT_STATE" in
      draining|at-drain-limit|ready-to-swap)
        echo "An upgrade is already under way on the agent ($AGENT_STATE): following it." ;;
      *)
        if [ "$UNATTENDED" = "1" ]; then
          # A start someone asked for with the Upgrade button is a manual upgrade; otherwise the customer's window.
          if [ "$AGENT_STATE" = "requested" ]; then TRIGGER="platform"; else TRIGGER="automatic"; fi
        else
          TRIGGER="command-line"
        fi
        rc=0; out="$(agent_verb upgrade begin --target "$UPGRADE_TARGET" --trigger "$TRIGGER")" || rc=$?
        if [ "$rc" != "0" ]; then
          code="$(printf '%s\n' "$out" | sed -n '2p' | tr -d '\r')"
          why="$(printf '%s\n' "$out" | sed -n '3,$p' | tr -d '\r')"
          echo ""
          if [ "$rc" = "2" ]; then
            echo "Upgrade not started: the agent stopped answering. Nothing changed; run the upgrade again."
          else
            echo "Upgrade not started: ${code:-refused}${why:+ - $why}"
            echo "   Nothing changed. The new images are pulled, so the next try takes seconds."
            case "$code" in
              MANUAL_MODE) echo "   This agent upgrades only when someone asks: Upgrade in Settings > Agents, or --upgrade." ;;
              OUTSIDE_WINDOW|NOT_IDLE) echo "   The scheduled runner tries again; Settings > Agents > Updates holds the window." ;;
            esac
          fi
          exit 0
        fi
        echo ""
        echo "Upgrade to $UPGRADE_TARGET granted: the agent takes no new work and finishes what runs ($(printf '%s\n' "$out" | sed -n '2p'))."
        if [ "$UNATTENDED" != "1" ]; then
          echo "   Stopping this command does not stop the drain: cancel it in Settings > Agents on the Platform."
        fi ;;
    esac

    # --- 4. wait for the drain ------------------------------------------------------------------------------------
    LAST_STATUS=""; LIMIT_SAID=0; LOST=0
    while :; do
      rc=0; out="$(agent_verb upgrade status)" || rc=$?
      state="$(printf '%s\n' "$out" | head -n1 | tr -d '\r')"
      if [ "$rc" = "2" ] || [ "$state" = "unreachable" ]; then
        LOST=$((LOST + 5))
        if [ "$LOST" -ge 180 ]; then
          echo "Upgrade postponed: the agent stopped during the drain. Docker starts it again on the version it had, and it"
          echo "   recovers what it was doing as after any restart. Nothing changed; run the upgrade again."
          exit 0
        fi
        sleep 5; continue
      fi
      LOST=0
      if [ "$out" != "$LAST_STATUS" ]; then printf '%s\n' "$out" | sed 's/^/   /'; LAST_STATUS="$out"; fi
      case "$state" in
        ready-to-swap) break ;;
        at-drain-limit)
          if [ "$LIMIT_SAID" = "0" ]; then
            LIMIT_SAID=1
            echo "The drain limit is reached and work that is never cut still runs (listed above). Nothing is cut without a"
            echo "   person: in Settings > Agents on the Platform choose wait longer, cancel, or force (after seeing what would"
            echo "   be cut). This command waits for that choice."
          fi ;;
        aborted|idle|refused)
          echo "Upgrade postponed${out:+: $(printf '%s\n' "$out" | sed -n '2p' | tr -d '\r')}."
          echo "   Nothing changed; the agent takes up its work again on the version it runs."
          exit 0 ;;
      esac
      sleep 5
    done

    # --- 5. swap, 6. health wait, 7. finish ----------------------------------------------------------------------
    echo ""
    echo "Drained. Swapping to the new versions..."
    swap_to_new || swap_failed
    echo "Waiting for the new agent to pass its start checks..."
    health_wait "$UPGRADE_TARGET" || roll_back "$HEALTH_FAILING"
    finish_upgrade
    echo ""
    echo "✅ Upgraded to $UPGRADE_TARGET. The agent took up the work that waited; the previous images are removed."
    echo "   Settings → Agents on the Platform shows its version.   docker compose logs -f agent   shows it working."
    exit 0
  fi

  if [ "$AGENT_CHANGED" = "1" ] && [ "$UNATTENDED" = "1" ]; then
    # The runner never restarts an agent that cannot drain: a database change is never cut without a person.
    if [ "$AGENT_RUNNING" = "1" ]; then
      echo "Not upgrading: the running agent is of a version that cannot finish its work before an upgrade."
      echo "   Run --upgrade by hand once; from then on the Upgrade button and the update window work."
    else
      echo "Not upgrading: no agent runs here. Start it (docker compose up -d), or run --upgrade by hand."
    fi
    exit 0
  fi

  if [ "$AGENT_CHANGED" = "1" ]; then
    if [ "$AGENT_RUNNING" = "1" ]; then
      echo "warning: the running agent is of a version without the upgrade drain: it is restarted now, as by earlier"
      echo "         upgrades. What it was doing is recovered by the new agent as after any restart."
    else
      echo "No agent runs: the new versions are started."
    fi
  fi
  swap_to_new || swap_failed
  # The agent's own image changed, or the services beside it: the agent answers again before the upgrade is done.
  WAIT_FOR="$(value_of "$ENV_FILE" AGENT_TAG)"; WAIT_FOR="${WAIT_FOR#v}"
  if [ "$AGENT_CHANGED" = "1" ] || agent_has_verbs; then
    echo "Waiting for the agent to pass its start checks..."
    health_wait "$WAIT_FOR" || roll_back "$HEALTH_FAILING"
  fi
  finish_upgrade
  echo ""
  echo "✅ Upgraded. Settings → Agents on the Platform shows the agent's version; the previous images are removed."
  echo "   docker compose logs -f agent   shows the agent starting."
  exit 0
fi

# --- upgrade-only: a re-run in the folder of an install of an earlier release (mtx-* volumes) --------------------
# `docker compose up -d` below would start the new containers on new, empty volumes: the data is copied first. Its
# containers are stopped for the copy; the start below replaces them.
EARLIER_STOPPED=0
if [ "$DOCKER_DOWN" != "1" ] && [ "$PULL" = "1" ] && old_volumes_present; then
  migrate_old_volumes "${REGISTRY_PREFIX}mgx-agent:$(value_of "$TAGS_FILE" AGENT_TAG)" || exit 1
  EARLIER_STOPPED="$VOLUMES_COPIED"
fi
if [ "$DOCKER_DOWN" != "1" ] && [ "$PULL" = "0" ] && old_volumes_waiting; then
  echo "" >&2
  echo "⚠️  This folder holds the data of an earlier release in volumes named mtx-*. Do not start the agent yet:" >&2
  echo "   run the installer again without --no-pull first. It copies that data into the new volumes; started now," >&2
  echo "   the agent would begin on empty ones." >&2
fi

# --- next steps ------------------------------------------------------------
if [ "$DOCKER_DOWN" = "1" ]; then
  # Not the green "Done", and not exit 0: nothing was pulled and nothing runs (onboarding trials ERR-05).
  cat >&2 <<EOF

⚠️  Prepared, NOT started (mode: $MODE): Docker is not installed or not running on this machine.
   The settings are in $ENV_FILE, but no image was pulled and no container runs.
   Start Docker (or install it: https://docs.docker.com/get-docker/), then run the same command again:
   it gets the registry login from Migratrix, pulls the images and starts the agent.
EOF
  [ -n "$CA_NOTE" ] && echo "   $CA_NOTE" >&2
  echo "   (To prepare the files on purpose without Docker, run the installer with --no-pull: it then ends with exit code 0.)" >&2
  exit 3
fi
if [ "$PULL" = "0" ]; then
  cat <<EOF

✅ Prepared (mode: $MODE; --no-pull: no image was pulled, nothing was started). Start the agent:
   cd "$REPO_ROOT"
   docker compose up -d
EOF
else
  cat <<EOF

✅ Done (mode: $MODE). Start the agent:
   cd "$REPO_ROOT"
   docker compose up -d
EOF
fi
[ -n "$CA_NOTE" ] && echo "   ⚠️  $CA_NOTE"
if [ "$EARLIER_STOPPED" = "1" ]; then
  echo "   The containers of the earlier release are stopped and their data is copied: this start replaces them."
fi
[ -n "$PROXY_NOTE" ] && echo "   The agent reaches Migratrix through the proxy $PROXY_NOTE."
if [ "$REPLACE" = "1" ]; then
  echo "   This start takes over from the agent that is connected with the same key; that one then stops serving."
fi
case "$MODE" in
  localhost) echo "   Agent will be reachable at: https://$HOST - from a browser on this machine only."
             if is_headless; then
               echo "   This machine has no desktop: for a browser on another machine, run the installer again with"
               echo "   --mode managed, --mode custom --host <your domain> or --mode ip --host <address>."
             fi ;;
  custom|ip) if [ "$HTTPS_PORT_VAL" = "443" ]; then REACH="https://$HOST"; else REACH="https://$HOST:$HTTPS_PORT_VAL"; fi
             echo "   Reachable at: $REACH once the agent connects and its certificate is applied."
             echo "   The HTTPS port (HTTPS_PORT in .env, 443 by default) must be open to the browsers that use the Platform." ;;
  managed)   echo "   Migratrix will assign a subdomain + certificate after the agent connects." ;;
esac
cat <<EOF

   Then check that the agent connected - a wrong key or an unreachable orchestrator is said there, in words:
   docker compose logs -f agent
   and on the Platform: Settings → Agents shows the agent as Connected.
   If the log says another agent is connected with this key: stop that agent, or run the installer again with
   --replace, or regenerate the key in Settings → Agents.

   The agent stays on the versions installed now. To move it to a newer release, run the install command again
   with --upgrade in place of its other options.
EOF