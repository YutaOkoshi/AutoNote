#!/usr/bin/env bash
# TCC（マイク・システム音声録音・音声認識の許可）のまとめ確認。人の手が要らない手順をすべて自動で行い、結果を記録する。
#
# 使い方: scripts/tcc-check.sh <phase> [--reset]
#   audio-persist  システム音声録音の許可の持続
#                  AudioCapture の許可（auth_value=2）が無ければ「初回」: tccutil reset → 起動 → 「システム音声を確認」
#                  → ダイアログの有無を記録して、利用者に許可を頼む。
#                  許可があれば「確認」: もう一度「システム音声を確認」→ TCC.db → 終了 → CFBundleVersion を 1 上げて
#                  再ビルド → 起動 → 「システム音声を確認」→ ダイアログが出ないこと・last_modified が変わらないことを記録。
#                  --reset を付けると許可があっても「初回」からやり直す。
#   audio-denied   許可なしの挙動（利用者が許可をオフにして再起動した後に回す）
#   dictation      DictationTranscriber が音声認識の許可なしで動くか
#   bt-silence     BT 出力で無音時に IOProc が止まるか（出力を Bluetooth のヘッドセットにして 1 回、内蔵スピーカーにして 1 回）
#
# 記録先: docs/superpowers/research/2026-10-24-spike-raw/tcc-check.log（追記。Bluetooth の UID は下 3 オクテットを伏せる）
# 許可ダイアログはこのスクリプトでは押さない。出ていれば記録して、利用者に頼む内容を最後に表示する。
# 終了・操作するのは build/AutoNote.app から起動したプロセスだけ（pid で指す。名前では指さない）。
# それ以外の場所から起動した AutoNoteApp（インストール済みのアプリなど）が動いていると、何もせずに終了コード 3 で止まる
# （同じ Bundle ID のアプリが動いていると `open` がどちらを起動するか確かめていないのと、許可の判定が混ざるため）。
# ★ audio-persist の初回と --reset、dictation は tccutil reset を実行する。許可は Bundle ID 単位なので、インストール済みの
#   AutoNote（同じ Bundle ID）の許可も消え、利用者が許可し直すまでシステム音声の録音・音声認識が使えなくなる。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}" || exit 2

PHASE="${1:-}"
RESET=0
[[ "${2:-}" == "--reset" ]] && RESET=1

# shellcheck source=config.sh
source "${ROOT}/scripts/config.sh"
BUNDLE_ID="${AUTONOTE_BUNDLE_ID}"
APP="${ROOT}/build/AutoNote.app"
OUT="${ROOT}/docs/superpowers/research/2026-10-24-spike-raw/tcc-check.log"
DEVLOG="${HOME}/Library/Application Support/AutoNote/logs/dev-checks.log"
TCCDB="${HOME}/Library/Application Support/com.apple.TCC/TCC.db"
PLIST="${ROOT}/Resources/Info.plist"
DICTATION_FILE="/tmp/autonote-dictation.aiff"
ITEM_SYSTEM="システム音声を確認（15 秒）"
ITEM_DICTATION="Dictation を確認（/tmp/autonote-dictation.aiff）"
TODO=()
AFPLAY_PID=""

mask() { sed -E 's/([0-9A-Fa-f]{2}[-:][0-9A-Fa-f]{2}[-:][0-9A-Fa-f]{2})[-:][0-9A-Fa-f]{2}[-:][0-9A-Fa-f]{2}[-:][0-9A-Fa-f]{2}/\1-xx-xx-xx/g'; }
now() { date '+%Y-%m-%d %H:%M:%S'; }
rec() { printf '%s\n' "$*" | mask | tee -a "${OUT}"; }
logcmd() { "$@" 2>&1 | mask | tee -a "${OUT}"; }
header() { rec ""; rec "## [$(now)] $*"; }

cleanup() {
    stop_afplay
}
trap cleanup EXIT

start_afplay() {
    local sound="${1:-/System/Library/Sounds/Submarine.aiff}"
    ( while true; do afplay "${sound}"; done ) >/dev/null 2>&1 &
    AFPLAY_PID=$!
    rec "afplay loop started (${sound##*/})"
}

stop_afplay() {
    if [[ -n "${AFPLAY_PID}" ]]; then
        kill "${AFPLAY_PID}" 2>/dev/null
        wait "${AFPLAY_PID}" 2>/dev/null
        pkill -x afplay 2>/dev/null
        AFPLAY_PID=""
        rec "afplay loop stopped"
    fi
}

