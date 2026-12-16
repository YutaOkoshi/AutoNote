#!/usr/bin/env bash
# 「AutoNote の録音中に Zoom を開くと、Zoom が固まる」を、Zoom を使わずに切り分ける。手順と読み方は docs/zoom-hang-check.md。
#
# 使い方: scripts/zoom-hang-check.sh [--mode auto|tap|idle|recording] [--out DIR] [--yes]
#   --mode tap        いちばん疑わしい原因（システム音声の tap の auto-start）の有無だけを比べる。内蔵マイクだけを使い、
#                     ヘッドセットは要らない（5 通り、約 2 分。止まる Mac では 3 分ほど）。何も鳴っていないときに回す
#   --mode idle       AutoNote が録音していないときに回す。AutoNote の役を試験プログラムがする（5 通り、約 4 分）
#   --mode recording  AutoNote が Bluetooth のマイクで録音しているときに回す。録音中の AutoNote に対して、別のアプリの役が
#                     同じマイクを開く（6 通り、約 2 分。録音の音が数秒途切れることがある）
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
case "$MODE" in auto|tap|idle|recording) ;; *) echo "--mode は auto / tap / idle / recording" >&2; exit 2 ;; esac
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
if [ "$MODE" != recording ] && [ "$STATE" = recording ]; then
    echo "AutoNote が録音中です。--mode ${MODE} は録音していないときに回してください（録音中に回すなら --mode recording）" >&2; exit 75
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
# 機器の名前には持ち主の名前が付いていることがあるので、まとめと画面には番号とレートだけを出す（名前は raw/ に残る）
BT_LINE="$(grep ' bt=true in=[1-9]' "$OUT/raw/devices.txt" | head -1 | sed 's/^\(#[0-9]*\) .* bt=true /\1 /')"
PLAYING="$("$PROBE" playing | tr '\n' ' ')"
if [ "$MODE" = tap ]; then
    # 会議中に回さない: どれかの入力が動いていたら止める
    if grep ' in=[1-9]' "$OUT/raw/devices.txt" | grep -q 'runningSomewhere=1'; then
        echo "ほかのアプリがマイクを使っています。使い終わってから回してください" >&2; exit 75
    fi
    if ! "$PROBE" permission | grep -q '^system audio 0 '; then
        echo "ターミナルに「システムオーディオ録音」の許可がありません（システム設定 › プライバシーとセキュリティ › 画面収録とシステムオーディオ録音）。許可してから回してください" >&2; exit 75
    fi
elif [ -z "$BT_LINE" ]; then
    echo "Bluetooth のマイク（入力のある Bluetooth の機器）が見つかりません。ヘッドセットをつないでから回してください" >&2
    sed 's/^\(#[0-9]*\) .* bt=/\1 bt=/' "$OUT/raw/devices.txt" >&2; exit 75
fi

case "$MODE" in idle) MINUTES="約 4 分" ;; *) MINUTES="約 2 分" ;; esac
if [ "$MODE" = tap ]; then
    MIC_NOTE="内蔵マイクを $MINUTES 使います。止まる Mac では、1 回につき最大 16 秒、ほかのアプリもマイクを始められません（すぐ外します）。"
else
    MIC_NOTE="Bluetooth のマイク（${BT_LINE}）を $MINUTES 使います。そのあいだヘッドセットが通話用に切り替わり、音楽はこもった音になります。"
fi
cat <<EOF
AutoNote × Zoom の固まりの切り分け（モード: ${MODE}）
- Zoom・QuickTime は起動しません。窓も出しません。
- ${MIC_NOTE}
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
    echo "Bluetooth のマイク: ${BT_LINE:-なし}"
    echo "音を出しているプロセス（始める前）: $PLAYING"
    echo "音声ドライバ（/Library/Audio/Plug-Ins/HAL）: $(ls /Library/Audio/Plug-Ins/HAL 2>/dev/null | tr '\n' ' ')"
    echo "音声ドライバ（~/Library/Audio/Plug-Ins/HAL）: $(ls "$HOME/Library/Audio/Plug-Ins/HAL" 2>/dev/null | tr '\n' ' ')"
} > "$SUMMARY"

