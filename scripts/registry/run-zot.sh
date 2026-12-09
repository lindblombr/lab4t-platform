#!/bin/bash
# run-zot.sh — lab4t registry container manager
#
# Runs on BIGMAC (the registry host). Clone or copy this repo there, then:
#   scripts/registry/run-zot.sh <command>
#
# Commands:
#   seed-secrets    interactively store the Google OAuth client id/secret in
#                   the login Keychain (prompts; values never hit argv/history)
#   render          render ~/zot/config/zot.json from Keychain (no container)
#   run             render config, pull image, (re)create + start the container,
#                   record the pinned digest, health-check. Pass
#                   --allow-anonymous to start WITHOUT credentials (loopback
#                   bootstrap only — see REG-8 warning below)
#   boot-start      LaunchAgent entry point: start the existing container
#                   (re-rendering config if the Keychain is available), or
#                   full run if none exists
#   stop            stop the container
#   status          container state, rendered-config mode, pinned digest, health
#   logs [N]        last N container log lines (default 50)
#
# Secrets design (SPEC decision 20): zot runs inside a Linux VM and cannot
# read the macOS Keychain, so credentials are stored there (store of record:
# account "zot-registry", services "lab4t-zot-google-client-id" /
# "lab4t-zot-google-client-secret") and RENDERED into ~/zot/config/zot.json
# (0600, outside any repo) at start. Never committed, never echoed (AUTH-6).
#
# Without credentials, `run` refuses unless --allow-anonymous: that renders a
# loopback-only bootstrap config (anonymous read of public repos + tmp/**
# playground). REG-8: an anonymous registry must NEVER be exposed through a
# Macaddy vhost — the auth chain goes live first.
#
# Env overrides: ZOT_HOME ZOT_IMAGE ZOT_NAME ZOT_PUBLISH ZOT_EXTERNAL_URL
#               ZOT_ADMIN_EMAIL ZOT_KC_ACCOUNT
#
# CLI facts verified against Bigmac `container --help` (apple/container
# 1.7.1, 2026-12-07): run --name/-d/--platform/-p [host-ip:]h:c/--mount
# type=bind,source=,target=; list --all --quiet; stop; delete --force;
# logs -n; image pull. bash 3.2 compatible (macOS).

set -euo pipefail

ZOT_HOME="${ZOT_HOME:-$HOME/zot}"
ZOT_IMAGE="${ZOT_IMAGE:-ghcr.io/project-zot/zot:v2.1.24}"
ZOT_NAME="${ZOT_NAME:-zot}"
ZOT_PUBLISH="${ZOT_PUBLISH:-127.0.0.1:8675:8675}"
ZOT_EXTERNAL_URL="${ZOT_EXTERNAL_URL:-https://registry.lab4t.xyz}"
ZOT_ADMIN_EMAIL="${ZOT_ADMIN_EMAIL:-lindblombr@gmail.com}"
ZOT_KC_ACCOUNT="${ZOT_KC_ACCOUNT:-zot-registry}"
KC_ID="lab4t-zot-google-client-id"
KC_SECRET="lab4t-zot-google-client-secret"

CONFIG_DIR="$ZOT_HOME/config"
CONFIG="$CONFIG_DIR/config.json"
SESSION_KEYS="$CONFIG_DIR/session-keys.json"
DIGEST_FILE="$CONFIG_DIR/pinned.digest"
RENDERED_MODE=""

log() { printf '[run-zot] %s\n' "$*"; }
die() { printf '[run-zot] ERROR: %s\n' "$*" >&2; exit 1; }

kc_get() { security find-generic-password -a "$ZOT_KC_ACCOUNT" -s "$1" -w 2>/dev/null || true; }

container_exists() { container list --all --quiet 2>/dev/null | grep -qx "$ZOT_NAME"; }

