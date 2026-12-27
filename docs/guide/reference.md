# AutoNote リファレンス — CLI・Automations・ショートカット・通知・ログイン時起動

はじめて使うときの手順は [利用者ガイド](getting-started.md) を見る。

## 使い方（CLI）

アプリ本体と同梱の `autonote`（`AutoNote.app/Contents/MacOS/autonote`）が、データ領域の UNIX ソケットで通信する。`/usr/local/bin` へのリンクの作り方は 設定 › 一般 に案内がある。アプリが起動していなければ CLI が起動を試みる（`AUTONOTE_DATA_DIR` を設定しているときは起動しない。[開発者ガイド](../development.md) を参照）。出力は人向けが既定で、`--json` で機械可読。終了コードは成功 0、失敗 1。

| コマンド | 動作 |
|---|---|
| `autonote start [--lang auto\|ja\|en]` | 録音開始（手動扱い） |
| `autonote stop` / `pause` / `resume` | 停止 / 一時停止 / 再開 |
| `autonote mute` / `unmute` | マイクだけをミュート / 解除（録音中のみ。相手の音声は録り続ける。0.8.4 以降。ミュート中は `autonote status --json` の `status.recorder.mic_muted` が `true`） |
| `autonote bookmark [メモ]` | ブックマーク（録音中のみ） |
| `autonote status [--json]` | 録音器の状態と待ち行列 |
| `autonote diagnose` | 診断データを集めて、できた zip のパスを出す（0.8.5 以降。[会議アプリに入れない・止まるとき](#会議アプリzoom-などに入れない止まるとき) を参照） |
| `autonote audio-summary` | 最後の録音のマイクとシステム音声の開き方・記録と、そのあいだに macOS の中でほかのアプリの音声の開始が失敗・時間切れになったかを、40 行以内の文字で出す（0.8.7 以降。アプリに問い合わせず、手元のログを読む。zip を渡せないとき向け） |
| `autonote list [--since YYYY-MM-DD] [--json]` | 会議一覧 |
| `autonote latest [--open] [--json]` | 最新の議事録ファイルのパス |
| `autonote import <file>` | 音声ファイルの取り込み |
| `autonote regenerate <id>` | 議事録の再生成 |
| `autonote automations list [--json]` / `run <名前> <id>` | Automation の一覧と手動実行 |

### メインウィンドウの一覧の右クリック

左の会議一覧で 1 件を右クリックすると、詳細画面のボタンと同じ操作を一覧から直接呼べる。

| 項目 | 出る会議 | 動作 |
|---|---|---|
| 再実行: <Automation 名> | Automation が失敗した会議 | その Automation をもう一度走らせる（失敗したものごとに 1 項目） |
| 再生成 | 議事録か文字起こしができている会議（状態「完了」「議事録 未生成」） | 議事録を作り直す（`autonote regenerate` と同じ）。詳細に表示中の会議の議事録に未保存の編集があれば、先に 保存 / 破棄 / キャンセル を聞く |
| Finder で表示 | すべて | 議事録ファイルを Finder で選んだ状態で開く。ファイルがまだ無ければ録音のフォルダを開く |
| この会議を削除 | 録音中・処理中以外 | 確認のあと、音声、アプリ内のデータ、Vault の会議ファイル、`_index.md` の行をまとめて削除する。元に戻せない |

2 件以上を選んで右クリックしたときは「1 つの会議に統合」だけが出る（次の節）。

### 分かれた録音を 1 つの会議にまとめる（`autonote merge`）

1 つの会議が途中の停止やクラッシュで複数の録音に分かれたときは、`autonote merge <id> <id> [<id>...]`（会議 ID は `autonote list --json` で分かる）か、メインウィンドウの一覧で ⌘クリック / ⇧クリックで 2 件以上を選び、右クリックの「1 つの会議に統合」でまとめる。新しい会議が 1 つでき、最初の録音の開始から最後の録音の終了までを 1 本の時間軸として、文字起こしから処理し直す（録音と録音の隙間は一時停止として扱う）。統合できるのは、録音中・処理中でなく、取り込んだ音声でなく、時間が重ならず、言語が同じ会議だけで、当てはまらなければ理由を出して何もしない（CLI は終了コード 1）。統合元の会議は消さず、manifest に `merged_into`（新しい会議の ID）を書いて一覧から外し、統合元の議事録ノートは Vault と `_index.md` から外す。統合元の録音ファイルは保持期間の設定どおりに消える。

統合を取り消す操作はない。元に戻すには、アプリを終了してから、データ領域の `recordings/<統合元の ID>/manifest.json` から `"merged_into"` の行を消し（統合元ごとに行う）、新しい会議の `recordings/<新しい ID>/`・`transcripts/<新しい ID>/`・`queue/jobs/<新しい ID>.json`・`vault-state/<新しい ID>.json` を削除する（Vault に新しい会議のノートが書かれていればそれも削除する）。統合元のノートは戻らないので、必要なら統合元ごとに `autonote regenerate <id>` で書き直す。

## Automations

議事録ができた瞬間などに、利用者のコマンドを自動で走らせる。定義は `~/Library/Application Support/AutoNote/automations.json`（設定 › Automations でも編集できる）。グループや他人が書き込める権限になっている、または自分の所有でないと、安全のため全部無効にして警告する（`chmod 600` で直る）。

```json
[
  {
    "name": "Slack に要約を投稿",
    "enabled": true,
    "on": "minutes_generated",
    "command": "~/bin/post-minutes-to-slack.sh",
    "timeout_sec": 60
  }
]
```

- きっかけ（`on`）: `minutes_generated` / `transcript_only` / `recording_started` / `recording_stopped`
- コマンドは `/bin/zsh -lc` で実行する（ログインシェルの PATH を引き継ぐ）。標準入力には同じ内容の JSON を流す。タイムアウトは 1〜86400 秒
- 環境変数: `AUTONOTE_EVENT`（きっかけ）、`AUTONOTE_MEETING_ID`、`AUTONOTE_FILE`（Vault の会議ファイル。録音開始時は空）、`AUTONOTE_TITLE` / `AUTONOTE_DATE` / `AUTONOTE_START`、`AUTONOTE_JSON`（構造化出力の JSON ＝ `minutes.json` のパス。議事録生成後のみ）。アプリの環境変数もそのまま引き継ぐ
- `minutes.json` のキー（議事録スキーマ v2）: `schema_version`（2。無ければ v1）、`title`、`summary`（3〜5 段落の文字列の配列）、`decisions[]`（`text`, `t`）、`agenda[]`（`title`, `body`, `t`）、`next_actions[]`（`text`, `owner`, `due`, `t`, `priority` = `high`/`medium`/`low`）、`suggested_terms[]`、`attendees[]`（`name`, `role`）、`key_points[]` / `insights[]` / `follow_ups[]`（`text`, `t`）、`questions[]`（`question`, `asked_by`, `is_resolved`, `answer`, `t`）、`deadlines[]`（`description`, `date`, `owner`, `t`）、`risks[]`（`description`, `severity` = `high`/`medium`/`low`, `mitigation`, `t`）、`architecture_diagram`（Mermaid のソースか null）。`t` は根拠となる発言の時刻 `HH:MM:SS`。v1 からある 6 キー（`title` `summary` `decisions` `agenda` `next_actions` `suggested_terms`）の名前と型は変わらない。v1 で作った `minutes.json` には v2 のキーが無いことがある
- ログ（標準出力・標準エラー・終了コード）は `~/Library/Application Support/AutoNote/logs/automations/<実行ごとのフォルダ>/`（`result.json`、`stdout.txt` など）。失敗しても議事録の成否には影響しない
- 定義の検証メッセージ: 「同じ名前の Automation があります」「コマンドを入れてください」「タイムアウトは 1〜86400 秒にしてください」「名前を入れてください」
- 見本: 会議ファイルを議事録と文字起こしに分けて共有の git リポジトリ（と、git を使わない人向けの同期フォルダ）に載せるスクリプトが [`examples/automations/share-to-repo/`](../../examples/automations/share-to-repo/README.md) にある（AutoNote の外で動かす。この版は載せたい会議を 1 件ずつ手で渡す形で、Automations にそのまま登録するものではない）

会議中に呼ばれて画面に「提案」を返すスクリプトは、Automations ではなく Plugin として置く（[作り方](suggestion-plugins.md)）。

## ショートカット

既定は ⌃⌥B（ブックマーク）、⌃⌥R（録音の開始・停止）、⌃⌥P（一時停止・再開）、⌃⌥M（マイクのミュート・解除。0.8.4 で加わった。更新すると、設定を変えていなくてもこのキーが AutoNote に割り当たる。すでに別の操作に ⌃⌥M を割り当てていた場合は、どちらかを変える）。設定 › ショートカット で別のキーに変えられる（割り当てを無しにはできない）。グローバルホットキーなので、アクセシビリティの許可は要らない。

## 通知

通知は音を鳴らさない。表示スタイルは システム設定 › 通知 の AutoNote に従い、アプリ内では通知パネルに出る。

### 録音に音が入っていないとき

0.8.1 以降。

**システム音声（相手の声）**: 録音中、ほかのアプリが音を出しているのにシステム音声が無音のまま届く、またはまったく届かないとき、AutoNote は音の取り込みを自動で作り直す。それでも戻らないときは、下の表のように知らせる。

無音のまま届くときの作り直しは、無音が続く 1 区間につき 3 回（無音になって 5・15・35 秒後）まで（0.8.3 以降。0.8.2 までは最長 60 秒おきに作り直し続けていた）。会議アプリは、参加してから誰かが話すまで無音を出し続けるので、それ以上は無音と見分けられない。音が届くか、既定の出力デバイスが変わると、また 3 回まで作り直す。3 回で止めた後も、1 分以上の無音は下の表のとおり知らせる。

システム音声の録音許可が無いときは、音の取り込みを作らない（0.8.3 以降）。許可をまだ尋ねられていなければ、録音を始めたときに macOS のダイアログが出る。10 秒以内に **許可** を押せばその録音から相手の声が入り、それより後に押した場合は次の録音から入る（ダイアログは 10 秒を過ぎても残る）。許可が無いまま始まった録音はマイクだけを録り、下の表の「録音を始めたとき、システム音声の録音許可が無い」の知らせを出す。その録音は、止めた後の会議一覧に黄色い三角（⚠）と「録音の欠損: システム音声（録音に失敗）」、議事録に「システム音声（相手の声）の録音に失敗しました。…」と出る（文は故障のときと同じだが、この場合は最初から録っていない）。許可するまで、毎回の録音でこうなる。対面の会議をマイクだけで録る場合も同じなので、許可しておくか、この表示は読み飛ばしてよい。

許可する場所は、システム設定 › プライバシーとセキュリティ › 画面収録とシステムオーディオ録音 の「システムオーディオ録音のみ」にある AutoNote。ここがオンなのに「許可されていない」と出るときは、AutoNote をいったんオフにしてオンに戻し、AutoNote を終了して開き直す。それでも出るときは、「−」で AutoNote を一覧から外し、録音を始めてダイアログで許可し直す。確認のダイアログが出ないまま「確認にまだ答えていない」と出るときも、同じ場所で AutoNote をオンにする。AutoNote がどう判定したかは、ログの `system audio permission:` の行で分かる（`log show --last 10m --predicate 'subsystem == "com.yutaokoshi.autonote" AND category == "ProcessTapSource"'`）。

**マイク（自分の声）**: マイクが完全な無音を返し続けるときも取り込みを作り直す。ただしヘッドセットのミュートと見分けられないので、作り直すのは無音が続く 1 区間につき 3 回（無音になって 5・15・35 秒後）まで。**完全な無音が 2 分続いたら、録音中に下の表のとおり知らせる**（0.9.0 以降）。黙っているだけなら、ふつうは出ない。内蔵マイクは静かな部屋でも部屋の音を拾う。話していないあいだ無音を送るヘッドセットもあるが、確かめた会議では続いても 63 秒までだった。議事録の注記と欠損の表示はしない。完全な無音が 2 分以上続いた録音は、止めた後に会議一覧の行へ灰色で「マイクが約 3 分続けて完全な無音でした（ミュートしていたなら問題ありません）」とだけ出る（0.11.2 以降）。この行が出るのは、**録音を始めた時刻から 24 時間のあいだだけ**で、それを過ぎた会議には出ない（0.11.2 以降。前の版で録った会議と、結合した会議も同じ。結合した会議は最初の録音の開始から数える）。数え方は録音中のお知らせと同じで（一時停止中は数えず、AutoNote でミュートしたあいだ・外れた機材を待つあいだは数え直す。外れた機材を開き直せず、マイクから何も届かなかった時間は数える。そのときも同じ文で出るので、機材を抜き差しした会議でこの行が出たら、議事録に自分の発言があるか確かめる）、録音中にお知らせが出た録音に出る（その後マイクが録音できなくなった録音は、代わりに欠損の行で知らせる）。数はいちばん長く続いた 1 回の長さで、無音の合計ではない。話していないあいだ無音を送るヘッドセットでは、ふつうの会議でも無音の合計が十数分から 20 分ほどになるが、1 回に続くのは数秒から 1 分ほどなので出ない。いちばん長く続いた無音を記録していない、0.11.1 までの版で録った録音（と、それを含めて結合した会議）は、これまでどおり無音の合計（下の欠損と同じ基準の長さ以上）で決まり、「マイクが約 20 分、完全な無音でした（…）」と出る（「続けて」が無い行は、この前の版の判定）。そうしたヘッドセットでは声が録れていても出ることがあるので、議事録に自分の発言があれば × で消してよい。この行は、その会議を開くか × を押すと消え、次に起動しても出ない（0.10.0 以降。録音を止めた直後に AutoNote が自動で選んだ会議では、ほかの会議を選ぶかウィンドウを閉じるまで残る。0.9.0 までに開いた会議は記録が無いので、24 時間のうちは、もう一度開くか × を押すまで出る）。無音だった長さの記録は消えない。話していたのに自分の発言が議事録に無いときは、まず AutoNote でマイクをミュートしていなかったかと、内蔵マイクなら画面が消えていなかったか（下の「内蔵マイクで録音しているあいだの画面」）を確かめる。ミュートした区間は、議事録ファイルの「文字起こし」に「── マイクをミュート 開始〜終了 ──」の行として入り、同じ manifest の `mic_mutes`（`start` / `end` は録音開始からの秒）にも残る（ミュートしたこと自体は、次の `zero_seconds` を増やさない。`zero_seconds` はマイクが完全な無音を返した秒数で、ミュートとは別に数える）。ミュートしていなかったなら、`~/Library/Application Support/AutoNote/recordings/<会議 ID>/manifest.json` の `audio_health` にあるマイクの `zero_seconds`（完全な無音だった秒数）で、無音だった長さを確かめられる（いちばん長く続いた無音は `longest_silence_seconds`）。マイクを欠損として扱うのは、入力そのものが止まったとき（`no_callback_seconds`）と、録音できなくなったときだけ。

**内蔵マイクで録音しているあいだの画面**（0.8.9 以降）: Mac の内蔵マイクは、画面が消えているときに開くと無音しか届かないことがある（macOS 27.3 で確認）。そこで AutoNote は、内蔵マイクで録音しているあいだ、画面が自動で消えないようにする。一時停止中もマイクのミュート中も続き、録音を止めると元に戻る（AutoNote が強制終了しても残らない）。システム設定は書き換えない。ほかのマイク（Bluetooth、USB、ヘッドホン端子につないだもの）で録音しているあいだは何もしない。

画面が消えているときに、内蔵マイクで録音が始まるか、録音中に入力が内蔵マイクへ替わると（ヘッドセットが外れたときなど）、AutoNote が画面を点ける（0.9.0 以降。一時停止中やミュート中も同じ）。ロックは解除しない。ロックしていなければ、開いていたウィンドウがそのまま見え、録音を止めるまで画面は自動では消えない。席を離れるときは、ヘッドセットで録音しているときも、先に画面をロックする（⌃⌘Q）。

- 内蔵マイクで録音しているあいだは、操作していなくても画面が点いたままなので、画面が消えたときの自動ロックもかからない。席を離れるときは、自分で画面をロックする（⌃⌘Q）。ロックしたあとに画面が消えると、次の項目と同じく自分の声が入らないことがあるので、戻ったら、相手が話していないときに自分で声を出して、緑のバーが伸びるか確かめる（バーは相手の音でも伸びる）。スクリーンセーバの開始でロックする設定でも、かからないことがある（確かめていない）。電池も多めに使う。止め忘れると、止めるまで画面が点いたままになる。自動ロックを効かせておきたいときは、内蔵ではないマイクで録音する。
- 止めるのは自動で消えることだけで、手で画面を消す・蓋を閉じることは止めない。内蔵マイクで録音しているあいだに手で消した画面は、AutoNote は点けない。そのあとでマイクが開き直されると、自分の声が入らないことがある。画面を点けると入り始めることを、1 台の Mac（macOS 27.3）で確かめた。入らないときは、録音を止めて始め直す。
- ヘッドホン端子につないだマイクは、macOS が返す識別子で内蔵マイクと見分けている（実際につないでは確かめていない）。
- 働いているかどうかは、ターミナルの `pmset -g assertions` に `AutoNote is recording with the built-in microphone` の行があるかで分かる。

| いつ | どこに | 何が出るか |
|---|---|---|
| 録音中、システム音声が作り直しても 1 分以上戻らない | 通知と、メインウィンドウ上部の帯 | 「システム音声が 1 分以上録音に入っていません（ほかのアプリは音を出しています）。相手が話しているのにこの通知が出たときは、録音を止めて始め直してください。相手が黙っている・ミュート中なら問題ありません」。音が戻ると消え、その後また 1 分以上続くともう一度出る。その録音でシステム音声がまだ一度も入っていないときは、録音許可が無い場合もあるので、文が「システム音声がこの録音でまだ一度も入っていません…システム音声の録音許可を確認し、録音を止めて始め直してください…」になり、通知に「システム設定を開く」が付く |
| 録音中、マイク（自分の声）の完全な無音が 2 分続いた（0.9.0 以降） | 通知と、メインウィンドウ上部の帯 | 「マイクの音が 2 分以上まったく入っていません。声を出してもメニューバーの ⚠ が消えなければ、接続を確かめて録音を始め直してください。ヘッドセットのボタンでミュート中なら問題ありません」。音が戻るか、AutoNote でマイクをミュートすると消え、その後また 2 分続くともう一度出る。その録音でマイクの音がまだ一度も入っていないときは、「マイクの音がまだ一度も入っていません…接続と許可を確かめて録音を始め直してください…」になり、通知に「システム設定を開く」が付く。一時停止中と、AutoNote でミュートしているあいだは数えないので、長くミュートするときは AutoNote の「マイクをミュート」（⌃⌥M）を使うと出ない |
| 録音を始めたとき、システム音声の録音許可が無い（0.8.3 以降） | 通知と、メインウィンドウ上部の帯 | 拒否しているとき: 「システム音声の録音が許可されていないので、この録音に相手の声は入りません。相手の声も録るには、システム設定で AutoNote を許可してから、録音を止めて始め直してください」。ダイアログにまだ答えていないとき: 「システム音声の録音を許可するかの確認にまだ答えていないので、この録音に相手の声は入りません。相手の声も録るには、確認のダイアログで「許可」を押してから、録音を止めて始め直してください」。どちらも通知に「システム設定を開く」が付く。録音を止めると消える |
| 録音中、マイクかシステム音声を録音できなくなった | 通知と、メインウィンドウ上部の帯 | 「システム音声を録音できていません。この先の相手の声は録音に入りません。システム音声の録音許可とディスクの空きを確認し、録音を止めて始め直してください」。通知には「システム設定を開く」が付く。その後に録音が戻ったとき（機材をつなぎ直してマイクが開けた、止まっていたシステム音声がまた届いた）は消え、止めた後も「録音に失敗」とは出ない（戻るまでの時間は欠けた長さに数える）。ディスクへの書き込みに失敗した場合は戻らない |
| 録音を止めた後 | 会議一覧の行 | 橙色の「録音の欠損の可能性: システム音声 約 12 分」。マイクの入力が止まっていたときは「録音の欠損: マイク 45 秒」、録音できなくなったときは「録音の欠損: マイク（録音に失敗）」。両方あるときは「録音の欠損: マイク 45 秒、システム音声 約 12 分（可能性）」。ポインターを置くと説明が出る。黄色い三角（無音の可能性）とは別の表示 |
| 議事録ができた後 | 議事録の題名のすぐ下 | 「システム音声（相手の声）が約 12 分、録音に入っていない可能性があります。その間に相手が話していた場合、その発言は文字起こしと議事録に入っていません。」。マイクは「マイク（自分の声）が 45 秒、録音されていません。…」、録音できなくなったときは「…の録音に失敗しました。失敗した後の…発言は文字起こしと議事録に入っていません。」 |

録音中の知らせは、macOS の通知、メインウィンドウ上部の帯、メニューバーの 3 か所に出る。メニューバーではアイコンが警告の三角（⚠）に変わり、メニューの先頭に「⚠ システム音声が録音に入っていません」「⚠ 自分の声が録音に入っていません」「⚠ マイクを録音できていません」の行が出る。画面を共有・ミラーしている間や集中モードでは macOS が通知を隠すことがあるので、会議中はメニューバーのアイコンで確かめられる。自分の声と相手の声のどちらのことかは、アイコンを押して先頭の行で見分ける（詳しい文は、メニューの「ウィンドウを開く」で帯を見る）。3 つとも、音が戻るか録音が終わると消える。「システム音声が届いていません…」「マイクが無音です…」（無音の通知）が先に出ていた場合は、1 分以上（マイクは 2 分）戻らないときの通知に置き換わる。

一覧と議事録に出るのは、欠けた時間が録音の長さの 1 割以上のとき。ただしこの基準は 30 秒より短くも、3 分より長くもならない（5 分の録音なら 30 秒、20 分なら 2 分、30 分以上なら 3 分）。録音できなくなったときは長さによらず出る。どの時間帯が欠けたかは表示しない（合計の長さだけ）。議事録はそのまま作られる。録音中に通知が出ても、欠けた合計がこの基準より短ければ欠損の表示は出ず、一覧には黄色い三角（無音の可能性）だけが残る。

「可能性」と書いているのは、見分けられない場合があるため。会議アプリが音の出口を開いたまま無音を流している間（相手が全員ミュートしている、再生を一時停止した直後の約 10 秒など）も、録音側からは「音を出しているのに無音」に見える。相手が話していたのに欠損と出たときは、会議アプリの音の出力先を確かめ、録音を止めて始め直す。始め直すと録音が 2 件に分かれるので、後で 1 つにまとめる（上の「分かれた録音を 1 つの会議にまとめる」）。相手が黙っていただけと分かっている場合は、議事録の題名の下の注記を消してよい（議事録のファイルの `>` で始まる行）。

次の時間は欠損に数えない。誰も音を出していない時間（対面の会議をマイクだけで録るときなど。システム音声の録音を許可している場合。許可が無いときは上のとおり「録音に失敗」と出る）、録音を一時停止している間、AutoNote でマイクをミュートしている間（マイクについて）、機材が外れたまま戻らずに録音が終わったときの、外れてから終わるまでの時間（自動停止までの猶予）。一時停止中は作り直しも通知もしない。

## ログイン時起動

設定 › 一般 でオンにすると、いま動かしている `AutoNote.app` の場所がログイン項目として登録される。ダウンロードフォルダや `build/AutoNote.app` から動かすと登録先がそこになるので、使う場所（例: `/Applications`）に置いてからオンにする。

## アプリが異常終了したとき

それまでの録音は残り、次の起動時に「前回の録音が途中で終わっています。文字起こしと議事録を作りますか？」と聞かれる（「はい」で修復して処理する）。ただし録音は自動では再開しないので、会議が続いていれば録音を開始し直す。

## 設定ファイル（settings.json）

設定画面の値は `~/Library/Application Support/AutoNote/settings.json` に保存される。ふつうは設定画面で変えればよい。手で書き換えるときはアプリを終了してから編集する。

- `default_language`: 文字起こしの既定の言語。`auto` / `ja`（既定）/ `en`。設定 › 文字起こし ›「言語」の「既定の言語」と同じ
- `live_engine` / `live_model`: リアルタイム版のエンジンと、whisper のときのモデル。`live_engine` は `dictation` / `speech` / `whisper`。書かないとこの Mac の既定（Apple Silicon は `speech`、Intel は `dictation`）。`live_model` は `live_engine` が `whisper` のときだけ読まれ、`base` / `small` / `large-v3-turbo` / `large-v3-turbo-q5_0` のうちダウンロード済みのもの（書かないと `small`）。設定 › 文字起こし ›「リアルタイム」の「エンジン」と同じ
- `final_engine` / `final_model`: 確定版のエンジンとモデル。`final_engine` に書けるのは `whisper` だけ。`final_model` は `final_engine` を書いたときだけ読まれ、名前は `live_model` と同じ（書かないと `large-v3-turbo`）。設定 › 文字起こし ›「確定版」の「エンジン」と同じ
- `live_summary_model`: リアルタイム要約に使う Claude のモデル名（既定 `haiku`）。設定 › 一般 ›「リアルタイム要約」の「モデル」と同じ
- `final_threads`: 確定版の whisper が使う CPU のスレッド数（整数、1〜8。範囲外は端に丸める）。書かない（または `null`）と自動で、物理コア数 − 1（上限 4、下限 1）になり、他の作業のために 1 コア空ける。設定 › 文字起こし ›「確定版」の「文字起こしに使う CPU」と同じ。変えると次のジョブから効く（キューを組み直す）。ライブの whisper は常に 2 スレッドで、この値に関係しない
- `disabled_suggestion_plugins`: 止めてある「提案」の Plugin の項目名（文字列の配列。既定 `[]`）。設定 › Automations ›「提案の Plugin」のスイッチと同じ（スイッチなら、録音中に変えても数秒で効く）。`settings.json` を読めないときは、どれを切ってあるか分からないため、Plugin をどれも動かさない
- `claude_args`: AutoNote が `claude` を起動するとき（議事録の作成、リアルタイム要約）に、AutoNote 自身の引数の後ろに付ける追加の引数（文字列の配列。既定 `[]`）。ただしログインの確認（`claude auth status --json`）には付けない（`auth` が受け付けない引数でログインしていない扱いになるのを避けるため。環境変数 `claude_env` は付ける）。配列の 1 要素が 1 つの引数で、空白を含んでも分けない。AutoNote の引数（`-p` など）と重なっても手を加えない。設定 › 一般 ›「Claude の起動」の「引数」と同じ
- `claude_env`: 議事録の作成、リアルタイム要約、ログインの確認の 3 つの起動で `claude` に渡す環境変数（名前 → 値のオブジェクト。既定 `{}`）。AutoNote が組み立てる環境（`claude` のフォルダとシステムのフォルダを前に足した `PATH` を含む）より優先し、`PATH` を書けばその値をそのまま使う。名前は英字・数字・`_` だけで数字で始めない（`^[A-Za-z_][A-Za-z0-9_]*$`）。設定画面ではそれ以外の名前は保存できず、手で書いた不正な名前は読み込み時に無視する。例: 別の設定フォルダの Claude Code を使うなら `"claude_env": {"CLAUDE_CONFIG_DIR": "/Users/<あなた>/.claude-work"}`。設定 › 一般 ›「Claude の起動」の「環境変数」と同じ

`claude_args` と `claude_env` は、議事録は次の作成から、リアルタイム要約は次の録音から効く（アプリの再起動は要らない）。

手で書いた値を AutoNote が使わなかったときの調べ方は、下の「ログで理由を調べる」を参照。

翻訳（設定 › 翻訳。どれも書かなければ既定）:

- `translation_mode`: `off`（既定）/ `after_recording`（録音後に訳す）/ `during_recording`（録音中も訳す。Intel では録音後だけになる）
- `translation_target`: `auto`（既定。日本語 ↔ 英語を発話ごとに反転）/ `ja` / `en`
- `translation_model`: `0.8b` / `2b` / `8b`。書かないとこの Mac の既定（Apple Silicon かつメモリ 16 GB 以上は `2b`、それ以外は `0.8b`）。メモリ 16 GB 未満の `8b` は既定に戻す
- `translation_license_version`: 同意した PLaMo Community License の版。これが今の版でない限り、翻訳モデルはダウンロードも使用もしない
- `translation_shown`: 文字起こしの「訳文」スイッチ（既定 `true`）

翻訳モデルは `~/Library/Application Support/AutoNote/models/translation/` に、訳文は会議ごとに `transcripts/<会議ID>/translation.json`（確定版の訳）と `live-translation.json`（録音中の訳。確定版の訳ができると消える）に保存する。文字起こしのファイル（`final.json` など）は書き換えない。モデルの重みには PLaMo Community License が適用され、業務（社内利用を含む）で使う場合は PFN への事前登録が要る（README の「翻訳モデル」を参照）。

## メインウィンドウが固まった・応答しないとき

外部ディスプレイを外した・つないだ、スリープから戻った、ウィンドウの大きさを変えた、などのあとで、AutoNote のウィンドウが応答しなくなり（虹色のくるくるが出る）、待っても戻らないときは、**強制終了する前に**次をする。ウィンドウが止まっているあいだは、メニューバーの AutoNote のメニューも開かない（同じところで止まっている）ので、「診断データを集める…」は使えない。

1. ターミナルで `/Applications/AutoNote.app/Contents/MacOS/autonote diagnose` を打つ。メニューの「診断データを集める…」と同じ zip ができ、Finder が開く（集める処理は止まっている画面の処理とは別に動く作りだが、画面が固まった状態で最後まで終わるかは確かめていない）。3 分たっても終わらなければ Ctrl-C で止め、代わりに次の 1 行を打つ（10 秒ほどかかる。デスクトップに `sample-autonote.txt` ができる）

   ```sh
   sample AutoNoteApp 5 10 -file ~/Desktop/sample-autonote.txt
   ```

2. AutoNote を強制終了する。録音中だった場合、強制終了した時点までに書けていた録音は残り、次の起動時に続きの処理を聞かれる（上の「アプリが異常終了したとき」）。画面が固まっているあいだの音声が録れ続けているかは確かめていないので、会議が続いているなら、強制終了して起動し直し、録音を始め直す
3. zip（できなかったときは `sample-autonote.txt` と、`~/Library/Application Support/AutoNote/logs/` の中の `audio.log`。`audio.log.1` があればそれも）を開発者に渡す（`logs` フォルダごとは渡さない。理由は下の「会議アプリ…」の節と同じ）。固まる直前にしたこと（ディスプレイを外した、など）と、固まったおおよその時刻を 1 行添える

`sample-autonote.txt` には、AutoNote の各スレッドがどこで待っていたかと、AutoNote の置き場所・起動時刻・macOS の版・読み込んだライブラリの場所が入る（zip と違い、ホームフォルダのパスは置き換えない）。文字起こしや会議の題名は入らない。メニューの「診断データを集める…」は、画面が固まっているあいだはメニューが開かないので使えない。`audio.log` には、0.11.1 以降の版では、止まっていた長さと、止まる前に出していた画面の種類・ウィンドウの大きさ・画面の構成が入る（下の表の `main thread has not run` と `MainWindow` の行）。

## 会議アプリ（Zoom など）に入れない・止まるとき

AutoNote を動かしていると、Zoom などの会議アプリ（Teams・Webex・ブラウザの会議でも同じ）で **ルームに入るときの「接続中」のぐるぐるが終わらない**・アプリが応答しなくなる、ということがあれば、次の順で記録を取る（0.8.5 以降。起動と終了の順番まで残るのは 0.8.6 以降）。

1. **ぐるぐるが回っている最中に**（会議アプリも AutoNote も終了する前に）、メニューバーの AutoNote のメニューから **診断データを集める…** を押す（ターミナルなら `autonote diagnose`）。押しても画面には何も出ないが、裏で集めている（メニューを開き直すと「診断データを集めています…（Finder が開くまで終了しない）」と出ている）。
2. ふつうは 20〜30 秒、長くて 3 分ほどで Finder が開き、`AutoNote-diagnostics-<日時>-<4 文字>.zip` が選ばれた状態になる。**Finder が開くまで、AutoNote も会議アプリも終了しない。**
3. そのあとで抜け出す。できれば、**まず AutoNote は動かしたまま、会議アプリだけを終了して起動し直し、もう一度入ってみる**。それで入れなければ、AutoNote を終了する。（AutoNote を動かしたままで入れるかどうかが、原因を絞る決め手になる。）
4. 会議が終わってからでよいので、もう一度 **診断データを集める…** を押す（AutoNote を終了していたら、起動し直してから押す。録音を始めたあとでも取れる）。AutoNote を終了した時刻と、AutoNote が動いているあいだに会議アプリを終了・起動し直した時刻が入った 2 つ目の zip ができる。
5. zip を 2 つとも開発者に渡す。次を 1 行ずつ書き添える: **どちらを先に終了したか**（AutoNote か、会議アプリか）／**終了したあとすぐ入れたか、入れたのは何時ごろか**／**会議アプリを起動し直したとき、AutoNote は動いていたか**。会議に入れた時刻そのものと、AutoNote を終了していたあいだの会議アプリの動きはログに残らないので、この書き添えが頼りになる。

**急いで会議に入らないといけないとき**は、1・2 を飛ばして先に抜けてよい。そのときも 3 の順番（会議アプリの起動し直しを先に試す）と、4・5 は同じ。会議アプリがどこで待っていたかは取れなくなるが、そこまでの AutoNote の記録と、終了・起動の順番は zip に入る。

**zip を渡せないとき**は、ぐるぐるが回っている最中か、抜けた直後（録音を止める前でも後でもよい。次の録音を始める前）に、ターミナルで `autonote audio-summary`（`/Applications/AutoNote.app/Contents/MacOS/autonote audio-summary`）を打ち、出た 40 行以内の文字を書き写すか貼る。録音の開始と停止の時刻、マイクの経路（Bluetooth の通話用か）とエンジン、AutoNote がマイクに開いていた IOProc の数とその変化、マイクの作り直し、録音の開始時に音を出していたアプリ、システム音声の受け口（tap）が動いていたか、マイクとシステム音声の記録の合計（届かなかった秒数・無音だった秒数・作り直しの回数。「録音の開始時に」からここまでは 0.8.8 以降）、会議アプリの起動と音声の開始、遅い呼び出し、macOS のログの「音声の開始の失敗・時間切れ（`0x3C`）」の数と時刻、最後に「判定」の 1 行が出る。2 行目の録音の開始と停止の時刻が、固まったときと合っているかを確かめてから渡す（まとめは最後の録音だけを読む。違っていたら、固まった時刻を添えて zip を渡す）。デバイスの名前・Bluetooth のアドレス・会議の中身は入らない。音を出していた・マイクを使ったアプリの識別子と、Mac の機種・macOS・Zoom の版は入る。macOS のログを読むのに最大 90 秒かかる。macOS のログが読めない設定の Mac では「読めなかった」と理由が出て、それ以外の行と判定（IOProc の本数と照らす案内）は出る。

zip にできなかったときは同じ名前のフォルダが選ばれるので、そのフォルダを右クリックして圧縮して渡す。

集めている間も録音は続き、設定は何も変わらない。スレッドの様子を取る 5 秒ほどのあいだ、AutoNote と Zoom は 10 ミリ秒ごとにごく短く止められる。

**AutoNote のメニューが開かない・`autonote diagnose` が終わらないとき**（AutoNote もいっしょに止まっているとき）は、AutoNote を終了する前に、ターミナルで次の 2 行を打つ（Zoom 以外のアプリなら `zoom.us` をそのアプリの名前に変える）。デスクトップにできる 2 つのファイルと、`~/Library/Application Support/AutoNote/logs/` の中の `audio.log`・`audio.log.1` の 2 つだけを開発者に渡す。**`logs` フォルダごとは渡さない**（Automation が出した文字が `automations/` に、「提案」の Plugin の名前と失敗の種類が `suggestions.log` に入っていて、会議の中身や使っている道具が分かりうる）。そのあとで AutoNote を強制終了する。

```sh
sample AutoNoteApp 5 10 -file ~/Desktop/sample-autonote.txt
sample zoom.us 5 10 -file ~/Desktop/sample-zoom.txt
```

集めるのに失敗したとき（ディスクがいっぱいなど）は、zip の代わりに `audio.log` と `audio.log.1` が Finder で選ばれるので、その 2 つを渡す。

zip の置き場所は `~/Library/Application Support/AutoNote/diagnostics/` で、新しいものから 5 つだけ残る。

| 入っているもの | 中身 |
|---|---|
| `summary.txt` | 何が取れて、何が取れなかったか |
| `autonote-audio.log` | AutoNote が macOS の音声の仕組みを呼んだ記録（時刻・呼び出しの名前・かかった時間・結果）と、録音中の音声デバイスの一覧と変化、音声を開いているアプリの変化（デバイスとアプリの変化が出るのは録音中だけ） |
| `autonote-calls-in-flight.txt` | 集めた時点で、まだ戻ってきていない AutoNote の呼び出し（AutoNote が時間を計っている呼び出しのうち） |
| `autonote-status.txt` | 集めた時点の AutoNote の状態（録音中か、後処理が何件あるか） |
| `sample-zoom.us-<番号>.txt` など | Zoom とその補助プロセス・AutoNote と、集めた時点で音声を使っているほかのアプリ（Zoom 以外の会議アプリはここに入る）の各スレッドがどこで待っていたか（macOS の `sample` コマンドの結果。5 秒ぶん）。取れなかった・途中で切れたときは `sample-…output.txt` に `sample` の文言が残る |
| `audio-state.txt` | 音声デバイスの一覧、既定の入出力、音声を開いているアプリ |
| `system-audio-log.txt` | macOS の音声まわりのログ（直近 15 分） |
| `machine.txt` | 機種、macOS・AutoNote・Zoom の版、入っている音声ドライバと常駐ソフトの設定ファイルの名前 |
| `system-profiler-audio.txt` | macOS が見ている音声デバイス（名前が入る） |
| `mdm-enrollment.txt`、`system-extensions.txt` | 管理サービス（MDM）に登録されているか、入っているシステム拡張 |
| `process-start-times.txt` | 各プロセスが起動した時刻（会議アプリと AutoNote のどちらが先に動いていたか。0.8.6 以降。時刻の形は `Tue Dec  1 10:00:00 2026`、現地時刻） |
| `processes.txt`、`top.txt` | 動いているプロセスの名前と、CPU・メモリの使用量（`top.txt` は表が 2 つあり、CPU の値が正しいのは 2 つ目） |
| `README.txt` | 上の一覧と、入っていないもの |

ログが一度上限に達していると、古い側が `autonote-audio.older.log` として入る。

管理者の権限は要らない。権限が無いと取れないもの（macOS の音声サーバー `coreaudiod` と音声ドライバの `sample`、管理者でないユーザーでの macOS のログ）は、取れなかったことが `summary.txt` に残る。管理者でないユーザーで Zoom の `sample` が取れるかは確かめていない（取れなければ、それも `summary.txt` に `NOT TAKEN` と残る）。Zoom 以外のアプリは、集めた時点で音声を使っていなければ `sample` の対象にならない。

**入らないもの**: 音声、文字起こし、議事録、会議の題名、参加者の名前、ほかのアプリの起動時の引数（会議のリンクが入りうるため）。**入るもの**のうち気にする人がいそうなのは、音声デバイスの名前（「◯◯の AirPods」のように持ち主の名前が付いていることがある）、動いているプログラムの場所（`processes.txt` と `process-start-times.txt`。アプリの名前と、ホームの下にあるものはフォルダの名前も入る。後者には、それぞれを起動した時刻も入る）、入れている常駐ソフトやシステム拡張の名前（`machine.txt`・`system-extensions.txt`）、管理サービス（MDM）に登録された Mac ではその登録先（`mdm-enrollment.txt`）。渡してよいか迷うときは、zip を開いてこれらのファイルを見てから渡す。ホームフォルダのパスは `~` に、Bluetooth 機器のアドレスは `xx-xx-xx-xx-xx-xx` に置き換える。

`autonote-audio.log` のもとになるログは、AutoNote が動いているあいだ常に `~/Library/Application Support/AutoNote/logs/audio.log` に書かれている（上限は 2 MB。超えると `audio.log.1` に 1 世代だけ残すので、合わせて最大 4 MB）。時刻はこの Mac の現地時刻で、行の時刻は呼び出しが**戻った**時刻（`STUCK` の行は、それを書いた時刻）。始まった時刻は、そこからかかった時間を引く。読み方:

| ログの行 | 意味 |
|---|---|
| `call AudioDeviceStart [tap aggregate #91] -> status=0 in 12.3 ms` | 音声の仕組みへの呼び出し 1 回。何に対して呼び、何ミリ秒かかり、何が返ったか |
| `SLOW call …` | 0.25 秒以上かかった呼び出し |
| `STUCK call … has not returned after 2.0 s` | 呼び出しが戻ってきていない（2 秒・10 秒・60 秒・300 秒を過ぎた時点で、まだ待っていれば 1 行ずつ出る。1 秒ごとに見ているので、書かれるのは最大 1 秒遅れる） |
| `<会議ID>: process opened audio: us.zoom.xos pid 900 running input+output on #81,#70` | ほかのアプリが音声を開いた（閉じたときは `process closed audio`）。録音中だけ出て、行の頭にその録音の会議 ID が付く。次の行も同じ |
| `device #81 "…": sample rate 16000 -> 24000 Hz` | デバイスのサンプルレート・チャンネル数・動作中かどうかの変化（2 秒ごとに見て、変わったときだけ出る） |
| `call read audio state -> ok in 13.0 ms` | その「見る」1 回にかかった時間（1 分に 1 回と、遅かったとき）。音声サーバーの応答の速さの目安になる。0.8.5 からは録音中にこの読み取りが 2 秒ごとに走る（0.8.4 までは無かった）ので、止まり方が 0.8.4 までと変わったと感じたら、そのことも開発者に伝える |
| `meeting apps running: us.zoom.xos pid 900 since 2026-12-01T10:00:00+09:00 (12 min ago)` | AutoNote の起動時と録音の開始ごとに、動いている会議アプリと、その起動した時刻（0.8.6 以降）。録音の開始時は `recording starting` の行の末尾に付く。動いていなければ `none`。起動した時刻が分からないアプリには `since` が付かない。対象は Zoom（会議に入るときに起動する補助プロセス `us.zoom.caphost`・`us.zoom.aomhost` なども並ぶ）・Teams・Webex・Slack のアプリで（Teams と Webex の識別子は実物で確かめていない）、ブラウザは対象外（ブラウザの会議では、ブラウザを起動した時刻を `process-start-times.txt` で見る） |
| `meeting app launched: us.zoom.xos pid 901`、`meeting app quit: …` | AutoNote が動いているあいだに、会議アプリが起動した・終了した（録音していなくても出る。0.8.6 以降）。行の時刻は AutoNote が気づいた時刻で、AutoNote 自身が止まっていると遅れるか、出ない。Zoom の補助プロセスの起動・終了は出ない（macOS が知らせてこない。録音中なら `process opened audio: us.zoom.caphost …` に出る） |
| `AutoNote started (pid …); …`、`AutoNote asked to quit (quit, recorder recording)`、`AutoNote quitting (pid …)` | AutoNote の起動、終了を頼まれた時刻、終了（終了の行と pid は 0.8.6 以降。強制終了では出ない）。録音中に終了を頼むと確認のダイアログが出て、`asked to quit` はそれを出す前の時刻。「停止して終了」で `AutoNote quit confirmed`、キャンセルで `AutoNote quit cancelled`（そのまま動き続け、`quitting` は出ない）。確認のあと録音を止めて保存するので、`quitting` は `confirmed` から最大 10 秒ほどあと。音声を手放した時刻は、あいだの `recording stopped` の行。ログアウト・電源オフでは `asked to quit (log out or power off, …)`。自動アップデートでも同じ行が出て、そのときは次の `started` の行の版が上がっている |
| `system tap and aggregate created … auto-start: off`、`system tap: first callback within 0.3 s of its start` | システム音声の受け口（tap）を作ったことと、最初のデータが届いたこと。`auto-start: off` は 0.8.8 以降（0.8.7 までは、何か鳴るまで始まらなかった） |
| `display awake hold: taken (the built-in microphone records)`、`display awake hold: released` | 内蔵マイクで録音しているので、画面が自動で消えないようにした・元に戻した（0.8.9 以降）。`not taken` は macOS に断られたとき。録音はそのまま続く。`not kept, the microphone's start has not returned` は、マイクの開始が 10 秒たっても戻らないので先に元へ戻したとき（戻ってくれば、また点いたままにする）。`the display is off, asked macOS to turn it on` は、画面が消えていたので、点けるよう macOS に頼んだとき（0.9.0 以降。`refused` は断られたとき） |
| `the microphone has been silent for 120 s (heard before): telling`、`the microphone is heard again` | 自分の声の無音を知らせた・音が戻ったので取り下げた（0.9.0 以降）。`never heard` は、その録音でまだ一度も音が入っていないとき |
| `WARN another process has been running input for 5.0 s while this tap has not called back for 10.2 s (it never started) …` | ほかのアプリがマイクを使い始めたのに、AutoNote の tap がまだ動いていない。そのアプリのマイクの開始が待たされている疑い（0.8.8 以降）。出たら開発者に伝える |
| `main thread has not run for 10 s (detail: processing <会議ID>; window: 1200x800 on screen 1 of 2 (1512x982 @2x))`、`main thread has not run for 10 s: screens now: 1 screen: 1512x982 @2x` | AutoNote の画面の処理（メインスレッド）が 10 秒止まっている（60 秒・300 秒、その後は 1 時間ごとにも出る。0.11.1 以降）。`detail` と `window` は止まる前に最後に出していた画面の種類とウィンドウの大きさ・どの画面の上か、`screens now` は続く行に、その時点でつながっている画面（眠っている画面には `asleep`）。行の時刻は書いた時刻で、止まり始めはその N 秒前。戻ると `main thread ran again after 12.3 s` |
| `screens at launch: 2 screens: …; scroller overlay; …`、`screens changed: …`、`window: resized (14 steps): …`、`window: moved to another screen: …`、`window: after the screens changed: …`、`window: backing scale 2x -> 1x`、`detail: minutes <会議ID>` | 起動時の画面の数・大きさ・倍率とスクロールバーの形、画面の構成の変化（とその後のウィンドウ）、メインウィンドウの大きさの変化（0.5 秒まとめて 1 行）・別の画面への移動・倍率の変化、詳細に出した画面の種類（0.11.1 以降。会議は ID だけで、題名・参加者の名前は入らない） |
| `diagnostics requested (AutoNote-diagnostics-…)` | 「診断データを集める…」が押された時刻 |
| `machine: Mac16,1 (…), macOS …, AutoNote 0.8.5, Zoom 6.x` | 機種と版（アプリの起動時と、録音の開始ごと） |

## ログで理由を調べる

設定が効いていない、リアルタイム要約が出ない・更新されない、というときは macOS のログに理由が残っている（この節の行が出るのは 0.8.1 以降の版。文字の遅れの行は 0.8.2 以降）。ターミナルで次の形のコマンドを打つ（`--last 1h` は「直近 1 時間」。`process == "AutoNoteApp"` はアプリ本体の行だけに絞る）。

### 使われなかった設定値

次のどれかに当たると、その項目は書いた値ではなく既定で動き、ログに 1 行出る。

- 知らない値: `live_engine`（`dictation` / `speech` / `whisper` のどれか）、`final_engine`（`whisper` だけ）、`translation_mode`、`translation_target`。`translation_mode` と `translation_target` は文字列でない値を書いたときも同じ（その項目だけ既定）
- この Mac で動かせないエンジン: 値は正しくても、`final_engine` に `dictation` / `speech` を書いた、`live_model` / `final_model` のモデルをダウンロードしていない・名前が違う、選んだ言語に対応していない、のどれか
- `claude_env` の不正な名前（無視した個数だけが出る。名前と値は出ない）
- `settings.json` 全体が読めない（JSON として壊れている、`translation_mode` と `translation_target` 以外の項目で値の型が違う（`live_engine` に数値を書いた、など）、`default_language` が知らない値、など）。このときはファイルを同じフォルダの `settings.json.corrupt-<日時>` に退避し、すべて既定で動く

ここに無いものはログに出さずに置き換わる: 範囲外の数値は端に丸め、空の `live_summary_model` は `haiku`、知らない `translation_model` はこの Mac の既定になり、`live_engine` / `final_engine` を書かずに書いた `live_model` / `final_model` と、打ち間違えたキーは読まれない。

読み方: AutoNote は起動しているあいだ 30 秒ごとに設定を読み直し、同じ内容の行は 30 分に 1 回出す。値が使われていないあいだは 30 分ごとに出直すので、録音しなくても直近 1 時間のログに入る。`settings.json` を書き換えた直後なら、起動して 1 分待ってから次を打つ。

```sh
log show --last 1h --predicate 'subsystem == "com.yutaokoshi.autonote" AND category == "Settings" AND process == "AutoNoteApp"'
```

出る行の例:

```text
settings: ignored live_engine "system" (known: dictation, speech, whisper); using this Mac's default engine
settings: ignored final_engine "speech" (only whisper can be the final engine); using whisper.cpp large-v3-turbo
settings: ignored live_engine "whisper" with model "small" (model small is not downloaded); using Apple SpeechTranscriber
settings: settings.json could not be read (invalid value at default_language); moved to settings.json.corrupt-20261127-221500, using the defaults
```

`live_engine` に `whisper` だけを書いてモデルを書いていないときは、行の `with model "…"` に既定のモデル名（リアルタイム版は `small`）が入る。

`settings.json` を退避した行だけは、退避したそのときに 1 回しか出ない（次からはファイルが無いので、黙って既定で動く）。設定が全部既定に戻っていたら、まず退避されたファイルがあるかを見る。

```sh
ls ~/Library/Application\ Support/AutoNote/ | grep corrupt
```

`settings.json` が退避されたときの戻し方: AutoNote を終了し、`settings.json.corrupt-<日時>` の中身を直して、名前を `settings.json` に戻してから起動する。退避されたまま設定画面で何かを保存すると、既定から新しい `settings.json` が作られる（退避されたファイルは残るので、そこから値を写せる）。

### 実際に動いたエンジン

リアルタイム版は、録音を始めるたびに次の行が出る（上のコマンドとはカテゴリが違う）。

```sh
log show --last 1h --predicate 'subsystem == "com.yutaokoshi.autonote" AND category == "LiveTranscriptionWiring" AND process == "AutoNoteApp"'
```

```text
20261127-1000-ab12: live transcript started (on recording started, engine: Apple SpeechTranscriber)
```

`engine:` の値と設定値の対応は、`Apple DictationTranscriber` = `dictation`、`Apple SpeechTranscriber` = `speech`、`whisper.cpp <モデル名>` = `whisper`。確定版で動いたエンジンは、議事録の先頭（frontmatter）の `transcript_engine` に同じ表記で入る。

### リアルタイムの文字が遅れて出るとき

リアルタイム版に whisper を選んでいて、文字が話に遅れていくときは、文字起こしが音声に追いついていない（0.8.2 以降の版で出る行。文字は遅れても捨てない）。

```sh
log show --last 1h --predicate 'subsystem == "com.yutaokoshi.autonote" AND category == "WhisperLiveTranscriber" AND process == "AutoNoteApp"'
```

```text
live backlog: track=mic depth=4 lag=21.0s
live backlog at stop: track=mic depth=6 lag=35.0s max_depth=6 max_lag=35.0s
live backlog cleared: track=mic max_depth=6 max_lag=35.0s
```

- `track` は `mic`（自分の声）か `system`（相手の声）。`depth` はまだ文字にできていない区間の数、`lag` はその後ろで待っている音声の秒数
- `live backlog:` は `depth` が 4・8・16… になったときに出る。`live backlog at stop:` は遅れが無くても録音を止めるたびに出る行で、`max_depth`・`max_lag` は録音全体でいちばん遅れたときの値
- 見るのは `lag` と `max_lag`。`max_lag` が 8 秒を超えるか `max_depth` が 3 以上なら、録音中に文字起こしが音声より遅い時間帯があった
- 値が小さくても、文字が遅れていないとは限らない。数えているのは待っている区間だけで、1 つの区間を文字にする時間は入らない。話しては黙る、を繰り返す会議では、黙っている間に待ちが無くなるので `max_depth=2 max_lag=3.6s` のままで、文字は話し終わりから 8〜11 秒遅れて出た例がある（large-v3-turbo を GPU なしで動かしたとき）
- 遅れているときは、リアルタイム版のモデルを小さいものにするか、Apple の音声入力に戻す（[はじめに](getting-started.md) の「ライブに whisper を選ぶとき」）。議事録に使う確定版の文字起こしは録音後に作り直すので、遅れの影響を受けない

### リアルタイム要約が失敗した理由

要約が 1 度も出ないとき、または録音中の画面に「要約を更新できません」と出たとき（3 回続けて失敗したとき）は、理由が 1 行ずつ残っている。

```sh
log show --last 1h --predicate 'subsystem == "com.yutaokoshi.autonote" AND category == "ClaudeLiveSummarizer" AND process == "AutoNoteApp"'
```

**要約が 1 度も出ないとき**は、録音の最初の確認で止まっている。その録音のあいだ要約は止まったままで（画面には何も出ない）、次の録音でやり直す。

```text
live claude -p unavailable: claudeNotFound (the configured claude command is missing or not executable)
live claude -p unavailable: notLoggedIn (claude auth status: exit 0, loggedIn false)
```

- `claudeNotFound` は `claude` が見つからないとき。設定 › 一般 の「コマンド」（`claude` の場所）を直すか、「探す」を押す
- `notLoggedIn` はログインの確認（`claude auth status --json`）が通らなかったとき。`loggedIn false` ならターミナルで `claude` にログインする。`exit` が 0 以外、または `stderr:` が付いているときは、確認そのものが失敗している（`claude_env` に書いた設定フォルダや API キーの値を確かめる）

**「要約を更新できません」と出たとき**は、失敗のたびに次の形の行が出ている。

```text
live claude -p failed: failed (exit 1): There's an issue with the selected model (…). It may not exist or you may not have access to it. Run --model to pick a different model. …
```

- `failed:` の後ろが失敗の種類、`(exit N)` が `claude` の終了コード、その後ろが `claude` 自身のエラー文（1 行、200 文字まで）。会議の内容は出ない
- `***` は、`claude_env` に書いた値（8 文字以上）のどれかを伏せたもの。秘密でない値（モデル名やリージョン）も伏せるので、エラー文の前後から、どのキーの値かを `settings.json` と突き合わせる
- 上の例はモデル名が使えないとき。設定 › 一般 ›「リアルタイム要約」の「モデル」（`live_summary_model`。既定は `haiku`）を、その Mac の Claude Code で使える名前に直す
- `subtype=error_max_turns` は `claude` が 1 回のやり取りで答えを出し切れなかったとき、`notLoggedIn` は録音の途中でログインや API キーが通らなくなったとき（後ろの文で区別できる。その録音の要約はそこで止まる）、`timedOut` は 60 秒で終わらなかったとき
- `no error text (stdout … bytes, …; stderr … bytes)` は `claude` が何も言わずに終わったとき（理由は分からない。出力の大きさだけが出る）
- `live claude -p did not run: …` は、録音の途中で `claude` を起動できなくなったとき（設定 › 一般 の「コマンド」を確かめる）
- ここに無い行や、直し方が分からない行は、その 1 行をそのまま issue に貼る（会議の内容と `claude_env` の値は入っていない）

### 「提案」の Plugin が失敗した理由

`~/Library/Application Support/AutoNote/logs/suggestions.log` に、時刻・会議 ID・Plugin・失敗の種類が 1 行ずつ残る（設定 › Automations の「ログを表示」）。直し方は [「提案」の Plugin の作り方](suggestion-plugins.md#動かないとき) を参照。
