#!/usr/bin/env bash
#
# Migratrix bootstrap (macOS / Linux).
#
# This is the PUBLIC one-liner entrypoint. It downloads the compose file (the defaults of its image tags are the
# released image versions), the .env template and the real installer into a working directory, then hands off to
# the installer. The installer pulls the container images (ghcr.io) with a registry
# login it fetches from Migratrix with the agent API key, while the organisation's licence is active; nothing is
# stored on the machine. --github-token remains an override.
#
# Usage:
#   curl -fsSL https://get.migratrix.com/install.sh | bash -s -- --api-key <key from Settings → Agents>
#   curl -fsSL https://get.migratrix.com/install.sh | bash -s -- --mode custom --host agent.acme.com
#       (without --api-key the installer asks for the key and does not echo it)
#   curl -fsSL https://get.migratrix.com/install.sh | bash -s -- --upgrade
#       (an installed agent: moves it to the released versions, keeps its key and settings)
#
# The files it downloads are checked against SHA256SUMS from the same place: a truncated or mixed-up download
# stops the install. (Same origin, so this is an integrity check of the transfer, not a signature.)
#
# Behind an outgoing proxy: curl reads HTTPS_PROXY (or https_proxy) of the environment, and --proxy <url> is
# used for the downloads too. A proxy that inspects TLS: give curl its CA yourself for the downloads
# (CURL_CA_BUNDLE=<pem>, also for the curl of the one-liner: curl --cacert <pem> ...), and pass --ca-file <pem>
# so that the agent trusts it.
#
# Overridable via env:
#   MIGRATRIX_BASE_URL  where to fetch the public files (default: https://get.migratrix.com)
#   MIGRATRIX_DIR       working dir to install into     (default: $HOME/migratrix)
#
# A download cut short must do nothing: the whole bootstrap is one function, main(), called on the very last line.
# bash reads a function's body to its closing brace before it runs any of it, so a script cut inside main() is a
# syntax error ("unexpected end of file") and runs nothing; one cut after the closing brace defines main() and
# never calls it. The body is not indented, so the lines the tests read (TIMER_FILES=, verify ...) stay as they are.
# What no script can do for itself: a download that is ENTIRELY empty (on 2026-12-13 get.migratrix.com answered
# 200 with 0 bytes for a while after a release) is an empty script; "curl | bash" runs it, prints nothing and
# exits 0. That case is caught on the release side: the release screen says "Released" only once the site serves
# every file of the release, non-empty and matching its SHA256SUMS (ReleaseService.CheckSiteServesAsync).
set -euo pipefail