# Resolve the manifest digest of the pinned image via the ghcr API (anonymous
# pull token; public image). Best-effort: empty string on failure.
ghcr_digest() {
  local img="${ZOT_IMAGE%:*}" tag="${ZOT_IMAGE##*:}" token digest
  local registry="${img%%/*}" path="${img#*/}"
  [ "$registry" = "ghcr.io" ] || { echo ""; return 0; }
  token=$(curl -fsS "https://ghcr.io/token?scope=repository:${path}:pull&service=ghcr.io" 2>/dev/null \
          | sed -n 's/.*"token":"\([^"]*\)".*/\1/p') || true
  [ -n "$token" ] || { echo ""; return 0; }
  digest=$(curl -fsSI -H "Authorization: Bearer ${token}" \
            -H "Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json" \
            "https://ghcr.io/v2/${path}/manifests/${tag}" 2>/dev/null \
            | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p') || true
  echo "$digest"
}

# render_config <allow_anonymous:0|1> — writes $CONFIG (0600); sets RENDERED_MODE
render_config() {
  local allow="$1" id secret mode
  id="$(kc_get "$KC_ID")"
  secret="$(kc_get "$KC_SECRET")"
  mkdir -p "$CONFIG_DIR"
  if [ -n "$id" ] && [ -n "$secret" ]; then
    mode="auth"
  elif [ "$allow" = "1" ]; then
    mode="anonymous"
    log "WARNING: no Google credentials in Keychain — rendering ANONYMOUS bootstrap config."
    log "WARNING: loopback only. Do NOT create the Macaddy vhost or expose this"
    log "WARNING: registry until the auth chain is live (SPEC REG-8 / decision 20)."
  else
    mode=""
  fi
  if [ -z "$mode" ]; then
    die "no Google OAuth credentials in Keychain (account '$ZOT_KC_ACCOUNT', services '$KC_ID'/'$KC_SECRET').
       Run '$0 seed-secrets' first (interactive), or pass --allow-anonymous for a
       loopback-only bootstrap config. REG-8: never expose an anonymous registry."
  fi
  (umask 077
   if [ "$mode" = "auth" ]; then
     HASH_KEY="$(openssl rand -hex 32)"
     ENCRYPT_KEY="$(openssl rand -hex 16)"

     cat > "$SESSION_KEYS" <<EOF
{
  "hashKey": "$HASH_KEY",
  "encryptKey": "$ENCRYPT_KEY"
}
EOF

     cat > "$CONFIG" <<EOF
{
  "distSpecVersion": "1.1.1",
  "storage": { "rootDirectory": "/var/lib/registry" },
  "extensions": {
    "search": {
      "enable": true
    },
    "ui": {
      "enable": true
    }
  },
  "http": {
    "address": "0.0.0.0",
    "port": "8675",
    "externalURL": "${ZOT_EXTERNAL_URL}",
    "realm": "${ZOT_EXTERNAL_URL}",
    "auth": {
      "openid": {
        "providers": {
          "google": {
            "issuer": "https://accounts.google.com",
            "clientid": "${id}",
            "clientsecret": "${secret}",
            "claimMapping": { "username": "email" },
            "scopes": ["openid", "email"]
          }
        }
      },
      "apikey": true,
      "sessionKeysFile": "/etc/zot/session-keys.json"
    },
    "accessControl": {
      "repositories": {
        "**": {
          "policies": [
            { "users": ["${ZOT_ADMIN_EMAIL}"], "actions": ["read", "create", "update", "delete"] }
          ]
        }
      },
      "adminPolicy": {
        "users": ["${ZOT_ADMIN_EMAIL}"],
        "actions": ["read", "create", "update", "delete"]
      }
    }
  }
}
EOF
   elif [ "$mode" = "anonymous" ]; then
     cat > "$CONFIG" <<EOF
{
  "distSpecVersion": "1.1.1",
  "storage": { "rootDirectory": "/var/lib/registry" },
  "http": {
    "address": "0.0.0.0",
    "port": "8675",
    "realm": "lab4t-registry",
    "accessControl": {
      "repositories": {
        "tmp/**": { "anonymousPolicy": ["read", "create", "update"] },
        "**": {}
      }
    }
  }
}
EOF
   fi
   chmod 600 "$CONFIG")
  RENDERED_MODE="$mode"
}

cmd_seed_secrets() {
  [ -t 0 ] || die "seed-secrets needs an interactive terminal (run it in Terminal on Bigmac)"
  log "Storing Google OAuth client credentials in the login Keychain (account: $ZOT_KC_ACCOUNT)."
  log "You will be prompted for each value; input is hidden and never passed via argv."
  local svc
  for svc in "$KC_ID" "$KC_SECRET"; do
    printf 'Enter the value for %s: ' "$svc"
    security add-generic-password -U -a "$ZOT_KC_ACCOUNT" -s "$svc" -w >/dev/null \
      || die "keychain write failed for $svc — add it manually:
       security add-generic-password -U -a $ZOT_KC_ACCOUNT -s $svc -w"
  done
  log "Seeded. Test with: $0 render   (then: $0 run)"
}

cmd_render() {
  render_config "${ALLOW_ANON:-0}"
  log "rendered $CONFIG (mode: $RENDERED_MODE, perms: $(ls -l "$CONFIG" | awk '{print $1}'))"
  log "NOTE: this file contains the OAuth client secret — it lives outside any repo, 0600."
}

cmd_run() {
  mkdir -p "$ZOT_HOME/bin" "$CONFIG_DIR" "$ZOT_HOME/data" "$ZOT_HOME/logs"
  render_config "${ALLOW_ANON:-0}"
  log "image:   $ZOT_IMAGE"
  log "publish: $ZOT_PUBLISH (loopback-only per REG-8)"
  container image pull "$ZOT_IMAGE" || die "image pull failed"
  local digest host_port code
  digest="$(ghcr_digest || true)"
  if [ -n "$digest" ]; then
    echo "$digest" > "$DIGEST_FILE"
    log "digest pinned: $digest"
  else
    log "WARN: digest resolution failed (offline?) — REG-1 requires the digest recorded at acceptance time."
  fi
  if container_exists; then
    log "recreating existing container '$ZOT_NAME' (bind-mounted data survives)"
    container stop "$ZOT_NAME" 2>/dev/null || true
    container delete --force "$ZOT_NAME" 2>/dev/null || true
  fi
  host_port=$(printf '%s' "$ZOT_PUBLISH" | cut -d: -f2)
  container run -d --name "$ZOT_NAME" --platform linux/arm64 \
    -p "$ZOT_PUBLISH" \
    --mount "type=bind,source=$CONFIG_DIR,target=/etc/zot" \
    --mount "type=bind,source=$ZOT_HOME/data,target=/var/lib/registry" \
    "$ZOT_IMAGE"
  sleep 3
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${host_port}/v2/" || echo 000)
  local expect=200
  [ "$RENDERED_MODE" = "auth" ] && expect=401
  if [ "$code" = "$expect" ]; then
    log "registry up: mode=$RENDERED_MODE  GET /v2/ -> $code (expected $expect)"
    log "health: curl -sI http://127.0.0.1:${host_port}/v2/    logs: $0 logs"
  else
    log "UNEXPECTED health code $code (expected $expect) — last log lines:"
    container logs -n 20 "$ZOT_NAME" 2>&1 | tail -20 || true
    die "container started but registry did not answer as expected — check config/log output above"
  fi
}

cmd_boot_start() {
  if container_exists; then
    if render_config 0 2>/dev/null; then
      log "config re-rendered from Keychain"
    else
      log "WARN: Keychain render unavailable at boot — starting with existing config"
    fi
    container start "$ZOT_NAME"
    log "started existing container '$ZOT_NAME'"
  else
    log "no container found — full run"
    cmd_run
  fi
}

cmd_stop() {
  container stop "$ZOT_NAME" 2>/dev/null && log "stopped '$ZOT_NAME'" || log "container not running"
}

cmd_status() {
  if container_exists; then
    log "container: $(container list --all 2>/dev/null | grep "$ZOT_NAME" || true)"
  else
    log "container '$ZOT_NAME': NOT FOUND"
  fi
  [ -f "$DIGEST_FILE" ] && log "pinned digest: $(cat "$DIGEST_FILE")" || log "pinned digest: (none recorded)"
  if [ -f "$CONFIG" ]; then
    if grep -q '"openid"' "$CONFIG" 2>/dev/null; then
      log "config: $CONFIG (mode: auth)"
    else
      log "config: $CONFIG (mode: ANONYMOUS — REG-8: do not expose via vhost)"
    fi
  else
    log "config: not rendered yet"
  fi
  local host_port code
  host_port=$(printf '%s' "$ZOT_PUBLISH" | cut -d: -f2)
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${host_port}/v2/" 2>/dev/null || echo 000)
  log "health: GET http://127.0.0.1:${host_port}/v2/ -> $code"
}

cmd_logs() {
  container logs -n "${1:-50}" "$ZOT_NAME"
}

cmd_help() {
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
}

# ---- arg parsing (bash 3.2 safe) ----
CMD="${1:-help}"
[ $# -gt 0 ] && shift
ALLOW_ANON=0
for a in "$@"; do
  case "$a" in
    --allow-anonymous) ALLOW_ANON=1 ;;
  esac
done

case "$CMD" in
  seed-secrets) cmd_seed_secrets ;;
  render)       cmd_render ;;
  run)          cmd_run ;;
  boot-start)   cmd_boot_start ;;
  stop)         cmd_stop ;;
  status)       cmd_status ;;
  logs)         cmd_logs "${1:-50}" ;;
  help|--help|-h) cmd_help ;;
  *)            die "unknown command '$CMD' — try '$0 help'" ;;
esac
