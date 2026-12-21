#!/usr/bin/env bash
# Release の本文（.github/release-notes.md）の最初の節が、今の版の「## <x.y.z> の変更」で、中身があるかを確かめる。
# 版を上げて節を足し忘れると、前の版の説明だけのリリースが公開されるため。
# 使い方: .github/scripts/check-release-notes.sh <x.y.z> [release-notes.md のパス]
# 終了コード: 0 = ある、1 = 無い
set -euo pipefail

version="${1:?使い方: check-release-notes.sh <x.y.z> [release-notes.md]}"
notes="${2:-.github/release-notes.md}"
want="## ${version} の変更"

first="$(awk '/^## / { print; exit }' "${notes}")"
if [[ "${first}" != "${want}" ]]; then
    echo "::error file=${notes}::リリースノートの最初の節が「${want}」でない（今は「${first}」）。利用者に見える変更を書き足す" >&2
    exit 1
fi
if ! awk '/^## / { n++; next } n == 1 && NF { found = 1 } END { exit !found }' "${notes}"; then
    echo "::error file=${notes}::リリースノートの「${want}」に中身が無い" >&2
    exit 1
fi