tcc_rows() {
    local label="$1"
    rec "### TCC.db (${label})"
    logcmd sqlite3 -readonly "${TCCDB}" \
        "select service,client,auth_value,auth_reason,datetime(last_modified,'unixepoch','localtime') from access where client like '${BUNDLE_ID}%' order by service"
}

# 指定サービスの last_modified（無ければ空）
tcc_value() {
    sqlite3 -readonly "${TCCDB}" \
        "select auth_value || '|' || datetime(last_modified,'unixepoch','localtime') from access where client='${BUNDLE_ID}' and service='$1'" 2>/dev/null
}

screen_locked() {
    local locked
    locked="$(ioreg -n Root -d1 | grep -o '"CGSSessionScreenIsLocked"=[A-Za-z]*' | cut -d= -f2)"
    echo "${locked:-No}"
}
screen_state() { rec "screen locked: $(screen_locked)（ロック中は許可ダイアログが見えず、System Events の窓一覧も空になる）"; }

# AutoNoteApp という実行ファイルのプロセスを「pid<TAB>実行ファイルのパス」で出す。ps はロケールで表せないバイトを M-… に
# 置き換えるので、UTF-8 のロケールで読む（リポジトリが日本語のフォルダの下にあってもパスを比べられるように）
app_procs() {
    LC_ALL=en_US.UTF-8 ps -axo pid=,comm= \
        | awk '{ pid = $1; sub(/^ *[0-9]+ +/, ""); if ($0 ~ /\/AutoNoteApp$/) print pid "\t" $0 }'
}
# build/AutoNote.app のプロセスかどうかは実行ファイルのパスで見る（`open` は実体のパスで起動することがあるので、両方と比べる）
OWN_BIN="${APP}/Contents/MacOS/AutoNoteApp"
OWN_BIN_REAL="$(pwd -P)/build/AutoNote.app/Contents/MacOS/AutoNoteApp"
own_pids() {      # build/AutoNote.app から起動した AutoNoteApp の pid（空白区切り）
    app_procs | OWN="${OWN_BIN}" REAL="${OWN_BIN_REAL}" awk -F'\t' '$2 == ENVIRON["OWN"] || $2 == ENVIRON["REAL"] { printf "%s ", $1 }'
}
foreign_apps() {  # それ以外の場所から起動した AutoNoteApp（「pid パス」を 1 行ずつ）
    app_procs | OWN="${OWN_BIN}" REAL="${OWN_BIN_REAL}" awk -F'\t' '$2 != ENVIRON["OWN"] && $2 != ENVIRON["REAL"] { print $1 " " $2 }'
}
app_running() { [[ -n "$(own_pids)" ]]; }

# 「開発」メニューは AUTONOTE_DATA_DIR の起動（か DEBUG ビルド）にだけ出るので、使い捨てのデータ領域で起動する。
# TCC の許可はバンドル単位なのでデータ領域を変えても判定は同じ。dev-checks.log は常に既定の場所（DEVLOG）に書かれる。
TCC_DATA=""
app_open() {
    if [[ -z "${TCC_DATA}" ]]; then
        TCC_DATA="$(mktemp -d /tmp/an-tcc.XXXXXX)"   # unix ソケットのパス上限に収まる短さ
        printf '{"launch_at_login": false, "first_run_completed": true}\n' >"${TCC_DATA}/settings.json"
        rec "data dir: ${TCC_DATA}"
    fi
    open --env "AUTONOTE_DATA_DIR=${TCC_DATA}" "${APP}" || { rec "open failed"; return 1; }
    local i
    for i in $(seq 1 50); do app_running && break; sleep 0.2; done
    sleep 2   # メニューバー項目ができるまで待つ
    if app_running; then rec "AutoNoteApp running (pid $(own_pids))"; else rec "AutoNoteApp not running"; return 1; fi
}

app_quit() {
    app_running || return 0
    # 終了させるのは build/AutoNote.app から起動した pid だけ（名前で pkill しない: 途中で起動された別の場所の AutoNoteApp を巻き込む）
    # shellcheck disable=SC2046
    kill $(own_pids) 2>/dev/null   # Apple Events の quit は応答待ちで 2 分止まることがある（実測）
    local i
    for i in $(seq 1 25); do app_running || break; sleep 0.2; done
    # shellcheck disable=SC2046
    app_running && kill -9 $(own_pids) 2>/dev/null
    sleep 1
    rec "AutoNoteApp quit"
}

