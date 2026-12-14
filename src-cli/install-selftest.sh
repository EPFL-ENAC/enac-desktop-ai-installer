#!/usr/bin/env bash
# Selftest for src-cli/install.sh. Sources the installer with HOME, curl,
# pgrep, uname, hdiutil, ditto and the browser openers stubbed, then asserts
# on the helpers and the end-to-end flows that stay inside the stubbed HOME.
# Needs jq to decode the written settings.json.
# Run: bash src-cli/install-selftest.sh
set -euo pipefail
cd "$(dirname "$0")/.."

ASSERTS=0
assert_eq() {
    local desc=$1 actual=$2 expected=$3
    if [[ $actual == "$expected" ]]; then
        ASSERTS=$((ASSERTS + 1))
    else
        printf 'FAIL %s\n  actual  : %s\n  expected: %s\n' "$desc" "$actual" "$expected" >&2
        exit 1
    fi
}
assert_match() {
    local desc=$1 actual=$2 pattern=$3
    if [[ $actual =~ $pattern ]]; then
        ASSERTS=$((ASSERTS + 1))
    else
        printf 'FAIL %s\n  actual: %s\n  want match: %s\n' "$desc" "$actual" "$pattern" >&2
        exit 1
    fi
}
# Runs in the background: an if condition would turn off set -e in the
# installer functions and hide a die inside a command substitution.
assert_fail() {
    local desc=$1
    shift
    ( "$@" ) > /dev/null 2>&1 &
    if wait $!; then
        printf 'FAIL %s: expected a nonzero exit\n' "$desc" >&2
        exit 1
    fi
    ASSERTS=$((ASSERTS + 1))
}

ST_HOME=$(mktemp -d)
ST_WORK=$(mktemp -d)
trap 'rm -rf "$ST_HOME" "$ST_WORK"' EXIT
ST_CURL_LOG="$ST_WORK/curl.log"
ST_CURL_STDIN="$ST_WORK/curl.stdin"
ST_RELEASE_FILE="$ST_WORK/release.json"
ST_KEYS_FILE="$ST_WORK/keys.json"
ST_KEYS_FILE2="$ST_WORK/keys2.json"
ST_CREATED="$ST_WORK/created"
ST_RUNNING="$ST_WORK/running"
ST_NIGHTLY_FINAL=""
ST_SMOKE_CODE=200
ST_UNAME_S="Linux"
ST_UNAME_M="x86_64"
export HOME="$ST_HOME"
export XDG_DATA_HOME="$ST_HOME/.local/share"
export XDG_CONFIG_HOME="$ST_HOME/.config"
unset JAN_DATA_ROOT JAN_DATA_FOLDER
FIXTURE="src-tauri/fixtures/jan-settings-fresh.json"

RELEASE_VERSION="0.8.8"
DMG_ASSET="Jan_${RELEASE_VERSION}_universal.dmg"
APPIMAGE_ASSET="Jan_${RELEASE_VERSION}_amd64.AppImage"
FAKE_BYTES="fake-binary12345"
FAKE_SHA=$(printf '%s' "$FAKE_BYTES" | sha256sum | awk '{print $1}')

write_release() {
    cat > "$ST_RELEASE_FILE" <<EOF
{"tag_name":"v$RELEASE_VERSION","assets":[
 {"name":"Jan_${RELEASE_VERSION}_x64-setup.exe","browser_download_url":"https://github.com/janhq/jan/releases/download/v1/x64-setup.exe","digest":"sha256:00"},
 {"name":"$DMG_ASSET","browser_download_url":"https://github.com/janhq/jan/releases/download/v1/$DMG_ASSET","digest":"sha256:$1"},
 {"name":"$APPIMAGE_ASSET","browser_download_url":"https://github.com/janhq/jan/releases/download/v1/$APPIMAGE_ASSET","digest":"sha256:$1"}
]}
EOF
}
write_release "$FAKE_SHA"
cat > "$ST_KEYS_FILE" <<'EOF'
[{"id":"keys_2","name":"RCP Key","is_enabled":1},{"id":"keys_3","name":"Secondary","is_enabled":1},{"id":"keys_4","name":"Disabled","is_enabled":0},{"id":"keys_5","name":"Pending","is_enabled":1,"is_pending":1},{"id":"keys_6","name":"AppKey","is_enabled":1,"is_application":1},{"id":"keys_7","name":"Old","is_enabled":1,"is_legacy":1},{"id":"keys_8","name":"Premium Key","is_enabled":1,"pool":"PREMIUM"}]
EOF
cat > "$ST_KEYS_FILE2" <<'EOF'
[{"id":"keys_2","name":"RCP Key","is_enabled":1},{"id":"keys_3","name":"Secondary","is_enabled":1},{"id":"keys_4","name":"Disabled","is_enabled":0},{"id":"keys_5","name":"Pending","is_enabled":1,"is_pending":1},{"id":"keys_6","name":"AppKey","is_enabled":1,"is_application":1},{"id":"keys_7","name":"Old","is_enabled":1,"is_legacy":1},{"id":"keys_8","name":"Premium Key","is_enabled":1,"pool":"PREMIUM"},{"id":"keys_9","name":"DesktopAI","is_enabled":1}]
EOF

