#!/bin/bash
# source කරන්න එපා (exit එකකදී SSH window එකම වැහෙනවා):  sudo bash install.sh
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    echo "❌ Run as:  sudo bash install.sh   ('source' කරන්න එපා)" >&2
    return 1 2>/dev/null || exit 1
fi
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1   # apt needrestart dialog එක නවත්තනවා

# =====================================================================
# 🎬 VNET MOVIES - DEPLOYMENT TOOL  (GitHub Release -> VPS)
#   App  : stream_bot.py  (FastAPI + Pyrogram + TeleBot)
#   View : templates/player.html
#   Web  : Nginx (HTTPS :443, port නැති clean URL) -> 127.0.0.1:8080
#   CDN  : Backblaze B2 (private) + Cloudflare Worker (cdn_worker.js)
#   Embed: optional online embed relay sidecar (Node + headless Chrome, loopback only)
#          /opt/vnet-online-embed -> systemd vnet-online-embed (EMBED_SIDECAR_URL)
#
#   Flows:
#     1. Full Install   - fresh server: .env prompts, systemd, Nginx/SSL, Worker (+ online embed sidecar)
#     2. Safe Update    - keep .env / DB / subs / sessions / venv, sync files, restart (+ sidecar sync)
#     3. Full Reinstall - back up state, rebuild venv, resync, re-apply the whole stack (+ sidecar)
#     4. Config only    - edit .env + restart (+ online embed sidecar sync/restart)
#     5. Worker only    - deploy/fix the Cloudflare Worker + verify
#
#   tiered_storage.py / worker_media.py / controls.py are imported natively by
#   stream_bot.py now, so there is NO apply_patches.py step anymore.
#
#   CDN traffic needs (this script does all of it):
#     1. boto3 installed (requirements.txt or the fallback package list)
#     2. CDN_BASE_URL = a hostname covered by Cloudflare Universal SSL (cdn.vnet.store)
#     3. Cloudflare API: origin IP prompt, proxied A records, SSL/HTTPS/TLS settings,
#        cache purge (all optional - missing token permissions degrade to guidance)
#     4. Worker deploy (custom domain + STREAM_SECRET/B2/Turnstile secrets + KV)
#     5. End-to-end test: /v meta + masked part + bad token (and a /d bad-seal probe)
# =====================================================================
SERVICE_NAME="vnet-bot"
FWD_SERVICE_NAME="vnet-forward"   # optional separate Telegram file-forwarder bot
EMBED_SERVICE_NAME="vnet-online-embed"   # optional online embed relay sidecar (Node + headless Chrome)
EMBED_DIR="/opt/vnet-online-embed"       # outside $WORK_DIR so rsync --delete never wipes node_modules
EMBED_ENV_FILE="$EMBED_DIR/.env"
EMBED_DEFAULT_PORT="18765"
APP_PORT="8080"                    # uvicorn (ඇතුළත විතරයි - nginx හරහා යන්නේ)
DEFAULT_DOMAIN="mov.vnet.store"
GITHUB_REPO="${GITHUB_REPO:-VihanNethmira/vnetmovies}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"   # private repo නම් විතරයි
ASSET_NAME="VNET_Movies.zip"       # release asset එක; නැත්නම් source zipball එක පාවිච්චි කරනවා
WRANGLER_VERSION="${WRANGLER_VERSION:-4}"

WORK_DIR="/var/www/vnet-movie-site"
ENV_FILE="$WORK_DIR/.env"
BACKUP_DIR="$WORK_DIR/backups"
PREV_DIR="$BACKUP_DIR/previous-release"
BK_LOCAL_DIR="$BACKUP_DIR/hourly"          # hourly DB/subs staging (BACKUP_LOCAL_DIR)
BK_LOG_FILE="$BACKUP_DIR/backup.log"       # hourly backup log (BACKUP_LOG)
BK_ENV_FILE="/etc/default/vnet-backup"     # values shared by cron script + bot
BK_CRON_FILE="/etc/cron.d/vnet-backup"     # hourly schedule
RCLONE_CONFIG="/root/.config/rclone/rclone.conf"   # root's rclone remote (cron runs as root)
RUN_USER="vnet"
SITE_FILE="/etc/nginx/sites-available/${SERVICE_NAME}"
SNIPPET="/etc/nginx/snippets/vnet-proxy.conf"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # release එකේ නැති files සඳහා fallback
CDN_DIR="/opt/vnet-cdn-worker"     # wrangler project (WORK_DIR එකෙන් පිටත, rsync --delete එකෙන් බේරෙන්න)
WORKER_NAME_OVERRIDE="${WORKER_NAME:-}"        # explicit process-env override (tests/CI)
WORKER_NAME="${WORKER_NAME_OVERRIDE:-vnet-cdn}" # .env එකෙන් ආයෙ කියවනවා (load_runtime_vars)
TS="$(date +%Y%m%d-%H%M%S)"
SWAPPED=0
TURNSTILE_CHANGED=0
WORKER_NAME_CHANGED=0
WORKER_DEPLOYED=0          # wrangler deploy + secrets upload both succeeded
WORKER_LIVE=0              # verify_cdn() confirmed the deployed script answers
WORKER_STATE_FILE="$CDN_DIR/.worker-state"
STAGE=""
SRC=""
REL_TAG=""
DB_SNAPSHOT=""
APP_IMPORTS_OK=0
CDN_ENV_CHANGED=0
CF_TOKEN=""
CF_ACCOUNT=""
CF_ZONE_ID=""
CF_CDN_ZONE_ID=""
CF_INIT_DONE=0
CF_HTTP=0
CF_BODY=""
CF_ERR_HTTP="/tmp/vnet-cf-http.$$"
CF_ERR_BODY="/tmp/vnet-cf-body.$$"
ORIGIN_IP=""
MEDIA_ROUTES_OK=0
VENV_NEW=""
VENV_OLD=""
VENV_SWAPPED=0
KV_ID=""
WORKER_MEDIA_CHANGED=0

# release එකෙන් නැවත ලියවෙන්න බැරි server files
RSYNC_EXCL=(
    --exclude=/.env --exclude=/links.db --exclude=/links.db-wal --exclude=/links.db-shm
    --exclude=/links.db-journal --exclude='/*.session' --exclude='/*.session-journal'
    --exclude=/venv/ --exclude=/venv.new*/ --exclude=/venv.old*/ --exclude=/venv.bad*/
    --exclude=/subs/ --exclude=/backups/ --exclude=/.release_tag
    --exclude=/.config/ --exclude=__pycache__/
)

# ─────────────────────────────────────────────
# HELPER FUNCTIONS
# ─────────────────────────────────────────────
check_root() {
    if [ "$EUID" -ne 0 ]; then
        echo "❌ Please run as root (sudo bash install.sh)"
        exit 1
    fi
}

cleanup() {
    if [ -n "$STAGE" ]; then rm -rf "$STAGE"; fi
    rm -f "$CF_ERR_HTTP" "$CF_ERR_BODY" 2>/dev/null || true
    return 0
}
trap cleanup EXIT

get_env() {  # get_env KEY -> current value. Strip ONLY a trailing CR and matching outer quotes
    # (never delete quotes inside a value: keys/tokens must survive a config round-trip verbatim).
    local v
    [ -f "$ENV_FILE" ] || return 0
    v="$(grep -E "^$1=" "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
    v="${v%$'\r'}"
    if [ "${#v}" -ge 2 ]; then
        case "$v" in
            \"*\") v="${v#\"}"; v="${v%\"}" ;;
            \'*\') v="${v#\'}"; v="${v%\'}" ;;
        esac
    fi
    printf '%s' "$v"
}

# .env එකට atomic write (mode 600, owner vnet). කිසිම වෙලාවක world-readable වෙන්නේ නෑ.
set_env() {  # set_env KEY VALUE
    local tmp; tmp="$(mktemp "${ENV_FILE}.XXXXXX")" || return 1
    chmod 600 "$tmp"
    if [ -f "$ENV_FILE" ]; then grep -v "^$1=" "$ENV_FILE" > "$tmp" || true; fi
    printf '%s=%s\n' "$1" "$2" >> "$tmp"
    if id "$RUN_USER" >/dev/null 2>&1; then chown "$RUN_USER:$RUN_USER" "$tmp" 2>/dev/null || true; fi
    mv -f "$tmp" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
}

# CRLF -> LF විතරයි. sed -i වගේ inode/mode/owner නැති කරන්නේ නෑ.
normalize_env() {
    [ -f "$ENV_FILE" ] || return 0
    local tmp; tmp="$(mktemp "${ENV_FILE}.XXXXXX")" || return 1
    chmod 600 "$tmp"
    tr -d '\r' < "$ENV_FILE" > "$tmp"
    if id "$RUN_USER" >/dev/null 2>&1; then chown "$RUN_USER:$RUN_USER" "$tmp" 2>/dev/null || true; fi
    mv -f "$tmp" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
}

# Azure Translator v3's real host is api.cognitive.microsofttranslator.com. The
# global.api.* alias (and <region>.api.* hosts) are NXDOMAIN, so old portal snippets
# or hand-edited .env values make every translation fail. A Global-location Translator
# resource must omit Ocp-Apim-Subscription-Region ("global" is not a region token).
# Repair these during Safe Update / Full Reinstall / Config only.
repair_azure_translator_endpoint() {
    [ -f "$ENV_FILE" ] || return 0
    local ep host count fixed="" reg reg_norm reg_count
    count="$(grep -cE '^AZURE_TRANSLATOR_ENDPOINT=' "$ENV_FILE" 2>/dev/null || true)"
    ep="$(get_env AZURE_TRANSLATOR_ENDPOINT)"
    ep="${ep#"${ep%%[![:space:]]*}"}"
    ep="${ep%"${ep##*[![:space:]]}"}"
    if [ -n "$ep" ]; then
        host="${ep#*://}"
        host="${host%%[/?#]*}"
        host="${host%.}"
        host="${host%%:*}"
        case "${host,,}" in
            api.cognitive.microsofttranslator.com) ;;
            global.api.cognitive.microsofttranslator.com|*.api.cognitive.microsofttranslator.com)
                fixed="https://api.cognitive.microsofttranslator.com/translate"
                ;;
        esac
    fi
    if [ -n "$fixed" ]; then
        set_env AZURE_TRANSLATOR_ENDPOINT "$fixed"
        echo "  🔧 AZURE_TRANSLATOR_ENDPOINT repaired -> $fixed"
    elif [ "${count:-0}" -gt 1 ]; then
        set_env AZURE_TRANSLATOR_ENDPOINT "$ep"
        echo "  🔧 Collapsed duplicate AZURE_TRANSLATOR_ENDPOINT lines (kept: ${ep:-<blank>})"
    fi
    reg_count="$(grep -cE '^AZURE_TRANSLATOR_REGION=' "$ENV_FILE" 2>/dev/null || true)"
    reg="$(get_env AZURE_TRANSLATOR_REGION)"
    reg="${reg#"${reg%%[![:space:]]*}"}"
    reg="${reg%"${reg##*[![:space:]]}"}"
    reg_norm="$(printf '%s' "$reg" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')"
    if [ "$reg_norm" = "global" ]; then
        set_env AZURE_TRANSLATOR_REGION ""
        echo "  🔧 AZURE_TRANSLATOR_REGION=global -> blank (Global Translator resources omit the region header)"
    elif [ "${reg_count:-0}" -gt 1 ]; then
        set_env AZURE_TRANSLATOR_REGION "$reg"
        echo "  🔧 Collapsed duplicate AZURE_TRANSLATOR_REGION lines (kept: ${reg:-<blank>})"
    fi
    return 0
}

set_default() {  # set_default KEY VALUE  -> key එක නැත්නම් හෝ හිස් නම් විතරයි ලියන්නේ
    if [ -z "$(get_env "$1")" ]; then set_env "$1" "$2"; fi
}

set_default_if_missing() {  # KEY line එකම නැත්නම් විතරයි -> explicit blank value එකක් තියාගන්නවා
    if ! grep -qE "^$1=" "$ENV_FILE" 2>/dev/null; then set_env "$1" "$2"; fi
}

ask() {      # ask "Prompt" KEY [optional] -> REPLY_VAL (Enter = current value තියාගන්නවා)
    local cur; cur="$(get_env "$2")"
    if [ -n "$cur" ]; then
        read -r -p "  $1 [$cur]: " REPLY_VAL || REPLY_VAL=""
        REPLY_VAL="${REPLY_VAL:-$cur}"
    elif [ "${3:-}" == "optional" ]; then
        read -r -p "  $1 (Enter = skip): " REPLY_VAL || REPLY_VAL=""
    else
        read -r -p "  $1: " REPLY_VAL || REPLY_VAL=""
    fi
}

ask_secret() {  # ask_secret "Prompt" KEY [optional] -> REPLY_VAL (input echo වෙන්නේ නෑ)
    local cur; cur="$(get_env "$2")"
    if [ -n "$cur" ]; then
        read -r -s -p "  $1 [Enter = keep current]: " REPLY_VAL || REPLY_VAL=""
    elif [ "${3:-}" == "optional" ]; then
        read -r -s -p "  $1 (Enter = skip): " REPLY_VAL || REPLY_VAL=""
    else
        read -r -s -p "  $1: " REPLY_VAL || REPLY_VAL=""
    fi
    printf '\n'
    if [ -z "$REPLY_VAL" ]; then REPLY_VAL="$cur"; fi
}

ask_set() {  # ask_set KEY "Prompt" [optional]
    ask "$2" "$1" "${3:-}"
    if [ -z "$REPLY_VAL" ]; then
        if [ "${3:-}" == "optional" ]; then return 0; fi
        echo "  ❌ $1 හිස් වෙන්න බෑ."; exit 1
    fi
    set_env "$1" "$REPLY_VAL"
}

ask_secret_set() {  # ask_secret_set KEY "Prompt" [optional]
    ask_secret "$2" "$1" "${3:-}"
    if [ -z "$REPLY_VAL" ]; then
        if [ "${3:-}" == "optional" ]; then return 0; fi
        echo "  ❌ $1 හිස් වෙන්න බෑ."; exit 1
    fi
    set_env "$1" "$REPLY_VAL"
}

ask_valid() {  # ask_valid KEY "Prompt" REGEX "Error" [optional]
    local key="$1" prompt="$2" rx="$3" err="$4" opt="${5:-}" tries=0
    while :; do
        ask "$prompt" "$key" "$opt"
        if [ -z "$REPLY_VAL" ]; then
            if [ "$opt" == "optional" ]; then return 0; fi
            echo "  ❌ $key හිස් වෙන්න බෑ."; exit 1
        fi
        if [[ "$REPLY_VAL" =~ $rx ]]; then set_env "$key" "$REPLY_VAL"; return 0; fi
        echo "  ❌ $err"
        tries=$((tries + 1))
        if [ "$tries" -ge 3 ]; then exit 1; fi
    done
}

ask_flag() {  # ask_flag KEY "Prompt" DEFAULT(0/1)
    local key="$1" prompt="$2" def="$3" cur
    cur="$(get_env "$key")"; cur="${cur:-$def}"
    read -r -p "  $prompt [$cur]: " REPLY_VAL || REPLY_VAL=""
    REPLY_VAL="${REPLY_VAL:-$cur}"
    case "$REPLY_VAL" in
        1|true|yes|on) REPLY_VAL=1 ;;
        0|false|no|off) REPLY_VAL=0 ;;
        *) echo "  ❌ 0 හෝ 1 දෙන්න."; exit 1 ;;
    esac
    set_env "$key" "$REPLY_VAL"
}

ask_default() {  # ask_default KEY "Prompt" DEFAULT -> Enter keeps current/default
    ask "$2" "$1"
    set_env "$1" "${REPLY_VAL:-$3}"
}

