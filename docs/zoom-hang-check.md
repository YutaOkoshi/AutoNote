# 録音中に Zoom を開くと固まる件: 起きた Mac で切り分ける手順

起きた Mac（会社の PC）で回す 1 枚の手順書。そこにいる人（オーナー、またはその Mac で動く Claude）向け。ログはその Mac から持ち出せないので、持ち出すのは最後に出る `summary.txt`（短い文字だけ）にする。

## 起きていること（2026-12 の報告）

- AutoNote で録音を始めてから Zoom を開くと、Zoom の画面が固まり、会議に入れない。マイクは Bluetooth のヘッドセット（Shokz OpenRun Pro 2）で、AutoNote がマイクを使い始めた時点で、ヘッドセットは通話用（HFP、16 kHz・1ch）に切り替わっている。
- Zoom のメインスレッドは `AudioDeviceStart` → `HALB_IOThread::StartAndWaitForState` → `HALB_Guard::WaitFor` で待っていた。macOS の音声のログには `StartIOThread: got an error from starting the IO thread, Error: 0x3C`（0x3C = 時間切れ）が 14.0 秒おきに出ていた。
- 逆の順番（Zoom を先に開いてマイクを使わせ、そのあと AutoNote の録音を始める）なら、同じヘッドセットで両方動いた。

**今すぐできる回避策**: Zoom を先に開いて会議に入り（マイクを使わせ）、そのあとで AutoNote の録音を始める。固まったときは、AutoNote を終了すると Zoom が動き出す、という報告もある。

## 0.8.7 で変えたこと（考えられる原因への対処）

- **AutoNote が Bluetooth のマイクに開く IOProc を、録音中のほとんどの時間 1 本にした。** これまでは「通話用を保つための保持」と「取り込み」の 2 本を録音のあいだずっと開いていた。0.8.7 からは、取り込みが 3 秒続いたら保持を外し（取り込みの IOProc がマイクを使い続けるので、ヘッドセットは通話用のまま）、マイクの作り直しのときだけ、止める前に保持を付け直す。録音される音は変わらない。効くかどうかは、会社の PC でしか確かめられない（逆の順番でも AutoNote は 2 本開いていて動いたので、効かない可能性もある）。
- **`autonote audio-summary` を足した。** 固まったとき（または抜けた直後）に打つと、40 行以内の文字で、録音のマイクの開き方・IOProc の数・会議アプリの起動と音声の開始・macOS のログの「音声の開始の失敗・時間切れ（0x3C）」の数と時刻・判定が出る。ログのファイルを持ち出せなくても、この文字だけで次の手が決まる。

## 次に固まったとき（会社の PC）

1. 固まっている最中か、抜けた直後に、ターミナルで `/Applications/AutoNote.app/Contents/MacOS/autonote audio-summary` を打つ。
2. 出た文字（40 行以内）を、そのまま貼るか書き写して渡す。最低限、最後の「macOS のログ」と「判定」の 2 行。

| 判定の行 | 読み方 | 次にすること |
|---|---|---|
| 「失敗・時間切れになっている。… IOProc: 1 本（取り込みだけ）」 | 0.8.7 の対処（1 本にした）は効いていない。AutoNote がマイクを先に開いていること自体が引き金か、AutoNote と関係ない | 下の `scripts/zoom-hang-check.sh --mode idle` の S0（AutoNote の役なし）で出るかを見る。出なければ「ほかのアプリがマイクを使い始めたら、AutoNote がいったん離して付け直す」対処に進む |
| 「失敗・時間切れになっている。… IOProc: 2 本（保持と取り込み）」 | 取り込みが 3 秒続く前か、作り直しの最中に重なった | 同じことが続くなら、保持を外すまでの 3 秒を短くする |
| 「止まった記録は無い」なのに固まった | macOS の音声の開始ではない所で止まっている | 「会議アプリ」の行（Zoom が音声を開いたか）と「遅い・戻らない呼び出し」を見る。可能なら「診断データを集める…」の zip の `sample-zoom.us-*.txt` の、メインスレッドの上の数行を書き写す |
| 「macOS のログ: 読めなかった」 | 会社の PC の設定で、管理者でないとログが読めない | それ以外の行（IOProc の数・会議アプリの行）だけで判断する |

## 開発用の Mac で分かっていること（2026-12-14）

同じヘッドセットで、録音中の AutoNote 0.8.6 と試験プログラムを 14 通り組み合わせた。どれでも、別のアプリのマイクの開始は 0.3 秒以内に成功した（時間切れ 0 回）。12/9 には本物の Zoom 7.2.5 でも入れた。**原因はまだ特定できていない。** 開発用の Mac には無く、会社の PC にだけある条件が効いている可能性がある。

| 項目 | 中身 |
|---|---|
| 仮説 | AutoNote が先に Bluetooth のマイクを開き（IOProc 2 本: 通話用を保つための保持と、取り込み）、そのあと別のアプリが同じマイクを開始すると、macOS の側で IO の開始が時間切れになる |
| 直接の証拠 | 会社の PC の Zoom の sample（`AudioDeviceStart` で 452/452 回待ち）と、macOS の音声のログの `Error: 0x3C`（14.0 秒おきに 6 回）。どちらも報告の文だけで、ログの実物は見ていない |
| 潰した別の仮説 | 開発用の Mac では、録音中の AutoNote があっても、別のアプリのマイクの開始は止まらない（14 通り）。AutoNote の IOProc が 2 本でも 1 本でも差は無い。マイクの許可・Zoom のクラッシュ・CPU 負荷・システム音のタップは、報告の側で外れている |
| 確信度 | Zoom が macOS の音声の開始で止まっていること: 高（報告の sample とログ）。AutoNote の開き方が引き金であること: 低〜中（会社の PC では順番で結果が変わるが、開発用の Mac では再現しない） |
| 外れたときの影響 | 根拠なく AutoNote のマイクの開き方を変えると、v0.7.0 で直した「Bluetooth のマイクが無音になる」不具合が戻りうる。そのため、会社の PC で切り分けるまで直しは入れていない |