mock_curl() {
    local -a args=("$@")
    local i url="" out="/dev/null" w_fmt="" a code=200 eff
    for ((i = 0; i < ${#args[@]}; i++)); do
        a=${args[i]}
        case $a in
            -o) out=${args[i + 1]}; ((i += 1)) ;;
            -w) w_fmt=${args[i + 1]}; ((i += 1)) ;;
            http*) url=$a ;;
            @-) cat >> "$ST_CURL_STDIN" ;;
        esac
    done
    printf '%s\n' "$*" >> "$ST_CURL_LOG"
    eff=$url
    local body=""
    case $url in
        *.dmg | *.AppImage) body=$FAKE_BYTES ;;
        "$JAN_NIGHTLY_URL"/*)
            body=$FAKE_BYTES
            eff=${ST_NIGHTLY_FINAL:-https://cdn.example.test/jan-nightly.bin}
            ;;
        "$JAN_RELEASE_API") body=$(cat "$ST_RELEASE_FILE") ;;
        */chat/completions)
            code=$ST_SMOKE_CODE
            body='{"choices":[{"message":{"content":"OK"}}]}'
            [[ $code == 2* ]] || body='{"error":"unauthorized"}'
            ;;
        *"/aiaas/api/v1/keys")
            if [[ -s $ST_CREATED ]]; then body=$(cat "$ST_KEYS_FILE2"); else body=$(cat "$ST_KEYS_FILE"); fi
            ;;
        "$PORTAL_NEW_KEY_MODAL") body='<html><form method="post" action="/aiaas/create_key"><input type="hidden" name="csrfmiddlewaretoken" value="csrfTOKEN123"><select name="unit"><option value="">---------</option><option value="lab1" selected>Lab One</option><option value="lab2">Lab Two</option></select><select name="pool"><option value="BASIC">Basic</option><option value="PREMIUM">Premium</option></select><select name="usage"><option value="PERSONAL">Personal</option><option value="APPLICATION">Application</option></select></form></html>' ;;
        *"/aiaas/create_key")
            body='created'
            printf '1' > "$ST_CREATED"
            ;;
        *"/aiaas/showsecret") body='<code>sk-aaaa1111bbbb2222cccc3333</code>' ;;
    esac
    if [[ $out != /dev/null ]]; then
        printf '%s' "$body" > "$out"
    else
        printf '%s' "$body"
    fi
    if [[ -n $w_fmt ]]; then
        w_fmt=${w_fmt//'%{http_code}'/$code}
        printf '%s' "${w_fmt//'%{url_effective}'/$eff}"
    fi
}
curl() { mock_curl "$@"; }
open() { printf '%s\n' "$*" >> "$ST_WORK/open.log"; }
xdg-open() { :; }
run_with_timeout() { shift; "$@"; }
timeout() { shift; "$@"; }
uname() { if [[ $1 == "-s" ]]; then printf '%s\n' "$ST_UNAME_S"; else printf '%s\n' "$ST_UNAME_M"; fi; }
# Jan runs until the first check, as if the user quit it after the prompt.
pgrep() {
    printf '%s\n' "$*" >> "$ST_WORK/pgrep.log"
    [[ -e $ST_RUNNING ]] && rm -f "$ST_RUNNING"
}
hdiutil() {
    local -a args=("$@") mp="" i
    for ((i = 1; i < ${#args[@]}; i++)); do
        if [[ ${args[i]} == "-mountpoint" ]]; then mp=${args[i + 1]}; fi
    done
    case $1 in
        attach)
            mkdir -p "$mp/Jan$SUFFIX.app/Contents/MacOS"
            printf 'macbin' > "$mp/Jan$SUFFIX.app/Contents/MacOS/Jan-Desktop$SUFFIX"
            ;;
        detach) rm -rf "$mp" ;;
    esac
    return 0
}
ditto() { mkdir -p "$2"; cp -R "$1/." "$2/"; }

# shellcheck disable=SC1091
source src-cli/install.sh

selftest_reset() {
    rm -rf "$ST_HOME/.config" "$ST_HOME/.local" "$ST_HOME/Applications" "$ST_WORK/Applications"
    mkdir -p "$ST_HOME/.config/desktop-ai-installer"
    CONFDIR="$ST_HOME/.config/desktop-ai-installer"
    # fixture globals for the stubbed environment, read by the installer at runtime
    # shellcheck disable=SC2034
    LOG_FILE="$CONFDIR/install.log"
    # shellcheck disable=SC2034
    SESSION_HEADER="" SESSION_CSRF="" MANUAL_TOKEN="" API_TOKEN="" REVEAL_KEY_ID=""
    # shellcheck disable=SC2034
    FORM_URL="" MODAL_CSRF="" UNITS_TSV=""
    # shellcheck disable=SC2034
    OS="linux" ARCH="x86_64" JAN_FRESH_INSTALL=0
    set_channel stable
    : > "$ST_CURL_LOG"
    : > "$ST_CURL_STDIN"
    rm -f "$ST_CREATED" "$ST_RUNNING"
}
selftest_reset

decode() {
    jq -S 'with_entries(if .key == "__settings_migrated_to_backend__" then . else .value |= fromjson end)' "$1"
}

# 1. platform: arm64 Linux stops, arm64 macOS and x64 Linux pass
assert_match "linux arm64 stops" "$( (ST_UNAME_M=aarch64 detect_platform) 2>&1 || true)" 'Jan has no Linux arm64 build'
assert_fail "linux arm64 exits nonzero" eval 'ST_UNAME_M=arm64 detect_platform'
ST_UNAME_S=Darwin ST_UNAME_M=arm64 detect_platform
assert_eq "macOS arm64 accepted" "$OS/$ARCH" "macos/aarch64"
detect_platform
assert_eq "linux x64 accepted" "$OS/$ARCH" "linux/x86_64"

# 2. channel prompt: stable by default, nightly on n
choose_channel <<< "" > /dev/null 2>&1
assert_eq "empty reply picks stable" "$CHANNEL/$SUFFIX" "stable/"
choose_channel <<< $'n\ny' > /dev/null 2>&1
assert_eq "n then y picks nightly" "$CHANNEL/$SUFFIX" "nightly/-nightly"
out=$(choose_channel <<< $'n\nn' 2>&1)
assert_match "nightly warns about the missing checksum" "$out" 'no published checksum'
choose_channel <<< $'n\n' > /dev/null 2>&1
assert_eq "nightly without y falls back to stable" "$CHANNEL/$SUFFIX" "stable/"
choose_channel <<< "S" > /dev/null 2>&1
assert_eq "S picks stable" "$CHANNEL" "stable"

# 3. Jan paths per channel and override
selftest_reset
assert_eq "linux stable settings" "$(jan_settings_file)" "$XDG_DATA_HOME/Jan/data/settings.json"
set_channel nightly
assert_eq "linux nightly settings" "$(jan_settings_file)" "$XDG_DATA_HOME/Jan-nightly/data/settings.json"
assert_eq "macOS nightly data root" "$(OS=macos jan_data_root)" "$HOME/Library/Application Support/Jan-nightly"
assert_eq "JAN_DATA_ROOT replaces the base" "$(JAN_DATA_ROOT=/srv/x jan_data_root)" "/srv/x/Jan-nightly"
assert_eq "relative JAN_DATA_ROOT ignored" "$(JAN_DATA_ROOT=rel jan_data_root)" "$XDG_DATA_HOME/Jan-nightly"
mkdir -p "$XDG_DATA_HOME/Jan-nightly"
printf '{"data_folder":"/data/jan folder"}' > "$XDG_DATA_HOME/Jan-nightly/settings.json"
assert_eq "data_folder followed" "$(jan_settings_file)" "/data/jan folder/settings.json"
assert_eq "JAN_DATA_FOLDER wins" "$(JAN_DATA_FOLDER=/env/dir jan_settings_file)" "/env/dir/settings.json"
assert_eq "linux nightly app" "$(jan_app)" "$HOME/Applications/Jan-nightly.AppImage"
assert_eq "linux nightly desktop entry" "$(desktop_entry)" "$HOME/.local/share/applications/jan-nightly.desktop"
assert_eq "macOS stable app" "$(OS=macos SUFFIX='' JAN_APP_DIR=/Applications jan_app)" "/Applications/Jan.app"

# 4. Linux stable install: digest checked, AppImage and desktop entry, then skipped
selftest_reset
install_jan <<< "" > "$ST_WORK/out" 2>&1
assert_eq "stable AppImage bytes" "$(cat "$HOME/Applications/Jan.AppImage")" "$FAKE_BYTES"
assert_match "digest verified" "$(cat "$ST_WORK/out")" "checksum verified for $APPIMAGE_ASSET"
assert_match "version reported" "$(cat "$ST_WORK/out")" "installed Jan $RELEASE_VERSION at"
assert_match "desktop entry exec" "$(cat "$HOME/.local/share/applications/jan.desktop")" "Exec=\"$HOME/Applications/Jan.AppImage\""
assert_eq "fresh install flagged" "$JAN_FRESH_INSTALL" "1"
: > "$ST_CURL_LOG"
install_jan <<< "" > "$ST_WORK/out" 2>&1
assert_match "second run skips" "$(cat "$ST_WORK/out")" 'already installed'
assert_eq "second run downloads nothing" "$(grep -c . "$ST_CURL_LOG" || true)" "0"
assert_eq "present install not fresh" "$JAN_FRESH_INSTALL" "0"

# 5. a wrong digest stops the install
selftest_reset
write_release "deadbeef"
assert_fail "digest mismatch dies" install_jan_linux
assert_eq "no AppImage after a bad digest" "$([[ -e $HOME/Applications/Jan.AppImage ]] && echo present || echo absent)" "absent"
write_release "$FAKE_SHA"

# 6. Linux nightly install, and the undefined nightly URL failure
selftest_reset
install_jan <<< $'n\ny' > /dev/null 2>&1
assert_eq "nightly AppImage bytes" "$(cat "$HOME/Applications/Jan-nightly.AppImage")" "$FAKE_BYTES"
assert_eq "nightly desktop entry" "$([[ -f $HOME/.local/share/applications/jan-nightly.desktop ]] && echo yes)" "yes"
assert_match "nightly slug" "$(cat "$ST_CURL_LOG")" "$JAN_NIGHTLY_URL/linux-amd64-appimage"
assert_eq "stable left alone" "$([[ -e $HOME/Applications/Jan.AppImage ]] && echo present || echo absent)" "absent"
selftest_reset
set_channel nightly
ST_NIGHTLY_FINAL="https://app.jan.ai/download/undefined"
assert_fail "undefined nightly URL dies" install_jan_linux
ST_NIGHTLY_FINAL=""

# 7. macOS install per channel into an overridable app dir
selftest_reset
JAN_APP_DIR="$ST_WORK/Applications"
OS=macos
install_jan <<< "" > /dev/null 2>&1
assert_eq "macOS stable app" "$(cat "$JAN_APP_DIR/Jan.app/Contents/MacOS/Jan-Desktop")" "macbin"
install_jan <<< $'n\ny' > /dev/null 2>&1
assert_eq "macOS nightly app" "$(cat "$JAN_APP_DIR/Jan-nightly.app/Contents/MacOS/Jan-Desktop-nightly")" "macbin"
assert_match "nightly mac slug" "$(cat "$ST_CURL_LOG")" "$JAN_NIGHTLY_URL/mac-universal"
launch_jan > /dev/null
assert_match "macOS launch opens the app" "$(cat "$ST_WORK/open.log")" "-a $JAN_APP_DIR/Jan-nightly.app"

# 8. fresh settings equal the fixture, mode 600, second run changes nothing
selftest_reset
JAN_FRESH_INSTALL=1
API_TOKEN="sk-test"
configure_jan > /dev/null
SETTINGS="$XDG_DATA_HOME/Jan/data/settings.json"
assert_eq "fresh merge equals the fixture" "$(decode "$SETTINGS")" "$(jq -S . "$FIXTURE")"
assert_eq "settings mode 600" "$(stat -c %a "$SETTINGS")" "600"
assert_eq "model-provider is stored as a string" "$(jq -r '."model-provider" | type' "$SETTINGS")" "string"
INODE=$(stat -c %i "$SETTINGS")
out=$(configure_jan)
assert_match "second run reports no change" "$out" 'already up to date'
assert_eq "second run keeps the file" "$(stat -c %i "$SETTINGS")" "$INODE"
assert_eq "no backup for a created file" "$([[ -e $SETTINGS.bak ]] && echo present || echo absent)" "absent"

# 9. Jan installed before without settings.json stops with the first-run message
selftest_reset
API_TOKEN="sk-test"
assert_match "first-run message" "$( (configure_jan) 2>&1 || true)" 'Start Jan once, quit it, then rerun the installer'
assert_fail "first-run stop exits nonzero" configure_jan

# 10. merge into an existing file: other providers, rcp in another case,
# selected model, deleted models, favorites and foreign keys
selftest_reset
mkdir -p "${SETTINGS%/*}"
jq -n '{
  "theme": "{\"mode\":\"dark\"}",
  "model-provider": ({state: {
      providers: [
        {provider: "openai", active: true, models: [{id: "gpt-x"}], api_key: "sk-openai1234"},
        {provider: "Rcp", active: false, models: [{id: "custom"}, {id: "epfl-aiaas/small", name: "old"}], api_key: "sk-old12345678"}
      ],
      selectedProvider: "openai", selectedModel: {id: "gpt-x"},
      deletedModels: ["epfl-aiaas/small", "other", "epfl-aiaas/large"]},
    version: 7} | tojson),
  "favorite-models": ({state: {favoriteModels: [{id: "gpt-x"}]}, version: 3} | tojson)
}' > "$SETTINGS"
chmod 644 "$SETTINGS"
ORIGINAL=$(cat "$SETTINGS")
API_TOKEN="sk-new"
configure_jan > /dev/null
D=$(decode "$SETTINGS")
assert_eq "other provider kept" "$(jq -c '."model-provider".state.providers[0]' <<< "$D")" '{"active":true,"api_key":"sk-openai1234","models":[{"id":"gpt-x"}],"provider":"openai"}'
assert_eq "no provider added" "$(jq '."model-provider".state.providers | length' <<< "$D")" "2"
assert_eq "rcp in another case updated" "$(jq -c '."model-provider".state.providers[1] | [.provider, .active, .api_key, .base_url]' <<< "$D")" '["RCP",true,"sk-new","https://inference-rcp.epfl.ch/v1"]'
assert_eq "rcp models replaced and kept" "$(jq -c '[."model-provider".state.providers[1].models[] | .id + ":" + (.name // "")]' <<< "$D")" '["custom:","epfl-aiaas/small:epfl-aiaas/small","epfl-aiaas/large:epfl-aiaas/large","epfl-aiaas/frontier:epfl-aiaas/frontier"]'
assert_eq "rcp settings template" "$(jq -c '."model-provider".state.providers[1].settings' <<< "$D")" "$(jq -cS '."model-provider".state.providers[0].settings' "$FIXTURE")"
assert_eq "selected model kept" "$(jq -c '."model-provider".state | [.selectedProvider, .selectedModel.id]' <<< "$D")" '["openai","gpt-x"]'
assert_eq "deleted models cleaned" "$(jq -c '."model-provider".state.deletedModels' <<< "$D")" '["other"]'
assert_eq "version kept" "$(jq '[."model-provider".version, ."favorite-models".version]' -c <<< "$D")" '[7,3]'
assert_eq "favorites appended" "$(jq -c '[."favorite-models".state.favoriteModels[].id]' <<< "$D")" '["gpt-x","epfl-aiaas/small","epfl-aiaas/large","epfl-aiaas/frontier"]'
assert_eq "foreign key kept" "$(jq -c '.theme' <<< "$D")" '{"mode":"dark"}'
assert_eq "no migration flag on an existing file" "$(jq 'has("__settings_migrated_to_backend__")' <<< "$D")" "false"
assert_eq "backup holds the original" "$(cat "$SETTINGS.bak")" "$ORIGINAL"
assert_eq "backup mode 600" "$(stat -c %a "$SETTINGS.bak")" "600"
assert_eq "rewritten file mode 600" "$(stat -c %a "$SETTINGS")" "600"
INODE=$(stat -c %i "$SETTINGS")
configure_jan > /dev/null
assert_eq "second run on an existing file changes nothing" "$(stat -c %i "$SETTINGS")" "$INODE"
API_TOKEN="sk-rotated"
configure_jan > /dev/null
assert_eq "key rotated" "$(decode "$SETTINGS" | jq -r '."model-provider".state.providers[1].api_key')" "sk-rotated"
assert_eq "backup made once" "$(cat "$SETTINGS.bak")" "$ORIGINAL"