# Online embed sidecar URL must stay loopback-only (the sidecar binds 127.0.0.1).
# Empty input means disabled; returns 0 with empty output for disabled, 1 for invalid.
normalize_embed_url() {   # $1 = URL -> http://127.0.0.1:<port>
    local raw port def="${EMBED_DEFAULT_PORT:-18765}"
    raw="$(printf '%s' "${1:-}" | tr -d '[:space:]')"
    while [[ "$raw" == */ ]]; do raw="${raw%/}"; done
    [ -n "$raw" ] || return 0
    [[ "$raw" =~ ^http://(127\.0\.0\.1|localhost)(:([0-9]{2,5}))?$ ]] || return 1
    port="${BASH_REMATCH[3]:-$def}"
    port=$((10#$port)) 2>/dev/null || return 1
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then return 1; fi
    printf 'http://127.0.0.1:%s' "$port"
}

# ── Turnstile keys: prompt once, persist verbatim, remember if they changed ──
# Both the bot (/download/{slug}) and the Worker (/dl/) read these at render time.
turnstile_key_ok() {   # advisory only - never reject a key Cloudflare may issue in a new format
    [[ "${1:-}" =~ ^0x4[A-Za-z0-9_-]+$ ]]
}

ask_turnstile_keys() {   # Enter = keep current; sets TURNSTILE_CHANGED=1 only on a real change
    local old_site old_secret site secret
    old_site="$(get_env TURNSTILE_SITEKEY)"
    old_secret="$(get_env TURNSTILE_SECRET)"

    ask "TURNSTILE_SITEKEY (Cloudflare dashboard -> Turnstile widget)" TURNSTILE_SITEKEY optional
    site="$REPLY_VAL"
    ask_secret "TURNSTILE_SECRET (hidden)" TURNSTILE_SECRET optional
    secret="$REPLY_VAL"

    # Always write both keys so a removed/empty value cannot be silently inherited from an older .env.
    set_env TURNSTILE_SITEKEY "$site"
    set_env TURNSTILE_SECRET "$secret"
    if [ "$site" != "$old_site" ] || [ "$secret" != "$old_secret" ]; then
        TURNSTILE_CHANGED=1
    fi
    if [ -n "$site" ] && ! turnstile_key_ok "$site"; then
        echo "  ⚠ TURNSTILE_SITEKEY එක සාමාන්‍ය 0x4... format එකේ නෑ - dashboard එකෙන් ආයෙ පරීක්ෂා කරන්න."
    fi
    if [ -n "$secret" ] && ! turnstile_key_ok "$secret"; then
        echo "  ⚠ TURNSTILE_SECRET එක සාමාන්‍ය 0x4... format එකේ නෑ - dashboard එකෙන් ආයෙ පරීක්ෂා කරන්න."
    fi
    if [ -z "$site" ] || [ -z "$secret" ]; then
        echo "  ⚠ Turnstile widget API එකක් නෑ - dashboard එකේම හදන්න:"
        echo "    dash.cloudflare.com -> Turnstile -> Add widget ($(get_env DOMAIN) / CDN host)"
        echo "    Sitekey/Secret ලැබුණාම Menu 4 එකෙන් .env එකට දාන්න."
    else
        echo "  ✅ Turnstile keys saved (sitekey: ${site:0:10}…)."
    fi
}

ask_worker_name() {   # Cloudflare Worker script name (wrangler name + workers.dev URL + KV title)
    local old cur
    old="$(get_env WORKER_NAME)"; old="${old:-vnet-cdn}"
    set_default WORKER_NAME "$old"
    ask_valid WORKER_NAME "WORKER_NAME (Cloudflare Worker script name)" \
        '^[A-Za-z0-9_-]+$' "Worker name එකේ අකුරු/අංක/-/_ විතරයි."
    cur="$(get_env WORKER_NAME)"
    if [ "$cur" != "$old" ]; then
        WORKER_NAME_CHANGED=1
        echo "  ✅ Worker name: $cur"
    fi
}

turnstile_fingerprint() {   # hash of both keys -> marker for detecting manual .env edits
    local s sec
    s="$(get_env TURNSTILE_SITEKEY)"; sec="$(get_env TURNSTILE_SECRET)"
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s\034%s' "$s" "$sec" | sha256sum | cut -d' ' -f1
    else
        printf '%s\034%s' "$s" "$sec" | openssl dgst -sha256 | awk '{print $NF}'
    fi
}

turnstile_needs_deploy() {   # 0 = Worker still has stale/empty keys -> redeploy needed
    [ "$TURNSTILE_CHANGED" -eq 1 ] && return 0
    [ -f "$CDN_DIR/wrangler.toml" ] || return 0
    local fp deployed
    fp="$(cat "$CDN_DIR/.turnstile-fingerprint" 2>/dev/null || true)"
    [ "$fp" == "$(turnstile_fingerprint)" ] || return 0
    deployed="$(sed -nE 's/^[[:space:]]*TURNSTILE_SITEKEY[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' \
                "$CDN_DIR/wrangler.toml" 2>/dev/null | head -n1)"
    [ "$deployed" == "$(get_env TURNSTILE_SITEKEY)" ] || return 0
    return 1
}

# .env.example එකේ තියෙන හැම key එකක්ම .env එකේ තියෙනවද (value එක හිස් වුණත් ok)
ensure_env_keys() {
    local example="" k
    for example in "$WORK_DIR/.env.example" "$SCRIPT_DIR/.env.example"; do
        [ -f "$example" ] && break
        example=""
    done
    [ -n "$example" ] || return 0
    while IFS='=' read -r k _; do
        case "$k" in ''|\#*) continue ;; esac
        if ! grep -qE "^${k}=" "$ENV_FILE"; then
            echo "  ⚠ .env හි $k නෑ (empty value එකක් හරි දාන්න)"
        fi
    done < "$example"
}

ensure_swap() {   # RAM අඩු VPS එකක pip compile වෙද්දී OOM වෙලා SSH කඩන එක නවත්තනවා
    local mem swap
    mem=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
    swap=$(awk '/SwapTotal/ {print int($2/1024)}' /proc/meminfo)
    if [ "$mem" -lt 900 ] && [ "$swap" -lt 512 ] && [ ! -f /swapfile-vnet ]; then
        echo "  ⚠ RAM ${mem}MB විතරයි. OOM එකෙන් බේරෙන්න 1GB swap හදනවා..."
        fallocate -l 1G /swapfile-vnet 2>/dev/null || dd if=/dev/zero of=/swapfile-vnet bs=1M count=1024 status=none
        chmod 600 /swapfile-vnet; mkswap /swapfile-vnet >/dev/null; swapon /swapfile-vnet
        grep -q '/swapfile-vnet' /etc/fstab || echo '/swapfile-vnet none swap sw 0 0' >> /etc/fstab
    fi
    return 0
}

# CDN hostname එක site domain එකේ ඇතුළේ නම් (cdn.mov.vnet.store) Cloudflare Free Universal SSL (*.vnet.store)
# cover කරන්නේ නෑ -> TLS fail වෙලා player එක Telegram එකට fallback වෙනවා. cdn.vnet.store වගේ එකක් යෝජනා කරනවා.
check_cdn_host() {
    local base host dom parent ans
    base="$(get_env CDN_BASE_URL)"
    [ -n "$base" ] || return 0
    host="${base#*://}"; host="${host%%/*}"
    dom="$(get_env DOMAIN)"
    if [ -n "$dom" ] && [[ "$dom" == *.*.* ]] && [[ "$host" == *".$dom" ]]; then
        parent="${dom#*.}"
        echo "  ⚠ $host කියන්නේ level දෙකක් ගැඹුරු hostname එකක්. Cloudflare Free SSL එක (*.$parent) ඒක cover කරන්නේ නෑ."
        read -r -p "  → https://cdn.$parent පාවිච්චි කරන්නද? (Y/n): " ans || ans="y"
        if [[ ! "$ans" =~ ^[Nn] ]]; then
            set_env CDN_BASE_URL "https://cdn.$parent"
            CDN_ENV_CHANGED=1
            echo "  ✅ CDN_BASE_URL = https://cdn.$parent"
        fi
    fi
    return 0
}

configure_env() {
    echo ""
    echo "── Telegram Bot & API ────────────────────────────"
    mkdir -p "$WORK_DIR"
    [ -f "$ENV_FILE" ] || : > "$ENV_FILE"
    normalize_env
    chmod 600 "$ENV_FILE"
    echo "  ℹ️ Enter = දැනට තියෙන value එක තියාගන්නවා. Secrets type කරද්දී screen එකේ පේන්නේ නෑ."

    ask_valid API_ID "API_ID (my.telegram.org)" '^[0-9]+$' "API_ID අංකයක් වෙන්න ඕනේ."
    ask_secret_set API_HASH "API_HASH"
    ask_secret_set BOT_TOKEN "BOT_TOKEN"
    echo "  ℹ️ TG source downloads need a SEPARATE bot. Create one with @BotFather, then paste:"
    echo "     token + username (without @). The bot must be a member of your DB channel(s)."
    ask_secret_set FWD_BOT_TOKEN "FWD_BOT_TOKEN (separate forwarder bot, Enter = skip)" optional
    ask_set FWD_BOT_USERNAME "FWD_BOT_USERNAME (without @, Enter = skip)" optional
    ask_valid FWD_TOKEN_TTL "FWD_TOKEN_TTL seconds (default 900)" '^[0-9]+$' "FWD_TOKEN_TTL අංකයක් වෙන්න ඕනේ." optional
    ask_valid ADMIN_ID "ADMIN_ID (Your Telegram User ID)" '^[0-9]+$' "ADMIN_ID අංකයක් වෙන්න ඕනේ."
    echo "  ℹ️ Extra admins (optional): තව admins ටික දෙන්න, comma එකෙන් වෙන් කරලා (උදා: 111111111,222222222)."
    ask_valid ADMIN_IDS "ADMIN_IDS extra admins (Enter = skip)" '^[0-9]+(,[0-9]+)*$' "ADMIN_IDS comma-separated Telegram user IDs වෙන්න ඕනේ (උදා: 111111111,222222222)." optional
    ask_valid DB_CHANNEL_ID_1 "DB_CHANNEL_ID_1 (-100...)" '^-100[0-9]+$' "DB_CHANNEL_ID_1 '-100' එකෙන් පටන් ගන්න ඕනේ."
    echo "  ℹ️ Backup channel (optional): ප්‍රධාන channel එක fail වුණොත් movie files එතනටත් save වෙනවා."
    ask_valid DB_CHANNEL_ID_2 "DB_CHANNEL_ID_2 backup (-100..., Enter = skip)" '^-100[0-9]+$' "DB_CHANNEL_ID_2 '-100' එකෙන් පටන් ගන්න ඕනේ." optional
    ask_valid TMDB_API_KEY "TMDB_API_KEY" '^[A-Za-z0-9]+$' "TMDB key එකේ අකුරු/අංක විතරයි."

    local cur_dom V_DOMAIN
    cur_dom="$(get_env DOMAIN)"
    read -r -p "  Domain [${cur_dom:-$DEFAULT_DOMAIN}]: " V_DOMAIN || V_DOMAIN=""
    V_DOMAIN="${V_DOMAIN:-${cur_dom:-$DEFAULT_DOMAIN}}"
    if ! [[ "$V_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then echo "  ❌ Domain එක වැරදියි."; exit 1; fi
    set_env DOMAIN "$V_DOMAIN"

    ask_valid PORT "PORT (internal uvicorn, default $APP_PORT)" '^[0-9]{2,5}$' "PORT අංකයක් වෙන්න ඕනේ."
    local cur_pub; cur_pub="$(get_env PUBLIC_BASE_URL)"
    read -r -p "  PUBLIC_BASE_URL [${cur_pub:-https://$V_DOMAIN}]: " REPLY_VAL || REPLY_VAL=""
    REPLY_VAL="${REPLY_VAL:-${cur_pub:-https://$V_DOMAIN}}"
    set_env PUBLIC_BASE_URL "${REPLY_VAL%/}"

    echo ""
    echo "── Cloudflare automation (optional) ──────────────"
    ask_secret_set CLOUDFLARE_API_TOKEN "CLOUDFLARE_API_TOKEN (Enter = skip API setup)" optional
    echo "  ℹ️ Account ID / Zone ID / origin IP auto-detect හරි prompt හරි කරගන්නවා."
    echo "     Token: dash.cloudflare.com/profile/api-tokens"
    echo "     Permissions: Zone:Read, Zone:DNS:Edit, Zone:Settings:Edit, Cache Purge:Purge,"
    echo "                  Account:Workers Scripts:Edit, Account:Workers KV Storage:Edit"

    echo ""
    echo "── Backblaze B2 + Cloudflare CDN (optional) ──────"
    ask_set B2_ENDPOINT "B2_ENDPOINT (https://s3.us-east-005.backblazeb2.com)" optional
    ask_set B2_KEY_ID "B2_KEY_ID" optional
    ask_secret_set B2_APP_KEY "B2_APP_KEY" optional
    ask_set B2_BUCKET "B2_BUCKET" optional
    ask_set CDN_BASE_URL "CDN_BASE_URL (https://cdn.vnet.store)" optional
    ask_valid B2_LIMIT_GB "B2_LIMIT_GB (hot-tier cap in GB)" '^[0-9]+([.][0-9]+)?$' "B2_LIMIT_GB අංකයක් වෙන්න ඕනේ." optional
    check_cdn_host

    # endpoint URLs normalize: https:// + trailing slash නැතුව
    local v
    v="$(get_env B2_ENDPOINT)"
    if [ -n "$v" ]; then v="${v#http://}"; v="${v#https://}"; set_env B2_ENDPOINT "https://${v%%/}"; fi
    v="$(get_env CDN_BASE_URL)"
    if [ -n "$v" ]; then v="${v#http://}"; v="${v#https://}"; set_env CDN_BASE_URL "https://${v%%/}"; fi

    echo ""
    echo "── Turnstile + Telegram downloads ────────────────"
    ask_turnstile_keys
    ask_valid TG_DL_PER_HOUR "TG_DL_PER_HOUR" '^[0-9]+$' "අංකයක් දෙන්න." optional
    ask_valid TG_DL_TICKET_TTL "TG_DL_TICKET_TTL (seconds)" '^[0-9]+$' "අංකයක් දෙන්න." optional
    ask_flag DL_ALLOW_RANGE "DL_ALLOW_RANGE (1 = resume/multi-part; 0 = one request per file)" 0
    ask_valid DL_MAX_SEGMENTS "DL_MAX_SEGMENTS (concurrent streams per download; 0 = unlimited)" '^[0-9]+$' "අංකයක් දෙන්න." optional

    echo ""
    echo "── Online embed fallback (Andromeda-only VPS relay sidecar) ────"
    echo "  ℹ️ Andromeda (VidFast) fallback when the local VNET Addon is missing/offline."
    echo "     A loopback Node + headless Chrome sidecar captures the embed session and"
    echo "     relays masked HLS through the VPS. Nebula (Vidly) is local VNET Addon only."
    echo "     Enter = keep/default, '-' = disable. Loopback URL only (default http://127.0.0.1:$EMBED_DEFAULT_PORT)."
    local cur_embed emb_raw emb_norm has_embed_key=0 embed_tries=0
    cur_embed="$(get_env EMBED_SIDECAR_URL)"
    if grep -q '^EMBED_SIDECAR_URL=' "$ENV_FILE"; then has_embed_key=1; fi
    while :; do
        read -r -p "  EMBED_SIDECAR_URL [${cur_embed:-http://127.0.0.1:$EMBED_DEFAULT_PORT}]: " emb_raw || emb_raw=""
        if [ "$emb_raw" == "-" ]; then
            set_env EMBED_SIDECAR_URL ""
            echo "  ℹ️ Online embed sidecar disabled (EMBED_SIDECAR_URL empty)."
            break
        fi
        if [ -z "$emb_raw" ]; then
            if [ -n "$cur_embed" ] || [ "$has_embed_key" -eq 0 ]; then
                emb_raw="${cur_embed:-http://127.0.0.1:$EMBED_DEFAULT_PORT}"
            else
                set_env EMBED_SIDECAR_URL ""
                echo "  ℹ️ Online embed sidecar disabled (EMBED_SIDECAR_URL empty)."
                break
            fi
        fi
        if emb_norm="$(normalize_embed_url "$emb_raw")" && [ -n "$emb_norm" ]; then
            set_env EMBED_SIDECAR_URL "$emb_norm"
            echo "  ✅ EMBED_SIDECAR_URL = $emb_norm"
            break
        fi
        embed_tries=$((embed_tries + 1))
        echo "  ❌ Loopback URL එකක් දෙන්න (උදා: http://127.0.0.1:$EMBED_DEFAULT_PORT) හෝ '-' (disable)."
        if [ "$embed_tries" -ge 5 ]; then
            echo "  ⚠ EMBED_SIDECAR_URL වෙනස් කළේ නෑ."
            break
        fi
    done
    ask_valid EMBED_SESSION_TTL_SECONDS "EMBED_SESSION_TTL_SECONDS (relay session TTL, default 21600)" '^[0-9]+$' "අංකයක් දෙන්න." optional
    ask_valid EMBED_SESSION_IDLE_SECONDS "EMBED_SESSION_IDLE_SECONDS (relay session idle expiry, default 900)" '^[0-9]+$' "අංකයක් දෙන්න." optional
    ask_valid EMBED_MAX_PUBLIC_SESSIONS "EMBED_MAX_PUBLIC_SESSIONS (max concurrent online embed sessions, default 16)" '^[0-9]+$' "අංකයක් දෙන්න." optional
    ask_valid EMBED_MAX_CONCURRENT_PER_TOKEN "EMBED_MAX_CONCURRENT_PER_TOKEN (relay requests per session, default 8)" '^[0-9]+$' "අංකයක් දෙන්න." optional
    ask_valid EMBED_SEGMENTS_PER_MINUTE "EMBED_SEGMENTS_PER_MINUTE (relay resource requests/min per session, default 600)" '^[0-9]+$' "අංකයක් දෙන්න." optional

    echo ""
    echo "── Subtitle translation ──────────────────────────"
    echo "  ℹ️ OpenSubtitles -> Sinhala. Azure AI Translator is the required VPS provider"
    echo "     (free F0 tier). Google Cloud Translation is optional as a secondary provider."
    echo "     නැත්නම් viewer ගේ local helper එකෙන් translate වෙනවා (viewer IP එකෙන්)."
    ask_secret_set AZURE_TRANSLATOR_KEY "AZURE_TRANSLATOR_KEY (required)"
    ask_set AZURE_TRANSLATOR_REGION "AZURE_TRANSLATOR_REGION (e.g. eastus)"
    ask_set LIBRETRANSLATE_URL "LIBRETRANSLATE_URL (self-hosted, Enter = skip)" optional
    ask_secret_set LIBRETRANSLATE_API_KEY "LIBRETRANSLATE_API_KEY (Enter = skip)" optional
    ask_set MYMEMORY_EMAIL "MYMEMORY_EMAIL (higher MyMemory free quota, Enter = skip)" optional
    ask_valid SUBTITLE_TRANSLATE_COOLDOWN_SECONDS "SUBTITLE_TRANSLATE_COOLDOWN_SECONDS (default 180)" '^[0-9]+$' "අංකයක් දෙන්න." optional
    ask_secret_set GOOGLE_TRANSLATE_API_KEY "GOOGLE_TRANSLATE_API_KEY (optional secondary provider, Enter = skip)" optional

    echo ""
    echo "── Controls dashboard + Earn ─────────────────────"
    ask_secret_set CONTROLS_PASSWORD "CONTROLS_PASSWORD (Enter = dashboard disabled)" optional
    ask_flag CONTROLS_2FA "CONTROLS_2FA (1 = DM code to ADMIN_ID)" 0
    ask_valid EARN_API_TIMEOUT "EARN_API_TIMEOUT (seconds)" '^[0-9]+([.][0-9]+)?$' "අංකයක් දෙන්න." optional
    ask_valid EARN_CACHE_TTL "EARN_CACHE_TTL (seconds)" '^[0-9]+$' "අංකයක් දෙන්න." optional

    echo ""
    echo "── Worker name & flags ───────────────────────────"
    ask_worker_name
    ask_flag CF_WORKER_ROUTES "CF_WORKER_ROUTES (1 = custom domain route, 0 = workers.dev)" 1
    ask_flag WORKER_MEDIA "WORKER_MEDIA (1 = Worker /d + /external-d routes)" 0

    echo ""
    echo "── Hourly backups (Google Drive via rclone) ──────"
    ask_flag BACKUP_ENABLED "BACKUP_ENABLED (1 = /backup + hourly cron)" 1
    ask_default GDRIVE_REMOTE "GDRIVE_REMOTE (rclone remote name)" "gdrive"
    ask_default GDRIVE_BACKUP_DIR "GDRIVE_BACKUP_DIR (folder on Drive)" "movie-backups"
    ask_valid BACKUP_KEEP_DAYS "BACKUP_KEEP_DAYS (days kept on Drive)" '^[0-9]+$' "අංකයක් දෙන්න." optional
    ask_default BACKUP_LOCAL_DIR "BACKUP_LOCAL_DIR (local staging)" "$BK_LOCAL_DIR"
    ask_default BACKUP_LOG "BACKUP_LOG (log file)" "$BK_LOG_FILE"
    echo "  ℹ️ rclone Google Drive OAuth cannot be automated. After install:"
    echo "     sudo rclone config   → new remote '$(get_env GDRIVE_REMOTE)' → type 'drive'"

    # skipped / old .env keys -> safe defaults
    set_default PORT "$APP_PORT"
    set_default PUBLIC_BASE_URL "https://$V_DOMAIN"
    set_default B2_LIMIT_GB "9.5"
    set_default TG_DL_PER_HOUR "3"
    set_default TG_DL_TICKET_TTL "3600"
    set_default DL_ALLOW_RANGE "0"
    set_default DL_MAX_SEGMENTS "2"
    set_default_if_missing EMBED_SIDECAR_URL "http://127.0.0.1:$EMBED_DEFAULT_PORT"
    set_default EMBED_SESSION_TTL_SECONDS "21600"
    set_default EMBED_SESSION_IDLE_SECONDS "900"
    set_default EMBED_MAX_PUBLIC_SESSIONS "16"
    set_default EMBED_MAX_CONCURRENT_PER_TOKEN "8"
    set_default EMBED_SEGMENTS_PER_MINUTE "600"
    set_default GOOGLE_TRANSLATE_API_KEY ""
    set_default AZURE_TRANSLATOR_KEY ""
    set_default AZURE_TRANSLATOR_REGION ""
    set_default AZURE_TRANSLATOR_ENDPOINT ""
    set_default LIBRETRANSLATE_URL ""
    set_default LIBRETRANSLATE_API_KEY ""
    set_default MYMEMORY_EMAIL ""
    set_default SUBTITLE_TRANSLATE_COOLDOWN_SECONDS "180"
    set_default AZURE_TRANSLATOR_MIN_INTERVAL "1.5"
    set_default GOOGLE_TRANSLATE_MIN_INTERVAL "0.5"
    set_default LIBRETRANSLATE_MIN_INTERVAL "0"
    set_default CONTROLS_2FA "0"
    set_default EARN_API_TIMEOUT "4.5"
    set_default EARN_CACHE_TTL "64800"
    set_default CF_WORKER_ROUTES "1"
    set_default WORKER_MEDIA "0"
    set_default BACKUP_ENABLED "1"
    set_default GDRIVE_REMOTE "gdrive"
    set_default GDRIVE_BACKUP_DIR "movie-backups"
    set_default BACKUP_KEEP_DAYS "7"
    set_default BACKUP_LOCAL_DIR "$BK_LOCAL_DIR"
    set_default BACKUP_LOG "$BK_LOG_FILE"
    set_default CLOUDFLARE_API_TOKEN ""
    set_default CLOUDFLARE_ACCOUNT_ID ""
    set_default CF_ZONE_ID ""
    set_default CF_CDN_ZONE_ID ""
    set_default ORIGIN_IP ""
    if [ -z "$(get_env STREAM_SECRET)" ]; then
        set_env STREAM_SECRET "$(openssl rand -hex 32)"
        echo "  🔑 STREAM_SECRET auto-generated."
    fi
    if [ -z "$(get_env EMBED_SIDECAR_SECRET)" ]; then
        set_env EMBED_SIDECAR_SECRET "$(openssl rand -hex 32)"
        echo "  🔑 EMBED_SIDECAR_SECRET auto-generated."
    fi
    normalize_env
    repair_azure_translator_endpoint
    chmod 600 "$ENV_FILE"
    ensure_env_keys
    echo "  ✅ .env saved ($ENV_FILE, mode 600)."
}

# .env එක prompt නැතුව fill කරනවා (Safe Update / Full Reinstall)
load_env_defaults() {
    [ -f "$ENV_FILE" ] || return 0
    normalize_env
    repair_azure_translator_endpoint
    echo "  ℹ️ Existing .env found - values තියාගෙන missing defaults පිරවුවා."
    set_default PORT "$APP_PORT"
    set_default DOMAIN "$DEFAULT_DOMAIN"
    set_default PUBLIC_BASE_URL "https://$(get_env DOMAIN)"
    set_default B2_LIMIT_GB "9.5"
    set_default TG_DL_PER_HOUR "3"
    set_default TG_DL_TICKET_TTL "3600"
    set_default DL_ALLOW_RANGE "0"
    set_default DL_MAX_SEGMENTS "2"
    set_default_if_missing EMBED_SIDECAR_URL "http://127.0.0.1:$EMBED_DEFAULT_PORT"
    set_default EMBED_SESSION_TTL_SECONDS "21600"
    set_default EMBED_SESSION_IDLE_SECONDS "900"
    set_default EMBED_MAX_PUBLIC_SESSIONS "16"
    set_default EMBED_MAX_CONCURRENT_PER_TOKEN "8"
    set_default EMBED_SEGMENTS_PER_MINUTE "600"
    set_default GOOGLE_TRANSLATE_API_KEY ""
    set_default AZURE_TRANSLATOR_KEY ""
    set_default AZURE_TRANSLATOR_REGION ""
    set_default AZURE_TRANSLATOR_ENDPOINT ""
    set_default LIBRETRANSLATE_URL ""
    set_default LIBRETRANSLATE_API_KEY ""
    set_default MYMEMORY_EMAIL ""
    set_default SUBTITLE_TRANSLATE_COOLDOWN_SECONDS "180"
    set_default AZURE_TRANSLATOR_MIN_INTERVAL "1.5"
    set_default GOOGLE_TRANSLATE_MIN_INTERVAL "0.5"
    set_default LIBRETRANSLATE_MIN_INTERVAL "0"
    set_default CONTROLS_2FA "0"
    set_default EARN_API_TIMEOUT "4.5"
    set_default EARN_CACHE_TTL "64800"
    set_default CF_WORKER_ROUTES "1"
    set_default WORKER_MEDIA "0"
    set_default WORKER_NAME "vnet-cdn"
    set_default BACKUP_ENABLED "1"
    set_default GDRIVE_REMOTE "gdrive"
    set_default GDRIVE_BACKUP_DIR "movie-backups"
    set_default BACKUP_KEEP_DAYS "7"
    set_default BACKUP_LOCAL_DIR "$BK_LOCAL_DIR"
    set_default BACKUP_LOG "$BK_LOG_FILE"
    set_default CLOUDFLARE_API_TOKEN ""
    set_default CLOUDFLARE_ACCOUNT_ID ""
    set_default CF_ZONE_ID ""
    set_default CF_CDN_ZONE_ID ""
    set_default ORIGIN_IP ""
    if [ -z "$(get_env STREAM_SECRET)" ]; then
        set_env STREAM_SECRET "$(openssl rand -hex 32)"
        echo "  🔑 STREAM_SECRET auto-generated."
    fi
    if [ -z "$(get_env EMBED_SIDECAR_SECRET)" ]; then
        set_env EMBED_SIDECAR_SECRET "$(openssl rand -hex 32)"
        echo "  🔑 EMBED_SIDECAR_SECRET auto-generated."
    fi
    check_cdn_host
    ensure_env_keys
    return 0
}

# stream_bot.py වල links හැදෙන්නේ https://DOMAIN:PORT (=8080) විදියට. Nginx හරහා port නැතුව යන නිසා
# ':PORT' කොටස අයින් කරනවා (release එක update වෙන හැම වතාවකම ආයෙ apply වෙනවා).
patch_bot() {
    local f="$WORK_DIR/stream_bot.py"
    [ -f "$f" ] || return 0
    if grep -q 'https://{DOMAIN}:{PORT}' "$f"; then
        sed -i 's|https://{DOMAIN}:{PORT}|https://{DOMAIN}|g' "$f"
        echo "  ✅ stream_bot.py patched (links -> https://$(get_env DOMAIN), port නැතුව)"
    else
        echo "  ℹ️ stream_bot.py links patch අවශ්‍ය නෑ."
    fi
    # uvicorn localhost එකට විතරක් bind කරනවා -> http://IP:8080 පිටින් කෙළින්ම යන්න බෑ, nginx හරහා විතරයි
    if grep -q 'uvicorn.run(app, host="0.0.0.0"' "$f"; then
        sed -i 's|uvicorn.run(app, host="0.0.0.0"|uvicorn.run(app, host="127.0.0.1"|' "$f"
        echo "  ✅ stream_bot.py patched (uvicorn -> 127.0.0.1:$APP_PORT)"
    fi
    return 0
}

# release එකේ තියෙන්නම ඕනේ files. rsync --delete එකට කලින් missing ඒවා fallback එකෙන් දානවා.
ensure_release_files() {   # $1 = release dir
    local dir="$1" f
    for f in stream_bot.py accounts.py controls.py tiered_storage.py worker_media.py source_health.py forwarder_core.py forward_bot.py admin_post.py cdn_worker.js sw.js; do
        [ -f "$dir/$f" ] && continue
        if [ -f "$SCRIPT_DIR/$f" ]; then
            cp -f "$SCRIPT_DIR/$f" "$dir/$f"; echo "  ➕ $f (install.sh folder එකෙන්)"
        elif [ -f "$PREV_DIR/$f" ]; then
            cp -f "$PREV_DIR/$f" "$dir/$f"; echo "  ➕ $f (පරණ release එකෙන්)"
        else
            echo "  ❌ $f නෑ (release එකේ හෝ install.sh ළඟ දාන්න)."; return 1
        fi
    done
    for f in templates static tests; do
        if [ ! -e "$dir/$f" ]; then
            if [ -e "$SCRIPT_DIR/$f" ]; then
                cp -a "$SCRIPT_DIR/$f" "$dir/$f"; echo "  ➕ $f/ (install.sh folder එකෙන්)"
            else
                echo "  ❌ $f නෑ (release එකේ හෝ install.sh ළඟ දාන්න)."; return 1
            fi
        fi
    done
    # Optional: the standalone hourly script. install.sh also writes the cron
    # entry, but /usr/local/bin/vnet-backup.sh needs this file.
    for f in backup/vnet-backup.sh backup/vnet-backup.cron; do
        [ -f "$dir/$f" ] && continue
        if [ -f "$SCRIPT_DIR/$f" ]; then
            mkdir -p "$dir/$(dirname "$f")"
            cp -f "$SCRIPT_DIR/$f" "$dir/$f"
            echo "  ➕ $f (install.sh folder එකෙන්)"
        fi
    done
    # Optional: online embed relay sidecar source (copied to /opt/vnet-online-embed at deploy).
    if [ ! -d "$dir/stream-helper" ]; then
        if [ -d "$SCRIPT_DIR/stream-helper" ]; then
            cp -a "$SCRIPT_DIR/stream-helper" "$dir/stream-helper"
            echo "  ➕ stream-helper/ (install.sh folder එකෙන්)"
        elif [ -d "$PREV_DIR/stream-helper" ]; then
            cp -a "$PREV_DIR/stream-helper" "$dir/stream-helper"
            echo "  ➕ stream-helper/ (පරණ release එකෙන්)"
        fi
    fi
    [ -f "$dir/templates/player.html" ] || { echo "  ❌ templates/player.html නෑ."; return 1; }
    return 0
}

# Copy root's rclone config into the app dir so the vnet service user (Telegram
# /backup) and root's cron use the same remote. Never fatal.
rclone_publish_service_config() {
    local src="$RCLONE_CONFIG" dest_dir dest
    [ -f "$src" ] || return 0
    dest_dir="$WORK_DIR/.config/rclone"
    dest="$dest_dir/rclone.conf"
    install -d -m 700 "$WORK_DIR/.config" "$dest_dir" 2>/dev/null || return 0
    if ! cp -f "$src" "$dest" 2>/dev/null; then
        echo "  ⚠ rclone config copy for $RUN_USER failed (bot /backup may not see the remote)."
        return 0
    fi
    chown -R "$RUN_USER:$RUN_USER" "$WORK_DIR/.config" 2>/dev/null || true
    chmod 700 "$WORK_DIR/.config" "$dest_dir" 2>/dev/null || true
    chmod 600 "$dest" 2>/dev/null || true
    return 0
}

fix_permissions() {
    id "$RUN_USER" >/dev/null 2>&1 || useradd --system --home-dir "$WORK_DIR" --shell /usr/sbin/nologin "$RUN_USER"
    mkdir -p "$WORK_DIR/subs" "$WORK_DIR/templates" "$BACKUP_DIR"
    chown -R "$RUN_USER:$RUN_USER" "$WORK_DIR"
    find "$WORK_DIR" -path "$WORK_DIR/venv" -prune -o -type d -exec chmod 755 {} +
    chmod 700 "$BACKUP_DIR"
    chmod -R go-rwx "$BACKUP_DIR" 2>/dev/null || true
    if [ -f "$ENV_FILE" ]; then chmod 600 "$ENV_FILE"; fi
    # SQLite වලට file එක විතරක් නෙවෙයි, folder එකත් writable වෙන්න ඕනේ
    for f in "$WORK_DIR"/links.db*; do if [ -e "$f" ]; then chmod 660 "$f"; fi; done
    # Re-apply after the chmod 755 pass (rclone config must stay private).
    rclone_publish_service_config
    return 0
}

fetch_files() {
    STAGE="$(mktemp -d /tmp/vnet-stage.XXXXXX)"
    local auth=()
    if [ -n "$GITHUB_TOKEN" ]; then auth=(-H "Authorization: Bearer $GITHUB_TOKEN"); fi

    echo "  → GitHub: $GITHUB_REPO (latest release)"
    local http
    http=$(curl -sS -o "$STAGE/release.json" -w '%{http_code}' --retry 3 --max-time 30 \
        -H "Accept: application/vnd.github+json" "${auth[@]}" \
        "https://api.github.com/repos/$GITHUB_REPO/releases/latest") || { echo "  ❌ GitHub එකට connect වෙන්න බෑ."; exit 1; }
    case "$http" in
        200) ;;
        404) echo "  ❌ Published release එකක් නෑ (repo private නම් GITHUB_TOKEN=... දෙන්න)."
             echo "     GitHub -> Releases -> Draft a new release කරලා ආයෙ run කරන්න."; exit 1 ;;
        403|429) echo "  ❌ GitHub API rate limit. GITHUB_TOKEN=... දාලා ආයෙ try කරන්න."; exit 1 ;;
        *) echo "  ❌ GitHub API HTTP $http"; exit 1 ;;
    esac

    REL_TAG="$(jq -r '.tag_name' "$STAGE/release.json")"
    local asset_api zip_url
    asset_api="$(jq -r --arg n "$ASSET_NAME" '[.assets[]? | select(.name==$n)][0].url // empty' "$STAGE/release.json")"
    zip_url="$(jq -r '.zipball_url' "$STAGE/release.json")"
    echo "  → Release: $REL_TAG (දැනට: $(cat "$WORK_DIR/.release_tag" 2>/dev/null || echo none))"

    if [ -n "$asset_api" ]; then
        echo "  → Downloading asset $ASSET_NAME"
        curl -fL --retry 3 --max-time 600 -H "Accept: application/octet-stream" "${auth[@]}" -o "$STAGE/release.zip" "$asset_api"
    else
        echo "  → '$ASSET_NAME' asset එක නෑ. Source zip එක download කරනවා."
        curl -fL --retry 3 --max-time 600 -H "Accept: application/vnd.github+json" "${auth[@]}" -o "$STAGE/release.zip" "$zip_url"
    fi
    unzip -tq "$STAGE/release.zip" >/dev/null || { echo "  ❌ Zip එක corrupt."; exit 1; }
    mkdir -p "$STAGE/src"
    unzip -q "$STAGE/release.zip" -d "$STAGE/src"
    SRC="$STAGE/src"
    local top; top="$(find "$SRC" -mindepth 1 -maxdepth 1)"
    if [ "$(echo "$top" | wc -l)" -eq 1 ] && [ -d "$top" ]; then SRC="$top"; fi   # GitHub zipball wrapper folder

    [ -f "$SRC/stream_bot.py" ] || { echo "  ❌ stream_bot.py release එකේ නෑ."; exit 1; }
    # zip එකේ player.html root එකේ නම් templates/ එකට දානවා
    if [ -f "$SRC/player.html" ] && [ ! -f "$SRC/templates/player.html" ]; then
        mkdir -p "$SRC/templates"; mv -f "$SRC/player.html" "$SRC/templates/player.html"
    fi
    ensure_release_files "$SRC" || exit 1

    # CRLF -> LF විතරයි *.py files වලට. sw.js CRLF එකේම තියෙන්න ඕනේ (PWA cache busting),
    # templates/player.html එක browser එකට CRLF වුණත් ok - ඒක අල්ලන්නේ නෑ.
    find "$SRC" -maxdepth 1 -name '*.py' -print0 | xargs -0 -r sed -i 's/\r$//'
    if ! crlf_ok "$SRC/sw.js"; then
        local fixed=0 f
        for f in "$SCRIPT_DIR/sw.js" "$PREV_DIR/sw.js"; do
            if [ -f "$f" ] && crlf_ok "$f"; then
                cp -f "$f" "$SRC/sw.js"; fixed=1
                echo "  ⚠ release sw.js CRLF නෑ - $f එකෙන් restore කළා."
                break
            fi
        done
        if [ "$fixed" -eq 0 ]; then
            echo "  ❌ sw.js CRLF guard fail - release එකේ sw.js එකට CRLF line endings නෑ."; exit 1
        fi
    fi
    echo "  ✅ Release ready ($REL_TAG)."
    return 0
}

install_python() {   # $1 = venv dir (default: $WORK_DIR/venv)
    local vd="${1:-$WORK_DIR/venv}" py pair mod pkg
    mkdir -p "$WORK_DIR"
    [ -x "$vd/bin/python" ] || python3 -m venv "$vd"
    py="$vd/bin/python"
    "$py" -m pip install -q --upgrade pip wheel
    if [ -f "$SRC/requirements.txt" ]; then
        nice -n 10 "$py" -m pip install -q --no-cache-dir -r "$SRC/requirements.txt"
    else
        echo "  ⚠ requirements.txt නෑ - default package list එක පාවිච්චි කරනවා."
        nice -n 10 "$py" -m pip install -q --no-cache-dir \
            fastapi "uvicorn[standard]" jinja2 requests pyTelegramBotAPI \
            pyrogram tgcrypto-pyrofork python-dotenv boto3 yt-dlp httpx
    fi

    # requirements.txt එකේ මඟ හැරුණු packages තිබුණොත් එකින් එක install කරනවා
    for pair in fastapi:fastapi uvicorn:uvicorn jinja2:jinja2 requests:requests \
                telebot:pyTelegramBotAPI pyrogram:pyrogram tgcrypto:tgcrypto-pyrofork \
                dotenv:python-dotenv boto3:boto3 yt_dlp:yt-dlp httpx:httpx; do
        mod="${pair%%:*}"; pkg="${pair#*:}"
        if ! "$py" -c "import $mod" >/dev/null 2>&1; then
            echo "  → $pkg install කරනවා (missing import: $mod)"
            nice -n 10 "$py" -m pip install -q --no-cache-dir "$pkg" || true
        fi
    done

    # yt-dlp හැම install එකකදීම update කරනවා (sites නිතර වෙනස් වෙනවා)
    nice -n 10 "$py" -m pip install -q --no-cache-dir --upgrade yt-dlp || true

    "$py" -m py_compile "$SRC/stream_bot.py" "$SRC/controls.py" "$SRC/tiered_storage.py" "$SRC/worker_media.py" "$SRC/source_health.py" \
        "$SRC/forwarder_core.py" "$SRC/forward_bot.py" "$SRC/admin_post.py" \
        || { echo "  ❌ Python syntax error - live site එක අල්ලන්නේ නෑ."; exit 1; }

    if ( cd "$SRC" && "$py" -c 'import tiered_storage, worker_media, source_health, controls, forwarder_core, admin_post' >/dev/null 2>&1 ); then
        APP_IMPORTS_OK=1
        echo "  ✅ App modules import වෙනවා (tiered_storage / worker_media / source_health / controls / forwarder_core / admin_post)."
    else
        APP_IMPORTS_OK=0
        echo "  ⚠ App module import check fail:"
        ( cd "$SRC" && "$py" -c 'import tiered_storage, worker_media, source_health, controls, forwarder_core, admin_post' ) 2>&1 | tail -n 8 || true
    fi
    echo "  ✅ Python packages ready ($vd)."
}

port_listener_pids() {   # $1 = TCP port -> space-separated listening PIDs (empty when free/tool unavailable)
    local port="$1" out=""
    if command -v ss >/dev/null 2>&1; then
        out="$(ss -ltnp "sport = :$port" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u | tr '\n' ' ' || true)"
    fi
    if [ -z "$out" ] && command -v lsof >/dev/null 2>&1; then
        out="$(lsof -t -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u | tr '\n' ' ' || true)"
    fi
    printf '%s' "${out% }"
}

stop_stale_app_processes() {
    # After systemctl stop, no old stream_bot.py may keep port $APP_PORT: an old
    # in-memory process would serve stale Python code while templates on disk look new.
    local p cmd cwd exe pids attempts=0
    if command -v pgrep >/dev/null 2>&1; then
        for p in $(pgrep -f 'stream_bot\.py' 2>/dev/null || true); do
            [ "$p" = "$$" ] && continue
            [ -r "/proc/$p/cmdline" ] || continue
            cmd="$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null || true)"
            cwd="$(readlink "/proc/$p/cwd" 2>/dev/null || true)"
            exe="$(readlink "/proc/$p/exe" 2>/dev/null || true)"
            case "$cmd" in *python*stream_bot.py*) ;; *) continue ;; esac
            if [ "$cwd" = "$WORK_DIR" ] || [ "$exe" = "$WORK_DIR/venv/bin/python" ] || [[ "$cmd" == *"$WORK_DIR"* ]]; then
                echo "  ⚠ Stale $SERVICE_NAME process still running after stop: PID $p ($cmd)"
                kill -TERM "$p" 2>/dev/null || true
            fi
        done
    fi
    while [ "$attempts" -lt 5 ]; do
        pids="$(port_listener_pids "$APP_PORT")"
        [ -z "$pids" ] && return 0
        for p in $pids; do
            [ -d "/proc/$p" ] || continue
            cmd="$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null || true)"
            case "$cmd" in
                *python*stream_bot.py*)
                    echo "  ⚠ Stale listener on 127.0.0.1:$APP_PORT: PID $p ($cmd)"
                    kill -TERM "$p" 2>/dev/null || true ;;
            esac
        done
        sleep 1
        attempts=$((attempts + 1))
    done
    pids="$(port_listener_pids "$APP_PORT")"
    if [ -z "$pids" ]; then return 0; fi
    for p in $pids; do
        [ -d "/proc/$p" ] || continue
        cmd="$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null || true)"
        case "$cmd" in
            *python*stream_bot.py*)
                echo "  ⚠ Force-stopping stale PID $p ($cmd)"
                kill -KILL "$p" 2>/dev/null || true ;;
        esac
    done
    sleep 1
    pids="$(port_listener_pids "$APP_PORT")"
    if [ -z "$pids" ]; then return 0; fi
    echo "  ❌ 127.0.0.1:$APP_PORT is still in use after stopping $SERVICE_NAME: PID(s) $pids"
    for p in $pids; do
        echo "     PID $p: $(ps -o args= -p "$p" 2>/dev/null || echo 'unknown process')"
    done
    echo "     Stop that process manually, then re-run Safe Update."
    return 1
}

