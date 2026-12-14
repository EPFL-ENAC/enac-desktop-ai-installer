#!/usr/bin/env bash
# Desktop AI terminal installer for Linux and macOS.
# Installs Jan, signs in to the EPFL portal, selects an RCP API key,
# configures Jan for RCP AIaaS and runs a smoke test.
# https://github.com/EPFL-ENAC/enac-desktop-ai-installer
set -euo pipefail
export LC_ALL=C
umask 077

INSTALL_URL="https://github.com/EPFL-ENAC/enac-desktop-ai-installer/releases/latest/download/install.sh"

JAN_RELEASE_API="https://api.github.com/repos/janhq/jan/releases/latest"
JAN_NIGHTLY_URL="https://app.jan.ai/download/nightly"
# Tests override it: /Applications is read only on a build host.
JAN_APP_DIR="${JAN_APP_DIR:-/Applications}"

PORTAL_BASE="https://portal.rcp.epfl.ch"
PORTAL_KEYS_PAGE="$PORTAL_BASE/aiaas/keys"
PORTAL_KEYS_API="$PORTAL_BASE/aiaas/api/v1/keys"
PORTAL_NEW_KEY_MODAL="$PORTAL_BASE/aiaas/modal_key_new"
PORTAL_SHOW_SECRET="$PORTAL_BASE/aiaas/showsecret"
PORTAL_UA="desktop-ai-installer-cli"

INSTALL_TIMEOUT=900
SHORT_TIMEOUT=120
LOGIN_TIMEOUT_SECS=600
COOKIE_POLL_INTERVAL=1
COOKIE_POLL_MAX_ERRORS=15
SESSION_REPROBE_TICKS=5
HTTP_TIMEOUT=30
SMOKE_TIMEOUT=60

RCP_BASE_URL="https://inference-rcp.epfl.ch/v1"
MODEL_SMALL="epfl-aiaas/small"
MODEL_LARGE="epfl-aiaas/large"
MODEL_FRONTIER="epfl-aiaas/frontier"
SMOKE_PROMPT="Reply with the single word OK."
DEFAULT_KEY_NAME="DesktopAI"

RCP_SETTINGS='[{"key":"api-key","title":"API Key","description":"The OpenAI API uses API keys for authentication. Visit your [API Keys](https://platform.openai.com/account/api-keys) page to retrieve the API key you'"'"'ll use in your requests.","controller_type":"input","controller_props":{"placeholder":"Insert API Key","value":"","type":"password","input_actions":["unobscure","copy"]}},{"key":"base-url","title":"Base URL","description":"The base endpoint to use. See the [OpenAI API documentation](https://platform.openai.com/docs/api-reference/chat/create) for more information.","controller_type":"input","controller_props":{"placeholder":"https://api.openai.com/v1","value":"'"$RCP_BASE_URL"'"}}]'
NEW_MODEL_PROVIDER='{"state":{"providers":[],"selectedProvider":null,"selectedModel":null,"deletedModels":[]},"version":20}'
NEW_FAVORITE_MODELS='{"state":{"favoriteModels":[]},"version":0}'

OS=""
ARCH=""
CONFDIR=""
LOG_FILE=""
CHANNEL="stable"
# Name suffix of the channel: "" or "-nightly".
SUFFIX=""
JAN_FRESH_INSTALL=0
# Prompts read this fd. main() moves it to /dev/tty when stdin carries the
# script instead of the terminal (curl | bash).
TTY_FD=0
STTY_SAVED=""
SESSION_HEADER=""
SESSION_CSRF=""
MANUAL_TOKEN=""

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
sub() { printf '  %s\n' "$*"; }
warn() { printf '!! %s\n' "$*" >&2; }
die() { printf 'xx error: %s\n' "$*" >&2; exit 1; }

run_with_timeout() {
    local secs=$1
    shift
    if command -v timeout > /dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        # Stock macOS has no timeout(1): keep the child's output.
        local pid rc watcher tmp
        tmp=$(mktemp)
        "$@" > "$tmp" 2>&1 & pid=$!
        ( sleep "$secs"; kill "$pid" 2> /dev/null ) 2> /dev/null & watcher=$!
        wait "$pid" 2> /dev/null
        rc=$?
        kill "$watcher" 2> /dev/null || true
        wait "$watcher" 2> /dev/null || true
        cat "$tmp"
        rm -f "$tmp"
        return "$rc"
    fi
}