# 11. a broken settings file stops, it is never overwritten
selftest_reset
mkdir -p "${SETTINGS%/*}"
printf '[1]' > "$SETTINGS"
assert_fail "non-object settings dies" configure_jan
printf '{"model-provider":"not json"}' > "$SETTINGS"
assert_fail "broken store dies" configure_jan
assert_eq "broken file untouched" "$(cat "$SETTINGS")" '{"model-provider":"not json"}'

# 12. Jan running: the user is asked to quit, then configure goes on
selftest_reset
JAN_FRESH_INSTALL=1
API_TOKEN="sk-test"
: > "$ST_RUNNING"
out=$(configure_jan <<< "")
assert_match "asks to quit Jan" "$out" 'Jan is running. Quit Jan, then press Enter.'
assert_eq "asked once" "$(grep -c 'Quit Jan' <<< "$out")" "1"
assert_eq "process matched on the command line" "$(tail -1 "$ST_WORK/pgrep.log")" '-f (^|/)Jan-Desktop( |$)'
(set_channel nightly; jan_running) || true
assert_eq "nightly pattern" "$(tail -1 "$ST_WORK/pgrep.log")" '-f (^|/)Jan-Desktop-nightly( |$)'
assert_eq "stable pattern skips nightly" "$([[ /opt/Jan-Desktop-nightly =~ (^|/)Jan-Desktop( |$) ]] && echo match || echo none)" "none"
assert_eq "settings written after the wait" "$([[ -f $SETTINGS ]] && echo yes)" "yes"

