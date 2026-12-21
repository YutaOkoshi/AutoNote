# 会議中の「提案」を出す Plugin の作り方

録音中の画面の「提案」に、自分のスクリプトが作ったものを出せます。用語の説明、関連する資料、次に聞くとよいことなど、何を出すかはスクリプトしだいです。AutoNote は会議の発話を渡し、返ってきた提案を並べます。

言語は問いません。標準入力から JSON を読み、標準出力に JSON を書く実行ファイルなら動きます。

## 足す・止める・外す

1. スクリプトの 1 行目に `#!/usr/bin/env python3` のように書き、`chmod +x` で実行できるようにする
2. `~/Library/Application Support/AutoNote/plugins/suggestions/` に置く（設定 › Automations ›「提案の Plugin」の「フォルダを開く」で、無ければ作って開く）
3. 録音を始める。録音中に置いても、数秒で見つかる（AutoNote の再起動は要らない）

止めるときは同じ設定画面のスイッチを切り、外すときはファイルを別の場所へ動かします。どちらも、もう出ている提案は残ります。

いちばん小さい例です。`hello.sh` という名前で置くと、「提案」に 1 件出ます。

```sh
#!/bin/sh
echo '{"suggestions": [{"title": "こんにちは"}]}'
```

動く見本は [`examples/suggestion-plugins/glossary/`](../../examples/suggestion-plugins/glossary/README.md) にあります。用語の表を読み、会議に出た用語の説明を返します（通信しません。`python3` が要ります）。

### フォルダで置く

データも一緒に置くときは、フォルダにします。動かすファイルの名前は `suggest`（拡張子なし）です。`plugin.json` は省けます。

```text
plugins/suggestions/
├── hello.sh
└── glossary/
    ├── suggest
    ├── plugin.json
    └── glossary.tsv
```

| `plugin.json` のキー | 意味 | 既定 |
|---|---|---|
| `name` | 画面に出す名前 | フォルダ名（1 ファイルなら拡張子を除いたファイル名） |
| `interval_sec` | 前の実行の開始から次の開始までの最短の秒数（0 以上） | 20 |
| `timeout_sec` | 1 回の時間切れの秒数（1〜86400） | 30 |

## 受け取るもの（標準入力）

```json
{
  "protocol_version": 1,
  "meeting": { "id": "20261221-1000-a1b2", "started_at": "2026-12-21T01:00:00.000Z", "language": "ja" },
  "utterances": [
    { "start": 12.4, "end": 15.1, "speaker": "other", "text": "SLA は 99.9% です", "is_new": true }
  ],
  "summary": {
    "topic": "保守契約の条件",
    "decisions": ["契約は 1 年"],
    "todos": [{ "text": "見積もりを送る", "owner": null, "side": "me" }]
  },
  "previous_suggestions": [
    { "id": "sla", "title": "SLA とは", "body": "…", "term": "SLA", "links": [] }
  ]
}
```

- `utterances`: この会議で確定した発話の**全部**を、早い順に。会議が長くなると増えるので、外部のサービスや LLM へ送るときは `is_new` で絞ってください
  - `is_new`: true は、まだこの Plugin に渡していないか、渡した回が失敗した発話。一度でも成功した回に渡したものは false。録音中に置いた Plugin の初回は全部 true、要約だけが変わって呼ばれた回は全部 false
  - `start`・`end`: 録音の開始からの秒数。`end` は null のことがある
  - `speaker`: `me`（自分）/ `other`（相手）/ `unknown`
- `summary`: リアルタイム要約の最新の結果。まだ無いときと、要約をオフにしているときは null。`topic`（いまの話題）も null のことがある。`side` は宿題を引き受けた側で、`me` / `other` / `unknown`
- `previous_suggestions`: この Plugin がこの会議で出した提案（新しい順）。`id` を付けなかったものは null
- `meeting.language`: 録音画面の「言語」で、`ja` / `en` / `auto`
- 後の版でキーが増えることがあります。知らないキーは無視してください

## 返すもの（標準出力、終了コード 0）

```json
{
  "protocol_version": 1,
  "suggestions": [
    {
      "id": "sla",
      "title": "SLA とは",
      "body": "サービス品質の約束。稼働率 99.9% は、月に約 43 分の停止にあたる。",
      "term": "SLA",
      "links": [{ "title": "用語集", "url": "https://example.com/glossary#sla" }]
    }
  ]
}
```

| キー | 必須 | 説明 |
|---|---|---|
| `protocol_version` | | 省くと 1 |
| `suggestions` | ○ | 配列。提案が無いときは `[]` を返すか、何も書かない |
| `title` | ○ | 太字で出る題 |
| `body` | | 本文。そのままの文字で出る（Markdown は効かない）。切らずに全部出るので、120 文字くらいまでが読みやすい |
| `term` | | 元になった単語や話題。下に小さく出る |
| `links` | | `url` が必須、`title` は省ける。`https` のほか `obsidian://` なども使える。`file:` は開かずに Finder で示す |
| `id` | | 同じ提案かどうかの目印（下） |

- 標準出力には JSON だけを書いてください。確認のための表示が 1 行でも混ざると読めません。表示は標準エラーへ書きます
- 返すのは**足す分**です。前に出したものは、返さなくても画面に残ります（取り下げる方法はありません）
- 同じ `id` で中身も同じなら何も起きず、中身が変わっていれば置き換えて一番上へ動きます。`id` が無いと、中身が完全に同じものだけを同じ提案とみなします。**LLM のように毎回言い回しが変わるものは、`id` を付けないと似た提案が増えていきます**
- 値が `null` のキーは、省いたのと同じです。読めない項目はその 1 件だけを飛ばし、飛ばしたことを画面に出します

