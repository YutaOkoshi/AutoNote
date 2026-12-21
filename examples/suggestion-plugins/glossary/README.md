# 用語集 — 「提案」Plugin の見本

`glossary.tsv` にある用語が会議に出ると、録音画面の「提案」に説明を出します。ファイルを読むだけで、通信はしません。

- 動かすには `python3` が要ります（無ければ `xcode-select --install` か Homebrew で入れます）。
- 書き方の約束は [docs/guide/suggestion-plugins.md](../../../docs/guide/suggestion-plugins.md) にあります。

## 試す

録音せずに、見本の入力で動かせます。JSON が 1 つ返れば準備は終わりです。コマンドは、どれもこのリポジトリの一番上のフォルダで打ちます。

```sh
examples/suggestion-plugins/glossary/suggest < examples/suggestion-plugins/glossary/sample-input.json
```

## 足す

```sh
mkdir -p ~/Library/Application\ Support/AutoNote/plugins/suggestions
cp -R examples/suggestion-plugins/glossary ~/Library/Application\ Support/AutoNote/plugins/suggestions/
```

AutoNote の再起動は要りません。録音中なら数秒で見つかります。

## 直す

置いた先（`~/Library/Application Support/AutoNote/plugins/suggestions/glossary/`）のファイルを直します。次に呼ばれた回から効きます。もう一度「足す」を打つと、直したものは上書きされます。

- **用語を足す**: `glossary.tsv` に 1 行 1 語で書きます。列はタブで区切り、用語（別の書き方は `|` で区切る）・説明・リンク（省ける）の順です。
- **名前と間隔を変える**: `plugin.json` の `name`・`interval_sec`・`timeout_sec` を変えます。