# 13. a big existing settings.json is merged, not rejected
selftest_reset
mkdir -p "${SETTINGS%/*}"
jq -n '{"threads": ([range(600) | {id: ., note: ("n" * 300)}] | tojson)}' > "$SETTINGS"
assert_eq "big settings clears the 128 KiB argv cap" "$(( $(wc -c < "$SETTINGS") > 131072 ? 1 : 0 ))" "1"
API_TOKEN="sk-big"
configure_jan > /dev/null
assert_eq "big settings keeps its keys" "$(decode "$SETTINGS" | jq '.threads | length')" "600"
assert_eq "big settings holds the token" "$(decode "$SETTINGS" | jq -r '."model-provider".state.providers[0].api_key')" "sk-big"

# 14. smoke test: one POST with the small model, the key stays out of argv
selftest_reset
API_TOKEN="sk-smoke1234567"
out=$(smoke_test 2>&1)
assert_match "smoke reports the answer" "$out" 'answered: OK'
assert_match "smoke posts to chat completions" "$(cat "$ST_CURL_LOG")" 'https://inference-rcp.epfl.ch/v1/chat/completions'
assert_match "smoke uses the small model" "$(cat "$ST_CURL_LOG")" '"model":"epfl-aiaas/small"'
assert_eq "key not in argv" "$(grep -c 'sk-smoke' "$ST_CURL_LOG" || true)" "0"
assert_match "key sent through stdin" "$(cat "$ST_CURL_STDIN")" 'Authorization: Bearer sk-smoke1234567'
ST_SMOKE_CODE=401
assert_fail "smoke fails on 401" smoke_test
ST_SMOKE_CODE=200

