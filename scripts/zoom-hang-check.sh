#!/usr/bin/env bash
# 「AutoNote の録音中に Zoom を開くと、Zoom が固まる」を、Zoom を使わずに切り分ける。手順と読み方は docs/zoom-hang-check.md。
#
# 使い方: scripts/zoom-hang-check.sh [--mode auto|idle|recording] [--out DIR] [--yes]
#   --mode idle       AutoNote が録音していないときに回す。AutoNote の役を試験プログラムがする（5 通り、約 3 分）
#   --mode recording  AutoNote が Bluetooth のマイクで録音しているときに回す。録音中の AutoNote に対して、別のアプリの役が
#                     同じマイクを開く（6 通り、約 1 分。録音の音が数秒途切れることがある）
#   --mode auto       （既定）AutoNote が録音中なら recording、そうでなければ idle
#   --out             結果の置き場所（既定 ~/autonote-zoom-hang-check-<日時>）。summary.txt が持ち出す短いまとめ
#   --yes             始める前の確認（Enter）を飛ばす
# Zoom・QuickTime は起動しない。窓は出さない（初回だけ、ターミナルのマイクの許可の窓が出ることがある）。
# 管理者の権限は使わない。音声・文字起こしは保存しない（試験プログラムはコールバックの回数を数えるだけ）。
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE=auto; OUT=""; YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --mode) MODE="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --yes) YES=1; shift ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *) echo "知らない引数: $1" >&2; exit 2 ;;
    esac
done
case "$MODE" in auto|idle|recording) ;; *) echo "--mode は auto / idle / recording" >&2; exit 2 ;; esac
OUT="${OUT:-$HOME/autonote-zoom-hang-check-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT/raw" || exit 2
SUMMARY="$OUT/summary.txt"
CLI=/Applications/AutoNote.app/Contents/MacOS/autonote

# ---- AutoNote の状態 ----
recorder_state() {   # recording / idle / paused / unknown（AutoNote が無い・動いていない）
    [ -x "$CLI" ] && pgrep -x AutoNoteApp >/dev/null || { echo unknown; return; }
    "$CLI" status --json 2>/dev/null | /usr/bin/python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); s=d.get("status",d); print(s.get("recorder",{}).get("state","unknown"))
except Exception: print("unknown")'
}
STATE="$(recorder_state)"
if [ "$MODE" = auto ]; then
    if [ "$STATE" = recording ]; then MODE=recording; else MODE=idle; fi
fi
if [ "$MODE" = idle ] && [ "$STATE" = recording ]; then
    echo "AutoNote が録音中です。--mode idle は録音していないときに回してください（録音中に回すなら --mode recording）" >&2; exit 75
fi
if [ "$MODE" = recording ] && [ "$STATE" != recording ]; then
    echo "AutoNote が録音していません（状態: ${STATE}）。Bluetooth のマイクで録音を始めてから回してください" >&2; exit 75
fi

# ---- 試験プログラムのビルド ----
command -v swiftc >/dev/null || { echo "swiftc がありません。xcode-select --install で Command Line Tools を入れてください" >&2; exit 2; }
PROBE="$OUT/zoom-hang-probe"
if ! swiftc -O -suppress-warnings "$ROOT/scripts/zoom-hang-probe.swift" -o "$PROBE" 2>"$OUT/compile.log"; then
    SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
    if [ -d "$SDK" ] && SDKROOT="$SDK" swiftc -O -suppress-warnings "$ROOT/scripts/zoom-hang-probe.swift" -o "$PROBE" 2>>"$OUT/compile.log"; then :; else
        echo "試験プログラムのビルドに失敗しました（$OUT/compile.log）" >&2; exit 2
    fi
fi
"$PROBE" list > "$OUT/raw/devices.txt" 2>&1
BT_LINE="$(grep ' bt=true in=[1-9]' "$OUT/raw/devices.txt" | head -1)"
if [ -z "$BT_LINE" ]; then
    echo "Bluetooth のマイク（入力のある Bluetooth の機器）が見つかりません。ヘッドセットをつないでから回してください" >&2
    cat "$OUT/raw/devices.txt" >&2; exit 75
fi

if [ "$MODE" = idle ]; then MINUTES="約 3 分"; else MINUTES="約 1 分"; fi
cat <<EOF
AutoNote × Zoom の固まりの切り分け（モード: ${MODE}）
- Zoom・QuickTime は起動しません。窓も出しません。
- Bluetooth のマイク（${BT_LINE}）を $MINUTES 使います。そのあいだヘッドセットが通話用に切り替わり、音楽はこもった音になります。
- 初回だけ「ターミナルがマイクへのアクセスを求めています」の窓が出ることがあります。出たら「許可」を押してください。
- 会議中・ほかのアプリでマイクを使っているあいだは回さないでください。中断は Ctrl-C。
- 結果: $OUT/summary.txt
EOF
if [ "$YES" -eq 0 ]; then printf "Enter で始めます: "; read -r _; fi