## 呼ばれるとき

- 新しく確定した発話があるか、要約が変わったときに、`interval_sec` 以上の間をあけて呼びます。誰も話していなければ呼びません。一時停止中も呼びません
- 同じ会議の中では、前の回が終わるまで次を呼びません。ただし、前の会議の最後の回が残ったまま次の会議が始まると、2 つ同時に動くことがあります
- 録音を止めた後は、新しくは呼びません。最後の発話は届かないことがあります
- 失敗した回の発話は、次の回にもう一度 `is_new` で届きます。`interval_sec` ごとに呼び直し続けるので、課金のある API を使うときは失敗の返り方に気をつけてください

## 動く環境

- `/bin/zsh -lc` から動かします。`PATH` は `.zprofile` で決まり、`.zshrc` は読まれません。ターミナルで動くのに `command not found` になるときは、ここを疑ってください
- 作業フォルダは、動かすファイルのあるフォルダです（シンボリックリンクなら、たどった先）
- 時間切れになると止めます。終わったときに残っている子プロセスも止めます。標準出力と標準エラーの合計が 10 MB を超えたときも止めます
- 録音中の文字起こしの邪魔をしないよう、優先度を下げて（`nice`）動かします
- フォルダとファイルは、自分だけが書き込める必要があります。違うときは直し方が画面に出ます

## 会議の内容と、秘密の値

- Plugin には会議の発話と要約がそのまま渡ります。Plugin が外部のサービスを呼べば、会議の内容はそこへ送られます。AutoNote は中身を調べません。もらったスクリプトは、読んで確かめてから置いてください
- 録音中の画面の「提案」の下に、発話を渡している Plugin の名前がいつも出ます
- API の鍵はスクリプトに直接書かず、パスワード管理ソフトのコマンドなどから読むことを勧めます

## 試す

録音せずに動かせます。`live.json` は、録音した会議の `~/Library/Application Support/AutoNote/transcripts/<会議 ID>/` にあります。

```sh
AN=/Applications/AutoNote.app/Contents/MacOS/autonote
$AN dev suggest live.json                          # 置いてある Plugin のうち、スイッチを切っていないものを 1 回ずつ動かす
$AN dev suggest live.json --plugins ./my-plugins   # 別のフォルダの中を全部動かす（1 つだけ試すとき）
$AN dev suggest live.json --print-input > in.json  # Plugin に渡す JSON だけを見る
./suggest < in.json                                # 自分のスクリプトだけを動かす
```

- 本物の Plugin が本当に動き、`live.json` の発話が全部渡ります。外部へ送る Plugin は、ここでも送ります
- アプリと同じく、ターミナルだけで効く `PATH` や環境変数は渡しません（`.zprofile` は読みます）。最後の `./suggest < in.json` はターミナルの環境で動くので、これだけでは `PATH` の間違いに気づけません
- 結果は JSON 1 行で出ます。Plugin が標準エラーに書いたものは、そのまま標準エラーに出ます。1 つも見つからない・失敗した Plugin があると終了コード 1 です
- 要約も渡すなら `--summary live-summary.json`、辞書の置き換えも効かせるなら `--dictionary dictionary.md`（保存先の `_autonote/` にある）を足します
- 2 回目以降の形を試すには、`in.json` の `is_new` や `previous_suggestions` を手で直して渡します

## 動かないとき

見つかった Plugin が失敗すると、録音中の画面の「提案」に ⚠ が出ます。何も出ないときは、Plugin として見つかっていません（表の最後）。録音・文字起こし・要約・議事録は、Plugin が失敗しても止まりません。

1. ⚠ の行を読む。理由と、標準エラーに何か書いていればその最後の行が出ている
2. 会議の後なら `~/Library/Application Support/AutoNote/logs/suggestions.log` を開く（設定の「ログを表示」）。時刻・会議 ID・Plugin・失敗の種類が 1 行ずつある
3. その会議 ID のフォルダ `transcripts/<会議 ID>/suggestion-failures/<Plugin>/` に、最後に失敗した回の `stdout.txt` と `stderr.txt` がある（会議の中身を含みうる。会議を削除すると一緒に消える）

| 出る理由 | 直し方 |
|---|---|
| 実行できる権限がありません | 出ている `chmod +x …` を打つ |
| 1 行目に #!… のような指定がありません | 1 行目に `#!/usr/bin/env python3` などを足す |
| 実行するファイルの名前を … に変えてください | フォルダの中のファイル名を `suggest`（拡張子なし）にする |
| 自分以外が書き換えられるため動かしません | 出ている `chmod go-w …` を打つ |
| 失敗しました（終了コード 127）、`not found`、`No such file or directory` | スクリプトの中のコマンドが見つからない（上の「動く環境」の `PATH`）か、1 行目の `#!` のパスの打ち間違い、改行が CRLF のどれか |
| 返事を読めません: JSON ではありません | 標準出力に JSON 以外のものを書いていないか確かめる |
| 時間切れ | `plugin.json` の `timeout_sec` を延ばす |
| 「リアルタイムの文字起こしが始まるのを待っています」のまま | Plugin は、リアルタイムの文字起こしが動いているときだけ呼ばれる。録音中の画面に文字が出ているかを見る |
| 「提案」が出ず、設定 › Automations の「Plugin とみなさなかった項目」に名前がある | 1 ファイルなら、1 行目の `#!` と `chmod +x` を確かめる。フォルダなら、中に `suggest` という名前のファイルを置く |
| 「提案」が出ず、設定の一覧に名前がある | スイッチが入っているかを見る |