# 15. Linux launch starts the AppImage detached
selftest_reset
mkdir -p "$HOME/Applications"
printf '#!/bin/sh\n: > "%s"\n' "$ST_WORK/launched" > "$HOME/Applications/Jan.AppImage"
chmod 755 "$HOME/Applications/Jan.AppImage"
rm -f "$ST_WORK/launched"
launch_jan > /dev/null
for _ in $(seq 50); do [[ -e $ST_WORK/launched ]] && break; sleep 0.1; done
assert_eq "AppImage launched" "$([[ -e $ST_WORK/launched ]] && echo yes)" "yes"

# 16. key list filtering: pending, disabled, legacy and application keys drop out
TSV=$(keys_selectable_tsv "$(cat "$ST_KEYS_FILE")")
assert_eq "selectable key count" "$(printf '%s\n' "$TSV" | grep -c . || true)" "3"
assert_eq "selectable keys sorted by name" "$(printf '%s\n' "$TSV" | head -1 | cut -f2)" "Premium Key"

# 17. session extraction helpers
assert_eq "sessionid extraction" "$(extract_pasted_session 'foo; sessionid=abc123; csrftoken=xyz')" "abc123"
assert_eq "sessionid bare value" "$(extract_pasted_session 'abc123def456ghi789jkl012mno345pq')" "abc123def456ghi789jkl012mno345pq"
assert_eq "short junk not a sessionid" "$(extract_pasted_session 'abc123' || true)" ""