# ---- 環境（会社の PC にだけある条件を控える） ----
{
    echo "== 環境"
    echo "日時: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "macOS: $(sw_vers -productVersion) ($(sw_vers -buildVersion))  機種: $(sysctl -n hw.model)  CPU: $(uname -m)"
    echo "AutoNote: $([ -x "$CLI" ] && "$CLI" --version 2>/dev/null || echo 無し)  状態: $STATE"
    ZV="$(defaults read /Applications/zoom.us.app/Contents/Info CFBundleShortVersionString 2>/dev/null || echo 無し)"
    echo "Zoom: $ZV  動作中: $(pgrep -x zoom.us >/dev/null && echo はい || echo いいえ)"
    echo "Bluetooth のマイク: $BT_LINE"
    echo "音声ドライバ（/Library/Audio/Plug-Ins/HAL）: $(ls /Library/Audio/Plug-Ins/HAL 2>/dev/null | tr '\n' ' ')"
    echo "音声ドライバ（~/Library/Audio/Plug-Ins/HAL）: $(ls "$HOME/Library/Audio/Plug-Ins/HAL" 2>/dev/null | tr '\n' ' ')"
} > "$SUMMARY"

# ---- macOS の音声のログ（時間切れの行だけ数える） ----
/usr/bin/log stream --style compact --predicate 'process == "coreaudiod" OR process == "zoom-hang-probe"' > "$OUT/raw/syslog.txt" 2>&1 &
LOGPID=$!
HOLDPID=""
cleanup() {
    [ -n "$HOLDPID" ] && kill "$HOLDPID" 2>/dev/null
    kill "$LOGPID" 2>/dev/null
}
trap cleanup EXIT
trap 'echo "中断しました"; exit 130' INT TERM
sleep 1

ROWS="$OUT/raw/rows.txt"; : > "$ROWS"
# 1 回の「別のアプリの役」: シナリオ名, AutoNote 側の説明, start の引数…
other() {
    local name="$1" holder="$2"; shift 2
    local f="$OUT/raw/$name.txt"
    "$PROBE" start --run 3 --timeout 30 "$@" > "$f" 2>&1
    local rc=$? last secs status nz
    last="$(grep RESULT "$f" | tail -1)"
    status="$(echo "$last" | sed -n 's/.*-> \([^ ]*\) in .*/\1/p')"
    secs="$(echo "$last" | sed -n 's/.* in \([0-9.]*\) s.*/\1/p')"
    nz="$(grep -o 'nz [0-9]*' "$f" | awk '{s+=$2} END {print s+0}')"
    [ -z "$status" ] && status="失敗(rc=$rc)"
    printf '%s|%s|%s|%s|%s\n' "$name" "$holder" "$*" "$status" "${secs:-?}" >> "$ROWS"
    printf '  %-22s %-34s -> %s (%s s)\n' "$name" "$*" "$status" "${secs:-?}"
    echo "$nz" >> "$OUT/raw/nonzero.txt"
}
# AutoNote の役を開いて READY を待つ
hold() {
    local f="$OUT/raw/$1-hold.txt"; shift
    "$PROBE" hold --seconds 90 "$@" > "$f" 2>&1 &
    HOLDPID=$!
    local i=0
    while [ $i -lt 100 ] && ! grep -q "HOLD READY" "$f" 2>/dev/null; do sleep 0.3; i=$((i+1)); done
    grep -E "AudioDeviceStart" "$f" | sed 's/^/    /'
}
unhold() { [ -n "$HOLDPID" ] && kill "$HOLDPID" 2>/dev/null; wait "$HOLDPID" 2>/dev/null; HOLDPID=""; sleep 3; }

if [ "$MODE" = idle ]; then
    echo "S0 比較用（AutoNote の役なし）"
    other S0-none-ioproc "なし" --device bt --api ioproc
    other S0-none-vpio "なし" --api vpio
    sleep 3
    echo "S1 AutoNote の役: Bluetooth のマイクに IOProc 2 本（今の AutoNote と同じ）"
    hold S1 --device bt --procs 2; sleep 5
    other S1-2procs-ioproc "BT に 2 本" --device bt --api ioproc
    other S1-2procs-vpio "BT に 2 本" --api vpio
    unhold
    echo "S2 AutoNote の役: IOProc 1 本"
    hold S2 --device bt --procs 1; sleep 5
    other S2-1proc-ioproc "BT に 1 本" --device bt --api ioproc
    other S2-1proc-vpio "BT に 1 本" --api vpio
    unhold
    echo "S3 AutoNote の役: 内蔵マイクに 2 本（ヘッドセットのマイクは使わない）"
    hold S3 --device builtin --procs 2; sleep 5
    other S3-builtin-ioproc "内蔵に 2 本" --device bt --api ioproc
    other S3-builtin-vpio "内蔵に 2 本" --api vpio
    unhold
    echo "S4 AutoNote の役: 2 本、開いた 0.5 秒後（通話用への切り替えの最中）"
    "$PROBE" hold --seconds 90 --device bt --procs 2 > "$OUT/raw/S4-hold.txt" 2>&1 & HOLDPID=$!
    sleep 0.5
    other S4-switching-ioproc "BT に 2 本（直後）" --device bt --api ioproc
    other S4-switching-vpio "BT に 2 本（直後）" --api vpio
    unhold