app_healthy() {
    local code main_pid pids
    for _ in $(seq 1 90); do
        if systemctl is-active --quiet "$SERVICE_NAME"; then
            main_pid="$(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null | tr -dc '0-9' || true)"
            if [ -n "$main_pid" ] && [ "$main_pid" != "0" ] && [ -d "/proc/$main_pid" ]; then
                pids="$(port_listener_pids "$APP_PORT")"
                # When the listener can be inspected, only accept it if our new service owns it.
                if [ -n "$pids" ] && [[ " $pids " != *" $main_pid "* ]]; then
                    sleep 1
                    continue
                fi
                code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$APP_PORT/" || true)"
                if [ -n "$code" ] && [ "$code" != "000" ]; then return 0; fi
            fi
        fi
        sleep 1
    done
    return 1
}

vnet_service_exists() {   # true only when the systemd unit is actually installed
    local unit_dir="${SERVICE_UNIT_DIR:-/etc/systemd/system}"
    [ -f "$unit_dir/${SERVICE_NAME}.service" ] && return 0
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl cat "${SERVICE_NAME}.service" >/dev/null 2>&1 && return 0
    systemctl list-unit-files --type=service --no-legend "${SERVICE_NAME}.service" 2>/dev/null \
        | grep -q "^${SERVICE_NAME}.service" && return 0
    return 1
}

service_missing_notice() {
    echo "  ⚠ $SERVICE_NAME.service systemd එකේ install වෙලා නෑ - restart skip කළා (fatal නෙවෙයි)."
    echo "     → සම්පූර්ණ install එකක් ඕනේ නම් Menu 1 (Full Install) හෝ Menu 3 (Full Reinstall) run කරන්න."
    echo "     → Worker-only වෙනස්කම් සඳහා Menu 5 (Deploy / Fix Cloudflare CDN Worker) පාවිච්චි කරන්න."
}

restart_vnet_service() {   # $1 = 1 -> quiet. rc 0 restarted / 2 skipped (unit missing) / 1 restart failed
    local quiet="${1:-0}"
    if ! vnet_service_exists; then
        service_missing_notice
        return 2
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    if [ "$quiet" == "1" ]; then
        if ! systemctl restart "$SERVICE_NAME" >/dev/null 2>&1; then
            echo "  ⚠ $SERVICE_NAME restart fail (details: journalctl -u $SERVICE_NAME -n 40)."
            return 1
        fi
    else
        if ! systemctl restart "$SERVICE_NAME"; then
            echo "  ⚠ $SERVICE_NAME restart fail (details: journalctl -u $SERVICE_NAME -n 40)."
            return 1
        fi
    fi
    write_forward_service >/dev/null 2>&1 || true
    if [ -f "/etc/systemd/system/${FWD_SERVICE_NAME}.service" ] && [ -n "$(get_env FWD_BOT_TOKEN)" ]; then
        systemctl restart "$FWD_SERVICE_NAME" >/dev/null 2>&1 \
            || echo "  ⚠ $FWD_SERVICE_NAME restart fail (details: journalctl -u $FWD_SERVICE_NAME -n 40)."
    fi
    return 0
}

# sw.js CRLF guard: හැම \n එකක්ම \r\n එකක් වෙන්න ඕනේ (සහ file එකේ line endings තියෙන්න ඕනේ).
crlf_ok() {   # $1 = file
    local f="$1" lf crlf
    [ -f "$f" ] || return 1
    lf="$(tr -cd '\n' < "$f" | wc -c | tr -d '[:space:]')"
    crlf="$(tr -cd '\r' < "$f" | wc -c | tr -d '[:space:]')"
    [ "$lf" -gt 10 ] && [ "$lf" -eq "$crlf" ]
}

run_tests() {   # $1 = source dir, $2 = python binary
    local dir="$1" py="$2" log tmp_env=0 tmp_installer=0 installer
    if [ "${SKIP_TESTS:-0}" == "1" ]; then echo "  ⏭ Tests skipped (SKIP_TESTS=1)."; return 0; fi
    [ -d "$dir/tests" ] || { echo "  ⚠ tests/ නෑ - test gate skip."; return 0; }
    # Release zip contains tests/ but not this installer. Stage a temporary copy so
    # the installer-helper tests can still run against the exact script being executed.
    installer="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    if [ -f "$installer" ] && [ ! -f "$dir/install.sh" ]; then
        if cp -f "$installer" "$dir/install.sh" 2>/dev/null; then tmp_installer=1; fi
    fi
    mkdir -p "$BACKUP_DIR"
    log="$BACKUP_DIR/tests-$TS.log"
    # tests වලට valid-format .env එකක් ඕනේ (TeleBot token validate කරනවා). Real secrets දාන්නේ නෑ.
    if [ ! -f "$dir/.env" ]; then
        cat > "$dir/.env" <<'EOF'
API_ID=123456
API_HASH=0123456789abcdef0123456789abcdef
BOT_TOKEN=123456789:AAHtest_token_for_unittests_onlyxxx
ADMIN_ID=100000001
DB_CHANNEL_ID_1=-1001234567890
STREAM_SECRET=test-secret
DOMAIN=example.com
PORT=8080
PUBLIC_BASE_URL=https://example.com
EOF
        chmod 600 "$dir/.env"
        tmp_env=1
    fi
    echo "  → Running test suite (log: $log)"
    local rc=0
    ( cd "$dir" && "$py" -m unittest discover -s tests -v ) >"$log" 2>&1 || rc=$?
    if [ "$tmp_env" -eq 1 ]; then rm -f "$dir/.env"; fi
    if [ "$tmp_installer" -eq 1 ]; then rm -f "$dir/install.sh"; fi
    if [ "$rc" -eq 0 ]; then
        echo "  ✅ Tests passed ($(grep -cE '\.\.\. ok$' "$log" 2>/dev/null || echo '?') checks)."
        return 0
    fi
    tail -n 40 "$log" >&2 || true
    echo "  ❌ Tests fail. Live site එකට අලුත් code යවන්නේ නෑ (SKIP_TESTS=1 එකෙන් bypass)."
    return 1
}