# 18. saved portal session is probed and reused
selftest_reset
printf 'sessionid=GOODSESS' > "$CONFDIR/portal-session"
portal_login < /dev/null
assert_eq "saved session reused" "$SESSION_HEADER" "sessionid=GOODSESS"
assert_eq "probe cookie not in argv" "$(grep -c 'GOODSESS' "$ST_CURL_LOG" || true)" "0"

# 19. pasted key secret during the poll window becomes the manual token
selftest_reset
portal_login < <(printf 'sk-aaaa1111bbbb2222cccc3333\n')
assert_eq "pasted sk- token captured" "$MANUAL_TOKEN" "sk-aaaa1111bbbb2222cccc3333"

# 20. rcp_key_step numeric pick flows through reveal_secret
selftest_reset
SESSION_HEADER="sessionid=STUBSESS"
rcp_key_step <<< "1"
assert_eq "numeric pick sets the token" "$API_TOKEN" "sk-aaaa1111bbbb2222cccc3333"
assert_match "reveal posted to the portal" "$(grep -c 'aiaas/showsecret' "$ST_CURL_LOG")" '[1-9]'
assert_match "reveal sent the session cookie" "$(grep -c 'Cookie: sessionid=STUBSESS' "$ST_CURL_STDIN")" '[1-9]'