main() {
BASE="${MIGRATRIX_BASE_URL:-https://get.migratrix.com}"
WORKDIR="${MIGRATRIX_DIR:-$HOME/migratrix}"

echo "Migratrix bootstrap"
echo "  source:      $BASE"
echo "  working dir: $WORKDIR"

command -v curl >/dev/null 2>&1 || { echo "error: curl is required" >&2; exit 1; }

# The installer's options are passed through untouched. Two of them matter here already: --proxy is also the
# proxy of the downloads below (curl reads HTTPS_PROXY / https_proxy by itself; the option is exported so that
# it does the same), and a relative --ca-file is relative to where the command was run, not to the working
# directory entered below.
# A proxy value is checked here, before anything is downloaded through it, with the installer's own rule and
# words (INST-4: a wrong --proxy used to surface as "could not download", or only after the downloads).
check_proxy_url() { # check_proxy_url <what> <value>
  [ -z "$2" ] && return 0
  case "$2" in
    http://*|https://*) : ;;
    *) echo "error: $1 must be a URL that starts with http:// or https:// (for example http://proxy.example.com:3128). Nothing was installed." >&2; exit 1 ;;
  esac
  case "$2" in
    *[[:space:]\$\'\"\`]*) echo "error: $1 holds a space, a quote or a \$ sign; write such characters of the user name or password percent-encoded (%24 for \$). Nothing was installed." >&2; exit 1 ;;
  esac
}
PROXY_OPTION=0
UPGRADING=0
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --upgrade) UPGRADING=1; ARGS+=("$1"); shift ;;
    --proxy)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "error: --proxy needs a value: the proxy's URL, or none. Nothing was installed." >&2; exit 1
      fi
      PROXY_OPTION=1
      [ "$2" = "none" ] || check_proxy_url "--proxy" "$2"
      if [ -n "${2:-}" ] && [ "$2" != "none" ]; then export HTTPS_PROXY="$2" HTTP_PROXY="$2" https_proxy="$2" http_proxy="$2"; fi
      if [ "${2:-}" = "none" ]; then unset HTTPS_PROXY HTTP_PROXY https_proxy http_proxy; ARGS+=("--proxy" "none"); fi
      shift; [ $# -gt 0 ] && shift ;;
    --ca-file)
      ca="${2:-}"
      case "$ca" in ""|none|/*) : ;; *) ca="$PWD/$ca" ;; esac
      ARGS+=("--ca-file" "$ca"); shift; [ $# -gt 0 ] && shift ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
if [ -n "${MIGRATRIX_EXTRA_CA_FILE:-}" ]; then
  case "$MIGRATRIX_EXTRA_CA_FILE" in /*) : ;; *) export MIGRATRIX_EXTRA_CA_FILE="$PWD/$MIGRATRIX_EXTRA_CA_FILE" ;; esac
fi
# Without --proxy the installer takes the proxy from the environment: the same check, before the downloads.
if [ "$PROXY_OPTION" = "0" ]; then
  check_proxy_url "the HTTPS proxy of the environment (HTTPS_PROXY)" "${HTTPS_PROXY:-${https_proxy:-}}"
  check_proxy_url "the HTTP proxy of the environment (HTTP_PROXY)" "${HTTP_PROXY:-${http_proxy:-}}"
fi

# Everything is downloaded into a fresh temporary folder and checked THERE. Only files that passed the check
# are moved into the working directory: a failed download or a wrong checksum leaves the working directory (and
# an existing installation's compose file) exactly as it was, so "Nothing was installed" is true (N-R2A-6).
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/migratrix-bootstrap.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/scripts" "$STAGE/upgrade-timer"
# The templates of the upgrade runner (migratrix-install.sh --upgrade-schedule on): systemd, launchd, cron.
TIMER_FILES="migratrix-upgrade.service migratrix-upgrade.timer com.migratrix.upgrade.plist migratrix-upgrade.cron"

# A file the site answers with 0 bytes is refused here, by name, before any checksum: right after a release
# GitHub Pages has answered 200 with an empty body for minutes. That is the site, not the download, so the
# message says to try again later (not "damaged", not "contact support").
fail_empty() {
  echo "error: $BASE/$1 came back empty: the release site returned an empty file (it may still be publishing a release). Try again in a few minutes. Nothing was installed." >&2
  exit 1
}
fetch() {
  curl -fsSL "$BASE/$1" -o "$STAGE/$2" || return 1
  [ -s "$STAGE/$2" ] || fail_empty "$1"
  echo "  fetched $1"
}
fail_download() {
  echo "error: could not download $BASE/$1. Nothing was installed." >&2
  exit 1
}

fetch docker-compose.yml   docker-compose.yml           || fail_download docker-compose.yml
fetch .env.example         .env.example                 || fail_download .env.example
fetch migratrix-install.sh scripts/migratrix-install.sh || fail_download migratrix-install.sh
for f in $TIMER_FILES; do fetch "upgrade-timer/$f" "upgrade-timer/$f" || fail_download "upgrade-timer/$f"; done

# --- integrity: every fetched file must match the published checksum ----------
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1
  else echo ""; fi
}
SUMS="$STAGE/SHA256SUMS"
if ! curl -fsSL "$BASE/SHA256SUMS" -o "$SUMS"; then
  echo "error: could not download $BASE/SHA256SUMS; the downloaded files cannot be checked. Nothing was installed." >&2
  exit 1
fi
[ -s "$SUMS" ] || fail_empty SHA256SUMS
verify() { # verify <published name> <path under the temporary folder>
  local want got
  want="$(awk -v n="$1" '$2 == n || $2 == "*" n { print $1 }' "$SUMS" | head -n1)"
  got="$(sha256_of "$STAGE/$2")"
  if [ -z "$got" ]; then
    echo "error: neither sha256sum nor shasum is installed; the downloaded files cannot be checked. Nothing was installed." >&2; exit 1
  fi
  # Two different faults: a file the published list does not name is a release published without it (contact
  # Migratrix support, trying again will not help); a file that differs is a damaged or changed download.
  if [ -z "$want" ]; then
    echo "error: $1 has no line in the published checksum list ($BASE/SHA256SUMS): the release is incomplete, trying again will not help. Contact Migratrix support. Nothing was installed." >&2
    exit 1
  fi
  if [ "$want" != "$got" ]; then
    echo "error: $1 does not match its published checksum (download damaged or changed). Nothing was installed." >&2
    exit 1
  fi
}
verify docker-compose.yml   docker-compose.yml
verify .env.example         .env.example
verify migratrix-install.sh scripts/migratrix-install.sh
for f in $TIMER_FILES; do verify "upgrade-timer/$f" "upgrade-timer/$f"; done
echo "  checksums ok"

# --- checked: now, and only now, into the working directory -------------------
mkdir -p "$WORKDIR/scripts" "$WORKDIR/upgrade-timer"
# An upgrade keeps the compose file the containers run on until the new versions are healthy: the installer's
# rollback puts it back (PD-9b U-3). Kept once: an upgrade that was postponed keeps the one that still runs.
if [ "$UPGRADING" = "1" ] && [ -f "$WORKDIR/docker-compose.yml" ] && [ ! -f "$WORKDIR/docker-compose.previous.yml" ] \
   && ! cmp -s "$WORKDIR/docker-compose.yml" "$STAGE/docker-compose.yml"; then
  cp "$WORKDIR/docker-compose.yml" "$WORKDIR/docker-compose.previous.yml"
fi
for f in docker-compose.yml .env.example scripts/migratrix-install.sh; do
  mv -f "$STAGE/$f" "$WORKDIR/$f"
done
for f in $TIMER_FILES; do mv -f "$STAGE/upgrade-timer/$f" "$WORKDIR/upgrade-timer/$f"; done
chmod +x "$WORKDIR/scripts/migratrix-install.sh"
trap - EXIT
rm -rf "$STAGE"
cd "$WORKDIR"

echo "Running installer…"
# The files were just fetched and checked: the installer's --upgrade does not fetch them a second time.
MIGRATRIX_UPGRADE_REFRESHED=1 exec ./scripts/migratrix-install.sh ${ARGS[@]+"${ARGS[@]}"}
}

# Keep this the last line: see main() above.
main "$@"