# .env / links.db / subs / sessions -> backups/full-$TS (last 3 keep)
backup_state() {
    local dir="$BACKUP_DIR/full-$TS" f
    mkdir -p "$dir"
    chmod 700 "$BACKUP_DIR" "$dir"
    if [ -f "$WORK_DIR/links.db" ]; then
        sqlite3 "$WORK_DIR/links.db" ".backup '$dir/links.db'" || cp -f "$WORK_DIR/links.db" "$dir/links.db"
    fi
    if [ -f "$ENV_FILE" ]; then cp -p "$ENV_FILE" "$dir/.env"; fi
    if [ -d "$WORK_DIR/subs" ]; then cp -a "$WORK_DIR/subs" "$dir/subs"; fi
    for f in "$WORK_DIR"/*.session*; do
        if [ -e "$f" ]; then cp -p "$f" "$dir/"; fi
    done
    chmod -R go-rwx "$dir" 2>/dev/null || true
    echo "  💾 State backup: $dir"
    # shellcheck disable=SC2012
    ls -1dt "$BACKUP_DIR"/full-* 2>/dev/null | tail -n +4 | xargs -r rm -rf
    return 0
}

swap_venv() {   # $1 = new venv dir -> venv swap (previous = venv.old-$TS)
    local new="$1" f
    [ -d "$new" ] || { echo "  ❌ New venv නෑ: $new"; return 1; }
    VENV_OLD="$WORK_DIR/venv.old-$TS"
    if [ -d "$WORK_DIR/venv" ]; then mv "$WORK_DIR/venv" "$VENV_OLD"; fi
    mv "$new" "$WORK_DIR/venv"
    VENV_SWAPPED=1
    # console scripts (yt-dlp, uvicorn ...) තාම venv.new-* path එකට shebang කරලා තියෙනවා -> repoint
    while IFS= read -r f; do
        sed -i "s|$new|$WORK_DIR/venv|g" "$f"
    done < <(grep -rlI -- "$new" "$WORK_DIR/venv/bin" 2>/dev/null || true)
    echo "  ✅ venv swapped (previous: $VENV_OLD)"
    return 0
}

rollback() {
    trap - ERR
    echo "  ⚠ Rolling back to previous release..."
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    if [ "$VENV_SWAPPED" -eq 1 ] && [ -d "$VENV_OLD" ]; then
        rm -rf "$WORK_DIR/venv.bad-$TS"
        if [ -d "$WORK_DIR/venv" ]; then mv "$WORK_DIR/venv" "$WORK_DIR/venv.bad-$TS"; fi
        mv "$VENV_OLD" "$WORK_DIR/venv"
        VENV_SWAPPED=0
        echo "  ⚠ පරණ venv එක restore කළා."
    fi
    if [ -d "$PREV_DIR" ]; then
        rsync -a --delete "${RSYNC_EXCL[@]}" "$PREV_DIR"/ "$WORK_DIR"/
        fix_permissions
        systemctl start "$SERVICE_NAME" || true
        if [ -f "$WORK_DIR/forward_bot.py" ]; then
            systemctl start "$FWD_SERVICE_NAME" 2>/dev/null || true
        fi
        echo "  ⚠ පරණ code එක restore කළා. DB backup: ${DB_SNAPSHOT:-none}"
    fi
}
on_err() {
    echo "❌ Failed at line $1" >&2
    if [ "$SWAPPED" -eq 1 ]; then SWAPPED=0; rollback; fi
}
trap 'on_err $LINENO' ERR

apply_files() {
    echo "  → Stopping $SERVICE_NAME"
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl stop "$FWD_SERVICE_NAME" 2>/dev/null || true
    if ! stop_stale_app_processes; then
        echo "  ❌ Update aborted before syncing files: port $APP_PORT is owned by another process."
        return 1
    fi
    mkdir -p "$BACKUP_DIR"
    DB_SNAPSHOT=""
    if [ -f "$WORK_DIR/links.db" ]; then
        DB_SNAPSHOT="$BACKUP_DIR/links-$TS.db"
        if ! sqlite3 "$WORK_DIR/links.db" ".backup '$DB_SNAPSHOT'" 2>/dev/null; then
            cp -f "$WORK_DIR/links.db" "$DB_SNAPSHOT" || echo "  ⚠ DB snapshot fail (rsync DB එක අල්ලන්නේ නෑ)."
        fi
        echo "  💾 DB backup: $DB_SNAPSHOT"
        # shellcheck disable=SC2012
        ls -1t "$BACKUP_DIR"/links-*.db 2>/dev/null | tail -n +8 | xargs -r rm -f
    fi
    mkdir -p "$PREV_DIR"
    rsync -a --delete "${RSYNC_EXCL[@]}" "$WORK_DIR"/ "$PREV_DIR"/
    SWAPPED=1
    rsync -a --delete "${RSYNC_EXCL[@]}" "$SRC"/ "$WORK_DIR"/
    echo "$REL_TAG" > "$WORK_DIR/.release_tag"
    patch_bot
    if ! crlf_ok "$WORK_DIR/sw.js"; then
        echo "  ❌ Synced sw.js CRLF guard fail - rollback."; return 1
    fi
    fix_permissions
    echo "  ✅ Files synced ($REL_TAG)."
}

write_service() {
    cat > /etc/systemd/system/${SERVICE_NAME}.service <<EOF
[Unit]
Description=VNET Movies - FastAPI + Telegram bot
After=network-online.target
Wants=network-online.target

[Service]
User=$RUN_USER
Group=$RUN_USER
WorkingDirectory=$WORK_DIR
Environment=PYTHONUNBUFFERED=1
Environment=PATH=$WORK_DIR/venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=HOME=$WORK_DIR
ExecStart=$WORK_DIR/venv/bin/python stream_bot.py
Restart=always
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
}

write_forward_service() {
    # Optional second service: the separate one-time file-forwarder bot.
    local tok unit="/etc/systemd/system/${FWD_SERVICE_NAME}.service"
    if [ ! -f "$WORK_DIR/forward_bot.py" ]; then
        systemctl stop "$FWD_SERVICE_NAME" >/dev/null 2>&1 || true
        systemctl disable "$FWD_SERVICE_NAME" >/dev/null 2>&1 || true
        rm -f "$unit"
        systemctl daemon-reload >/dev/null 2>&1 || true
        return 0
    fi
    tok="$(get_env FWD_BOT_TOKEN)"
    if [ -z "$tok" ]; then
        systemctl stop "$FWD_SERVICE_NAME" >/dev/null 2>&1 || true
        systemctl disable "$FWD_SERVICE_NAME" >/dev/null 2>&1 || true
        rm -f "$unit"
        systemctl daemon-reload >/dev/null 2>&1 || true
        return 0
    fi
    cat > "$unit" <<EOF
[Unit]
Description=VNET Movies - one-time Telegram file forwarder
After=network-online.target
Wants=network-online.target

[Service]
User=$RUN_USER
Group=$RUN_USER
WorkingDirectory=$WORK_DIR
Environment=PYTHONUNBUFFERED=1
Environment=PATH=$WORK_DIR/venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=HOME=$WORK_DIR
ExecStart=$WORK_DIR/venv/bin/python forward_bot.py
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$FWD_SERVICE_NAME" >/dev/null 2>&1
}

write_proxy_snippet() {
    mkdir -p /etc/nginx/snippets
    cat > "$SNIPPET" <<EOF
proxy_pass         http://127.0.0.1:$APP_PORT;
proxy_http_version 1.1;
proxy_set_header   Host \$host;
proxy_set_header   X-Real-IP \$remote_addr;
proxy_set_header   X-Forwarded-For \$proxy_add_x_forwarded_for;
proxy_set_header   X-Forwarded-Proto \$scheme;
proxy_set_header   X-Forwarded-Host \$host;
proxy_set_header   Connection "";

# Video streaming (Range requests ඒ විදියටම යනවා, disk buffer නෑ)
proxy_buffering off;
proxy_request_buffering off;
proxy_read_timeout 3600s;
proxy_send_timeout 3600s;
EOF
}

write_nginx_http() {   # $1 domain  - cert එක ගන්නකම් HTTP :80 එකෙන්ම site එක වැඩ කරනවා
    cat > "$SITE_FILE" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $1;
    server_tokens off;
    client_max_body_size 50M;

    location / {
        include snippets/vnet-proxy.conf;
    }
}
EOF
}

write_nginx_ssl() {    # $1 domain  $2 cert  $3 key
    cat > "$SITE_FILE" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $1;
    server_tokens off;
    return 301 https://$1\$request_uri;
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $1;
    server_tokens off;
    client_max_body_size 50M;

    ssl_certificate     $2;
    ssl_certificate_key $3;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:vnet_ssl:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;
    add_header Strict-Transport-Security "max-age=15552000" always;

    location / {
        include snippets/vnet-proxy.conf;
    }
}
EOF
}

nginx_apply() {   # test -> reload. fail වුණොත් පරණ config එක restore කරනවා
    if nginx -t >/tmp/vnet-nginx-test.log 2>&1; then
        systemctl enable nginx >/dev/null 2>&1
        systemctl reload-or-restart nginx
    else
        cat /tmp/vnet-nginx-test.log >&2
        if [ -f "$SITE_FILE.bak" ]; then cp -f "$SITE_FILE.bak" "$SITE_FILE"; fi
        echo "❌ nginx config test fail වුණා."; exit 1
    fi
}

setup_firewall() {
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
        local sp; sp="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}')"
        ufw allow "${sp:-22}/tcp" >/dev/null || true       # SSH කවදාවත් වහන්නේ නෑ
        ufw allow 'Nginx Full' >/dev/null || true
        ufw deny "$APP_PORT/tcp" >/dev/null || true
        ufw delete allow 8443/tcp >/dev/null 2>&1 || true   # පරණ :8443 setup එක
        echo "  ✅ ufw: 80/443 open, $APP_PORT closed (nginx localhost හරහා යනවා)."
    else
        echo "  ℹ️ ufw active නෑ. uvicorn 127.0.0.1 එකට bind වෙන නිසා $APP_PORT පිටින් නෑ."
        echo "     Linode Cloud Firewall තියෙනවා නම් 80/443 inbound allow කරන්න."
    fi
}

OLD_CERT=""; OLD_KEY=""

preflight_ports() {   # 443 වල වෙන service එකක් (xray ආදී) ඉන්නවා නම් නවත්තනවා
    local owner
    owner="$(ss -tlnpH 'sport = :443' 2>/dev/null | grep -v '"nginx"' || true)"
    if [ -n "$owner" ]; then
        echo "❌ Port 443 දැනටමත් වෙන program එකක් පාවිච්චි කරනවා:" >&2
        echo "$owner" >&2
        echo "   ඒක නවත්තන්න (උදා: systemctl disable --now xray) ඊට පස්සේ ආයෙ run කරන්න." >&2
        exit 1
    fi
}

adopt_old_nginx() {   # පරණ :8443 nginx sites අයින් කරලා, ඒවායේ cert එක ගන්නවා
    local f hit=0 bdir="/root/nginx-old-$TS"
    for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
        [ -e "$f" ] || continue
        [ "$(basename "$f")" == "$SERVICE_NAME" ] && continue
        grep -Eq 'listen[^;]*:?8443' "$f" || continue
        hit=1
        mkdir -p "$bdir"
        local real; real="$(readlink -f "$f")"
        local c k
        c="$(grep -E '^\s*ssl_certificate\s' "$real" | head -n1 | awk '{print $2}' | tr -d ';')"
        k="$(grep -E '^\s*ssl_certificate_key\s' "$real" | head -n1 | awk '{print $2}' | tr -d ';')"
        if [ -z "$OLD_CERT" ] && [ -f "$c" ] && [ -f "$k" ] \
           && openssl x509 -in "$c" -noout -subject 2>/dev/null | grep -q "$DOMAIN_VAL"; then
            OLD_CERT="$c"; OLD_KEY="$k"
        fi
        cp -a "$real" "$bdir/"
        rm -f "$f"
        echo "  🧹 පරණ :8443 nginx config අයින් කළා: $f (backup: $bdir)"
    done
    [ "$hit" -eq 1 ] || echo "  ℹ️ පරණ :8443 nginx config නෑ."
    return 0
}

setup_nginx_ssl() {
    local DOMAIN_VAL="$1"
    preflight_ports
    adopt_old_nginx
    local LE_DIR="/etc/letsencrypt/live/$DOMAIN_VAL"
    local SS_DIR="/etc/ssl/vnet"
    local email_args=(--register-unsafely-without-email)

    if [ -n "${CERTBOT_EMAIL:-}" ]; then
        email_args=(--email "$CERTBOT_EMAIL")
    elif [ ! -f "$LE_DIR/fullchain.pem" ]; then
        read -r -p "  Let's Encrypt email (expiry notices) (Enter = skip): " LE_EMAIL
        if [ -n "$LE_EMAIL" ]; then email_args=(--email "$LE_EMAIL"); fi
    fi

    if [ -f "$SITE_FILE" ]; then cp -f "$SITE_FILE" "$SITE_FILE.bak"; fi
    write_proxy_snippet
    ln -sf "$SITE_FILE" /etc/nginx/sites-enabled/${SERVICE_NAME}
    rm -f /etc/nginx/sites-enabled/default

    # Step 1: HTTP :80 (site එක + certbot challenge)
    write_nginx_http "$DOMAIN_VAL"
    nginx_apply

    # DNS check (Cloudflare proxy නම් වෙනස් IP එකක් එන එක සාමාන්‍යයි)
    local dns_ips my_ip
    dns_ips="$(dig +short A "$DOMAIN_VAL" | tr '\n' ' ')"
    my_ip="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
    if [ -z "$dns_ips" ]; then
        echo "  ⚠ $DOMAIN_VAL සඳහා A record එකක් නෑ - Let's Encrypt fail වෙයි."
    elif [ -n "$my_ip" ] && [[ "$dns_ips" != *"$my_ip"* ]]; then
        echo "  ℹ️ DNS -> $dns_ips | server -> $my_ip (Cloudflare proxy නම් ok)"
    fi

    # Step 2: cert. LE cert එක තියෙනවා නම් / ඒක නැතුව පරණ nginx cert එක තියෙනවා නම් ඒක පාවිච්චි කරනවා.
    if [ ! -f "$LE_DIR/fullchain.pem" ] && [ -n "$OLD_CERT" ]; then
        echo "  ✅ පරණ cert එකම පාවිච්චි කරනවා: $OLD_CERT"
        write_nginx_ssl "$DOMAIN_VAL" "$OLD_CERT" "$OLD_KEY"
    elif certbot certonly --nginx -d "$DOMAIN_VAL" --non-interactive --agree-tos \
            --keep-until-expiring "${email_args[@]}" --deploy-hook "systemctl reload nginx"; then
        echo "  ✅ Let's Encrypt certificate ready."
        write_nginx_ssl "$DOMAIN_VAL" "$LE_DIR/fullchain.pem" "$LE_DIR/privkey.pem"
        systemctl enable --now certbot.timer >/dev/null 2>&1 || echo "  ⚠ certbot.timer නෑ - 'certbot renew' cron එකක් දාන්න."
    else
        echo "  ⚠ Certbot fail වුණා (port 80 open ද? DNS හරිද?)."
        echo "  ⚠ Self-signed cert එකක් දානවා. Cloudflare SSL mode = 'Full' (not Strict) කරන්න."
        mkdir -p "$SS_DIR"
        [ -f "$SS_DIR/key.pem" ] || openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
            -keyout "$SS_DIR/key.pem" -out "$SS_DIR/cert.pem" -subj "/CN=$DOMAIN_VAL" 2>/dev/null
        write_nginx_ssl "$DOMAIN_VAL" "$SS_DIR/cert.pem" "$SS_DIR/key.pem"
    fi
    nginx_apply
    setup_firewall
    echo "  → Verify: https://$DOMAIN_VAL"
    local code; code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 --resolve "$DOMAIN_VAL:443:127.0.0.1" "https://$DOMAIN_VAL/" || true)"
    echo "     nginx:443 -> app HTTP $code  ($(ss -tlnH 'sport = :443' | wc -l) listener)"
}

# ─────────────────────────────────────────────
# CLOUDFLARE CDN WORKER  (B2 private bucket -> Worker -> player)
# ─────────────────────────────────────────────
# ── Cloudflare API layer (token -> account -> zone -> DNS -> settings -> purge) ──
# Every call is non-fatal: a missing permission prints an actionable hint and the
# installer continues with a manual fallback instead of aborting under `set -e`.

cf_perm_hint() {   # $1 context (details come from the last cf_req via temp files)
    local ctx="${1:-api}" code body msg
    code="$(cat "$CF_ERR_HTTP" 2>/dev/null || echo 0)"
    body="$(cat "$CF_ERR_BODY" 2>/dev/null || echo '')"
    msg="$(printf '%s' "$body" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null || true)"
    echo "  ❌ Cloudflare $ctx fail (HTTP $code${msg:+: $msg})." >&2
    case "$ctx" in
        verify)     echo "     → Token invalid/expired. New token: dash.cloudflare.com/profile/api-tokens" >&2 ;;
        zones)      echo "     → Grant Zone:Read (Include → Zone → Zone → Read)." >&2 ;;
        dns)        echo "     → Grant Zone:DNS:Edit (Include → Zone → DNS → Edit)." >&2 ;;
        settings)   echo "     → Grant Zone:Settings:Edit (Include → Zone → Zone Settings → Edit)." >&2 ;;
        purge)      echo "     → Grant Cache Purge:Purge (Include → Zone → Cache Purge → Purge)." >&2 ;;
        accounts)   echo "     → Grant Account:Account Settings:Read, or set CLOUDFLARE_ACCOUNT_ID in .env." >&2 ;;
        workers)    echo "     → Grant Account:Workers Scripts:Edit." >&2 ;;
        workersdev) echo "     → Grant Account:Workers Scripts:Edit (workers.dev subdomain read)." >&2 ;;
        kv)         echo "     → Grant Account:Workers KV Storage:Edit." >&2 ;;
        *)          echo "     → Check token permissions: dash.cloudflare.com/profile/api-tokens" >&2 ;;
    esac
    echo "     Full set: Zone:Read, Zone:DNS:Edit, Zone:Settings:Edit, Cache Purge:Purge," >&2
    echo "               Account:Workers Scripts:Edit, Account:Workers KV Storage:Edit" >&2
    return 0
}

cf_req() {   # cf_req METHOD path [json] -> prints body; sets CF_HTTP / CF_BODY; rc = API success
    local method="$1" path="$2" data="${3:-}" out code body rc=0 ok=0
    local -a a=(-sS --max-time 25 -X "$method" -H "Authorization: Bearer $CF_TOKEN" \
                -H "Content-Type: application/json" -w '\n%{http_code}')
    [ -n "$data" ] && a+=(--data "$data")
    out="$(curl "${a[@]}" "https://api.cloudflare.com/client/v4/$path" 2>/dev/null)" || rc=$?
    code="$(printf '%s\n' "$out" | tail -n1 | tr -d '[:space:]')"
    body="$(printf '%s\n' "$out" | sed '$d')"
    CF_HTTP="$code"; CF_BODY="$body"
    # subshell-safe: callers often run `x=$(cf_req ...)`, so persist details on disk
    printf '%s' "$code" > "$CF_ERR_HTTP"
    printf '%s' "$body" > "$CF_ERR_BODY"
    if [ "$rc" -eq 0 ] && [[ "$code" =~ ^2[0-9][0-9]$ ]] \
       && [ "$(printf '%s' "$body" | jq -r '.success // false' 2>/dev/null || echo false)" == "true" ]; then
        ok=1
    fi
    printf '%s' "$body"
    [ "$ok" -eq 1 ]
}

cf_api()  { cf_req GET "$@"; }
cf_post() { cf_req POST "$1" "${2:-}"; }
cf_patch(){ cf_req PATCH "$1" "${2:-}"; }

cdn_host_from_env() {
    local b; b="$(get_env CDN_BASE_URL)"; b="${b#*://}"
    printf '%s' "${b%%/*}"
}

detect_public_ip() {
    local ip="" url
    for url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
        ip="$(curl -4 -fsS --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] \
           && printf '%s' "$ip" | awk -F. '$1<=255 && $2<=255 && $3<=255 && $4<=255 {exit 0} {exit 1}'; then
            printf '%s' "$ip"; return 0
        fi
        ip=""
    done
    return 1
}

ask_origin_ip() {   # explicit confirm/enter; Enter keeps detected/stored value
    local detected cur ans
    detected="$(detect_public_ip || true)"
    cur="$(get_env ORIGIN_IP)"; cur="${cur:-$detected}"
    echo "  ℹ️ Detected public IPv4: ${detected:-not detected}"
    read -r -p "  VPS / origin IPv4 [${cur:-<enter IP>}]: " ans || ans=""
    ans="${ans:-$cur}"
    if ! [[ "$ans" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] \
       || ! printf '%s' "$ans" | awk -F. '$1<=255 && $2<=255 && $3<=255 && $4<=255 {exit 0} {exit 1}'; then
        echo "  ❌ Invalid IPv4 - DNS records unchanged."; return 1
    fi
    if [ "$(get_env ORIGIN_IP)" != "$ans" ]; then set_env ORIGIN_IP "$ans"; fi
    ORIGIN_IP="$ans"
    echo "  ✅ Origin IP = $ans"
    return 0
}

cf_hex32() {   # $1 -> 0 only for a clean 32-character hex id (Cloudflare account / KV namespace)
    [[ "${1:-}" =~ ^[a-fA-F0-9]{32}$ ]]
}

cf_sanitize_account_env() {   # drop malformed (raw JSON / truncated) account id from .env
    local cur
    cur="$(get_env CLOUDFLARE_ACCOUNT_ID)"
    if [ -n "$cur" ] && ! cf_hex32 "$cur"; then
        echo "  ⚠ .env CLOUDFLARE_ACCOUNT_ID එක වැරදි format එකක් (JSON හෝ truncated) - මකනවා."
        set_env CLOUDFLARE_ACCOUNT_ID ""
    fi
}

cf_account_rows() {   # $1 = /accounts JSON -> "id<TAB>name" lines, valid ids only
    local json="$1" out="" rows=""
    if command -v jq >/dev/null 2>&1; then
        out="$(printf '%s' "$json" | jq -r '.result[]? | select(.id != null) | "\(.id)\t\(.name // "")"' 2>/dev/null || true)"
    fi
    if [ -z "$out" ] && command -v python3 >/dev/null 2>&1; then
        out="$(printf '%s' "$json" | python3 -c 'import sys, json
try:
    for a in (json.load(sys.stdin).get("result") or []):
        i = str(a.get("id") or "")
        if len(i) == 32:
            print(i + "\t" + str(a.get("name") or ""))
except Exception:
    pass' 2>/dev/null || true)"
    fi
    local id name
    while IFS=$'\t' read -r id name; do
        cf_hex32 "$id" || continue
        rows+="$id"$'\t'"${name:-}"$'\n'
    done <<< "$out"
    printf '%s' "$rows"
}

cf_init() {   # idempotent: token -> verify -> account. return 0 ok / 1 invalid / 2 skipped
    local account_name=""
    if [ "$CF_INIT_DONE" -eq 1 ]; then
        [ -n "$CF_TOKEN" ] && return 0
        CF_TOKEN="$(get_env CLOUDFLARE_API_TOKEN)"
        [ -n "$CF_TOKEN" ] && return 0
    fi
    CF_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
    [ -n "$CF_TOKEN" ] || CF_TOKEN="$(get_env CLOUDFLARE_API_TOKEN)"
    if [ -z "$CF_TOKEN" ]; then
        echo "  ℹ️ Cloudflare API: dash.cloudflare.com/profile/api-tokens"
        echo "     Permissions: Zone:Read, Zone:DNS:Edit, Zone:Settings:Edit, Cache Purge:Purge,"
        echo "                  Account:Workers Scripts:Edit, Account:Workers KV Storage:Edit"
        read -r -s -p "  Cloudflare API token (Enter = skip Cloudflare automation): " CF_TOKEN || CF_TOKEN=""
        echo ""
        [ -n "$CF_TOKEN" ] && set_env CLOUDFLARE_API_TOKEN "$CF_TOKEN"
    fi
    if [ -z "$CF_TOKEN" ]; then
        echo "  ⏭ Cloudflare automation skipped. Manual: DNS A -> VPS IP, SSL mode = Full."
        return 2
    fi
    if [ "$(get_env CLOUDFLARE_API_TOKEN)" != "$CF_TOKEN" ]; then set_env CLOUDFLARE_API_TOKEN "$CF_TOKEN"; fi
    if ! cf_req GET user/tokens/verify >/dev/null; then
        cf_perm_hint verify "$CF_HTTP" "$CF_BODY"
        CF_TOKEN=""
        return 1
    fi
    echo "  ✅ Cloudflare token verified."

    cf_sanitize_account_env
    CF_ACCOUNT="${CLOUDFLARE_ACCOUNT_ID:-}"
    [ -n "$CF_ACCOUNT" ] || CF_ACCOUNT="$(get_env CLOUDFLARE_ACCOUNT_ID)"
    cf_hex32 "$CF_ACCOUNT" || CF_ACCOUNT=""
    if [ -z "$CF_ACCOUNT" ]; then
        local lst rows n id name
        if lst="$(cf_req GET accounts)"; then
            rows="$(cf_account_rows "$lst")"
            n="$(printf '%s\n' "$rows" | grep -c . || true)"
            if [ "$n" -eq 1 ]; then
                CF_ACCOUNT="${rows%%$'\t'*}"
                account_name="${rows#*$'\t'}"; account_name="${account_name%$'\n'}"
            elif [ "$n" -gt 1 ]; then
                echo "  Cloudflare accounts:"
                while IFS=$'\t' read -r id name; do
                    [ -n "$id" ] || continue
                    printf '     %s  %s\n' "$id" "${name:-}"
                done <<< "$rows"
                read -r -p "  Cloudflare Account ID (from list above): " CF_ACCOUNT || CF_ACCOUNT=""
            fi
        else
            cf_perm_hint accounts "$CF_HTTP" "$CF_BODY"
            echo "     → Set CLOUDFLARE_ACCOUNT_ID in .env (Menu 4) to continue."
        fi
        if [ -n "$CF_ACCOUNT" ] && ! cf_hex32 "$CF_ACCOUNT"; then
            echo "  ⚠ Account ID එක වැරදි format එකක් - ignore කළා (32-char hex ඕනේ)."
            CF_ACCOUNT=""
        fi
    fi
    if [ -n "$CF_ACCOUNT" ]; then
        set_env CLOUDFLARE_ACCOUNT_ID "$CF_ACCOUNT"
        printf '  ✅ Cloudflare account: %s%s\n' "$CF_ACCOUNT" "${account_name:+ ($account_name)}"
        echo "  ✅ Account ID .env එකට save කළා."
    else
        echo "  ⚠ Account ID නෑ - KV / workers.dev auto-detect සීමා වෙනවා."
    fi
    CF_INIT_DONE=1
    return 0
}

cf_resolve_zone() {   # $1 hostname  $2 output-variable name
    local host="$1" outvar="$2" root body="" id=""
    root="$(printf '%s' "$host" | awk -F. 'NF>=2 {print $(NF-1) "." $NF}')"
    if [ -n "$root" ] && body="$(cf_req GET "zones?name=$root&per_page=50")"; then
        id="$(printf '%s' "$body" | jq -r --arg r "$root" '.result[]? | select(.name==$r) | .id' 2>/dev/null | head -n1)"
    else
        cf_perm_hint zones "$CF_HTTP" "$CF_BODY"
    fi
    if [ -z "$id" ]; then
        echo "  ⚠ Zone '$root' Cloudflare account එකේ හොයාගන්න බැරි වුණා (domain එක add කරලාද?)."
        read -r -p "  Zone ID (Enter = skip zone automation): " id || id=""
    fi
    printf -v "$outvar" '%s' "$id"
    [ -n "$id" ]
}

cf_ensure_a_record() {   # $1 zone $2 host $3 ip $4 proxied(0|1) [$5 createonly]
    local zone="$1" host="$2" ip="$3" prox="$4" only="${5:-0}" body="" id="" content="" p="" want data
    [ -n "$zone" ] || { echo "  ⚠ $host: zone ID නෑ - DNS skip."; return 1; }
    if ! body="$(cf_req GET "zones/$zone/dns_records?name=$host&type=A&per_page=100")"; then
        cf_perm_hint dns "$CF_HTTP" "$CF_BODY"
        echo "     → Manual: Cloudflare DNS → A $host → $ip (proxied) දාන්න."
        return 1
    fi
    id="$(printf '%s' "$body" | jq -r --arg h "$host" '.result[]? | select(.name==$h and .type=="A") | .id' 2>/dev/null | head -n1)"
    content="$(printf '%s' "$body" | jq -r --arg h "$host" '.result[]? | select(.name==$h and .type=="A") | .content' 2>/dev/null | head -n1)"
    p="$(printf '%s' "$body" | jq -r --arg h "$host" '.result[]? | select(.name==$h and .type=="A") | .proxied' 2>/dev/null | head -n1)"
    [ "$p" == "true" ] && p=1 || p=0
    if [ -n "$id" ]; then
        if [ "$only" == "1" ]; then
            echo "  ✅ DNS $host දැනටමත් තියෙනවා (Worker-managed) - වෙනස් කළේ නෑ."
            return 0
        fi
        if [ "$content" == "$ip" ] && [ "$p" == "$prox" ]; then
            echo "  ✅ DNS $host -> $ip (proxied=$prox) unchanged"
            return 0
        fi
    fi
    [ "$prox" == "1" ] && want=true || want=false
    if [ -n "$id" ]; then
        data="$(jq -nc --arg c "$ip" --argjson v "$want" '{content:$c, proxied:$v, ttl:1}')"
        if cf_patch "zones/$zone/dns_records/$id" "$data" >/dev/null; then
            echo "  ✅ DNS $host -> $ip (proxied=$prox) updated"; return 0
        fi
    else
        data="$(jq -nc --arg n "$host" --arg c "$ip" --argjson v "$want" '{type:"A", name:$n, content:$c, ttl:1, proxied:$v}')"
        if cf_post "zones/$zone/dns_records" "$data" >/dev/null; then
            echo "  ✅ DNS $host -> $ip (proxied=$prox) created"; return 0
        fi
    fi
    cf_perm_hint dns "$CF_HTTP" "$CF_BODY"
    echo "     → Manual: Cloudflare DNS → A $host → $ip (proxied=$want)."
    return 1
}

cf_zone_settings() {   # $1 zone  $2 domain
    local zone="$1" dom="$2" cert="/etc/letsencrypt/live/$2/fullchain.pem" ssl="full" pair key val data
    if [ -f "$cert" ] && openssl x509 -in "$cert" -noout -checkend 604800 >/dev/null 2>&1; then ssl="strict"; fi
    echo "  ℹ️ Cloudflare SSL mode = $ssl"
    for pair in "ssl:$ssl" "always_use_https:on" "min_tls_version:1.2"; do
        key="${pair%%:*}"; val="${pair#*:}"
        data="$(jq -nc --arg v "$val" '{value:$v}')"
        if cf_patch "zones/$zone/settings/$key" "$data" >/dev/null; then
            echo "  ✅ Zone setting $key = $val"
        else
            cf_perm_hint settings "$CF_HTTP" "$CF_BODY"
            echo "     → Manual: Cloudflare → SSL/TLS → $key = $val"
        fi
    done
    return 0
}

cf_purge_cache() {   # $1 zone (optional)
    [ -n "${1:-}" ] || return 0
    if cf_post "zones/$1/purge_cache" '{"purge_everything":true}' >/dev/null; then
        echo "  ✅ Cloudflare cache purged ($1)"
    else
        cf_perm_hint purge "$CF_HTTP" "$CF_BODY"
        echo "     → Manual: Cloudflare → Caching → Configuration → Purge Everything."
    fi
    return 0
}

cloudflare_setup() {   # $1 domain  $2 cdn-host  (idempotent, never fatal)
    local dom="$1" cdn="${2:-}" rc=0 zsite="" zcdn=""
    cf_init || rc=$?
    case "$rc" in
        0) ;;
        2) return 0 ;;
        *) echo "  ⚠ Cloudflare API එක ස්වයංක්‍රීයව සෙට් කරන්න බැරි වුණා - manual fallback."; return 0 ;;
    esac

    if ! ask_origin_ip; then echo "  ⚠ Origin IP නෑ - DNS වෙනස් කළේ නෑ."; else
        if cf_resolve_zone "$dom" zsite; then
            set_env CF_ZONE_ID "$zsite"
            echo "  ✅ Site zone: $zsite ($dom)"
            cf_zone_settings "$zsite" "$dom"
            cf_ensure_a_record "$zsite" "$dom" "$ORIGIN_IP" 1 || true
        else
            echo "  ⚠ $dom zone නෑ - DNS/SSL manual කරන්න."
        fi
        # CDN custom domain: Wrangler එක DNS record එක manage කරනවා. Deploy එකෙන් පස්සේ
        # record එකක් නැත්නම් විතරක් proxied A fallback එකක් දානවා (deploy_cdn_worker එකෙන්).
        if [ -n "$cdn" ] && [ "$(get_env CF_WORKER_ROUTES)" != "0" ] \
           && cf_resolve_zone "$cdn" zcdn; then
            set_env CF_CDN_ZONE_ID "$zcdn"
            echo "  ✅ CDN zone: $zcdn ($cdn)"
        fi
    fi
    return 0
}

cf_kv_rows() {   # $1 = KV namespaces JSON -> "id<TAB>title" lines, valid ids only
    local json="$1" out="" rows="" id title
    if command -v jq >/dev/null 2>&1; then
        out="$(printf '%s' "$json" | jq -r '.result[]? | select(.id != null) | "\(.id)\t\(.title // "")"' 2>/dev/null || true)"
    fi
    if [ -z "$out" ] && command -v python3 >/dev/null 2>&1; then
        out="$(printf '%s' "$json" | python3 -c 'import sys, json
try:
    for a in (json.load(sys.stdin).get("result") or []):
        i = str(a.get("id") or "")
        if len(i) == 32:
            print(i + "\t" + str(a.get("title") or ""))
except Exception:
    pass' 2>/dev/null || true)"
    fi
    while IFS=$'\t' read -r id title; do
        cf_hex32 "$id" || continue
        rows+="$id"$'\t'"${title:-}"$'\n'
    done <<< "$out"
    printf '%s' "$rows"
}

cf_kv_find_id() {   # $1 = KV JSON, $2.. = accepted titles -> first matching valid id
    local json="$1"; shift
    local rows id title t
    rows="$(cf_kv_rows "$json")"
    for t in "$@"; do
        while IFS=$'\t' read -r id title; do
            [ -n "$id" ] || continue
            [ "$title" == "$t" ] && { printf '%s' "$id"; return 0; }
        done <<< "$rows"
    done
    return 1
}

# RATE_LIMIT KV namespace: existing wrangler.toml -> .env -> Cloudflare API list/create -> prompt
resolve_kv_id() {   # $1 = account id (may be empty)
    local acct="${1:-}" id="" title="$WORKER_NAME-rate-limit" body="" page=1 total=1
    KV_ID=""
    if [ -f "$CDN_DIR/wrangler.toml" ]; then
        id="$(sed -nE 's/^[[:space:]]*id[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$CDN_DIR/wrangler.toml" | head -n1)"
    fi
    if [ -z "$id" ]; then id="$(get_env CF_KV_NAMESPACE_ID)"; fi
    if [ -z "$id" ]; then id="$(get_env RATE_LIMIT_KV_ID)"; fi
    cf_hex32 "$id" || id=""
    if [ -z "$id" ] && ! cf_hex32 "$acct"; then
        echo "  ⚠ Account ID එක වැරදියි (32-char hex ඕනේ) - KV auto-detect skip."
        acct=""
    fi
    if [ -z "$id" ] && [ -n "$acct" ]; then
        local matched=0
        while [ "$page" -le "$total" ]; do
            if ! body="$(cf_req GET "accounts/$acct/storage/kv/namespaces?per_page=100&page=$page")"; then
                cf_perm_hint kv "$CF_HTTP" "$CF_BODY"
                break
            fi
            if id="$(cf_kv_find_id "$body" "$title" RATE_LIMIT)"; then
                matched=1
                break
            fi
            total="$(printf '%s' "$body" | jq -r '.result_info.total_pages // 1' 2>/dev/null || echo 1)"
            case "$total" in ''|*[!0-9]*) total=1 ;; esac
            [ "$total" -gt 100 ] && total=100
            page=$((page + 1))
        done
        if [ "$matched" -eq 1 ]; then
            echo "  ✅ RATE_LIMIT KV namespace හම්බුණා: $id"
        else
            if body="$(cf_req POST "accounts/$acct/storage/kv/namespaces" "{\"title\":\"$title\"}")"; then
                id="$(printf '%s' "$body" | jq -r '.result.id // empty' 2>/dev/null || true)"
                cf_hex32 "$id" || id=""
                [ -n "$id" ] && echo "  ✅ KV namespace created: $title ($id)"
            else
                # cf_req ran in a subshell ($( )): read persisted details, not lost globals
                local err_http err_body
                err_http="$(cat "$CF_ERR_HTTP" 2>/dev/null || echo 0)"
                err_body="$(cat "$CF_ERR_BODY" 2>/dev/null || echo '')"
                if [ "$err_http" == "400" ] && printf '%s' "$err_body" | grep -qi 'already exists'; then
                    echo "  ℹ KV namespace එක දැනටමත් තියෙනවා - නැවත හොයනවා..."
                    page=1; total=1; matched=0
                    while [ "$page" -le "$total" ]; do
                        body="$(cf_req GET "accounts/$acct/storage/kv/namespaces?per_page=100&page=$page")" || break
                        if id="$(cf_kv_find_id "$body" "$title" RATE_LIMIT)"; then matched=1; break; fi
                        total="$(printf '%s' "$body" | jq -r '.result_info.total_pages // 1' 2>/dev/null || echo 1)"
                        case "$total" in ''|*[!0-9]*) total=1 ;; esac
                        [ "$total" -gt 100 ] && total=100
                        page=$((page + 1))
                    done
                else
                    cf_perm_hint kv "$CF_HTTP" "$CF_BODY"
                fi
            fi
        fi
    fi
    if [ -z "$id" ]; then
        echo "  ⚠ RATE_LIMIT KV namespace ID auto-detect කරගන්න බැරි වුණා."
        read -r -p "  KV namespace ID (Enter = KV binding නැතුව deploy): " id || id=""
    fi
    cf_hex32 "$id" || { echo "  ⚠ KV ID එක වැරදි format එකක් - binding නැතුව deploy කරනවා."; id=""; }
    KV_ID="$id"
    if [ -n "$KV_ID" ]; then
        set_env CF_KV_NAMESPACE_ID "$KV_ID"
        set_env RATE_LIMIT_KV_ID "$KV_ID"
        echo "  ✅ RATE_LIMIT KV: $KV_ID"
    else
        echo "  ⚠ KV binding නැතුව deploy කරනවා (Turnstile download rate-limit off)."
    fi
    return 0
}

ensure_node() {   # wrangler + online embed sidecar ට Node 20+ ඕනේ
    local v=0
    if command -v node >/dev/null 2>&1; then
        v="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
    fi
    if [ "$v" -lt 20 ]; then
        echo "  → Node.js 22 (NodeSource) install කරනවා (wrangler / online embed)..." >&2
        curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null || return 1
        apt-get install -y -qq nodejs || return 1
    fi
    command -v npx >/dev/null 2>&1 || { echo "  ❌ npx නෑ." >&2; return 1; }
    return 0
}

ensure_chrome() {   # online embed sidecar capture needs headless Chrome/Chromium/Edge
    local c arch deb
    for c in /usr/bin/google-chrome /usr/bin/google-chrome-stable /usr/bin/chromium /usr/bin/chromium-browser \
             /usr/bin/microsoft-edge /usr/bin/microsoft-edge-stable; do
        if [ -x "$c" ]; then echo "  ✅ Headless browser: $c"; return 0; fi
    done
    arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
    echo "  → Headless Chrome install කරනවා (online embed capture)..."
    if [ "$arch" == "amd64" ]; then
        deb="/tmp/google-chrome-stable_current_amd64.deb"
        if curl -fsSL --retry 3 --max-time 180 -o "$deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb; then
            if apt-get install -y -qq "$deb" >/dev/null 2>&1 \
                || { dpkg -i "$deb" >/dev/null 2>&1 && apt-get -f install -y -qq >/dev/null 2>&1; }; then
                rm -f "$deb"
                for c in /usr/bin/google-chrome /usr/bin/google-chrome-stable; do
                    if [ -x "$c" ]; then echo "  ✅ Headless browser: $c"; return 0; fi
                done
            fi
        fi
        rm -f "$deb"
    fi
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq --no-install-recommends chromium >/dev/null 2>&1 \
        || apt-get install -y -qq --no-install-recommends chromium-browser >/dev/null 2>&1 || true
    for c in /usr/bin/chromium /usr/bin/chromium-browser /usr/bin/google-chrome /usr/bin/google-chrome-stable \
             /usr/bin/microsoft-edge /usr/bin/microsoft-edge-stable; do
        if [ -x "$c" ]; then echo "  ✅ Headless browser: $c"; return 0; fi
    done
    echo "  ⚠ Chrome/Chromium install fail - online embed capture වැඩ නොකරයි (manual: apt install chromium)." >&2
    return 1
}

deploy_online_embed() {
    # Optional loopback relay sidecar for the Andromeda-only online embed fallback.
    # Lives outside $WORK_DIR (/opt/vnet-online-embed) so app rsync --delete never wipes node_modules.
    # Non-fatal: a sidecar problem must never abort or roll back the main site deployment.
    local unit="/etc/systemd/system/${EMBED_SERVICE_NAME}.service"
    local url secret port src="" cand f node_bin ttl idle_ttl idle max_sessions ping_body sidecar_ver sidecar_max tmp_env lock_hash old_hash
    local cands=() ok=0 i
    url="$(get_env EMBED_SIDECAR_URL)"; url="${url%/}"
    if [ -z "$url" ]; then
        if [ -f "$unit" ]; then
            echo "  → Online embed sidecar disabled - stopping/removing $EMBED_SERVICE_NAME..."
            systemctl stop "$EMBED_SERVICE_NAME" >/dev/null 2>&1 || true
            systemctl disable "$EMBED_SERVICE_NAME" >/dev/null 2>&1 || true
            rm -f "$unit"
            systemctl daemon-reload >/dev/null 2>&1 || true
        fi
        return 0
    fi
    if [[ ! "$url" =~ ^http://(127\.0\.0\.1|localhost):([0-9]{2,5})$ ]]; then
        echo "  ⚠ EMBED_SIDECAR_URL loopback http URL එකක් නෙවෙයි ($url) - sidecar deploy skip."
        return 0
    fi
    port=$((10#${BASH_REMATCH[2]})) 2>/dev/null || port=0
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        echo "  ⚠ EMBED_SIDECAR_URL port එක වැරදියි ($url) - sidecar deploy skip."
        return 0
    fi
    if [ -n "$SRC" ]; then cands+=("$SRC/stream-helper"); fi
    cands+=("$WORK_DIR/stream-helper" "$SCRIPT_DIR/stream-helper")
    for cand in "${cands[@]}"; do
        if [ -f "$cand/online-embed-server.js" ] && [ -f "$cand/vidly-source.js" ] \
           && [ -f "$cand/vidfast-source.js" ] && [ -f "$cand/package.json" ] && [ -f "$cand/package-lock.json" ]; then
            src="$cand"; break
        fi
    done
    if [ -z "$src" ]; then
        echo "  ⚠ stream-helper/ source හමු නොවුණා - online embed sidecar deploy skip."
        return 0
    fi
    echo "  → Online embed sidecar ($EMBED_SERVICE_NAME -> http://127.0.0.1:$port)..."
    if ! id "$RUN_USER" >/dev/null 2>&1; then
        useradd --system --home-dir "$WORK_DIR" --shell /usr/sbin/nologin "$RUN_USER" 2>/dev/null || true
    fi
    if ! ensure_node; then
        echo "  ⚠ Node.js 20+ නෑ - online embed sidecar deploy skip."
        return 0
    fi
    node_bin="$(command -v node || true)"
    if [ -z "$node_bin" ]; then
        echo "  ⚠ node binary හමු නොවුණා - online embed sidecar deploy skip."
        return 0
    fi
    ensure_chrome || true

    secret="$(get_env EMBED_SIDECAR_SECRET)"
    if [ -z "$secret" ] || [[ ! "$secret" =~ ^[A-Za-z0-9._~-]+$ ]]; then
        if [ -n "$secret" ]; then echo "  ⚠ EMBED_SIDECAR_SECRET unsafe characters - regenerating."; fi
        secret="$(openssl rand -hex 32)"
        set_env EMBED_SIDECAR_SECRET "$secret"
        echo "  🔑 EMBED_SIDECAR_SECRET auto-generated (Stream Bot + sidecar share it)."
    fi

    mkdir -p "$EMBED_DIR" "$EMBED_DIR/scripts"
    for f in online-embed-server.js vidly-source.js vidfast-source.js package.json package-lock.json; do
        install -m 644 "$src/$f" "$EMBED_DIR/$f" || { echo "  ⚠ $f copy fail - online embed sidecar deploy skip."; return 0; }
    done
    if [ -f "$src/README.md" ]; then install -m 644 "$src/README.md" "$EMBED_DIR/README.md" || true; fi
    if [ -f "$src/scripts/vnet-online-embed.service" ]; then
        install -m 644 "$src/scripts/vnet-online-embed.service" "$EMBED_DIR/scripts/vnet-online-embed.service" || true
    fi
    if ! node --check "$EMBED_DIR/online-embed-server.js" >/dev/null 2>&1; then
        echo "  ⚠ online-embed-server.js syntax check fail - online embed sidecar deploy skip."
        return 0
    fi
    if ! grep -q 'SESSION_IDLE_MS' "$EMBED_DIR/online-embed-server.js" 2>/dev/null; then
        echo "  ⚠ Deployed online-embed-server.js has no idle-session/eviction support (old release asset?)."
        echo "     Upload the rebuilt VNET_Movies.zip to the GitHub release and re-run Safe Update."
    fi

    lock_hash="$(sha256sum "$EMBED_DIR/package-lock.json" 2>/dev/null | awk '{print $1}')" || lock_hash=""
    old_hash="$(cat "$EMBED_DIR/.deps-lock.sha256" 2>/dev/null || true)"
    if [ ! -f "$EMBED_DIR/node_modules/ws/package.json" ] || [ -z "$lock_hash" ] || [ "$lock_hash" != "$old_hash" ]; then
        echo "    → npm ci --omit=dev (online embed runtime deps)..."
        if ( cd "$EMBED_DIR" && npm ci --omit=dev --no-audit --no-fund --ignore-scripts ) >/dev/null 2>&1; then
            if [ -n "$lock_hash" ]; then printf '%s\n' "$lock_hash" > "$EMBED_DIR/.deps-lock.sha256"; fi
            echo "    ✅ Sidecar dependencies ready."
        else
            echo "  ⚠ Sidecar npm ci fail - service restart skip (journalctl -u $EMBED_SERVICE_NAME)."
            return 0
        fi
    fi

    ttl="$(get_env EMBED_SESSION_TTL_SECONDS)"; [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=21600
    idle_ttl="$(get_env EMBED_SESSION_IDLE_SECONDS)"; [[ "$idle_ttl" =~ ^[0-9]+$ ]] || idle_ttl=900
    max_sessions="$(get_env EMBED_MAX_PUBLIC_SESSIONS)"; [[ "$max_sessions" =~ ^[0-9]+$ ]] || max_sessions=16
    if [ "$max_sessions" -lt 1 ]; then max_sessions=1; fi
    if [ "$max_sessions" -gt 128 ]; then max_sessions=128; fi
    idle="${EMBED_BROWSER_IDLE_MS:-60000}"; [[ "$idle" =~ ^[0-9]+$ ]] || idle=60000
    tmp_env="$(mktemp "$EMBED_DIR/.env.XXXXXX" 2>/dev/null || true)"
    if [ -z "$tmp_env" ]; then
        echo "  ⚠ $EMBED_ENV_FILE හදන්න බැරි වුණා - online embed sidecar deploy skip."
        return 0
    fi
    chmod 600 "$tmp_env" || true
    {
        printf 'EMBED_PORT=%s\n' "$port"
        printf 'EMBED_SECRET=%s\n' "$secret"
        printf 'EMBED_MAX_SESSIONS=%s\n' "$max_sessions"
        printf 'EMBED_SESSION_TTL_SECONDS=%s\n' "$ttl"
        printf 'EMBED_SESSION_IDLE_SECONDS=%s\n' "$idle_ttl"
        printf 'EMBED_BROWSER_IDLE_MS=%s\n' "$idle"
    } > "$tmp_env"
    chown "$RUN_USER:$RUN_USER" "$tmp_env" 2>/dev/null || true
    mv -f "$tmp_env" "$EMBED_ENV_FILE"
    chmod 600 "$EMBED_ENV_FILE" 2>/dev/null || true

    cat > "$unit" <<EOF
[Unit]
Description=VNET online embed sidecar (loopback relay)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$RUN_USER
Group=$RUN_USER
WorkingDirectory=$EMBED_DIR
Environment=HOME=$EMBED_DIR
Environment=NODE_ENV=production
EnvironmentFile=$EMBED_ENV_FILE
ExecStart=$node_bin $EMBED_DIR/online-embed-server.js
Restart=on-failure
RestartSec=3
KillSignal=SIGTERM
TimeoutStopSec=10
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    chown -R "$RUN_USER:$RUN_USER" "$EMBED_DIR" 2>/dev/null || true
    chmod 600 "$EMBED_ENV_FILE" 2>/dev/null || true
    chmod 755 "$EMBED_DIR" 2>/dev/null || true
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable "$EMBED_SERVICE_NAME" >/dev/null 2>&1 || true
    if ! systemctl restart "$EMBED_SERVICE_NAME"; then
        echo "  ⚠ $EMBED_SERVICE_NAME start fail (journalctl -u $EMBED_SERVICE_NAME -n 40)."
        return 0
    fi
    ping_body=""
    for i in $(seq 1 20); do
        ping_body="$(curl -fsS --max-time 2 -H "X-Embed-Secret: $secret" "http://127.0.0.1:$port/ping" 2>/dev/null || true)"
        if printf '%s' "$ping_body" | grep -q '"ok":true'; then
            ok=1; break
        fi
        sleep 1
    done
    if [ "$ok" -eq 1 ]; then
        echo "  ✅ $EMBED_SERVICE_NAME healthy (loopback http://127.0.0.1:$port, relay mode)."
        sidecar_ver="$(printf '%s' "$ping_body" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
        sidecar_max="$(printf '%s' "$ping_body" | sed -n 's/.*"maxSessions":\([0-9]*\).*/\1/p')"
        if [ -n "$sidecar_max" ] && [ "$sidecar_max" != "$max_sessions" ]; then
            echo "  ⚠ $EMBED_SERVICE_NAME reports maxSessions=$sidecar_max but EMBED_MAX_PUBLIC_SESSIONS=$max_sessions."
            echo "     Old sidecar code or stale $EMBED_ENV_FILE? Check: journalctl -u $EMBED_SERVICE_NAME -n 40"
        else
            echo "     sidecar v${sidecar_ver:-?} maxSessions=${sidecar_max:-?} idle=${idle_ttl}s"
        fi
    else
        echo "  ⚠ $EMBED_SERVICE_NAME health check fail - online embed fallback වැඩ නොකරයි."
        journalctl -u "$EMBED_SERVICE_NAME" -n 20 --no-pager 2>/dev/null | tail -n 20 || true
    fi
    return 0
}