# 21. create_key_flow: modal parse, unit pick, name pick, POST, refreshed list
selftest_reset
SESSION_HEADER="sessionid=STUBSESS"
SESSION_CSRF="cookieCSRF"
out=$(create_key_flow "$(cat "$ST_KEYS_FILE")" <<< $'1\n\n'; printf 'id=%s' "$REVEAL_KEY_ID")
assert_match "default key name DesktopAI" "$out" 'creating key DesktopAI on the portal'
assert_match "created key id from the refreshed list" "$out" 'id=keys_9$'
assert_eq "POST line comes before the result line" \
    "$(printf '%s\n' "$out" | awk '/creating key DesktopAI on the portal/ { print "announce" } /key DesktopAI created on the portal/ { print "created" }' | paste -sd'|')" \
    'announce|created'
assert_match "create POST carried the pool" "$(grep -c 'pool=BASIC' "$ST_CURL_LOG")" '[1-9]'
assert_match "modal csrf wins over the session cookie" "$(grep -c 'cookieCSRF' "$ST_CURL_LOG")" '^0$'
assert_match "unit picker scoped to the unit select" "$(grep -c 'unit=lab1' "$ST_CURL_LOG")" '[1-9]'
assert_eq "session cookie not in argv" "$(grep -c 'STUBSESS' "$ST_CURL_LOG" || true)" "0"
assert_eq "next free name" "$(suggest_key_name "$(cat "$ST_KEYS_FILE2")")" "DesktopAI-2"