# 「開発」サブメニューの項目を押す（menu bar 2 = ステータス項目のメニューバー）
# build/AutoNote.app のプロセスを pid で指す（`tell process "AutoNoteApp"` は名前で引くので、同じ名前の別のアプリに当たる）。
# 参照を変数に入れない: System Events は参照を名前の形に直して返す（scripts/e2e-check.sh の app_ax の説明）
click_dev() {
    local item="$1" r pid
    pid="$(own_pids | awk '{ print $1 }')"
    [[ -n "${pid}" ]] || { rec "click 開発 > ${item}: build/AutoNote.app のプロセスが無い"; return 1; }
    r="$(osascript 2>&1 <<EOF
tell application "System Events" to tell (first process whose unix id is ${pid}) to tell menu bar item 1 of menu bar 2
    click it
    delay 0.5
    click menu item "開発" of menu 1
    delay 0.5
    click menu item "${item}" of menu 1 of menu item "開発" of menu 1
end tell
EOF
)"
    rec "click 開発 > ${item}: ${r}"
}

# 窓を持つプロセスの一覧（許可ダイアログが出たかを見る。押しはしない）。画面ロック中は空になる。
window_snapshot() {
    osascript 2>/dev/null <<'EOF'
tell application "System Events"
    set out to ""
    repeat with p in (every process)
        try
            set c to count of windows of p
            if c > 0 then set out to out & (name of p) & ": " & ((name of every window of p) as text) & linefeed
        end try
    end repeat
    return out
end tell
EOF
}

# tccd / coreaudiod のログで、指定時刻以降のプロンプト（AUTHREQ_PROMPTING）・問い合わせ・tap の出来事を拾う
tcc_log_since() {
    local since="$1" service="$2"
    log show --start "${since}" --style compact \
        --predicate 'process == "tccd" OR process == "coreaudiod"' 2>/dev/null \
        | grep -E "AUTHREQ_PROMPTING.*${service}|AUTHREQ_CTX.*service=${service}|not granted|autonote\.tap|Client is not granted" \
        | cut -c1-400 | tail -n 60 | mask
}

devlog_lines() { [[ -f "${DEVLOG}" ]] && wc -l < "${DEVLOG}" | tr -d ' ' || echo 0; }

# dev-checks.log に pattern が現れるまで待つ（from 行より後）
wait_devlog() {
    local from="$1" pattern="$2" timeout="$3" i
    for i in $(seq 1 "${timeout}"); do
        if [[ -f "${DEVLOG}" ]] && tail -n "+$((from + 1))" "${DEVLOG}" | grep -qE "${pattern}"; then return 0; fi
        sleep 1
    done
    return 1
}

devlog_since() {
    local from="$1"
    rec "### dev-checks.log"
    [[ -f "${DEVLOG}" ]] && tail -n "+$((from + 1))" "${DEVLOG}" | mask | tee -a "${OUT}"
}

# 「システム音声を確認」を 1 回押して、ダイアログの有無と結果を記録する。DIALOG に yes/no/unknown を入れる
DIALOG=""
run_system_check() {
    local label="$1" before after from since
    header "${PHASE}: ${label}"
    screen_state
    before="$(window_snapshot)"
    from="$(devlog_lines)"
    since="$(date '+%Y-%m-%d %H:%M:%S')"
    click_dev "${ITEM_SYSTEM}"
    sleep 4
    after="$(window_snapshot)"
    local newwin
    newwin="$(diff <(printf '%s\n' "${before}") <(printf '%s\n' "${after}") | grep '^>' | sed 's/^> //')"
    rec "### windows appeared after click (System Events)"
    rec "${newwin:-（なし）}"
    # 許可の問い合わせが保留中だと AudioDeviceStart と破棄がそれぞれ約 90 秒止まる（実測）ので長めに待つ
    if ! wait_devlog "${from}" 'system end' 300; then rec "dev-checks.log: 'system end' が 300 秒以内に出なかった"; fi
    devlog_since "${from}"
    local tl
    tl="$(tcc_log_since "${since}" kTCCServiceAudioCapture)"
    rec "### log show (tccd/coreaudiod since ${since}, filtered)"
    rec "${tl:-（該当なし）}"
    if grep -qE 'AUTHREQ_PROMPTING.*kTCCServiceAudioCapture' <<<"${tl}" || [[ -n "${newwin}" ]]; then
        DIALOG="yes"
    elif [[ "$(screen_locked)" == "Yes" ]]; then
        DIALOG="unknown"
    else
        DIALOG="no"
    fi
    rec "dialog shown: ${DIALOG}"
}

bump_and_rebuild() {
    local v next
    v="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${PLIST}")"
    next=$((v + 1))
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${next}" "${PLIST}"
    rec "CFBundleVersion ${v} -> ${next}"
    if scripts/build-app.sh >/dev/null 2>&1; then rec "build-app exit 0"; else rec "build-app FAILED"; return 1; fi
    codesign -dv "${APP}" 2>&1 | grep -E '^Identifier|^CDHash' | mask | tee -a "${OUT}"
}