# End-to-end test: B2 write -> /v meta + masked part + bare-URL 404 + bad token 403,
# then a /d bad-seal probe to prove the media route is deployed.
# exit: 0 = /v OK + media routes OK, 3 = /v failed, 4 = /v OK but media routes missing
verify_cdn() {
    local py="$WORK_DIR/venv/bin/python" base
    [ -x "$py" ] || { echo "  ⚠ venv නෑ - verify skip."; return 2; }
    base="$(get_env CDN_BASE_URL)"; base="${base%/}"
    echo "  → End-to-end test: $base"
    local rc=0
    env B2_ENDPOINT="$(get_env B2_ENDPOINT)" B2_KEY_ID="$(get_env B2_KEY_ID)" \
        B2_APP_KEY="$(get_env B2_APP_KEY)" B2_BUCKET="$(get_env B2_BUCKET)" \
        STREAM_SECRET="$(get_env STREAM_SECRET)" CDN_BASE="$base" \
        SITE_ORIGIN="https://$(get_env DOMAIN)" \
        "$py" - <<'PY' || rc=$?
import os, sys, time, hmac, hashlib, json, urllib.request, urllib.error
import boto3
from botocore.config import Config

E = os.environ
region = E["B2_ENDPOINT"].split("//", 1)[-1].split(".")[1]
kw = dict(signature_version="s3v4", retries={"max_attempts": 2})
try:   # B2 අලුත් boto3 default checksums අල්ලන්නේ නෑ
    cfg = Config(request_checksum_calculation="when_required",
                 response_checksum_validation="when_required", **kw)
except TypeError:
    cfg = Config(**kw)
s3 = boto3.client("s3", endpoint_url=E["B2_ENDPOINT"], region_name=region,
                  aws_access_key_id=E["B2_KEY_ID"], aws_secret_access_key=E["B2_APP_KEY"], config=cfg)
bucket, secret, base, origin = E["B2_BUCKET"], E["STREAM_SECRET"], E["CDN_BASE"], E["SITE_ORIGIN"]

slug, msg = "healthcheck", str(int(time.time()))
key = f"v/{slug}/{msg}"
body = os.urandom(4096)

def token(ttl=900):
    exp = int(time.time()) + ttl
    sig = hmac.new(secret.encode(), f"{slug}:{exp}".encode(), hashlib.sha256).hexdigest()
    return f"{exp}.{sig}"

def get(url, headers=None):
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 vnet-check", **(headers or {})})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status, r.read(), None
    except urllib.error.HTTPError as e:
        return e.code, e.read(), None
    except Exception as e:
        return 0, b"", e

def mask_key(tok):
    raw = (tok or "v").encode()
    return bytes(raw[i % len(raw)] for i in range(16))

def unmask(data, tok, offset):
    k = mask_key(tok)
    return bytes(b ^ k[(offset + i) % 16] for i, b in enumerate(data))

def cleanup():
    try:
        r = s3.list_object_versions(Bucket=bucket, Prefix=key)
        for v in r.get("Versions", []) + r.get("DeleteMarkers", []):
            if v["Key"] == key:
                s3.delete_object(Bucket=bucket, Key=key, VersionId=v["VersionId"])
    except Exception as e:
        print(f"  ⚠ test object cleanup fail: {e}")

try:
    s3.put_object(Bucket=bucket, Key=key, Body=body, ContentType="video/mp4")
except Exception as e:
    print(f"  ❌ B2 write fail (.env හි B2_ENDPOINT / B2_KEY_ID / B2_APP_KEY / B2_BUCKET බලන්න): {e}")
    sys.exit(2)
print("  ✅ B2 bucket write OK")

tok = token()
vurl = f"{base}/v/{slug}/{msg}"
st, data, err, fails = 0, b"", None, 0
for i in range(18):                       # custom domain DNS + cert propagate වෙන්න විනාඩි 2-3ක් යන්න පුළුවන්
    st, data, err = get(f"{vurl}?t={tok}&meta=1", {"Origin": origin})
    if st == 200:
        break
    if st in (403, 404):
        fails += 1
        if fails >= 4:
            break
    print(f"     … try {i + 1}: HTTP {st or 'no-connection'} {('(' + str(err)[:80] + ')') if err else ''}")
    time.sleep(10 if st not in (403, 404) else 5)

if st != 200:
    if st == 0:
        print(f"  ❌ CDN එකට connect වෙන්න බෑ: {err}")
        print("     • 'Name or service not known' -> DNS record නෑ (Worker custom domain bind වුණේ නෑ / zone Cloudflare එකේ නෑ)")
        print("     • SSL error -> hostname එක Universal SSL cover කරන්නේ නෑ (cdn.vnet.store පාවිච්චි කරන්න), නැත්නම් cert තාම හැදෙනවා")
    elif st == 403:
        print("  ❌ HTTP 403: Worker එකේ STREAM_SECRET එක .env එකේ එකට වඩා වෙනස්, නැත්නම් Origin allow-list (ALLOWED_ORIGINS) වැරදියි.")
    elif st == 404:
        print("  ❌ HTTP 404: Worker එකට B2 object එක කියවන්න බෑ -> Worker secrets B2_KEY_ID/B2_APP_KEY, B2_BUCKET/B2_HOST/B2_REGION බලන්න.")
    else:
        print(f"  ❌ HTTP {st}. Worker logs: cd /opt/vnet-cdn-worker && npx wrangler tail")
    cleanup()
    sys.exit(3)

try:
    meta = json.loads(data.decode())
except Exception:
    meta = {}
if meta.get("n") != len(body) or meta.get("c") != "mp4":
    print(f"  ❌ /v meta mismatch: {data[:120]!r}")
    cleanup()
    sys.exit(3)
print(f"  ✅ /v meta: n={meta.get('n')} c={meta.get('c')}")

st_bare, _, _ = get(f"{vurl}?t={tok}", {"Origin": origin})
ok_bare = st_bare == 404
print(("  ✅ " if ok_bare else "  ❌ ") + f"bare /v -> HTTP {st_bare} (404 වෙන්න ඕනේ)")

st_part, part, _ = get(f"{vurl}?t={tok}&part=1&o=0&n=100", {"Origin": origin})
ok_part = st_part in (200, 206) and len(part) == 100 and unmask(part, tok, 0) == body[:100]
print(("  ✅ " if ok_part else "  ❌ ") + f"masked part -> HTTP {st_part}, {len(part)} bytes, unmask match={ok_part}")

st_bad, _, _ = get(f"{vurl}?t=1.{'0' * 64}&meta=1", {"Origin": origin})
ok_bad = st_bad == 403
print(("  ✅ " if ok_bad else "  ❌ ") + f"bad token -> HTTP {st_bad} (403 වෙන්න ඕනේ)")

# /d with a valid token but a broken seal: 403 = route is deployed and rejecting bad seals.
st_d, _, _ = get(f"{base}/d/{slug}/{msg}?t={tok}&e=AAAA&meta=1", {"Origin": origin})
ok_media = st_d == 403
print(("  ✅ " if ok_media else "  ⚠ ") +
      f"/d -> HTTP {st_d} (bad seal -> 403 = media route deployed)")

cleanup()
if not (ok_bare and ok_part and ok_bad):
    sys.exit(3)
sys.exit(0 if ok_media else 4)
PY
    return "$rc"
}