# 22. parse_modal_form scopes options to the unit select and takes the first form target
selftest_reset
parse_modal_form '<html><div hx-post="#ignored"></div><form hx-post="/aiaas/create_key"><input type="hidden" name="csrfmiddlewaretoken" value="tok1"><meta name="csrfmiddlewaretoken" content="tok2"><select name="unit"><option value="">---------</option><option value="lab1">Lab One</option></select><select name="pool"><option value="BASIC">Basic</option><option value="PREMIUM">Premium</option></select></form></html>'
assert_eq "first hx-post target" "$FORM_URL" "/aiaas/create_key"
assert_eq "unit options only" "$(printf '%s' "$UNITS_TSV" | cut -f1 | paste -sd,)" "lab1"
assert_eq "hidden csrf wins, meta is a fallback" "$MODAL_CSRF" "tok1"
parse_modal_form '<html><form action="/aiaas/create_key"><meta name="csrfmiddlewaretoken" content="tok2"></form></html>'
assert_eq "action fallback" "$FORM_URL" "/aiaas/create_key"
assert_eq "meta csrf fallback" "$MODAL_CSRF" "tok2"
parse_modal_form '<html><form hx-post="#self" action="/aiaas/create_key"><input type="hidden" name="csrfmiddlewaretoken" value="tok3"></form></html>'
assert_eq "hash target skipped, action wins" "$FORM_URL" "/aiaas/create_key"
assert_eq "input csrf wins over meta" "$MODAL_CSRF" "tok3"
parse_modal_form '<html><div hx-post="/accounts/logout"></div><form id="k"><input type="hidden" name="csrfmiddlewaretoken" value="tok4"></form><button hx-post="/aiaas/modal_key_new"></button></html>'
assert_eq "button and div targets ignored" "$FORM_URL" ""

# 23. fresh_csrf_from_headers keeps the first Set-Cookie token
selftest_reset
printf 'Set-Cookie: csrftoken=first; Path=/\nSet-Cookie: csrftoken=second; Path=/\n' > "$ST_WORK/hdrs"
fresh_csrf_from_headers "$ST_WORK/hdrs"
assert_eq "csrf takes the first set-cookie" "$SESSION_CSRF" "first"

# 24. a big portal key list stays under the argv cap and the named key is reused
selftest_reset
SESSION_HEADER="sessionid=STUBSESS"
jq -n '[range(600) | {id: "keys_\(.)", name: "Key \(.)", is_enabled: 1, pool: "BASIC", note: ("n" * 300)}] + [{id: "keys_named", name: "DesktopAI", is_enabled: 1}]' > "$ST_WORK/keys-big.json"
assert_eq "big key list clears the 128 KiB argv cap" "$(( $(wc -c < "$ST_WORK/keys-big.json") > 131072 ? 1 : 0 ))" "1"
assert_eq "big key list stays selectable" "$(keys_selectable_tsv "$(cat "$ST_WORK/keys-big.json")" | grep -c . || true)" "601"
SMALL_KEYS_FILE=$ST_KEYS_FILE
ST_KEYS_FILE="$ST_WORK/keys-big.json"
rcp_key_step < /dev/null > /dev/null
ST_KEYS_FILE=$SMALL_KEYS_FILE
assert_eq "big key list reused the DesktopAI key" "$API_TOKEN" "sk-aaaa1111bbbb2222cccc3333"

# 25. run_with_timeout without timeout(1), stock macOS, passes output through
ST_BIN="$ST_WORK/bin"
mkdir -p "$ST_BIN"
for t in bash mktemp cat rm sleep; do
    p=$(command -v "$t" 2> /dev/null) && ln -sf "$p" "$ST_BIN/$t"
done
OUT=$(PATH="$ST_BIN" bash -c "$(declare -f run_with_timeout)
run_with_timeout 5 bash -c 'echo fallback-output'
")
assert_eq "fallback passes output through" "$OUT" "fallback-output"

# 26. curl | bash leaves BASH_SOURCE unset and puts the script itself on stdin,
# so the entry guard must tolerate set -u and no prompt may read stdin directly.
assert_eq "entry guard is set -u safe" "$(grep -c 'BASH_SOURCE\[0\]:-}' src-cli/install.sh)" "1"
assert_eq "no prompt reads stdin directly" "$(grep -cE 'read -r( -t "[^"]+")? (reply|line|_)' src-cli/install.sh || true)" "0"
assert_eq "no inline read prompt left" "$(grep -c 'read -r -p' src-cli/install.sh || true)" "0"
assert_eq "six step labels" "$(grep -o '\[[0-9]/[0-9]\]' src-cli/install.sh | sort -u | paste -sd' ')" "[1/6] [2/6] [3/6] [4/6] [5/6] [6/6]"
assert_eq "no jq or python in the installer" "$(grep -cE '\b(jq|python3?)\b' src-cli/install.sh || true)" "0"

printf 'selftest: %s checks passed\n' "$ASSERTS"