phase_audio_persist() {
    local granted
    granted="$(tcc_value kTCCServiceAudioCapture)"
    if [[ "${RESET}" -eq 1 || "${granted%%|*}" != "2" ]]; then
        header "audio-persist: 初回（AudioCapture=${granted:-none}）"
        tcc_rows before
        app_quit
        logcmd tccutil reset AudioCapture "${BUNDLE_ID}"
        tcc_rows "after tccutil reset"
        start_afplay
        app_open || return 1
        run_system_check "1 回目（許可前）"
        tcc_rows "after 1st check"
        stop_afplay
        TODO+=("「システム オーディオ録音」の許可ダイアログで AutoNote を許可する（ダイアログが無ければ システム設定 > プライバシーとセキュリティ > 画面とシステムオーディオ録音 で AutoNote の「システムオーディオ録音のみ」をオン）。画面ロック中なら解除してから。")
        TODO+=("許可したら AutoNote は終了せずに: scripts/tcc-check.sh audio-persist")
        return 0
    fi
    header "audio-persist: 確認（AudioCapture=${granted}）"
    start_afplay
    app_running || app_open || return 1
    run_system_check "許可後 2 回目"
    tcc_rows "Step 4.4（許可後）"
    local before_mod="${granted#*|}"
    app_quit
    bump_and_rebuild || return 1
    app_open || return 1
    run_system_check "CFBundleVersion を上げて再ビルド後"
    local after
    after="$(tcc_value kTCCServiceAudioCapture)"
    tcc_rows "Step 4.5（再ビルド後）"
    stop_afplay
    header "audio-persist: まとめ"
    rec "AudioCapture before rebuild: ${granted} / after: ${after:-none}"
    if [[ "${after#*|}" == "${before_mod}" ]]; then rec "last_modified unchanged: yes"; else rec "last_modified unchanged: no"; fi
    rec "dialog after rebuild: ${DIALOG}"
}

phase_audio_denied() {
    header "audio-denied: 許可なし（再起動後）"
    rec "uptime: $(uptime)"
    tcc_rows before
    local v
    v="$(tcc_value kTCCServiceAudioCapture)"
    if [[ "${v%%|*}" != "0" ]]; then
        rec "AudioCapture が auth_value=0 ではない（${v:-none}）"
        TODO+=("システム設定 > プライバシーとセキュリティ > 画面とシステムオーディオ録音 で AutoNote の「システムオーディオ録音のみ」をオフ → Mac を再起動 → scripts/tcc-check.sh audio-denied")
        return 0
    fi
    app_quit
    start_afplay
    app_open || return 1
    run_system_check "許可なしで「システム音声を確認」"
    stop_afplay
    header "audio-denied: log show --last 3m (coreaudiod/tccd, tap|AudioCapture)"
    log show --last 3m --predicate 'process == "coreaudiod" OR process == "tccd"' 2>/dev/null \
        | grep -iE 'tap|AudioCapture' | tail -n 80 | mask | tee -a "${OUT}"
    tcc_rows after
    TODO+=("システム設定で AutoNote の「システムオーディオ録音のみ」をオンに戻す")
}

phase_dictation() {
    header "dictation: 音声認識の許可なしで DictationTranscriber"
    screen_state
    tcc_rows before
    logcmd tccutil reset SpeechRecognition "${BUNDLE_ID}"
    say -v Kyoko -o "${DICTATION_FILE}" "本日の定例会議を始めます。議題は三つあります。" && rec "say -> ${DICTATION_FILE} ($(stat -f %z "${DICTATION_FILE}") bytes)"
    app_running || app_open || return 1
    local before after from since newwin tl
    before="$(window_snapshot)"
    from="$(devlog_lines)"
    since="$(date '+%Y-%m-%d %H:%M:%S')"
    click_dev "${ITEM_DICTATION}"
    sleep 4
    after="$(window_snapshot)"
    newwin="$(diff <(printf '%s\n' "${before}") <(printf '%s\n' "${after}") | grep '^>' | sed 's/^> //')"
    rec "### windows appeared after click (System Events)"
    rec "${newwin:-（なし）}"
    wait_devlog "${from}" 'dictation (ok|error)' 180 || rec "dev-checks.log: dictation の結果が 180 秒以内に出なかった"
    devlog_since "${from}"
    tl="$(tcc_log_since "${since}" kTCCServiceSpeechRecognition)"
    rec "### log show (tccd since ${since}, filtered)"
    rec "${tl:-（該当なし）}"
    tcc_rows after
    local sr
    sr="$(tcc_value kTCCServiceSpeechRecognition)"
    rec "kTCCServiceSpeechRecognition row: ${sr:-none}"
    if grep -qE 'AUTHREQ_PROMPTING.*kTCCServiceSpeechRecognition' <<<"${tl}" || [[ -n "${newwin}" ]]; then
        rec "dialog shown: yes"
        TODO+=("音声認識の許可ダイアログが出ている。押さずに内容を確認し（許可が要るという結果になる）、結果を Lead に伝える")
    else
        rec "dialog shown: no"
    fi
}