# ── Worker deploy helpers (idempotent custom domain + honest status) ──
cf_worker_domain_rows() {   # $1 account id -> "id<TAB>hostname<TAB>service" (paginated)
    local acct="$1" body="" page=1 total=1 pages
    while [ "$page" -le "$total" ]; do
        if ! body="$(cf_req GET "accounts/$acct/workers/domains?per_page=100&page=$page")"; then
            cf_perm_hint workers "$CF_HTTP" "$CF_BODY"
            return 1
        fi
        printf '%s' "$body" | jq -r '.result[]? | [(.id // ""), (.hostname // ""), (.service // "")] | @tsv' 2>/dev/null || true
        pages="$(printf '%s' "$body" | jq -r '.result_info.total_pages // 1' 2>/dev/null || echo 1)"
        case "$pages" in ''|*[!0-9]*) pages=1 ;; esac
        [ "$pages" -gt 100 ] && pages=100
        total="$pages"
        page=$((page + 1))
    done
    return 0
}

worker_state_value() { sed -nE "s/^$1=(.*)$/\1/p" "$WORKER_STATE_FILE" 2>/dev/null | head -n1; }

worker_previous_name() {   # last name that was successfully deployed (from state file)
    local name
    name="$(worker_state_value WORKER_NAME)"
    [ "$name" != "$WORKER_NAME" ] && printf '%s' "$name"
}

cf_delete_stale_worker_domains() {   # $1 account id  $2 hostname to keep (empty = routes=0)
    # Idempotency: a route can only belong to one Worker. Remove a domain still bound
    # to the OLD worker name, any domain for the current host bound elsewhere, and
    # leftover domains from the current worker when switching to workers.dev.
    local acct="$1" keep="${2:-}" prev="${3:-$(worker_previous_name)}" rows="" id host svc drop removed=0
    [ -n "$acct" ] || return 0
    rows="$(cf_worker_domain_rows "$acct")" || return 0
    while IFS=$'\t' read -r id host svc; do
        [ -n "$id" ] || continue
        drop=0
        if [ -n "$prev" ] && [ "$svc" == "$prev" ]; then drop=1; fi
        if [ "$svc" == "$WORKER_NAME" ] && { [ -z "$keep" ] || [ "$host" != "$keep" ]; }; then drop=1; fi
        if [ -n "$keep" ] && [ "$host" == "$keep" ] && [ "$svc" != "$WORKER_NAME" ]; then drop=1; fi
        if [ "$drop" -eq 0 ]; then continue; fi
        if cf_req DELETE "accounts/$acct/workers/domains/$id" >/dev/null; then
            echo "  ✅ Removed stale Worker domain: $host (was: ${svc:-unknown})"
            removed=1
        else
            cf_perm_hint workers "$CF_HTTP" "$CF_BODY"
        fi
    done <<< "$rows"
    if [ "$removed" -eq 1 ]; then echo "  ℹ️ Stale custom domains cleaned (idempotent re-deploy)."; fi
    return 0
}

cf_delete_old_worker_script() {   # $1 account id  $2 old Worker name -> delete only after a successful new deploy
    local acct="$1" old="${2:-}" body=""
    [ -n "$acct" ] && [ -n "$old" ] && [ "$old" != "$WORKER_NAME" ] || return 0
    if body="$(cf_req DELETE "accounts/$acct/workers/scripts/$old")"; then
        echo "  ✅ Removed superseded Worker script: $old"
    else
        echo "  ⚠ Old Worker script '$old' still exists (manual: npx wrangler delete --name $old)."
        cf_perm_hint workers "$CF_HTTP" "$CF_BODY"
    fi
    return 0
}

worker_state_fail() {   # $1 deploy rc  $2 first error line -> keep the last known-good state visible
    local rc="$1" msg="${2:-}" tmp
    msg="${msg%%$'\n'*}"; msg="${msg:0:300}"
    tmp="${WORKER_STATE_FILE}.tmp.$$"
    mkdir -p "$CDN_DIR" 2>/dev/null || true
    if [ -f "$WORKER_STATE_FILE" ]; then
        grep -v -E '^(DEPLOYED|LAST_DEPLOY_RC|LAST_DEPLOY_ERROR|CHECKED_AT)=' "$WORKER_STATE_FILE" > "$tmp" 2>/dev/null || true
    else
        : > "$tmp"
    fi
    {
        printf 'DEPLOYED=0\n'
        printf 'LAST_DEPLOY_RC=%s\n' "$rc"
        printf 'LAST_DEPLOY_ERROR=%s\n' "$msg"
        printf 'CHECKED_AT=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date)"
    } >> "$tmp"
    mv -f "$tmp" "$WORKER_STATE_FILE" 2>/dev/null || true
    chmod 600 "$WORKER_STATE_FILE" 2>/dev/null || true
}

worker_toml_check() {   # $1 routes(0|1)  $2 cdn_host  $3 KV_ID -> 0 = config clean
    local routes="$1" host="$2" kv="$3" toml="$CDN_DIR/wrangler.toml" bad=0 url
    if [ ! -f "$toml" ]; then echo "  ❌ $toml නෑ."; return 1; fi
    url="$(get_env CDN_BASE_URL)"
    if [ -z "$WORKER_NAME" ] || ! [[ "$WORKER_NAME" =~ ^[A-Za-z0-9_-]+$ ]]; then
        echo "  ❌ WORKER_NAME එක වැරදියි: '${WORKER_NAME}'"; bad=1
    else
        grep -q "^name = \"$WORKER_NAME\"$" "$toml" || { echo "  ❌ wrangler.toml name එක වැරදියි ($WORKER_NAME)."; bad=1; }
    fi
    case "$routes" in
        0) if grep -q '^routes = ' "$toml"; then echo "  ❌ routes=0 උනත් wrangler.toml එකේ route එකක් තියෙනවා."; bad=1; fi
           [[ "$url" == *".workers.dev" ]] || echo "  ⚠ CDN_BASE_URL එක workers.dev URL එකක් නෙවෙයි: $url" ;;
        1) [ -n "$host" ] || { echo "  ❌ routes=1 නමුත් CDN host නෑ."; bad=1; }
           grep -q "^routes = \[{ pattern = \"$host\", custom_domain = true }\]$" "$toml" \
               || { echo "  ❌ wrangler.toml custom-domain route එක වැරදියි ($host)."; bad=1; } ;;
        *) echo "  ❌ CF_WORKER_ROUTES 0 හෝ 1 විය යුතුයි (දැන්: $routes)."; bad=1 ;;
    esac
    local key
    for key in CF_WORKER_ROUTES CDN_BASE_URL B2_BUCKET B2_HOST B2_REGION ALLOWED_ORIGINS \
               TURNSTILE_SITEKEY DL_PER_HOUR DL_URL_TTL DL_ALLOW_RANGE DL_MAX_SEGMENTS WORKER_MEDIA_UA; do
        grep -q "^$key = " "$toml" || { echo "  ❌ wrangler.toml එකේ $key නෑ."; bad=1; }
    done
    grep -q '^name = "STREAM_LIMITER"$' "$toml" \
        && grep -q '^class_name = "StreamLimiter"$' "$toml" \
        || { echo "  ❌ wrangler.toml එකේ STREAM_LIMITER Durable Object binding නෑ."; bad=1; }
    grep -q "^CF_WORKER_ROUTES = \"$routes\"$" "$toml" \
        || { echo "  ❌ wrangler.toml CF_WORKER_ROUTES එක .env එකත් එක්ක නොගැළපේ."; bad=1; }
    grep -q "^CDN_BASE_URL = \"$url\"$" "$toml" \
        || { echo "  ❌ wrangler.toml CDN_BASE_URL එක .env එකත් එක්ක නොගැළපේ."; bad=1; }
    if [ -n "$kv" ]; then
        if ! cf_hex32 "$kv"; then echo "  ❌ KV ID එක 32-char hex නෙවෙයි: $kv"; bad=1; fi
        grep -q '^binding = "RATE_LIMIT"$' "$toml" || { echo "  ❌ RATE_LIMIT KV binding නෑ."; bad=1; }
        grep -q "^id = \"$kv\"$" "$toml" || { echo "  ❌ wrangler.toml KV id එක වැරදියි."; bad=1; }
    else
        echo "  ⚠ RATE_LIMIT KV binding නෑ - Turnstile download rate-limit off වෙනවා."
    fi
    if [ -n "$CF_ACCOUNT" ]; then
        if ! cf_hex32 "$CF_ACCOUNT"; then
            echo "  ❌ CLOUDFLARE_ACCOUNT_ID එක 32-char hex නෙවෙයි - wrangler එකට දෙන්නේ නෑ."; bad=1
        else
            grep -q "^# CLOUDFLARE_ACCOUNT_ID = \"$CF_ACCOUNT\"$" "$toml" \
                || { echo "  ❌ wrangler.toml එකේ CLOUDFLARE_ACCOUNT_ID (env-overridden) සටහන නෑ."; bad=1; }
        fi
    fi
    if [ "$bad" -eq 0 ]; then
        echo "  ✅ Worker config preflight: name=$WORKER_NAME routes=$routes host=${host:-workers.dev} account=${CF_ACCOUNT:-auto} kv=${kv:-none} url=$url"
    else
        echo "  ❌ Worker config preflight failed ($bad issue(s)) - wrangler deploy කරන්නේ නෑ."
    fi
    [ "$bad" -eq 0 ]
}

worker_state_write() {   # $1 = verify_cdn rc (0/2/3/4)
    local prev; prev="$(worker_state_value WORKER_NAME)"
    [ "$prev" == "$WORKER_NAME" ] && prev=""
    mkdir -p "$CDN_DIR" 2>/dev/null || true
    {
        printf 'WORKER_NAME=%s\n' "$WORKER_NAME"
        printf 'PREVIOUS_WORKER_NAME=%s\n' "$prev"
        printf 'ROUTES=%s\n' "$(get_env CF_WORKER_ROUTES)"
        printf 'CDN_HOST=%s\n' "$(cdn_host_from_env)"
        printf 'CDN_BASE_URL=%s\n' "$(get_env CDN_BASE_URL)"
        printf 'CLOUDFLARE_ACCOUNT_ID=%s\n' "$CF_ACCOUNT"
        printf 'KV_ID=%s\n' "$KV_ID"
        printf 'DEPLOYED=%s\n' "$WORKER_DEPLOYED"
        printf 'WORKER_LIVE=%s\n' "$WORKER_LIVE"
        printf 'LAST_DEPLOY_RC=0\n'
        printf 'LAST_DEPLOY_ERROR=\n'
        printf 'VERIFIED_RC=%s\n' "$1"
        printf 'CHECKED_AT=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date)"
    } > "$WORKER_STATE_FILE" 2>/dev/null || true
    chmod 600 "$WORKER_STATE_FILE" 2>/dev/null || true
}