sha256_file() {
    if command -v sha256sum > /dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

html_unescape() {
    local s=$1
    s=${s//\&amp;/\&}
    s=${s//\&lt;/<}
    s=${s//\&gt;/>}
    s=${s//\&quot;/\"}
    s=${s//\&\#39;/"'"}
    printf '%s' "$s"
}

sqlq() {
    printf '%s' "$1" | sed -e "s/'/''/g"
}

# SQL reaches sqlite3 on stdin, never as an argv word: Linux caps one exec
# argument at 128 KiB (MAX_ARG_STRLEN) and a whole JSON body overruns it with
# "Argument list too long".
jvalid() {
    [[ $(sqlite3 :memory: <<< "SELECT json_valid('$(sqlq "$1")');") == "1" ]]
}

jtype_at() {
    sqlite3 :memory: <<< "SELECT json_type('$(sqlq "$1")', '$(sqlq "$2")');"
}

# JSON text of the value at the path, empty when the path is missing.
jraw_at() {
    sqlite3 :memory: <<< "SELECT json('$(sqlq "$1")') -> '$(sqlq "$2")';"
}

# SQL value at the path: the bare text of a JSON string.
jstr_at() {
    sqlite3 :memory: <<< "SELECT json_extract('$(sqlq "$1")', '$(sqlq "$2")');"
}

jset() {
    sqlite3 :memory: <<< "SELECT json_set('$(sqlq "$1")', '$(sqlq "$2")', json('$(sqlq "$3")'));"
}

model_json() {
    printf '{"id":"%s","model":"%s","name":"%s","capabilities":["vision","tools"],"version":"1.0","_userConfiguredCapabilities":true}' "$1" "$1" "$1"
}

# Replace the two RCP models by id in a model array, or append them.
# Callers run it in $(...), where bash turns set -e off.
upsert_models() {
    set -e
    local arr=$1 id i idx
    [[ $(jtype_at "$arr" '$') == "array" ]] || arr='[]'
    for id in "$MODEL_SMALL" "$MODEL_LARGE" "$MODEL_FRONTIER"; do
        idx=$(sqlite3 :memory: <<< "SELECT key FROM json_each('$(sqlq "$arr")') WHERE json_extract('$(sqlq "$arr")', fullkey || '.id') = '$id';")
        for i in ${idx:-#}; do
            arr=$(jset "$arr" "\$[$i]" "$(model_json "$id")")
        done
    done
    printf '%s' "$arr"
}

# Jan keeps each store in settings.json as a JSON-encoded string.
store_at() {
    local v
    v=$(jstr_at "$1" "\$.\"$2\"")
    [[ -n $v ]] || v=$3
    if ! jvalid "$v" || [[ $(jtype_at "$v" '$') != "object" ]]; then
        die "the $2 entry of the Jan settings is not a JSON object, fix it and rerun the installer"
    fi
    printf '%s' "$v"
}

# $1 settings.json text or empty, $2 API key, $3 1 when this run creates the file.
# Callers run it in $(...), where bash turns set -e off.
merge_settings() {
    set -e
    local doc=${1:-'{}'} token=$2 created=$3 mp fav p idx i flag=""
    mp=$(store_at "$doc" model-provider "$NEW_MODEL_PROVIDER")
    [[ $(jtype_at "$mp" '$.state.providers') == "array" ]] || mp=$(jset "$mp" '$.state.providers' '[]')
    idx=$(sqlite3 :memory: <<< "SELECT key FROM json_each('$(sqlq "$mp")', '\$.state.providers') WHERE lower(json_extract('$(sqlq "$mp")', fullkey || '.provider')) = 'rcp' LIMIT 1;")
    p='{"provider":"RCP","active":true,"models":[]}'
    [[ -z $idx ]] || p=$(jraw_at "$mp" "\$.state.providers[$idx]")
    p=$(sqlite3 :memory: <<< "SELECT json_set('$(sqlq "$p")', '\$.provider', 'RCP', '\$.active', json('true'), '\$.models', json('$(sqlq "$(upsert_models "$(jraw_at "$p" '$.models')")")'), '\$.settings', json('$(sqlq "$RCP_SETTINGS")'), '\$.base_url', '$RCP_BASE_URL', '\$.api_key', '$(sqlq "$token")');")
    mp=$(jset "$mp" "\$.state.providers[${idx:-#}]" "$p")
    for i in $(sqlite3 :memory: <<< "SELECT key FROM json_each('$(sqlq "$mp")', '\$.state.deletedModels') WHERE value IN ('$MODEL_SMALL', '$MODEL_LARGE', '$MODEL_FRONTIER') ORDER BY key DESC;"); do
        mp=$(sqlite3 :memory: <<< "SELECT json_remove('$(sqlq "$mp")', '\$.state.deletedModels[$i]');")
    done
    i=$(jtype_at "$mp" '$.state.selectedModel')
    if [[ -z $i || $i == "null" ]]; then
        mp=$(sqlite3 :memory: <<< "SELECT json_set('$(sqlq "$mp")', '\$.state.selectedProvider', 'RCP', '\$.state.selectedModel', json('$(model_json "$MODEL_LARGE")'));")
    fi
    fav=$(store_at "$doc" favorite-models "$NEW_FAVORITE_MODELS")
    fav=$(jset "$fav" '$.state.favoriteModels' "$(upsert_models "$(jraw_at "$fav" '$.state.favoriteModels')")")
    [[ $created == "1" ]] && flag=", '\$.__settings_migrated_to_backend__', 'true'"
    sqlite3 :memory: <<< "SELECT json_set('$(sqlq "$doc")', '\$.\"model-provider\"', '$(sqlq "$mp")', '\$.\"favorite-models\"', '$(sqlq "$fav")'$flag);"
}

set_channel() {
    CHANNEL=$1
    SUFFIX=""
    [[ $CHANNEL == "nightly" ]] && SUFFIX="-nightly"
    true
}

choose_channel() {
    local reply=""
    printf 'Jan channel: [S]table / [n]ightly:\n' >&2
    read -r -u "$TTY_FD" reply || die "aborted"
    set_channel stable
    if [[ $reply == [Nn]* ]]; then
        warn "the nightly build has no published checksum. The installer cannot verify it"
        printf 'Install it without verification? [y/N]:\n' >&2
        read -r -u "$TTY_FD" reply || die "aborted"
        if [[ $reply == [Yy] ]]; then set_channel nightly; fi
    fi
    sub "channel: $CHANNEL"
}

jan_data_root() {
    local base="${XDG_DATA_HOME:-$HOME/.local/share}"
    [[ $OS == "macos" ]] && base="$HOME/Library/Application Support"
    [[ ${JAN_DATA_ROOT:-} == /* ]] && base=$JAN_DATA_ROOT
    printf '%s/Jan%s\n' "$base" "$SUFFIX"
}

jan_settings_file() {
    local root folder=${JAN_DATA_FOLDER:-}
    root=$(jan_data_root)
    if [[ -z $folder && -f $root/settings.json ]]; then
        folder=$(jstr_at "$(cat "$root/settings.json")" '$.data_folder' 2> /dev/null || true)
    fi
    printf '%s/settings.json\n' "${folder:-$root/data}"
}

jan_app() {
    if [[ $OS == "macos" ]]; then
        printf '%s/Jan%s.app\n' "$JAN_APP_DIR" "$SUFFIX"
    else
        printf '%s/Applications/Jan%s.AppImage\n' "$HOME" "$SUFFIX"
    fi
}

desktop_entry() {
    printf '%s/.local/share/applications/jan%s.desktop\n' "$HOME" "$SUFFIX"
}

# Path of the installed Jan of the current channel.
installed_jan() {
    local app exec_line
    app=$(jan_app)
    if [[ $OS == "macos" ]]; then
        [[ -d $app ]] && printf '%s\n' "$app"
        return
    fi
    if [[ -x $app ]]; then
        printf '%s\n' "$app"
        return 0
    fi
    exec_line=$(sed -n 's/^Exec="\([^"]*\)".*/\1/p' "$(desktop_entry)" 2> /dev/null | head -1 || true)
    [[ $exec_line == *.AppImage && -x $exec_line ]] && printf '%s\n' "$exec_line"
}

# Linux cuts process names at 15 characters, so match the command line.
jan_running() {
    pgrep -f "(^|/)Jan-Desktop$SUFFIX( |\$)" > /dev/null 2>&1
}

wait_for_jan_quit() {
    while jan_running; do
        say "Jan is running. Quit Jan, then press Enter."
        read -r -u "$TTY_FD" _ || die "aborted"
    done
}

check_prereqs() {
    local c
    for c in curl sqlite3; do
        command -v "$c" > /dev/null 2>&1 || die "$c is required but missing (on Ubuntu: sudo apt install $c)"
    done
    if [[ $OS == "macos" ]]; then
        command -v open > /dev/null 2>&1 || die "the open command is required to launch the EPFL portal in a browser"
    else
        command -v xdg-open > /dev/null 2>&1 || die "xdg-open is required to launch the EPFL portal in a browser (on Ubuntu: sudo apt install xdg-utils)"
    fi
    [[ $(sqlite3 :memory: <<< "SELECT json_valid('{}');") == "1" ]] \
        || die "the sqlite3 binary lacks JSON support (json1), install a full sqlite3 build"
    [[ $(sqlite3 :memory: <<< "SELECT json('{}') -> '\$';") == "{}" ]] \
        || die "the sqlite3 binary lacks the JSON arrow operator (3.38+), install a newer sqlite3"
    if [[ $OS == "linux" ]] && command -v ldconfig > /dev/null 2>&1 && ! ldconfig -p 2> /dev/null | grep -q "libfuse.so.2"; then
        warn "libfuse2 is missing, the Jan AppImage may not start (on Ubuntu: sudo apt install libfuse2)"
    fi
    sub "curl, sqlite3 and the browser opener are present"
    sub "architecture: $OS/$ARCH"
}

check_network() {
    if curl -sS -m 5 -o /dev/null "$PORTAL_BASE" 2> /dev/null; then
        sub "network: $PORTAL_BASE is reachable"
    else
        die "no network: $PORTAL_BASE is not reachable (connect to the EPFL network or VPN and rerun)"
    fi
}

# Downloads the Jan package of the current channel to $1, prints the version.
download_jan() {
    local dest=$1 release row name url digest final
    if [[ -n $SUFFIX ]]; then
        local slug="linux-amd64-appimage"
        [[ $OS == "macos" ]] && slug="mac-universal"
        say "downloading Jan nightly ($slug)" >&2
        final=$(curl -fL --proto-redir =https --max-time "$INSTALL_TIMEOUT" -H "User-Agent: $PORTAL_UA" \
            -o "$dest" -w '%{url_effective}' "$JAN_NIGHTLY_URL/$slug") || die "could not download the Jan nightly build"
        [[ $final == https://* && $final != *undefined ]] || die "no Jan nightly build is available for $slug"
        printf 'nightly\n'
        return 0
    fi
    local pattern="_amd64.AppImage"
    [[ $OS == "macos" ]] && pattern="_universal.dmg"
    release=$(curl -fsSL --max-time "$HTTP_TIMEOUT" -H "Accept: application/vnd.github+json" -H "User-Agent: $PORTAL_UA" "$JAN_RELEASE_API") \
        || die "could not read the Jan release list from GitHub"
    row=$(sqlite3 -separator $'\t' :memory: <<< "SELECT json_extract(value,'\$.name'), json_extract(value,'\$.browser_download_url'), COALESCE(json_extract(value,'\$.digest'),'') FROM json_each('$(sqlq "$release")','\$.assets') WHERE json_extract(value,'\$.name') GLOB 'Jan_*$pattern' LIMIT 1;")
    IFS=$'\t' read -r name url digest <<< "$row"
    [[ -n $url ]] || die "the Jan release holds no asset named Jan_<version>$pattern"
    [[ $digest == sha256:* ]] || die "the Jan release lists no sha256 digest for $name"
    [[ $url == https://github.com/janhq/jan/releases/download/* ]] || die "the Jan release asset is not hosted on GitHub: $url"
    say "downloading $name" >&2
    curl -fL --max-time "$INSTALL_TIMEOUT" -H "User-Agent: $PORTAL_UA" -o "$dest" "$url" \
        || die "could not download $url"
    [[ $(sha256_file "$dest") == "${digest#sha256:}" ]] || die "the downloaded file $name does not match the published sha256"
    sub "checksum verified for $name" >&2
    jstr_at "$release" '$.tag_name' | sed 's/^v//'
}

write_desktop_entry() {
    local appimage=$1 icon=$2 file
    file=$(desktop_entry)
    mkdir -p "${file%/*}"
    cat > "$file" <<EOF
[Desktop Entry]
Type=Application
Name=Jan$SUFFIX
Exec="$appimage"
Icon=$icon
Terminal=false
Categories=Development;
EOF
    sub "wrote $file"
}

install_jan_linux() {
    local dest tmp version icon_tmp biggest f sz png="" icon="application-x-executable"
    dest=$(jan_app)
    tmp=$(mktemp -d)
    version=$(download_jan "$tmp/jan.AppImage")
    mkdir -p "${dest%/*}"
    rm -f "$dest"
    cp "$tmp/jan.AppImage" "$dest"
    chmod 755 "$dest"
    icon_tmp=$(mktemp -d)
    (cd "$icon_tmp" && run_with_timeout "$SHORT_TIMEOUT" "$dest" --appimage-extract '*.png' > /dev/null 2>&1) || true
    if [[ -d $icon_tmp/squashfs-root ]]; then
        biggest=0
        while IFS= read -r f; do
            sz=$(wc -c < "$f")
            if ((sz > biggest)); then
                biggest=$sz
                png=$f
            fi
        done < <(find "$icon_tmp/squashfs-root" -type f -name '*.png')
        if [[ -n $png ]]; then
            icon="$HOME/.local/share/icons/jan$SUFFIX.png"
            mkdir -p "${icon%/*}"
            cp "$png" "$icon"
        fi
    fi
    rm -rf "$icon_tmp" "$tmp"
    write_desktop_entry "$dest" "$icon"
    sub "installed Jan $version at $dest"
}

install_jan_macos() {
    local dest tmp mp app version
    dest=$(jan_app)
    tmp=$(mktemp -d)
    mp="$tmp/mount"
    mkdir -p "$mp"
    version=$(download_jan "$tmp/jan.dmg")
    run_with_timeout "$SHORT_TIMEOUT" hdiutil attach "$tmp/jan.dmg" -nobrowse -noverify -noautoopen -quiet -mountpoint "$mp" \
        || { rm -rf "$tmp"; die "could not mount the Jan disk image"; }
    app=$(find "$mp" -maxdepth 1 -name '*.app' | head -1)
    if [[ -z $app ]]; then
        hdiutil detach "$mp" -quiet 2> /dev/null || true
        rm -rf "$tmp"
        die "the Jan disk image holds no app"
    fi
    ditto "$app" "$dest"
    run_with_timeout "$SHORT_TIMEOUT" hdiutil detach "$mp" -quiet 2> /dev/null || true
    rm -rf "$tmp"
    sub "installed Jan $version at $dest"
}

install_jan() {
    step "[2/6] Installing Jan"
    choose_channel
    local existing
    if existing=$(installed_jan); then
        JAN_FRESH_INSTALL=0
        sub "Jan is already installed at $existing, skipping"
        return 0
    fi
    JAN_FRESH_INSTALL=1
    if [[ $OS == "macos" ]]; then install_jan_macos; else install_jan_linux; fi
}

# Secret headers go through stdin, not argv, so other local users cannot read them.
curl_secret() {
    local headers=$1
    shift
    printf '%s\n' "$headers" | curl -H @- "$@"
}

probe_session() {
    local header=$1 code
    code=$(curl_secret "Cookie: $header" -sS --max-time "$HTTP_TIMEOUT" -o /dev/null -w '%{http_code}' \
        -H "User-Agent: $PORTAL_UA" "$PORTAL_KEYS_PAGE" 2> /dev/null) || return 1
    [[ $code == 2* ]]
}

save_session() {
    printf '%s' "$SESSION_HEADER" > "$CONFDIR/portal-session"
    chmod 600 "$CONFDIR/portal-session"
}

try_saved_session() {
    local file="$CONFDIR/portal-session" header
    [[ -f $file ]] || return 1
    header=$(cat "$file")
    if [[ -n $header ]] && probe_session "$header"; then
        SESSION_HEADER=$header
        SESSION_CSRF=$(printf '%s' "$header" | sed -n 's/.*csrftoken=\([^;]*\).*/\1/p')
        sub "reusing the portal session saved by the previous run"
        return 0
    fi
    rm -f "$file"
    return 1
}

extract_pasted_session() {
    local line=$1 sid
    sid=$(printf '%s' "$line" | sed -n 's/.*sessionid[[:space:]]*=[[:space:]]*\([A-Za-z0-9_-][A-Za-z0-9_-]*\).*/\1/p')
    if [[ -z $sid && $line =~ ^[A-Za-z0-9_-]{20,}$ ]]; then
        sid=$line
    fi
    [[ -n $sid ]] || return 1
    printf '%s\n' "$sid"
}

portal_login() {
    step "[3/6] Signing in to the EPFL portal"
    if try_saved_session; then
        return 0
    fi
    local line sid code errs pending pending_ticks deadline
    say "opening $PORTAL_KEYS_PAGE in your browser"
    if [[ $OS == "macos" ]]; then
        open "$PORTAL_KEYS_PAGE" 2> /dev/null || warn "could not open a browser, open $PORTAL_KEYS_PAGE manually"
    else
        xdg-open "$PORTAL_KEYS_PAGE" 2> /dev/null || warn "could not open a browser, open $PORTAL_KEYS_PAGE manually"
    fi
    say ""
    say "Sign in with your EPFL account in the browser tab."
    say "This script cannot read the browser cookies, so while it polls, do one of:"
    say "  1. paste the sessionid cookie from the browser devtools (Application > Cookies), or"
    say "  2. paste a key secret shown on the portal keys page (it starts with sk-)."
    say "Polling every ${COOKIE_POLL_INTERVAL}s for up to ${LOGIN_TIMEOUT_SECS}s."
    say ""
    STTY_SAVED=$(stty -g <&"$TTY_FD" 2> /dev/null || true)
    [[ -n $STTY_SAVED ]] && stty -echo <&"$TTY_FD" 2> /dev/null || true
    pending=""
    pending_ticks=0
    errs=0
    deadline=$((SECONDS + LOGIN_TIMEOUT_SECS))
    while ((SECONDS < deadline)); do
        line=""
        if IFS= read -r -t "$COOKIE_POLL_INTERVAL" -u "$TTY_FD" line; then
            line=${line#"${line%%[![:space:]]*}"}
            if [[ $line == *sk-* ]]; then
                MANUAL_TOKEN=$(printf '%s' "$line" | grep -oE 'sk-[A-Za-z0-9_-]+' | head -1)
                if [[ -n $MANUAL_TOKEN ]]; then
                    say "stored a pasted key secret (value masked)"
                    __restore_tty
                    return 0
                fi
            else
                sid=$(extract_pasted_session "$line" || true)
                if [[ -n $sid ]]; then
                    local paste_csrf=""
                    paste_csrf=$(printf '%s' "$line" | sed -n 's/.*csrftoken[[:space:]]*=[[:space:]]*\([A-Za-z0-9_-]*\).*/\1/p')
                    local paste_header="sessionid=$sid"
                    [[ -n $paste_csrf ]] && paste_header+="; csrftoken=$paste_csrf"
                    if probe_session "$paste_header"; then
                        SESSION_HEADER=$paste_header
                        SESSION_CSRF=$paste_csrf
                        save_session
                        say "portal session verified (sessionid masked)"
                        __restore_tty
                        return 0
                    fi
                    pending="sessionid=$sid"
                    pending_ticks=0
                    say "that sessionid is not signed in yet, keep going in the browser, it will be retried"
                fi
            fi
        fi
        if [[ -n $pending ]]; then
            pending_ticks=$((pending_ticks + 1))
            if ((pending_ticks >= SESSION_REPROBE_TICKS)); then
                if probe_session "$pending"; then
                    SESSION_HEADER=$pending
                    save_session
                    say "portal session verified (sessionid masked)"
                    __restore_tty
                    return 0
                fi
                pending_ticks=0
            fi
        fi
        # The CLI cannot read the browser cookie store, so this GET is only a
        # reachability probe; sign-in happens through the pasted values above.
        code=$(curl -sS --max-time "$HTTP_TIMEOUT" -o /dev/null -w '%{http_code}' \
            -H "User-Agent: $PORTAL_UA" "$PORTAL_KEYS_PAGE" 2> /dev/null) || code=""
        if [[ -z $code ]]; then
            errs=$((errs + 1))
            if ((errs >= COOKIE_POLL_MAX_ERRORS)); then
                __restore_tty
                die "the portal is unreachable after $COOKIE_POLL_MAX_ERRORS failed checks"
            fi
        else
            errs=0
        fi
    done
    __restore_tty
    if ask_yn "The portal sign-in timed out. Try again?"; then
        portal_login
        return 0
    fi
    die "the portal sign-in timed out"
}

__restore_tty() {
    [[ -n $STTY_SAVED ]] && stty "$STTY_SAVED" <&"$TTY_FD" 2> /dev/null || true
    STTY_SAVED=""
}

ask_yn() {
    local reply=""
    printf '%s [Y/n]:\n' "$1" >&2
    read -r -u "$TTY_FD" reply || return 1
    [[ -z $reply || $reply == [Yy]* ]]
}

fetch_keys_json() {
    local hdr_out="$1" resp code url
    resp=$(curl_secret "Cookie: $SESSION_HEADER" -sSL --max-time "$HTTP_TIMEOUT" \
        -H "Accept: application/json" -H "User-Agent: $PORTAL_UA" \
        -o "$CONFDIR/.keys.json" -D "$hdr_out" -w '%{http_code} %{url_effective}' "$PORTAL_KEYS_API") \
        || die "could not list the RCP keys, is the portal session still valid?"
    code=${resp%% *}
    url=${resp#* }
    case $code in
        401 | 403) die "the portal session is not valid, rerun the installer to sign in again" ;;
        5*) die "the portal had a server error listing the keys, retry later" ;;
    esac
    case $url in
        "$PORTAL_BASE"/*) : ;;
        *) die "the portal redirected away from the keys page, sign in again and rerun the installer" ;;
    esac
    sqlite3 :memory: <<< "SELECT json(readfile('$CONFDIR/.keys.json'));" 2> /dev/null \
        || sqlite3 :memory: <<< "SELECT json('$(sqlq "$(cat "$CONFDIR/.keys.json")")');"
}

keys_selectable_tsv() {
    sqlite3 :memory: <<< "SELECT json_extract(value,'\$.id') || char(9) || COALESCE(json_extract(value,'\$.name'),'') || char(9) || COALESCE(json_extract(value,'\$.pool'),'') FROM json_each('$(sqlq "$1")') WHERE COALESCE(json_extract(value,'\$.is_application'),0) = 0 AND COALESCE(json_extract(value,'\$.is_legacy'),0) = 0 AND COALESCE(json_extract(value,'\$.is_enabled'),0) = 1 AND COALESCE(json_extract(value,'\$.is_pending'),0) = 0 ORDER BY json_extract(value,'\$.name');"
}

reveal_secret() {
    local key_id=$1 page token
    local hdr="Cookie: $SESSION_HEADER"
    if [[ -n $SESSION_CSRF ]]; then hdr+=$'\nX-CSRFToken: '$SESSION_CSRF; fi
    page=$(curl_secret "$hdr" -sSL --max-time "$HTTP_TIMEOUT" -H "Referer: $PORTAL_KEYS_PAGE" -H "HX-Request: true" \
        --data-urlencode "key=$key_id" "$PORTAL_SHOW_SECRET") || die "could not read the key secret from the portal"
    token=$(printf '%s' "$page" | grep -oE '(^|[^A-Za-z0-9_-])(sk-[A-Za-z0-9_-]+)' | awk '{ v=$0; if (substr(v,1,1) != "s") v=substr(v,2); if (length(v) > 8 && length(v) > m) { m = length(v); t = v } } END { print t }')
    [[ -n $token ]] || die "the portal response held no key secret"
    API_TOKEN=$token
}

suggest_key_name() {
    local keys_json=$1 i candidate
    for ((i = 2; i < 100; i++)); do
        candidate="$DEFAULT_KEY_NAME-$i"
        if ! sqlite3 :memory: <<< "SELECT 1 FROM json_each('$(sqlq "$keys_json")') WHERE json_extract(value,'\$.name')='$candidate';" | grep -q 1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    printf '%s\n' "$DEFAULT_KEY_NAME"
}

parse_modal_form() {
    local html=$1 tag v u
    # Form target like form_action: form tags only, hx-post then action, empty
    # and #-targets skipped. The live modal posts through an htmx footer
    # button, so no form tag matches and create_key_flow falls back to the
    # modal's final URL.
    FORM_URL=""
    while IFS= read -r tag; do
        [[ -n $tag ]] || continue
        for v in hx-post action; do
            u=$(printf '%s' "$tag" | grep -oE "$v=\"[^\"]*\"" | head -1) || true
            [[ -n $u ]] || continue
            u=${u#"$v=\""}
            u=${u%\"}
            if [[ -n $u && $u != "#"* ]]; then FORM_URL=$u; break 2; fi
        done
    done <<< "$(printf '%s' "$html" | tr '\n' ' ' | grep -oE '<form[^>]*>' || true)"
    [[ -n $FORM_URL ]] && FORM_URL=$(html_unescape "$FORM_URL")
    # CSRF like csrf_from_document: hidden input value, then the two meta
    # variants in the same order.
    MODAL_CSRF=$(printf '%s' "$html" | tr '\n' ' ' | sed -n 's/.*name="csrfmiddlewaretoken"[^>]*value="\([^"]*\)".*/\1/p' | head -1)
    if [[ -z $MODAL_CSRF ]]; then
        MODAL_CSRF=$(printf '%s' "$html" | tr '\n' ' ' | sed -n 's/.*name="csrf-token"[^>]*content="\([^"]*\)".*/\1/p' | head -1)
    fi
    if [[ -z $MODAL_CSRF ]]; then
        MODAL_CSRF=$(printf '%s' "$html" | tr '\n' ' ' | sed -n 's/.*name="csrfmiddlewaretoken"[^>]*content="\([^"]*\)".*/\1/p' | head -1)
    fi
    # Only the unit select: a greedy capture would leak the pool and usage
    # options of the sibling selects into the picker.
    local sel
    sel=$(printf '%s' "$html" | tr '\n' ' ' | sed 's/.*<select[^>]*name="unit"[^>]*>//; s#</select>.*##')
    UNITS_TSV=$(printf '%s' "$sel" \
        | grep -oE '<option[^>]*>[^<]*</option>' \
        | sed -E 's/<option[^>]*value="([^"]*)"[^>]*>([^<]*)<.*/\1\t\2/' \
        | awk -F'\t' '$2 != "" && $2 != "---------"' ) || true
}

create_key_flow() {
    local keys_json=$1
    local modal hdr_out form_url csrf name unit uchoice label resp body code final_url
    say "fetching the key creation form from the portal"
    hdr_out=$(mktemp)
    modal=$(curl_secret "Cookie: $SESSION_HEADER" -sSL --max-time "$HTTP_TIMEOUT" \
        -H "Referer: $PORTAL_KEYS_PAGE" -H "User-Agent: $PORTAL_UA" \
        -o "$CONFDIR/.modal.html" -D "$hdr_out" -w '%{url_effective}' "$PORTAL_NEW_KEY_MODAL") \
        || die "could not fetch the key creation form"
    fresh_csrf_from_headers "$hdr_out"
    parse_modal_form "$(cat "$CONFDIR/.modal.html")"
    rm -f "$hdr_out" "$CONFDIR/.modal.html"
    form_url=$FORM_URL
    [[ -n $form_url ]] || form_url=$modal
    case $form_url in
        http*) : ;;
        /*) form_url="$PORTAL_BASE$form_url" ;;
        *) form_url="${modal%/*}/$form_url" ;;
    esac
    [[ $form_url == "$PORTAL_BASE/aiaas"* ]] || die "the portal key form posts outside $PORTAL_BASE"
    # Django rotates the token on the form response, so the modal's hidden
    # field wins over the stale csrftoken cookie.
    csrf=${MODAL_CSRF:-$SESSION_CSRF}
    [[ -n $csrf ]] || die "the key creation form held no CSRF token"

    if [[ $(printf '%s\n' "${UNITS_TSV:-}" | grep -c . || true) -gt 1 ]]; then
        say "available units:"
        uchoice=$(pick_numbered_list "${UNITS_TSV}" "unit" 1)
        unit=$(printf '%s' "$uchoice" | cut -f1)
        label=$(printf '%s' "$uchoice" | cut -f2)
        sub "selected unit $label"
    else
        unit=$(printf '%s' "${UNITS_TSV:-}" | head -1 | cut -f1)
    fi

    name=$(ask_default_value "key name" "$DEFAULT_KEY_NAME")
    while :; do
        if [[ ! $name =~ ^[A-Za-z0-9_-]{1,15}$ ]]; then
            warn "the key name must be 1 to 15 characters from A-Z, a-z, 0-9, hyphen and underscore"
            name=$(ask_default_value "key name" "$name")
            continue
        fi
        if sqlite3 :memory: <<< "SELECT 1 FROM json_each('$(sqlq "$keys_json")') WHERE json_extract(value,'\$.name')='$name';" | grep -q 1; then
            local existing_id
            existing_id=$(sqlite3 :memory: <<< "SELECT json_extract(value,'\$.id') FROM json_each('$(sqlq "$keys_json")') WHERE json_extract(value,'\$.name')='$name' AND COALESCE(json_extract(value,'\$.is_application'),0) = 0 AND COALESCE(json_extract(value,'\$.is_legacy'),0) = 0 AND COALESCE(json_extract(value,'\$.is_enabled'),0) = 1 AND COALESCE(json_extract(value,'\$.is_pending'),0) = 0 LIMIT 1;")
            if [[ -n $existing_id ]] && ask_yn "a usable key named $name already exists, reuse it?"; then
                REVEAL_KEY_ID=$existing_id
                return 0
            fi
            local suggestion
            suggestion=$(suggest_key_name "$keys_json")
            say "name $name is taken, next free suggestion: $suggestion"
            name=$(ask_default_value "key name" "$suggestion")
            continue
        fi
        say "creating key $name on the portal"
        resp=$(curl_secret "Cookie: $SESSION_HEADER" -sS --max-time "$HTTP_TIMEOUT" -o "$CONFDIR/.create.html" -w '%{http_code} %{url_effective}' -X POST "$form_url" \
            -H "Referer: $form_url" -H "HX-Request: true" \
            -H "Content-Type: application/x-www-form-urlencoded" -H "User-Agent: $PORTAL_UA" \
            --data-urlencode "csrfmiddlewaretoken=$csrf" \
            --data-urlencode "name=$name" \
            --data-urlencode "unit=$unit" \
            --data "pool=BASIC" \
            --data "usage=PERSONAL") || die "could not submit the key creation form"
        code=${resp%% *}
        final_url=${resp#* }
        body=$(cat "$CONFDIR/.create.html")
        rm -f "$CONFDIR/.create.html"
        case $code in
            401 | 403) die "the portal session or CSRF token expired, rerun the installer" ;;
            5*) die "the portal had a server error creating the key, retry later" ;;
        esac
        case $final_url in
            "$PORTAL_BASE/aiaas"*) : ;;
            *) die "the portal redirected away during key creation, sign in again and rerun" ;;
        esac
        if printf '%s' "$body" | grep -qiE 'errorlist|already exists|invalid'; then
            local suggestion
            suggestion=$(suggest_key_name "$keys_json")
            warn "the portal refused the key name $name, next free suggestion: $suggestion"
            name=$(ask_default_value "key name" "$suggestion")
            continue
        fi
        say "key $name created on the portal, reading its secret"
        hdr_out=$(mktemp)
        keys_json=$(fetch_keys_json "$hdr_out")
        rm -f "$hdr_out"
        REVEAL_KEY_ID=$(sqlite3 :memory: <<< "SELECT json_extract(value,'\$.id') FROM json_each('$(sqlq "$keys_json")') WHERE json_extract(value,'\$.name')='$name' AND COALESCE(json_extract(value,'\$.is_application'),0) = 0 AND COALESCE(json_extract(value,'\$.is_legacy'),0) = 0 AND COALESCE(json_extract(value,'\$.is_enabled'),0) = 1 AND COALESCE(json_extract(value,'\$.is_pending'),0) = 0 LIMIT 1;")
        [[ -n $REVEAL_KEY_ID && $REVEAL_KEY_ID != "null" ]] || die "the created key $name did not appear in the key list"
        return 0
    done
}

pick_numbered_list() {
    local tsv=$1 what=$2 default=$3 i n
    n=$(printf '%s\n' "$tsv" | grep -c . || true)
    for ((i = 1; i <= n; i++)); do
        printf '  %d) %s\n' "$i" "$(printf '%s\n' "$tsv" | sed -n "${i}p" | cut -f2)" >&2
    done
    local reply choice=""
    while :; do
        printf 'select %s [%s]:\n' "$what" "$default" >&2
        read -r -u "$TTY_FD" reply || die "aborted"
        reply=${reply:-$default}
        if [[ $reply =~ ^[0-9]+$ ]] && ((reply >= 1 && reply <= n)); then
            break
        fi
        warn "pick a number between 1 and $n"
    done
    choice=$(printf '%s\n' "$tsv" | sed -n "${reply}p")
    printf '%s\n' "$choice"
}

ask_default_value() {
    local what=$1 default=$2 reply=""
    printf '%s [%s]:\n' "$what" "$default" >&2
    read -r -u "$TTY_FD" reply || die "aborted"
    reply=${reply#"${reply%%[![:space:]]*}"}
    reply=${reply%"${reply##*[![:space:]]}"}
    printf '%s\n' "${reply:-$default}"
}

rcp_key_step() {
    step "[4/6] Selecting an RCP AIaaS key"
    if [[ -n $MANUAL_TOKEN ]]; then
        sub "using the key secret pasted during sign-in"
        API_TOKEN=$MANUAL_TOKEN
        return 0
    fi
    local hdr_out keys_json named_id
    hdr_out=$(mktemp)
    keys_json=$(fetch_keys_json "$hdr_out")
    rm -f "$hdr_out"
    named_id=$(sqlite3 :memory: <<< "SELECT json_extract(value,'\$.id') FROM json_each('$(sqlq "$keys_json")') WHERE json_extract(value,'\$.name')='$DEFAULT_KEY_NAME' AND COALESCE(json_extract(value,'\$.is_application'),0) = 0 AND COALESCE(json_extract(value,'\$.is_legacy'),0) = 0 AND COALESCE(json_extract(value,'\$.is_enabled'),0) = 1 AND COALESCE(json_extract(value,'\$.is_pending'),0) = 0 LIMIT 1;")
    if [[ -n $named_id && $named_id != "null" ]]; then
        sub "reusing the existing key named $DEFAULT_KEY_NAME"
        reveal_secret "$named_id"
        return 0
    fi
    local tsv count choice line id name pool label token
    tsv=$(keys_selectable_tsv "$keys_json")
    count=$(printf '%s\n' "$tsv" | grep -c . || true)
    if ((count > 0)); then
        say "existing API keys:"
        printf '%s\n' "$tsv" | awk -F'\t' '{ p = (tolower($3) == "premium") ? "premium" : "basic"; print "  " NR ") " $2 " (" p ")" }'
        say "  n) create a new key"
        local reply
        printf 'select a key or n [new]:\n' >&2
        read -r -u "$TTY_FD" reply || die "aborted"
        if [[ $reply == [Nn]* ]]; then
            create_key_flow "$keys_json"
            reveal_secret "$REVEAL_KEY_ID"
            return 0
        fi
        if [[ $reply =~ ^[0-9]+$ ]] && ((reply >= 1 && reply <= count)); then
            line=$(printf '%s\n' "$tsv" | sed -n "${reply}p")
            id=$(printf '%s' "$line" | cut -f1)
            name=$(printf '%s' "$line" | cut -f2)
            pool=$(printf '%s' "$line" | cut -f3)
            label="basic"
            [[ $(printf '%s' "$pool" | tr '[:upper:]' '[:lower:]') == "premium" ]] && label="premium"
            sub "using key $name ($label)"
            reveal_secret "$id"
            return 0
        fi
        warn "no selection, creating a new key"
    fi
    create_key_flow "$keys_json"
    reveal_secret "$REVEAL_KEY_ID"
}

fresh_csrf_from_headers() {
    local v
    # The first Set-Cookie wins, like the Rust header parse.
    v=$(grep -i '^set-cookie:.*csrftoken=' "$1" | head -1 | sed -n 's/^[Ss]et-[Cc]ookie:.*csrftoken=\([^;]*\).*/\1/p' || true)
    if [[ -n $v ]]; then SESSION_CSRF=$v; fi
    true
}

configure_jan() {
    step "[5/6] Configuring Jan"
    wait_for_jan_quit
    local file doc="" created=0 out
    file=$(jan_settings_file)
    if [[ -f $file ]]; then
        doc=$(cat "$file")
        if ! jvalid "$doc" || [[ $(jtype_at "$doc" '$') != "object" ]]; then
            die "$file is not a JSON object, fix it and rerun the installer"
        fi
    elif [[ $JAN_FRESH_INSTALL == "1" ]]; then
        created=1
    else
        die "Jan has no settings file yet ($file). Start Jan once, quit it, then rerun the installer."
    fi
    out=$(merge_settings "$doc" "$API_TOKEN" "$created")
    if [[ -n $doc && $out == "$(sqlite3 :memory: <<< "SELECT json('$(sqlq "$doc")');")" ]]; then
        sub "Jan settings already up to date ($file)"
        return 0
    fi
    mkdir -p "${file%/*}"
    if [[ -f $file && ! -e $file.bak ]]; then
        cp "$file" "$file.bak"
        chmod 600 "$file.bak"
        sub "saved a backup at $file.bak"
    fi
    printf '%s\n' "$out" > "$file.tmp"
    chmod 600 "$file.tmp"
    mv -f "$file.tmp" "$file"
    sub "wrote $file"
}

smoke_test() {
    local tmp code body answer
    say "running the smoke test: $MODEL_SMALL answers one prompt"
    tmp=$(mktemp)
    code=$(curl_secret "Authorization: Bearer $API_TOKEN" -sS --max-time "$SMOKE_TIMEOUT" -o "$tmp" -w '%{http_code}' \
        -H "Content-Type: application/json" -H "User-Agent: $PORTAL_UA" \
        --data "{\"model\":\"$MODEL_SMALL\",\"messages\":[{\"role\":\"user\",\"content\":\"$SMOKE_PROMPT\"}]}" \
        "$RCP_BASE_URL/chat/completions") || code=""
    body=$(cat "$tmp")
    rm -f "$tmp"
    answer=$(sqlite3 :memory: <<< "SELECT 'ok:' || COALESCE(json_extract('$(sqlq "$body")', '\$.choices[0].message.content'), '') WHERE json_valid('$(sqlq "$body")') AND json_array_length('$(sqlq "$body")', '\$.choices') > 0;" 2> /dev/null || true)
    if [[ $code == 2* && $answer == ok:* ]]; then
        answer=${answer#ok:}
        sub "$MODEL_SMALL answered: ${answer:0:200}"
        return 0
    fi
    warn "smoke test failed (HTTP status ${code:-none})"
    printf '    %s\n' "${body:0:500}" >&2
    return 1
}

launch_jan() {
    local app
    app=$(installed_jan) || { warn "Jan was not found, start it from the applications menu"; return 0; }
    if [[ $OS == "macos" ]]; then
        open -a "$app" || warn "could not start Jan, start it from the Applications folder"
    else
        nohup "$app" > /dev/null 2>&1 &
        disown
    fi
    sub "started Jan ($app)"
}

print_summary() {
    say ""
    say "==> Summary"
    sub "Jan ($CHANNEL) is installed: $(installed_jan || jan_app)"
    sub "provider: RCP ($RCP_BASE_URL)"
    sub "models: $MODEL_SMALL, $MODEL_LARGE and $MODEL_FRONTIER"
    sub "settings: $(jan_settings_file)"
    sub "log: $LOG_FILE"
    sub "Jan moves the API key to the system keyring on its first start"
}

detect_platform() {
    OS=$(uname -s)
    ARCH=$(uname -m)
    case $OS in
        Darwin) OS="macos" ;;
        Linux) OS="linux" ;;
        *) die "unsupported operating system: $OS (Linux and macOS only)" ;;
    esac
    case $ARCH in
        x86_64) ;;
        arm64 | aarch64) ARCH="aarch64" ;;
        *) die "unsupported architecture: $ARCH" ;;
    esac
    if [[ $OS == "linux" && $ARCH == "aarch64" ]]; then
        die "Jan has no Linux arm64 build"
    fi
}

main() {
    if [[ $# -gt 0 ]]; then
        die "this installer takes no arguments"
    fi
    # A piped install (curl | bash) puts this script on stdin, so stdin cannot
    # answer the prompts. fd 9 rather than {var}: macOS ships bash 3.2.
    if [[ ! -t 0 ]] && { exec 9<> /dev/tty; } 2> /dev/null; then
        TTY_FD=9
    fi
    if [[ ! -t $TTY_FD ]]; then
        printf 'This installer needs an interactive terminal (no TTY available).\n'
        printf 'Run it with:\n  bash <(curl -fsSL %s)\n' "$INSTALL_URL"
        exit 1
    fi
    detect_platform
    CONFDIR="${XDG_CONFIG_HOME:-$HOME/.config}/desktop-ai-installer"
    mkdir -p "$CONFDIR"
    LOG_FILE="$CONFDIR/install.log"
    # GNU sed takes -u, BSD sed takes -l, to keep the masking filter line-buffered.
    # The filter is line oriented, so every prompt must end its line or the user
    # sees nothing until the next newline lands.
    sed_flags=(-E)
    [[ $OS == "macos" ]] && sed_flags=(-l "${sed_flags[@]}")
    [[ $OS == "linux" ]] && sed_flags=(-u "${sed_flags[@]}")
    exec > >(sed "${sed_flags[@]}" -e 's/sk-[A-Za-z0-9_-]{6,}/sk-***masked***/g; s/(sessionid=)[^;[:space:]]+/\1***masked***/g; s/(csrftoken=)[^;[:space:]]+/\1***masked***/g' | tee -a "$LOG_FILE") 2>&1
    chmod 600 "$LOG_FILE" 2> /dev/null || true
    trap cleanup EXIT
    trap 'exit 130' INT

    say "Desktop AI terminal installer ($(date -u '+%Y-%m-%dT%H:%M:%SZ'))"
    step "[1/6] Checking prerequisites and network"
    check_prereqs
    check_network
    install_jan
    portal_login
    rcp_key_step
    configure_jan
    step "[6/6] Testing the key and starting Jan"
    if ! smoke_test; then
        print_summary
        die "the smoke test failed, fix the cause above and rerun the installer"
    fi
    launch_jan
    print_summary
    say "done"
}

cleanup() {
    __restore_tty
    exec 1>&- 2>&- || true
    sleep 0.2
}

# BASH_SOURCE is unset when bash reads this file from a pipe or from -c.
if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