phase_bt_silence() {
    header "bt-silence: 無音時の IOProc（出力デバイス別）"
    local dev
    dev="$(system_profiler SPAudioDataType 2>/dev/null | awk '/^        [^ ].*:$/{name=$0} /Default Output Device: Yes/{gsub(/^ +|:$/,"",name); print name}')"
    rec "default output device: ${dev:-unknown}"
    app_running || app_open || return 1
    screen_state
    local from
    from="$(devlog_lines)"
    click_dev "${ITEM_SYSTEM}"
    ( sleep 5; afplay /System/Library/Sounds/Glass.aiff; sleep 5; afplay /System/Library/Sounds/Glass.aiff ) &
    local snd=$!
    rec "sound plan: +5 s Glass, +10 s Glass (relative to click)"
    wait "${snd}"
    wait_devlog "${from}" 'system end' 300 || rec "dev-checks.log: 'system end' が 300 秒以内に出なかった"
    devlog_since "${from}"
    TODO+=("Bluetooth のヘッドセットと内蔵スピーカーの両方で 1 回ずつ回す: 出力を切り替えて scripts/tcc-check.sh bt-silence（今回の出力: ${dev:-unknown}）")
}

case "${PHASE}" in audio-persist|audio-denied|dictation|bt-silence) ;; *) sed -n '2,21p' "$0"; exit 2 ;; esac

# 別の場所から起動した AutoNoteApp（/Applications のインストール済みのアプリなど）が動いていたら、何もせずに止まる。
# 終了・操作は pid で指すのでそちらには届かないが、同じ Bundle ID のアプリが動いているときに `open` が build/AutoNote.app を
# 起動するかは確かめていない。許可（TCC）もバンドル単位なので、どちらの動きを記録したのか分からなくなる。
if [[ -n "$(foreign_apps)" ]]; then
    {
        echo "別の場所から起動した AutoNoteApp が動いているので始めません:"
        foreign_apps | sed 's/^/  pid /'
        echo "そのアプリを自分で終了してから実行し直してください（このスクリプトは終了も起動もしません）。"
        echo "インストール済みの AutoNote なら、録音中・後処理中でないことを先に確かめてから終了します:"
        echo "  /Applications/AutoNote.app/Contents/MacOS/autonote status --json  →  status.queue が空、status.recorder.state が idle"
        echo "  osascript -e 'tell application id \"${BUNDLE_ID}\" to quit'"
        echo "確認が終わったら、自分で起動し直してください: open -g /Applications/AutoNote.app（起動し直すまで自動録音は動きません）"
        echo "★ audio-persist の初回と --reset、dictation は tccutil reset を実行します。許可は Bundle ID 単位なので、"
        echo "  インストール済みの AutoNote の許可も消え、許可し直すまでシステム音声の録音・音声認識が使えなくなります。"
    } >&2
    exit 3
fi
[[ -f "${OUT}" ]] || printf '# TCC 確認（scripts/tcc-check.sh の出力。Bluetooth の UID は下 3 オクテットを伏せる）\n' > "${OUT}"
rec ""
rec "# ===== [$(now)] tcc-check.sh ${PHASE} $(sw_vers -productVersion) $(uname -m) ====="

case "${PHASE}" in
    audio-persist) phase_audio_persist ;;
    audio-denied) phase_audio_denied ;;
    dictation) phase_dictation ;;
    bt-silence) phase_bt_silence ;;
    *) sed -n '2,21p' "$0"; exit 2 ;;
esac

echo
if [[ ${#TODO[@]} -gt 0 ]]; then
    echo "=== 利用者の手で行うこと（終わったら上の phase を再実行） ==="
    for t in "${TODO[@]}"; do echo "- ${t}"; done
    { echo "### 利用者待ち"; for t in "${TODO[@]}"; do echo "- ${t}"; done; } >> "${OUT}"
else
    echo "=== ${PHASE}: 利用者の手は不要。結果は ${OUT#"${ROOT}/"} ==="
fi