# return: 0 = deployed+verified (/v), 1 = failed, 2 = skipped
deploy_cdn_worker() {
    local k
    for k in B2_ENDPOINT B2_KEY_ID B2_APP_KEY B2_BUCKET CDN_BASE_URL STREAM_SECRET DOMAIN; do
        if [ -z "$(get_env "$k")" ]; then
            echo "  ⚠ .env හි $k නෑ -> CDN worker skip. (Menu 4 -> Menu 5)"
            return 2
        fi
    done
    check_cdn_host

    local cdn_host b2_host b2_region js="" routes
    b2_host="$(get_env B2_ENDPOINT)"; b2_host="${b2_host#*://}"; b2_host="${b2_host%%/*}"
    b2_region="$(sed -nE 's/^s3\.([^.]+)\.backblazeb2\.com$/\1/p' <<<"$b2_host")"
    if [ -z "$b2_region" ]; then
        echo "  ❌ B2_ENDPOINT ($b2_host) එකෙන් region එක ගන්න බෑ. (උදා: https://s3.us-east-005.backblazeb2.com)"
        return 1
    fi
    for k in "$WORK_DIR/cdn_worker.js" "$SCRIPT_DIR/cdn_worker.js"; do
        if [ -f "$k" ]; then js="$k"; break; fi
    done
    if [ -z "$js" ]; then echo "  ❌ cdn_worker.js නෑ (release එකේ හෝ install.sh ළඟ දාන්න)."; return 1; fi

    # ── Cloudflare token / account (via shared helper) ──
    local init_rc=0
    cf_init || init_rc=$?
    case "$init_rc" in
        0) ;;
        2) echo "  ⏭ Worker deploy skip කළා (token නෑ)."; return 2 ;;
        *) echo "  ⚠ Worker deploy skip කළා (token verify fail)."; return 1 ;;
    esac
    local acct="$CF_ACCOUNT" zcdn=""

    routes="$(get_env CF_WORKER_ROUTES)"; routes="${routes:-1}"
    case "$routes" in
        0|1) ;;
        *) echo "  ❌ CF_WORKER_ROUTES '$routes' වැරදියි (0 හෝ 1 විය යුතුයි)."; worker_state_fail 1 "invalid CF_WORKER_ROUTES=$routes"; return 1 ;;
    esac

    # CF_WORKER_ROUTES=0 -> workers.dev host; CDN_BASE_URL ඒකට set කරනවා
    if [ "$routes" != "1" ] && [ -n "$acct" ]; then
        local sub wurl body=""
        if body="$(cf_req GET "accounts/$acct/workers/subdomain")"; then
            sub="$(printf '%s' "$body" | jq -r '.result.subdomain // empty' 2>/dev/null)"
        else
            cf_perm_hint workersdev "$CF_HTTP" "$CF_BODY"; sub=""
        fi
        if [ -n "$sub" ]; then
            wurl="https://$WORKER_NAME.$sub.workers.dev"
            echo "  ℹ️ workers.dev URL: $wurl"
            if [ "$(get_env CDN_BASE_URL)" != "$wurl" ]; then
                set_env CDN_BASE_URL "$wurl"; CDN_ENV_CHANGED=1
                echo "  ✅ CDN_BASE_URL = $wurl"
            fi
        else
            echo "  ⚠ workers.dev subdomain හොයාගන්න බැරි වුණා - CDN_BASE_URL manual set කරන්න."
        fi
    fi
    cdn_host="$(cdn_host_from_env)"

    # custom-domain mode: zone ID එක API එකෙන් හොයාගන්නවා / .env එකේ තියෙනවා නම් ඒක පාවිච්චි කරනවා
    if [ "$routes" == "1" ]; then
        zcdn="$(get_env CF_CDN_ZONE_ID)"
        if [ -z "$zcdn" ]; then
            if cf_resolve_zone "$cdn_host" zcdn; then
                set_env CF_CDN_ZONE_ID "$zcdn"
            else
                zcdn=""
            fi
        fi
        if [ -n "$zcdn" ]; then
            echo "  ✅ CDN zone: $zcdn ($cdn_host)"
        else
            echo "  ⚠ $cdn_host zone එක හොයාගන්න බැරි වුණා - custom domain එක වැඩ කරන්නේ නෑ."
        fi
    fi

    # Worker එක Turnstile sitekey එක [vars] එකෙන් කියවනවා -> මෙතන හිස් නම් browser එකේ
    # 'Invalid input for parameter "sitekey", got ""' කියලා Turnstile script එක crash වෙනවා.
    local ts_site ts_secret
    ts_site="$(get_env TURNSTILE_SITEKEY)"; ts_secret="$(get_env TURNSTILE_SECRET)"
    if [ -n "$ts_site" ] && [ -n "$ts_secret" ]; then
        echo "  ✅ Turnstile keys loaded (sitekey: ${ts_site:0:10}…)."
    else
        echo "  ⚠ TURNSTILE_SITEKEY/SECRET නෑ - Worker /dl page එකේ widget එක render වෙන්නේ නෑ."
        echo "     → dash.cloudflare.com -> Turnstile -> widget එක හදලා Menu 4 එකෙන් keys දාන්න."
    fi

    ensure_node || return 1
    resolve_kv_id "$acct"

    local allowed dl_per_hour dl_ttl dl_max dl_range ua
    allowed="$(get_env ALLOWED_ORIGINS)"; allowed="${allowed:-https://$(get_env DOMAIN)}"
    dl_per_hour="$(get_env TG_DL_PER_HOUR)"; dl_per_hour="${dl_per_hour:-3}"
    dl_ttl="$(get_env TG_DL_TICKET_TTL)"; dl_ttl="${dl_ttl:-3600}"
    dl_max="$(get_env DL_MAX_SEGMENTS)"; dl_max="${dl_max:-2}"
    dl_range="$(get_env DL_ALLOW_RANGE)"; dl_range="${dl_range:-0}"
    ua="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

    # ── wrangler project (.env එකෙන් generate වෙනවා, ඒ නිසා කවදාවත් වෙනස් වෙන්නේ නෑ) ──
    mkdir -p "$CDN_DIR"
    cp -f "$js" "$CDN_DIR/cdn_worker.js"
    {
        echo "name = \"$WORKER_NAME\""
        echo "main = \"cdn_worker.js\""
        echo "compatibility_date = \"2024-11-01\""
        echo "# Account ID is exported to wrangler as CLOUDFLARE_ACCOUNT_ID (never a Worker var)."
        echo "# CLOUDFLARE_ACCOUNT_ID = \"$acct\""
        echo "# CF_WORKER_ROUTES=0 -> workers.dev, 1 -> custom domain (CDN_BASE_URL / route එක පහළින්)"
        if [ "$routes" == "1" ]; then
            echo "routes = [{ pattern = \"$cdn_host\", custom_domain = true }]"
        fi
        echo ""
        echo "[vars]"
        echo "CF_WORKER_ROUTES = \"$routes\""
        echo "CDN_BASE_URL = \"$(get_env CDN_BASE_URL)\""
        echo "B2_BUCKET = \"$(get_env B2_BUCKET)\""
        echo "B2_HOST = \"$b2_host\""
        echo "B2_REGION = \"$b2_region\""
        echo "ALLOWED_ORIGINS = \"$allowed\""
        echo "TURNSTILE_SITEKEY = \"$(get_env TURNSTILE_SITEKEY)\""
        echo "DL_PER_HOUR = \"$dl_per_hour\""
        echo "DL_URL_TTL = \"$dl_ttl\""
        echo "DL_ALLOW_RANGE = \"$dl_range\""
        echo "DL_MAX_SEGMENTS = \"$dl_max\""
        echo "WORKER_MEDIA_UA = \"$ua\""
        if [ -n "$KV_ID" ]; then
            echo ""
            echo "[[kv_namespaces]]"
            echo "binding = \"RATE_LIMIT\""
            echo "id = \"$KV_ID\""
        fi
        echo ""
        echo "# Atomic per-ticket slot counter for download segment limiting (DL_MAX_SEGMENTS)."
        echo "[[durable_objects.bindings]]"
        echo "name = \"STREAM_LIMITER\""
        echo "class_name = \"StreamLimiter\""
        echo ""
        echo "[[migrations]]"
        echo "tag = \"v1\""
        echo "new_sqlite_classes = [\"StreamLimiter\"]"
    } > "$CDN_DIR/wrangler.toml"

    # Fail BEFORE touching Cloudflare when the generated config is inconsistent.
    if ! worker_toml_check "$routes" "$cdn_host" "$KV_ID"; then
        worker_state_fail 1 "wrangler.toml preflight failed"
        return 1
    fi

    # Custom domain එක පරණ Worker එකට බැඳිලා තිබ්බොත් wrangler deploy එක සාමාන්‍යයෙන් fail වෙනවා.
    # API එකෙන් stale bindings අයින් කරනවා (permission නැත්නම් warning එකක් විතරයි - deploy නවත්තන්නේ නෑ).
    local prev_name; prev_name="$(worker_previous_name)"
    if [ -n "$acct" ] && [ "$CF_INIT_DONE" -eq 1 ]; then
        cf_delete_stale_worker_domains "$acct" "$([ "$routes" == "1" ] && printf '%s' "$cdn_host")" "$prev_name" || true
    fi

    local wrlog; wrlog="$(mktemp)"
    echo "  → wrangler deploy ($WORKER_NAME -> ${cdn_host:-workers.dev})"
    if ( cd "$CDN_DIR" && export CLOUDFLARE_API_TOKEN="$CF_TOKEN" CI=true WRANGLER_SEND_METRICS=false \
             ${acct:+CLOUDFLARE_ACCOUNT_ID="$acct"} && npx --yes wrangler@"$WRANGLER_VERSION" deploy \
       ) >"$wrlog" 2>&1; then
        rm -f "$wrlog"
    else
        local wr_rc=$?
        cat "$wrlog" >&2
        echo "  ❌ wrangler deploy failed (exit $wr_rc). Exact wrangler output is above." >&2
        echo "     → Required: Account:Workers Scripts:Edit + Zone:DNS:Edit (custom domain)." >&2
        echo "     → Token permissions: dash.cloudflare.com/profile/api-tokens" >&2
        worker_state_fail "$wr_rc" "$(grep -v '^$' "$wrlog" | tail -n1)"
        rm -f "$wrlog"; CF_TOKEN=""
        return 1
    fi

    # ── secrets (Worker එක කියවන්නේ bot එකේ .env එකේ එකම STREAM_SECRET එක) ──
    # Worker එකට වෙනම read-only B2 key එකක් දෙන්න ඕනේ නම් .env එකට B2_READ_KEY_ID / B2_READ_APP_KEY දාන්න.
    local sf rk ra sflog
    rk="$(get_env B2_READ_KEY_ID)";  rk="${rk:-$(get_env B2_KEY_ID)}"
    ra="$(get_env B2_READ_APP_KEY)"; ra="${ra:-$(get_env B2_APP_KEY)}"
    sf="$(mktemp)"; chmod 600 "$sf"
    jq -n --arg a "$(get_env STREAM_SECRET)" --arg b "$rk" --arg c "$ra" --arg d "$(get_env TURNSTILE_SECRET)" \
        '{STREAM_SECRET:$a, B2_KEY_ID:$b, B2_APP_KEY:$c} + (if $d != "" then {TURNSTILE_SECRET:$d} else {} end)' > "$sf"
    sflog="$(mktemp)"
    echo "  → Worker secrets upload"
    if ( cd "$CDN_DIR" && export CLOUDFLARE_API_TOKEN="$CF_TOKEN" CI=true WRANGLER_SEND_METRICS=false \
             ${acct:+CLOUDFLARE_ACCOUNT_ID="$acct"} && npx --yes wrangler@"$WRANGLER_VERSION" secret bulk "$sf" \
       ) >"$sflog" 2>&1; then
        rm -f "$sflog"
    else
        local sf_rc=$?
        cat "$sflog" >&2
        echo "  ❌ Worker secrets upload failed (exit $sf_rc). Exact wrangler output is above." >&2
        worker_state_fail "$sf_rc" "$(grep -v '^$' "$sflog" | tail -n1)"
        rm -f "$sf" "$sflog"; CF_TOKEN=""; return 1
    fi
    rm -f "$sf"
    # Deploy succeeded: now it is safe to remove a superseded Worker script.
    WORKER_DEPLOYED=1
    cf_delete_old_worker_script "$acct" "$prev_name"

    # Wrangler custom-domain එක DNS record එකක් නොහැදුවොත් විතරක් proxied A fallback එකක් දානවා.
    # තියෙන record එකක් කවදාවත් overwrite කරන්නේ නෑ (Worker-managed record එක රකින්න).
    local origin; origin="${ORIGIN_IP:-$(get_env ORIGIN_IP)}"
    if [ "$routes" == "1" ] && [ -n "$zcdn" ] && [ -n "$origin" ]; then
        cf_ensure_a_record "$zcdn" "$cdn_host" "$origin" 1 1 || true
    elif [ "$routes" == "1" ] && [ -n "$zcdn" ]; then
        echo "  ⚠ ORIGIN_IP නෑ - $cdn_host DNS fallback එක skip කළා."
    fi
    cf_purge_cache "${CF_CDN_ZONE_ID:-$CF_ZONE_ID}"
    # Mark the exact keys deployed, so Safe Update / Menu 4 can detect a manual .env edit
    # and redeploy the Worker (wrangler [vars] are baked into the script at deploy time).
    turnstile_fingerprint > "$CDN_DIR/.turnstile-fingerprint" 2>/dev/null || true
    CF_TOKEN=""

    local vrc=0
    verify_cdn || vrc=$?
    case "$vrc" in
        0) MEDIA_ROUTES_OK=1; WORKER_LIVE=1 ;;
        4) MEDIA_ROUTES_OK=0; WORKER_LIVE=1
           echo "  ⚠ /v verified, but /d route 403 (Worker එකේ පරණ version එකක් deploy වෙලා)." ;;
        2) MEDIA_ROUTES_OK=0; WORKER_LIVE=0
           echo "  ⚠ venv නැති නිසා CDN verify skip වුණා." ;;
        *) MEDIA_ROUTES_OK=0; WORKER_LIVE=0
           worker_state_write "$vrc"
           echo "  ❌ CDN end-to-end verify failed (rc=$vrc) - Worker deploy එක සාර්ථක වුණත් traffic තවම හරි නෑ."
           return 1 ;;
    esac
    worker_state_write "$vrc"
    echo "  ✅ Worker deploy recorded: $WORKER_NAME -> $(get_env CDN_BASE_URL) (verify rc=$vrc)."
    return 0
}

# /v + /d verify වුණොත් විතරයි WORKER_MEDIA=1 (නැත්නම් VPS fallback)
auto_worker_media() {
    if [ "$MEDIA_ROUTES_OK" -ne 1 ]; then
        echo "  ℹ️ WORKER_MEDIA=$(get_env WORKER_MEDIA) (media routes verify වුණේ නෑ - VPS fallback)."
        return 0
    fi
    if [ "$(get_env WORKER_MEDIA)" != "1" ]; then
        set_env WORKER_MEDIA 1
        WORKER_MEDIA_CHANGED=1
        echo "  ✅ WORKER_MEDIA=1 (Worker /d + /external-d verified)."
    fi
    return 0
}

worker_status() {   # printed by Menu 6 and by the final deploy summary
    local name url routes deployed live verified err checked
    name="$(worker_state_value WORKER_NAME)"; name="${name:-$WORKER_NAME}"
    url="$(worker_state_value CDN_BASE_URL)"; url="${url:-$(get_env CDN_BASE_URL)}"
    routes="$(worker_state_value ROUTES)"; routes="${routes:-$(get_env CF_WORKER_ROUTES)}"
    deployed="$(worker_state_value DEPLOYED)"
    live="$(worker_state_value WORKER_LIVE)"
    verified="$(worker_state_value VERIFIED_RC)"
    err="$(worker_state_value LAST_DEPLOY_ERROR)"
    checked="$(worker_state_value CHECKED_AT)"
    echo " ☁️ Worker               : name=$name  url=${url:-<unset>}  routes=${routes:-?}"
    case "$deployed" in
        1) echo " 🧱 Worker deploy        : ✅ recorded${checked:+ (checked $checked)}" ;;
        0) echo " 🧱 Worker deploy        : ❌ not deployed${err:+ — $err}" ;;
        *) echo " 🧱 Worker deploy        : ⏳ unknown (Menu 5 එකෙන් deploy කරන්න)" ;;
    esac
    case "$verified" in
        0|4) echo " 🔎 Worker /v traffic    : ✅ live (verify rc=$verified)" ;;
        2) echo " 🔎 Worker /v traffic    : ⏳ not verified (venv missing)" ;;
        3) echo " 🔎 Worker /v traffic    : ❌ failed (verify rc=3)" ;;
        *) echo " 🔎 Worker /v traffic    : ⏳ no verification recorded" ;;
    esac
    [ "$live" == "1" ] && echo "    → latest deploy confirmed by end-to-end /v test."
}

print_cdn_summary() {   # $1 = deploy_cdn_worker return code
    local tiered="❌ NOT applied"
    if grep -q 'import tiered_storage as tiered' "$WORK_DIR/stream_bot.py" 2>/dev/null; then tiered="✅ native import"; fi
    echo " 🎞 Tiered storage       : $tiered"
    if [ "$MEDIA_ROUTES_OK" -eq 1 ]; then
        echo " 🧩 Worker media routes  : ✅ verified (/d + /external-d)"
    else
        echo " 🧩 Worker media routes  : ⏳ not verified (WORKER_MEDIA=$(get_env WORKER_MEDIA))"
    fi
    worker_status
    case "$1" in
        0) echo " ☁️ CDN Worker result    : ✅ deploy + verify ok ($(get_env CDN_BASE_URL))" ;;
        2) echo " ☁️ CDN Worker result    : ⏭ skipped (Menu 5 එකෙන් deploy කරන්න)" ;;
        *) echo " ☁️ CDN Worker result    : ❌ failed (exact error above; Menu 5 එකෙන් ආයෙ try කරන්න)" ;;
    esac
}

# ─────────────────────────────────────────────
# FLOW FUNCTIONS
# ─────────────────────────────────────────────
install_system_deps() {
    echo "[1/8] Installing system dependencies..."
    ensure_swap
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
        python3 python3-pip python3-venv python3-dev build-essential \
        nginx certbot python3-certbot-nginx unzip curl jq rsync sqlite3 openssl \
        ffmpeg dnsutils ca-certificates cron rclone
    command -v ffmpeg >/dev/null 2>&1 || echo "  ⚠ ffmpeg නෑ (subtitle burn / remux වැඩ කරන්නේ නෑ)."
    command -v rclone >/dev/null 2>&1 || echo "  ⚠ rclone නෑ (Google Drive backups fail වෙනවා)."
    systemctl enable --now cron >/dev/null 2>&1 || true
}

# ── Google Drive / rclone (root config; cron runs as root) ─────────
rclone_drive_ready() {   # $1 = remote name; 0 = exists and answers "about"
    local remote="$1" remotes=""
    command -v rclone >/dev/null 2>&1 || return 1
    remotes="$(rclone --config "$RCLONE_CONFIG" listremotes 2>/dev/null || true)"
    printf '%s\n' "$remotes" | grep -F -x "${remote}:" >/dev/null 2>&1 || return 1
    timeout 45 rclone --config "$RCLONE_CONFIG" about "${remote}:" >/dev/null 2>&1
}

rclone_install() {
    command -v rclone >/dev/null 2>&1 && return 0
    echo "  → rclone missing - installing..."
    apt-get install -y -qq --no-install-recommends rclone >/dev/null 2>&1 || {
        echo "  ⚠ rclone install failed - Drive uploads stay disabled."
        return 1
    }
    command -v rclone >/dev/null 2>&1
}

rclone_configure_gdrive_token() {   # $1 = remote name; 0 = ready, 1 = skipped/failed
    local remote="$1" token="" team="" ans="" rtype="" rc=0 remotes=""
    local -a extra=() create_extra=()

    rclone_install || return 1
    install -d -m 700 "$(dirname "$RCLONE_CONFIG")" 2>/dev/null || true
    touch "$RCLONE_CONFIG" 2>/dev/null || true
    chmod 600 "$RCLONE_CONFIG" 2>/dev/null || true

    if rclone_drive_ready "$remote"; then
        echo "  ✅ rclone remote '${remote}:' already configured - reusing it"
        return 0
    fi

    # Existing name may point at a different backend or an expired token.
    rtype="$(rclone --config "$RCLONE_CONFIG" config show "$remote" 2>/dev/null \
             | sed -n 's/^type[[:space:]]*=[[:space:]]*//p' | head -n1 || true)"
    if [ -n "$rtype" ] && [ "$rtype" != "drive" ]; then
        echo "  ⚠ rclone remote '${remote}:' is type '${rtype}', not 'drive' - skipping."
        return 1
    fi

    echo "  ℹ️ Google Drive OAuth needs a browser (the VPS has none):"
    echo "     1. On your PC:   rclone authorize \"drive\""
    echo "     2. Sign in with the Google account that owns the Drive and press Allow."
    echo "     3. Copy the whole JSON line that starts with {\"access_token\"..."
    echo "     Enter = skip now; run Menu 7 again or 'sudo rclone config' later."
    read -r -s -p "  Paste Google Drive token JSON (hidden, Enter = skip): " token || token=""
    printf '\n'
    token="$(printf '%s' "$token" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    # Accept the wrapper text printed by 'rclone authorize' too.
    case "$token" in
        \{*) ;;
        *) token="$(printf '%s' "$token" | sed -n 's/.*\({.*}\)).*/\1/p' | tail -n1)" ;;
    esac

    if [ -z "$token" ]; then
        echo "  ⏭ skipped Google Drive token - local backups still work."
        return 1
    fi

    if command -v jq >/dev/null 2>&1; then
        if ! printf '%s' "$token" | jq -e 'type == "object" and (.refresh_token | type == "string" and length > 0)' >/dev/null 2>&1; then
            echo "  ❌ That is not a valid rclone token (missing refresh_token)."
            return 1
        fi
    else
        case "$token" in
            \{*\"refresh_token\"*) ;;
            *) echo "  ❌ That is not a valid rclone token (missing refresh_token)."; return 1 ;;
        esac
    fi

    read -r -p "  Is '${remote}' a Google Workspace Shared Drive? (y/N): " ans || ans=""
    if [[ "$ans" =~ ^[Yy]$ ]]; then
        read -r -p "  Shared Drive ID (blank = choose later): " team || team=""
        team="$(printf '%s' "$team" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
        if [ -z "$team" ]; then
            echo "  ℹ️ No Shared Drive ID given; add it later with 'sudo rclone config'."
        fi
    fi
    if [ -n "$team" ]; then extra=(team_drive "$team"); fi

    # Shared-client-ID acknowledgement: needed by newer rclone (otherwise
    # non-interactive create stops at the deprecation prompt). Older versions
    # just store the extra key.
    create_extra=(config_is_local false config_shared_client_id true)

    remotes="$(rclone --config "$RCLONE_CONFIG" listremotes 2>/dev/null || true)"
    if printf '%s\n' "$remotes" | grep -F -x "${remote}:" >/dev/null 2>&1; then
        rclone --config "$RCLONE_CONFIG" config update "$remote" \
            config_refresh_token true config_shared_client_id true scope drive token "$token" "${extra[@]}" \
            --non-interactive >/dev/null 2>&1 || rc=$?
    else
        rclone --config "$RCLONE_CONFIG" config create "$remote" drive \
            scope drive "${create_extra[@]}" \
            token "$token" "${extra[@]}" --non-interactive >/dev/null 2>&1 || rc=$?
    fi
    chmod 600 "$RCLONE_CONFIG" 2>/dev/null || true

    if [ "$rc" -ne 0 ]; then
        echo "  ❌ rclone config failed (rc=$rc)."
        return 1
    fi
    if rclone_drive_ready "$remote"; then
        echo "  ✅ Google Drive '${remote}:' configured and reachable"
        return 0
    fi
    echo "  ⚠ Saved, but 'rclone about ${remote}:' failed (expired token / wrong account / network)."
    return 1
}