## 用意（会社の PC）

1. Command Line Tools（`xcode-select --install`）。入っていれば `swiftc --version` が通る。
2. このリポジトリ（`git clone https://github.com/YutaOkoshi/AutoNote.git`）。アプリのビルドは要らない。
3. ヘッドセットをつなぐ。会議・録音をしていない時間に回す。

## 回すもの（2 回、合わせて 5 分ほど）

```sh
# 1 回目: AutoNote が録音していないとき（試験プログラムが AutoNote の役をする。約 3 分）
scripts/zoom-hang-check.sh --mode idle

# 2 回目: AutoNote を Bluetooth のマイクで録音させておき、そのあいだに（約 1 分。終わったら録音を止める）
/Applications/AutoNote.app/Contents/MacOS/autonote start
scripts/zoom-hang-check.sh --mode recording
/Applications/AutoNote.app/Contents/MacOS/autonote stop
```

- Zoom・QuickTime は起動しない。窓も出さない。初回だけ「ターミナルがマイクへのアクセスを求めています」が出ることがあるので「許可」を押す（拒否でも開始の時間は測れる）。
- 結果は `~/autonote-zoom-hang-check-<日時>/summary.txt`。持ち出すのはこのファイルだけでよい（環境の数行と結果の表。音声や会議の内容は入らない）。持ち出せなければ、「判定」の行と「開始に 30 秒を超えた」の数だけでも伝える。

recording モードでは、AutoNote が 0.8.7 以降なら最後に `autonote audio-summary` も取り、`summary.txt` の末尾に判定の行を足す（全文は `audio-summary.txt`）。

## 結果の読み方

`summary.txt` の表の「結果」が `STUCK`（30 秒たっても開始から戻らない）や 2 秒以上の行、「macOS のログ: … Error: 0x3C」が 1 以上の行を見る。

| 時間切れが出た所 | 読み方 | 次にすること |
|---|---|---|
| S1（AutoNote の役が 2 本）で出て、S2（1 本）で出ない | **AutoNote が IOProc を 2 本開くことが引き金** | AutoNote の Bluetooth の保持と取り込みを 1 本の IOProc にまとめる直しを入れる（開発側に結果を伝える） |
| S1 と S2 の両方で出て、S0（AutoNote の役なし）と S3（内蔵マイク）では出ない | **AutoNote がヘッドセットのマイクを先に開いていること自体が引き金**（本数は関係ない） | 「ほかのアプリがマイクを開こうとしたら AutoNote がいったん離して付け直す」か、「会議アプリが先」の案内を入れる |
| S0（AutoNote の役なし）でも出る | **AutoNote と関係なく起きる**（macOS・ヘッドセット・会社の PC の環境の側） | 下の「環境」の欄を控えて伝える。AutoNote の直しではなく、回避策（Zoom を先に開く）の案内だけにする |
| idle では出ず、recording（R1〜R6）でだけ出る | 試験プログラムでは足りず、**本物の AutoNote にしかない何か**（システム音のタップ、録音中の作り直し）が効いている | recording を回した時刻と、AutoNote の `~/Library/Application Support/AutoNote/logs/audio.log` のその時刻の行（`SLOW`・`STUCK`・`rebuild`）を見る |
| どこでも出ない | **再現しなかった**。Zoom 固有の開き方か、そのときの状態（ヘッドセットの接続し直し、長い録音）が要る | 次に Zoom が固まったら、その最中にメニューバーの AutoNote →「診断データを集める…」を押し、zip の中の `sample-zoom.us-*.txt` の `AudioDeviceStart` より上の数行（Zoom のどの部品から呼んでいるか）だけを書き写して伝える |

「マイクの音: 無音しか届かなかった」と出ても、開始の時間の測定には影響しない（マイクの許可が無いだけ）。

## 控える欄（会社の PC にだけある条件）

`summary.txt` の「環境」に、macOS・機種・AutoNote・Zoom の版と、入っている音声ドライバ（`/Library/Audio/Plug-Ins/HAL`）が自動で入る。次は手で書き足す。

- 管理用・セキュリティのソフト（MDM、EDR、DLP など）: 
- 音声を扱う常駐のもの（仮想オーディオ、会議の文字起こし、ノイズ除去など）: 
- Zoom のサインインの状態と、Zoom の音声の設定（「オーディオ」のマイク・スピーカーの選択、「元の音声」など）: 
- ヘッドセットの機種とつなぎ方（Mac に直接か、ドングルか）: 
- 起きたときに AutoNote の録音がどう始まったか（手動か、ヘッドセットをつないだときの自動か）: 

## 道具の中身（開発者向け）

- `scripts/zoom-hang-check.sh`: 試験プログラムをビルドし、モードごとのシナリオを回して `summary.txt` を書く。macOS の音声のログは実行中だけ `log stream` で取り、`Error: 0x3C` と IO の開始の失敗の行を数える。
- `scripts/zoom-hang-probe.swift`: `hold`（AutoNote の役。`MicrophoneInputHold` と `HALMicrophoneEngine` と同じキュー・同じ順で IOProc を開く）と `start`（別のアプリの役。入力の IOProc・AUHAL・出力の IOProc・VoiceProcessingIO のどれかで開始し、戻るまでの秒数を計る）。
