#!/usr/bin/env bash
# レイアウトのループの確認。アプリの本物の画面（後処理中の画面・録音中の画面）を、作り物の内容で、画面に出さない
# ウィンドウ（一度も前に出さない NSWindow）に置き、大きさと内容を変えながら配置させる。
# 録音・マイク・データ領域・メニューバー・アプリの設定（defaults）には触らない（アプリは AUTONOTE_LAYOUT_CHECK が付くと起動の
# 手順に入らない。スクロールバーの種類は起動引数で渡し、プロセスが終われば残らない）。
#
# 使い方: scripts/layout-check.sh [--app <AutoNoteApp の実行ファイル>] [--seeds N] [--stall S] [--out DIR] [--quick]
#   --app     確かめる実行ファイル（既定: swift build --product AutoNoteApp の成果物。build/AutoNote.app の
#             Contents/MacOS/AutoNoteApp も渡せる）
#   --seeds   場面ごとに変える乱数の種の数（既定 3。--quick は 1）
#   --stall   メインスレッドが戻らないのを失敗とみなす秒数（既定 8）
#   --out     各回の出力を残すフォルダ（既定: 一時フォルダ）
#
# 場面（Sources/AutoNoteApp/LayoutCheck.swift）:
#   cap         上限つきのスクロール領域（ライブ要約のカード・聞きたいこと）が、短い内容では内容の高さ、長い内容では上限になる
#   processing  後処理中の画面。大きいディスプレイから小さいディスプレイへ移るような大きさの変化（111 通り）と、カードの長さ
#   recording   録音中の画面の並べ方（聞きたいことが上、ライブ要約が横か上）。行が届き、要約が変わり、ウィンドウの大きさが変わる（2026-11-01 のループ）
# processing と recording は、旧式スクロールバー（-AppleShowScrollBars Always）とオーバーレイ型（WhenScrolling）の両方で回す。
# 1 回の途中でスクロールバーの種類を変えることはしない（アプリの設定に書いても途中では切り替わらない。マウスの抜き差しで
# 起きる途中の切り替えは確かめていない）。各回は使い捨ての AUTONOTE_DATA_DIR で起動し、15 秒たっても 1 行目が出なければ
# 確認を持たない古い実行ファイルとみなして FAIL にする。
#
# 失敗とみなすもの: メインスレッドが --stall 秒戻らない（ループ）、サイドバーと詳細欄の幅の合計がウィンドウより広い
# （測った幅が自分の最小幅に戻っている）、後処理中の文字起こしの領域がウィンドウからはみ出す・高さが 40 未満、上限つきのスクロール領域の高さが違う、異常終了（AppKit のレイアウト回数の上限の例外など）。
# 1 回が 600 秒で終わらないときも失敗。結果は 1 行ずつ。FAIL が 1 つでもあれば終了コード 1。各回の出力は --out に残す。
# 落ちた 1 組だけを回し直す: AUTONOTE_LAYOUT_CHECK=recording AUTONOTE_LAYOUT_CHECK_SEED=7 <実行ファイル> -AppleShowScrollBars Always
# （AUTONOTE_LAYOUT_CHECK_VERBOSE=1 で各歩のスクロール領域の枠も出す）
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_BIN=""
SEEDS=3
STALL=8
OUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) APP_BIN="$2"; shift 2 ;;
        --seeds) SEEDS="$2"; shift 2 ;;
        --stall) STALL="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --quick) SEEDS=1; shift ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "不明な引数: $1" >&2; exit 2 ;;
    esac
done

OUT="${OUT:-$(mktemp -d /tmp/an-layout.XXXXXX)}"
mkdir -p "${OUT}"
if [[ -z "${APP_BIN}" ]]; then
    (cd "${ROOT}" && swift build --product AutoNoteApp >"${OUT}/build.log" 2>&1) \
        || { echo "FAIL swift build --product AutoNoteApp（${OUT}/build.log）"; exit 1; }
    APP_BIN="$(cd "${ROOT}" && swift build --show-bin-path)/AutoNoteApp"
fi
[[ -x "${APP_BIN}" ]] || { echo "FAIL 実行ファイルが無い: ${APP_BIN}"; exit 1; }

# 1 回分。メインスレッドの見張りが自分で終わるので、ここの上限は見張りが働かなかったときの保険。
run_one() {
    local scenario="$1" style="$2" seed="$3" log="${OUT}/${1}-${2}-${3}.txt"
    # A throwaway data folder (short: the socket path has a length limit): a binary from before the check would start
    # the real app instead, and must not touch the user's data folder.
    local data; data="$(mktemp -d /tmp/an-lc.XXXXXX)"
    AUTONOTE_DATA_DIR="${data}" \
    AUTONOTE_LAYOUT_CHECK="${scenario}" AUTONOTE_LAYOUT_CHECK_SEED="${seed}" AUTONOTE_LAYOUT_CHECK_STALL="${STALL}" \
        "${APP_BIN}" -AppleShowScrollBars "${style}" >"${log}" 2>&1 &
    local pid=$! waited=0
    while kill -0 "${pid}" 2>/dev/null; do
        if (( waited >= 15 )) && ! grep -q '^layout-check ' "${log}"; then
            kill -9 "${pid}" 2>/dev/null; wait "${pid}" 2>/dev/null
            echo "FAIL ${scenario} ${style} seed=${seed}: 15 秒たっても layout-check の 1 行目が出ない（この実行ファイルは確認を持たない古いビルドの疑い。${log}）"
            rm -rf "${data}"; return 1
        fi
        if (( waited >= 600 )); then kill -9 "${pid}" 2>/dev/null; rm -rf "${data}"; echo "FAIL ${scenario} ${style} seed=${seed}: 600 秒で終わらない（${log}）"; return 1; fi
        sleep 1; waited=$((waited + 1))
    done
    wait "${pid}"; local code=$?
    rm -rf "${data}"
    local last; last="$(grep -E '^(PASS|FAIL)' "${log}" | tail -1)"
    if [[ ${code} -eq 0 && "${last}" == PASS* ]]; then
        echo "PASS ${scenario} ${style} seed=${seed}: ${last#PASS }"
        return 0
    fi
    echo "FAIL ${scenario} ${style} seed=${seed}: ${last:-exit ${code}（出力なし。異常終了の可能性。~/Library/Logs/DiagnosticReports を見る）}（${log}）"
    return 1
}

failures=0
total=0
run_one cap WhenScrolling 1 || failures=$((failures + 1)); total=$((total + 1))
for style in Always WhenScrolling; do
    for scenario in processing recording; do
        for seed in $(seq 1 "${SEEDS}"); do
            run_one "${scenario}" "${style}" "${seed}" || failures=$((failures + 1))
            total=$((total + 1))
        done
    done
done
echo "layout-check: $((total - failures))/${total} PASS（出力: ${OUT}）"
[[ ${failures} -eq 0 ]]