# ---- macOS の音声のログ（時間切れの行だけ数える） ----
/usr/bin/log stream --style compact --predicate 'process == "coreaudiod" OR process == "zoom-hang-probe"' > "$OUT/raw/syslog.txt" 2>&1 &
LOGPID=$!
HOLDPID=""
# 片付けの呼び出しが戻らなければ強制終了する（残った tap は、プロセスが消えれば macOS が外す）
stop_hold() {
    [ -n "$HOLDPID" ] || return 0
    local pid="$HOLDPID" i=0; HOLDPID=""
    kill "$pid" 2>/dev/null
    while [ $i -lt 25 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.2; i=$((i+1)); done
    kill -9 "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
}
cleanup() {
    stop_hold
    kill "$LOGPID" 2>/dev/null
}
trap cleanup EXIT
trap 'echo "中断しました"; exit 130' INT TERM
sleep 1

ROWS="$OUT/raw/rows.txt"; : > "$ROWS"
# マイクは 1 回 5 秒以上開き、次まで 6 秒あける。1 秒ほどの開け閉めを続けていた最中に、macOS 27.3 がカーネルパニックで落ちた
# ことがある（2026-12-16。画面の「マイク使用中」の印を描く部品。因果は確かめていない）。縮めない・回数を増やさない
RUN=5; GAP=6; TIMEOUT=30
if [ "$MODE" = tap ]; then TIMEOUT=16; fi   # macOS の時間切れは 14 秒
# 1 回の「別のアプリの役」: シナリオ名, AutoNote 側の説明, start の引数…
other() {
    local name="$1" holder="$2"; shift 2
    local f="$OUT/raw/$name.txt" before
    before="$(wc -l < "$OUT/raw/syslog.txt")"
    "$PROBE" start --run "$RUN" --timeout "$TIMEOUT" "$@" > "$f" 2>&1
    local rc=$? last secs status nz
    last="$(grep RESULT "$f" | tail -1)"
    status="$(echo "$last" | sed -n 's/.*-> \([^ ]*\) in .*/\1/p')"
    secs="$(echo "$last" | sed -n 's/.* in \([0-9.]*\) s.*/\1/p')"
    nz="$(grep -o 'nz [0-9]*' "$f" | awk '{s+=$2} END {print s+0}')"
    [ -z "$status" ] && status="失敗(rc=$rc)"
    sleep 0.5
    local x3c; x3c="$(tail -n "+$((before + 1))" "$OUT/raw/syslog.txt" | grep -c 'Error: 0x3C')"
    printf '%s|%s|%s|%s|%s|%s\n' "$name" "$holder" "$*" "$status" "${secs:-?}" "$x3c" >> "$ROWS"
    printf '  %-22s %-34s -> %s (%s s, 0x3C %s 行)\n' "$name" "$*" "$status" "${secs:-?}" "$x3c"
    echo "$nz" >> "$OUT/raw/nonzero.txt"
    [ -n "$HOLDPID" ] || sleep "$GAP"
}
# AutoNote の役を開いて READY を待つ
hold() {
    local f="$OUT/raw/$1-hold.txt"; shift
    "$PROBE" hold --seconds 90 "$@" > "$f" 2>&1 &
    HOLDPID=$!
    local i=0
    while [ $i -lt 100 ] && ! grep -q "HOLD READY" "$f" 2>/dev/null; do sleep 0.3; i=$((i+1)); done
    grep -E "AudioDeviceStart" "$f" | sed -e 's/; #.*//' -e 's/^/    /'
}
unhold() { stop_hold; sleep "$GAP"; }

# tap が音のデータを受け取った回数（1 秒あたり。片付けの行にも tap=<終了コード> があるので、回数の行だけを読む）
tap_rate() { grep 'callbacks/s' "$OUT/raw/$1-hold.txt" | grep -o ' tap=[0-9]*' | tail -1 | cut -d= -f2; }

if [ "$MODE" = tap ]; then
    tapcase() {   # 名前, 説明, hold の引数…
        local name="$1" what="$2"; shift 2
        hold "$name" --device builtin "$@"; sleep 3
        local rate; rate="$(tap_rate "$name")"
        if ! grep -q READY "$OUT/raw/$name-hold.txt" || ! kill -0 "$HOLDPID" 2>/dev/null; then
            printf '%s|%s|%s|%s|%s|%s\n' "$name" "$what" "-" "準備の失敗" "?" 0 >> "$ROWS"
            printf '  %-22s AutoNote の役を作れなかった（raw/%s-hold.txt）\n' "$name" "$name"
            unhold; return
        fi
        other "$name" "$what$([ -n "$rate" ] && echo "、tap は毎秒 $rate 回")" --device builtin --api ioproc
        unhold
    }
    echo "T 何も鳴っていないときに AutoNote の役が録音を始め、そのあと別のアプリの役が内蔵マイクを開く"
    tapcase T1-mic "マイクだけ（tap なし）" --procs 1
    tapcase T2-tap-auto "tap だけ、auto-start あり" --procs 0 --tap autostart
    tapcase T3-tap-plain "tap だけ、auto-start なし" --procs 0 --tap plain
    tapcase T4-auto "マイクと tap、auto-start あり（0.8.7 まで）" --procs 1 --tap autostart
    tapcase T5-plain "マイクと tap、auto-start なし（0.8.8 から）" --procs 1 --tap plain
elif [ "$MODE" = idle ]; then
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
while IFS='|' read -r name holder args status secs x3c; do
    TOTAL=$((TOTAL+1))
    case "$status" in
        0) awk -v s="$secs" 'BEGIN {exit !(s >= 2)}' && SLOW=$((SLOW+1)) ;;
        STUCK) STUCK=$((STUCK+1)) ;;
        *) FAIL=$((FAIL+1)) ;;
    esac