else
    echo "R 録音中の AutoNote に対して、別のアプリの役が同じマイクを開く"
    other R1-ioproc "録音中の AutoNote" --device bt --api ioproc
    other R2-auhal "録音中の AutoNote" --device bt --api auhal
    other R3-output "録音中の AutoNote" --api out
    other R4-vpio "録音中の AutoNote" --api vpio
    other R5-buffer160 "録音中の AutoNote" --device bt --api ioproc --buffer 160
    other R6-buffer512 "録音中の AutoNote" --device bt --api ioproc --buffer 512
    echo "AutoNote の状態（試験のあと）: $(recorder_state)"
    # 0.8.7 以降: AutoNote 自身のまとめ（マイクの IOProc の数と、macOS のログの時間切れ）
    echo "AutoNote のまとめを取っています（macOS のログを読むので最大 90 秒）"
    if "$CLI" audio-summary > "$OUT/audio-summary.txt" 2>/dev/null; then :; else rm -f "$OUT/audio-summary.txt"; fi
fi
sleep 1
kill "$LOGPID" 2>/dev/null
STARTERR="$(grep -c -E 'got an error from starting the IO thread|failed to start' "$OUT/raw/syslog.txt" 2>/dev/null || true)"
X3C="$(grep -c 'Error: 0x3C' "$OUT/raw/syslog.txt" 2>/dev/null || true)"
NZ="$(awk '{s+=$1} END {print s+0}' "$OUT/raw/nonzero.txt" 2>/dev/null)"

# ---- まとめ ----
STUCK=0; SLOW=0; FAIL=0; TOTAL=0
while IFS='|' read -r name holder args status secs; do
    TOTAL=$((TOTAL+1))
    case "$status" in
        0) awk -v s="$secs" 'BEGIN {exit !(s >= 2)}' && SLOW=$((SLOW+1)) ;;
        STUCK) STUCK=$((STUCK+1)) ;;
        *) FAIL=$((FAIL+1)) ;;
    esac
done < "$ROWS"
{
    echo
    echo "== 結果（モード: ${MODE}）  開始に 30 秒を超えた: $STUCK / 2 秒以上: $SLOW / エラー: $FAIL / 全 $TOTAL"
    echo "シナリオ | AutoNote 側 | 別のアプリの役 | 結果(0=成功) | 秒"
    while IFS='|' read -r name holder args status secs; do
        echo "$name | $holder | $args | $status | $secs"
    done < "$ROWS"
    echo "macOS のログ: IO の開始の失敗 $STARTERR 行、うち Error: 0x3C $X3C 行"
    if [ "${NZ:-0}" -eq 0 ]; then
        echo "マイクの音: 試験プログラムには無音しか届かなかった（ターミナルにマイクの許可が無い可能性。開始の時間は測れている）"
    else
        echo "マイクの音: 届いた"
    fi
    echo
    if [ -s "$OUT/audio-summary.txt" ]; then
        echo "AutoNote の判定（autonote audio-summary。全文は audio-summary.txt）:"
        grep -E "^(マイクのエンジン|AutoNote がマイクに開いた|macOS のログ|失敗の時刻に|判定)" "$OUT/audio-summary.txt" | sed 's/^/  /'
    fi
    if [ "$STUCK" -gt 0 ] || [ "$X3C" -gt 0 ]; then
        echo "判定: 時間切れが起きた。どのシナリオかを docs/zoom-hang-check.md の表で読む"
    elif [ "$SLOW" -gt 0 ] || [ "$FAIL" -gt 0 ]; then
        echo "判定: 時間切れは無いが、遅い・失敗した開始がある。docs/zoom-hang-check.md の表で読む"
    else
        echo "判定: このモードでは再現しなかった"
    fi
} >> "$SUMMARY"
echo
cat "$SUMMARY"
echo
echo "持ち出すのは $SUMMARY だけで足ります（音声・会議の内容は入っていません）。細かい記録は $OUT/raw"