rclone_ensure_backup_dirs() {   # $1 = remote, $2 = backup folder
    local remote="$1" rdir="$2" sub
    for sub in db subs; do
        if rclone --config "$RCLONE_CONFIG" mkdir "${remote}:${rdir}/${sub}" >/dev/null 2>&1; then
            echo "  ✅ Drive folder ${remote}:${rdir}/${sub}"
        else
            echo "  ⚠ Could not create ${remote}:${rdir}/${sub} (first upload will retry)."
        fi
    done
    return 0
}

setup_backup_system() {
    local enabled remote rdir keep local_dir log_file subs_val src c
    if [ ! -f "$ENV_FILE" ]; then
        echo "  ❌ $ENV_FILE නෑ. මුලින් Full Install (Menu 1) run කරන්න."
        return 1
    fi
    enabled="$(get_env BACKUP_ENABLED)"; enabled="${enabled:-1}"
    remote="$(get_env GDRIVE_REMOTE)"; remote="${remote:-gdrive}"; remote="${remote%:}"
    rdir="$(get_env GDRIVE_BACKUP_DIR)"; rdir="${rdir:-movie-backups}"
    rdir="${rdir#/}"; rdir="${rdir%/}"
    keep="$(get_env BACKUP_KEEP_DAYS)"; keep="${keep:-7}"
    local_dir="$(get_env BACKUP_LOCAL_DIR)"; local_dir="${local_dir:-$BK_LOCAL_DIR}"
    log_file="$(get_env BACKUP_LOG)"; log_file="${log_file:-$BK_LOG_FILE}"
    subs_val="$(get_env SUBS_DIR)"

    echo "  → Backups: ${remote}:${rdir} (keep ${keep}d)"
    mkdir -p "$local_dir" "$(dirname "$log_file")" "$BACKUP_DIR"
    chown -R "$RUN_USER:$RUN_USER" "$local_dir" "$(dirname "$log_file")" 2>/dev/null || true
    touch "$log_file" 2>/dev/null || true
    chown "$RUN_USER:$RUN_USER" "$log_file" 2>/dev/null || true

    # Single source of truth for cron + bot (they source/read this file).
    {
        echo "# Generated by install.sh. Read by /usr/local/bin/vnet-backup.sh and stream_bot.py."
        printf 'APP_DIR=%q\n' "$WORK_DIR"
        printf 'DB_FILE=%q\n' "$WORK_DIR/links.db"
        if [ -n "$subs_val" ]; then printf 'SUBS_DIR=%q\n' "$subs_val"; fi
        printf 'BACKUP_LOCAL_DIR=%q\n' "$local_dir"
        printf 'BACKUP_LOG=%q\n' "$log_file"
        printf 'GDRIVE_REMOTE=%q\n' "$remote"
        printf 'GDRIVE_BACKUP_DIR=%q\n' "$rdir"
        printf 'BACKUP_KEEP_DAYS=%q\n' "$keep"
    } > "$BK_ENV_FILE"
    chmod 640 "$BK_ENV_FILE"
    # If root already has a working config, mirror it even when backups are
    # disabled so the bot can still see the remote after a restart.
    rclone_publish_service_config

    if [ "$enabled" != "1" ]; then
        rm -f "$BK_CRON_FILE"
        echo "  ℹ️ BACKUP_ENABLED=0 -> hourly cron removed."
        return 0
    fi

    src=""
    for c in "$WORK_DIR/backup/vnet-backup.sh" "$SCRIPT_DIR/backup/vnet-backup.sh"; do
        [ -f "$c" ] && { src="$c"; break; }
    done
    if [ -n "$src" ]; then
        install -m 0755 "$src" /usr/local/bin/vnet-backup.sh
        sed -i 's/\r$//' /usr/local/bin/vnet-backup.sh
        echo "  ✅ /usr/local/bin/vnet-backup.sh installed"
    else
        echo "  ⚠ backup/vnet-backup.sh හමු නොවුණා -> hourly cron install කළේ නෑ."
        echo "     Telegram /backup command still works."
        rm -f "$BK_CRON_FILE"
        return 0
    fi

    cat > "$BK_CRON_FILE" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""

0 * * * * root /usr/local/bin/vnet-backup.sh >> $log_file 2>&1
EOF
    chmod 644 "$BK_CRON_FILE"
    systemctl enable --now cron >/dev/null 2>&1 || true
    echo "  ✅ Hourly cron: $BK_CRON_FILE"

    # Google Drive: reuse a working remote, otherwise accept a pasted token.
    # Never fatal - the cron entry stays valid and uploads resume once fixed.
    if rclone_configure_gdrive_token "$remote"; then
        rclone_ensure_backup_dirs "$remote" "$rdir"
    else
        echo "  ℹ️ Drive uploads paused until '${remote}:' works:"
        echo "      sudo rclone config        (or re-run Menu 7)"
        echo "      sudo rclone about ${remote}:"
        echo "     Local backups/cron still run: $local_dir"
    fi
    # New/updated token -> make it readable by the vnet service user too.
    rclone_publish_service_config
    return 0
}

load_runtime_vars() {
    APP_PORT="$(get_env PORT)"; APP_PORT="${APP_PORT:-8080}"
    DOMAIN_VAL="$(get_env DOMAIN)"; DOMAIN_VAL="${DOMAIN_VAL:-$DEFAULT_DOMAIN}"
    WORKER_NAME="$(get_env WORKER_NAME)"
    # Precedence: explicit process env > .env > default. The default must never
    # clobber a custom name when the env var was not actually provided.
    WORKER_NAME="${WORKER_NAME_OVERRIDE:-${WORKER_NAME:-vnet-cdn}}"
}

run_cloudflare_setup() {
    echo "  → Cloudflare API: origin IP / DNS / SSL / HTTPS / TLS settings..."
    cloudflare_setup "$DOMAIN_VAL" "$(cdn_host_from_env)"
}

start_and_check() {
    echo "  → Starting $SERVICE_NAME..."
    local rc=0 main_pid pids
    restart_vnet_service || rc=$?
    if [ "$rc" -eq 2 ]; then
        echo "  ℹ️ Service එක නැති නිසා app health check skip කළා - ඉතුරු steps ඉදිරියට යනවා."
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
        if [ "$SWAPPED" -eq 1 ]; then SWAPPED=0; rollback; fi
        echo "❌ $SERVICE_NAME start වුණේ නෑ. (Menu 3 Full Reinstall එකෙන් ආයෙ හදන්න)"; exit 1
    fi
    if app_healthy; then
        SWAPPED=0
        main_pid="$(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null | tr -dc '0-9' || true)"
        echo "  ✅ App 127.0.0.1:$APP_PORT එකේ answer කරනවා (PID ${main_pid:-?})."
        return 0
    fi
    pids="$(port_listener_pids "$APP_PORT")"
    if [ -n "$pids" ]; then
        echo "  ⚠ Port $APP_PORT is owned by PID(s): $pids (systemd MainPID: $(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null || echo '?'))" >&2
    fi
    journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
    if [ "$SWAPPED" -eq 1 ]; then SWAPPED=0; rollback; fi
    echo "❌ $SERVICE_NAME start වුණේ නෑ."; exit 1
}

deploy_worker_if_configured() {
    CDN_RC=0
    if [ -n "$(get_env B2_BUCKET)" ] && [ -n "$(get_env CDN_BASE_URL)" ]; then
        deploy_cdn_worker || CDN_RC=$?
        if [ "$CDN_RC" -eq 0 ]; then auto_worker_media; fi
    else
        echo "  ℹ️ B2_BUCKET / CDN_BASE_URL .env හි නෑ -> skip (Menu 4 -> Menu 5)."
        CDN_RC=2
    fi
    if [ "$CDN_ENV_CHANGED" -eq 1 ] || [ "$WORKER_MEDIA_CHANGED" -eq 1 ]; then
        if restart_vnet_service 1; then
            echo "  🔄 CDN env වෙනස් වුණු නිසා $SERVICE_NAME restart කළා."
        fi
    fi
    return 0
}

print_final() {
    echo ""
    echo "================================================"
    echo " ✅ DEPLOYMENT COMPLETE!  ($REL_TAG)"
    echo " 🌐 URL : https://$DOMAIN_VAL"
    if [ "$APP_IMPORTS_OK" -eq 1 ]; then
        echo " 🧱 App imports          : ✅ tiered_storage / worker_media / controls"
    fi
    print_cdn_summary "${CDN_RC:-2}"
    if [ -f "$BK_CRON_FILE" ]; then
        echo " 🗄 Backups              : hourly -> $(get_env GDRIVE_REMOTE):$(get_env GDRIVE_BACKUP_DIR)"
    else
        echo " 🗄 Backups              : ⏳ cron not installed (Menu 7 after rclone config)"
    fi
    if [ -n "$(get_env FWD_BOT_TOKEN)" ] && [ -n "$(get_env FWD_BOT_USERNAME)" ] && [ -f "/etc/systemd/system/${FWD_SERVICE_NAME}.service" ]; then
        echo " 📤 TG forwarder         : @$(get_env FWD_BOT_USERNAME) ($FWD_SERVICE_NAME)"
    else
        echo " 📤 TG forwarder         : ⏳ not configured (FWD_BOT_TOKEN / FWD_BOT_USERNAME)"
    fi
    if [ -n "$(get_env EMBED_SIDECAR_URL)" ] && [ -f "/etc/systemd/system/${EMBED_SERVICE_NAME}.service" ]; then
        echo " 🧩 Online embed relay   : $(get_env EMBED_SIDECAR_URL) ($EMBED_SERVICE_NAME)"
    else
        echo " 🧩 Online embed relay   : ⏳ off / not deployed (EMBED_SIDECAR_URL)"
    fi
    echo " 📜 Logs: journalctl -u $SERVICE_NAME -f  |  journalctl -u $EMBED_SERVICE_NAME -f"
    echo " 🧪 Tests: $BACKUP_DIR/tests-$TS.log"
    echo "================================================"
}

full_install() {
    install_system_deps
    echo "[2/8] Downloading latest release..."
    mkdir -p "$WORK_DIR"
    fetch_files
    echo "[3/8] Configuring environment (.env)..."
    configure_env
    load_runtime_vars
    echo "[4/8] Installing Python packages..."
    install_python "$WORK_DIR/venv"
    echo "[5/8] Running test suite..."
    run_tests "$SRC" "$WORK_DIR/venv/bin/python" || exit 1
    echo "[6/8] Applying files & permissions..."
    write_service
    apply_files
    start_and_check
    echo "  → Online embed sidecar (optional)..."
    deploy_online_embed || true
    echo "[7/8] Cloudflare DNS/SSL + Nginx + SSL for $DOMAIN_VAL ..."
    run_cloudflare_setup
    setup_nginx_ssl "$DOMAIN_VAL"
    echo "[8/8] Cloudflare CDN Worker (B2 hot tier)..."
    deploy_worker_if_configured
    echo "[+] Hourly Google Drive backups..."
    setup_backup_system
    print_final
}

safe_update() {
    [ -f "$ENV_FILE" ] || { echo "❌ $ENV_FILE නෑ. මුලින් Full Install (Menu 1) run කරන්න."; exit 1; }
    install_system_deps
    load_env_defaults
    load_runtime_vars
    fetch_files
    echo "  → Reusing existing venv..."
    install_python "$WORK_DIR/venv"
    run_tests "$SRC" "$WORK_DIR/venv/bin/python" || exit 1
    write_service
    apply_files
    start_and_check
    echo "  → Online embed sidecar (optional)..."
    deploy_online_embed || true
    run_cloudflare_setup
    if [ ! -f "$SITE_FILE" ]; then
        echo "  → Nginx config නෑ - setup කරනවා."
        setup_nginx_ssl "$DOMAIN_VAL"
    else
        echo "  ℹ️ Nginx unchanged (update mode)."
    fi
    deploy_worker_if_configured
    setup_backup_system
    print_final
}

full_reinstall() {
    [ -f "$ENV_FILE" ] || { echo "❌ $ENV_FILE නෑ. මුලින් Full Install (Menu 1) run කරන්න."; exit 1; }
    echo "  ⚠ Full Reinstall: code + venv අලුතින් හදනවා."
    echo "     .env / links.db / subs / sessions -> $BACKUP_DIR/full-$TS"
    local ans=""
    read -r -p "  Continue? (y/N): " ans || ans=""
    [[ "$ans" =~ ^[Yy]$ ]] || { echo "  ⏭ cancelled."; return 0; }
    install_system_deps
    load_env_defaults
    load_runtime_vars
    backup_state
    fetch_files
    VENV_NEW="$WORK_DIR/venv.new-$TS"
    echo "[4/8] Building fresh venv ($VENV_NEW)..."
    rm -rf "$VENV_NEW"
    install_python "$VENV_NEW"
    run_tests "$SRC" "$VENV_NEW/bin/python" || exit 1
    echo "[6/8] Applying files & swapping venv..."
    write_service
    apply_files
    swap_venv "$VENV_NEW"
    fix_permissions
    start_and_check
    echo "  → Online embed sidecar (optional)..."
    deploy_online_embed || true
    echo "[7/8] Re-applying Cloudflare + Nginx + SSL..."
    run_cloudflare_setup
    setup_nginx_ssl "$DOMAIN_VAL"
    echo "[8/8] Cloudflare CDN Worker + cache purge..."
    deploy_worker_if_configured
    if [ -n "$(get_env CLOUDFLARE_API_TOKEN)" ]; then
        cf_init >/dev/null 2>&1 || true
        cf_purge_cache "$CF_ZONE_ID"
    fi
    setup_backup_system
    print_final
}

config_only() {
    [ -f "$ENV_FILE" ] || { echo "❌ $ENV_FILE නෑ. මුලින් Full Install (Menu 1) run කරන්න."; exit 1; }
    configure_env
    load_runtime_vars
    run_cloudflare_setup
    fix_permissions
    setup_backup_system
    # stream_bot.py reads .env at import (load_dotenv) -> a restart is required for new keys.
    # BUT Menu 4 may run before Full Install: never let a missing unit abort the config update.
    local rc=0
    restart_vnet_service || rc=$?
    case "$rc" in
        0)
            if app_healthy; then
                echo "  ✅ $SERVICE_NAME restarted and healthy with the updated .env."
            else
                echo "  ⚠ $SERVICE_NAME restart වුණත් health check fail - journalctl -u $SERVICE_NAME බලන්න."
            fi ;;
        2) echo "  ℹ️ .env සේව් උණා; service restart නැති නිසා app එකට අලුත් values තවම පේන්නේ නෑ." ;;
        *) echo "  ⚠ $SERVICE_NAME restart fail - .env සේව් උණා, ඉතුරු steps ඉදිරියට යනවා." ;;
    esac
    # Worker sitekey is a [var] in wrangler.toml: restarting the bot alone leaves the
    # deployed /dl page with the OLD (often empty) sitekey -> TurnstileError in the browser.
    if [ "$TURNSTILE_CHANGED" -eq 1 ] || [ "$WORKER_NAME_CHANGED" -eq 1 ] || turnstile_needs_deploy; then
        echo "  → Worker name / Turnstile keys changed - redeploying Worker + purging cache..."
        deploy_worker_if_configured
    fi
    echo "  → Online embed sidecar (optional)..."
    deploy_online_embed || true
    if [ "$rc" -eq 2 ]; then
        echo "✅ .env updated and Cloudflare synced (service restart skipped - unit missing)."
    else
        echo "✅ .env updated, Cloudflare synced and service restarted."
    fi
    echo "   CDN URL / B2 keys / STREAM_SECRET වෙනස් කළා නම් Menu 5 එකෙන් Worker එකත් update කරන්න."
}

worker_only() {
    [ -f "$ENV_FILE" ] || { echo "❌ $ENV_FILE නෑ. මුලින් Full Install (Menu 1) run කරන්න."; exit 1; }
    load_env_defaults
    load_runtime_vars
    run_cloudflare_setup
    CDN_RC=0
    deploy_cdn_worker || CDN_RC=$?
    if [ "$CDN_RC" -eq 0 ]; then auto_worker_media; fi
    fix_permissions
    restart_vnet_service 1 || true
    echo ""
    echo "================================================"
    print_cdn_summary "$CDN_RC"
    echo "================================================"
}

show_status() {
    local bk_remote bk_dir
    systemctl status "$SERVICE_NAME" --no-pager || true
    if [ -f "/etc/systemd/system/${FWD_SERVICE_NAME}.service" ]; then
        systemctl status "$FWD_SERVICE_NAME" --no-pager | head -n 5 || true
    fi
    if [ -f "/etc/systemd/system/${EMBED_SERVICE_NAME}.service" ]; then
        systemctl status "$EMBED_SERVICE_NAME" --no-pager | head -n 8 || true
    fi
    systemctl status nginx --no-pager | head -n 5 || true
    certbot certificates 2>/dev/null | grep -E "Domains|Expiry" || true
    journalctl -u "$SERVICE_NAME" -n 30 --no-pager || true
    if [ -f "$ENV_FILE" ]; then
        echo "  WORKER_MEDIA=$(get_env WORKER_MEDIA)  CF_WORKER_ROUTES=$(get_env CF_WORKER_ROUTES)  CDN_BASE_URL=$(get_env CDN_BASE_URL)"
        echo "  ORIGIN_IP=$(get_env ORIGIN_IP)  CF_ZONE_ID=$(get_env CF_ZONE_ID)  CF_CDN_ZONE_ID=$(get_env CF_CDN_ZONE_ID)"
        echo "  EMBED_SIDECAR_URL=$(get_env EMBED_SIDECAR_URL)  EMBED_SESSION_TTL_SECONDS=$(get_env EMBED_SESSION_TTL_SECONDS)  EMBED_SESSION_IDLE_SECONDS=$(get_env EMBED_SESSION_IDLE_SECONDS)  EMBED_MAX_PUBLIC_SESSIONS=$(get_env EMBED_MAX_PUBLIC_SESSIONS)"
        if [ -f "/etc/systemd/system/${EMBED_SERVICE_NAME}.service" ]; then
            if systemctl is-active --quiet "$EMBED_SERVICE_NAME"; then
                echo "  Online embed sidecar: ✅ $EMBED_SERVICE_NAME active (loopback relay)"
            else
                echo "  Online embed sidecar: ⚠ $EMBED_SERVICE_NAME inactive (journalctl -u $EMBED_SERVICE_NAME)"
            fi
        elif [ -n "$(get_env EMBED_SIDECAR_URL)" ]; then
            echo "  Online embed sidecar: ⚠ configured but $EMBED_SERVICE_NAME unit missing (Menu 2 / 4)"
        else
            echo "  Online embed sidecar: ℹ️ disabled (EMBED_SIDECAR_URL empty)"
        fi
        bk_remote="$(get_env GDRIVE_REMOTE)"; bk_remote="${bk_remote:-gdrive}"; bk_remote="${bk_remote%:}"
        bk_dir="$(get_env GDRIVE_BACKUP_DIR)"; bk_dir="${bk_dir:-movie-backups}"
        echo "  BACKUP_ENABLED=$(get_env BACKUP_ENABLED)  Drive=${bk_remote}:${bk_dir}  Keep=$(get_env BACKUP_KEEP_DAYS)d"
        if [ -f "$BK_CRON_FILE" ]; then echo "  Backups: ✅ hourly cron ($BK_CRON_FILE)"; else echo "  Backups: ⚠ cron missing (Menu 7)"; fi
        if ! command -v rclone >/dev/null 2>&1; then
            echo "  rclone: ❌ missing"
        elif rclone_drive_ready "$bk_remote"; then
            echo "  rclone: ✅ ${bk_remote}: configured & reachable"
        else
            echo "  rclone: ⚠ ${bk_remote}: missing/expired (Menu 7 or sudo rclone config)"
        fi
    fi
    worker_status
    if [ -x "$WORK_DIR/venv/bin/yt-dlp" ]; then echo "  yt-dlp: $WORK_DIR/venv/bin/yt-dlp"; else echo "  yt-dlp: ❌ missing"; fi
    if command -v ffmpeg >/dev/null 2>&1; then echo "  ffmpeg: $(ffmpeg -version 2>/dev/null | head -n1)"; else echo "  ffmpeg: ❌ missing"; fi
}

uninstall_all() {
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    systemctl stop "$FWD_SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$FWD_SERVICE_NAME" 2>/dev/null || true
    systemctl stop "$EMBED_SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$EMBED_SERVICE_NAME" 2>/dev/null || true
    rm -f /etc/systemd/system/${SERVICE_NAME}.service
    rm -f /etc/systemd/system/${FWD_SERVICE_NAME}.service
    rm -f /etc/systemd/system/${EMBED_SERVICE_NAME}.service
    rm -f /etc/nginx/sites-enabled/${SERVICE_NAME} "$SITE_FILE" "$SITE_FILE.bak" "$SNIPPET"
    rm -f "$BK_CRON_FILE" "$BK_ENV_FILE" /usr/local/bin/vnet-backup.sh
    systemctl daemon-reload
    if nginx -t 2>/dev/null; then systemctl reload nginx 2>/dev/null || true; fi
    read -r -p "Delete all files in $WORK_DIR and $EMBED_DIR (DB, subs, session, .env, node_modules)? (y/n): " DEL_FOLD || DEL_FOLD=""
    if [ "$DEL_FOLD" == "y" ]; then rm -rf "$WORK_DIR" "$EMBED_DIR"; else echo "  ℹ️ $EMBED_DIR kept (sidecar files/deps)."; fi
    echo "✅ Uninstall complete. (SSL certs /etc/letsencrypt එකේ ඒ විදියටම තියෙනවා)"
    echo "   Cloudflare Worker ($WORKER_NAME) ඉවත් කරන්න: cd $CDN_DIR && npx wrangler delete"
}

# ─────────────────────────────────────────────
# MAIN MENU
# ─────────────────────────────────────────────
check_root
clear
echo "================================================"
echo "   VNET MOVIES - STREAMING SERVER DEPLOYER"
echo "   Repo : github.com/$GITHUB_REPO"
echo "================================================"
echo "1. Full Install        (fresh: .env + systemd + Nginx/SSL + Worker + online embed)"
echo "2. Safe Update         (keep .env/DB/subs/sessions/venv; sync + restart + sidecar)"
echo "3. Full Reinstall      (backup state, rebuild venv, resync, full stack + sidecar)"
echo "4. Update Config       (.env) & Restart (+ online embed sidecar)"
echo "5. Deploy / Fix Cloudflare CDN Worker"
echo "6. Check Status & Logs"
echo "7. Setup / Repair Hourly Backups (Google Drive + cron)"
echo "8. Uninstall"
echo "9. Exit"
echo ""
read -r -p "Choose an option (1-9): " MAIN_OPT || MAIN_OPT="9"

case "$MAIN_OPT" in
    1) full_install ;;
    2) safe_update ;;
    3) full_reinstall ;;
    4) config_only ;;
    5) worker_only ;;
    6) show_status ;;
    7) setup_backup_system ;;
    8) uninstall_all ;;
    *) exit 0 ;;
esac