done < "$ROWS"
{
    echo
    echo "== 結果（モード: ${MODE}）  開始に $TIMEOUT 秒を超えた: $STUCK / 2 秒以上: $SLOW / エラー: $FAIL / 全 $TOTAL"
    echo "シナリオ | AutoNote 側 | 別のアプリの役 | 結果(0=成功) | 秒 | 0x3C の行"
    while IFS='|' read -r name holder args status secs x3c; do
        echo "$name | $holder | $args | $status | $secs | $x3c"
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
        grep -E "^(マイクのエンジン|AutoNote がマイクに開いた|システム音声の tap|macOS のログ|失敗の時刻に|判定)" "$OUT/audio-summary.txt" | sed 's/^/  /'
    fi
    # tap モードで「止まった」= 戻らない・失敗・10 秒以上・0x3C の行がある、のどれか（macOS の時間切れは 14 秒で、エラーで戻ることも、あとから成功することもありうる）
    BLOCKED=""; UNREADY=""; RATES=""
    if [ "$MODE" = tap ]; then
        UNREADY="$(awk -F'|' '$4 == "準備の失敗" {printf "%s ", $1}' "$ROWS")"
        BLOCKED="$(awk -F'|' '$4 != "準備の失敗" && ($4 != "0" || $5 + 0 >= 10 || $6 + 0 > 0) {printf "%s ", $1}' "$ROWS")"
        # 比べられるのは、auto-start ありの tap が始まっておらず（0 回）、なしの tap が動いているとき
        for t in T2-tap-auto T4-auto; do [ "$(tap_rate $t)" = 0 ] || RATES="$RATES$t "; done
        for t in T3-tap-plain T5-plain; do [ "$(tap_rate $t)" != 0 ] || RATES="$RATES$t "; done
    fi
    if [ "$MODE" = tap ] && [ -n "$UNREADY" ]; then
        echo "判定: AutoNote の役を作れない回があった（${UNREADY}）。この回では比べられない${BLOCKED:+。止まった回: $BLOCKED}"
    elif [ "$MODE" = tap ] && [ -n "$BLOCKED" ]; then
        echo "判定: 止まったのは: ${BLOCKED}（T2・T4 だけなら、tap の auto-start が原因で、0.8.8 の作り T5 では起きない）"
    elif [ "$MODE" = tap ] && [ -n "$RATES" ]; then
        echo "判定: tap の状態が試験の形になっていない（${RATES}）。この回では比べられない。音を出していたプロセス: ${PLAYING}。音を出すアプリ・タブを閉じてもう一度回す"
    elif [ "$STUCK" -gt 0 ] || [ "$X3C" -gt 0 ]; then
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
