# wezterm-session-recall

WezTerm のレイアウト・cwd・シェル履歴を保存・復元するヘルパーです。

> **メンテナンス状況**: 本プロジェクトは作者の個人的なユースケース（macOS / zsh / WezTerm 20240203）を満たした時点の状態で公開しており、**継続的な開発・メンテナンスの予定はありません**。現状有姿（as-is）で提供され、Issue や Pull Request への対応は保証されません。自由に fork してください（MIT ライセンス）。

> **先行プロジェクトとの関係**: 本プロジェクトは [resurrect.wezterm](https://github.com/MLFlexer/resurrect.wezterm) とは無関係の独立した実装であり、コードの流用はありません。レイアウト復元には resurrect.wezterm という優れた先行実装があります。本プロジェクトの独自性は **pane ごとに分類したシェル履歴の保存・復元** です。

**複数の WezTerm GUI ウィンドウを 1 つのセッション JSON に保存**します。保存された各ウィンドウは、それぞれのタブ・pane・cwd・pane ごとに分類されたシェル履歴を持ちます。

3 つの履歴データを区別して扱います:

```text
history             = その pane で UP キーがたどるシェルネイティブ履歴のスナップショット
pane_commands       = その WezTerm pane で実際に実行されたと観測されたコマンド
history_context     = ウィンドウ/タブ/pane の分類メタデータ
```

保存される JSON は次のように分類されます:

```text
session
  windows[]
    workspace
    title
    tabs[]
      title
      panes/layout leaves
        cwd
        history         # ネイティブ UP キー履歴のスナップショット
        pane_commands   # WezTerm pane 単位の操作ログ
        history_context # ウィンドウ/タブ/pane の ID とスロット
```

## 復元時の履歴ソース

復元時は **`pane_commands` を優先**して使います。`history`（`fc` スナップショット）は共有 HISTFILE の内容を含むため pane 間でほぼ同一になりがちですが、`pane_commands` は preexec フックで追跡された「その pane で実行されたコマンドだけ」なので、pane ごとに正しく異なる履歴が復元されます。`pane_commands` が空の場合のみ `history` にフォールバックします。

また、zsh/bash は HISTFILE を **rc ファイル処理の後**に読み込むため、履歴の注入は初回プロンプト直前（zsh は precmd、bash は PROMPT_COMMAND の初回実行）まで遅延されます。これにより、復元されたコマンドが共有履歴の下に埋もれず、UP キーの最初の数回でその pane 固有のコマンドが出てきます。

## 復元ペイロードの受け渡し

WezTerm の Lua mux API（`spawn_window` / `spawn_tab` / `pane:split`）は、バージョンによって `set_environment_variables` を黙って無視します（20240203 で確認）。そのため環境変数には頼らず、**pane ID をキーにしたファイル渡し**を使います:

1. Lua 側が pane 生成直後に `~/.local/state/wezterm-session-recall/runtime/replay-<pane_id>.txt` を書く
2. シェルフックが precmd で `$WEZTERM_PANE` に対応するファイルを見つけ、履歴に注入してファイルを削除する
3. WezTerm 再起動による pane ID の再利用に備え、作成から 300 秒を超えたファイルは無視される（復元開始時にも古いファイルを一掃）

このランタイムディレクトリは**意図的に `/tmp` を避けて**ユーザー専用の場所（権限 700）に置いています。誰でも書ける親ディレクトリだと、共用マシンの他ユーザーが replay ファイルを仕込んで他人の UP キー履歴へコマンドを注入できてしまうためです。場所は `WEZ_RECALL_RUNTIME_DIR` で変更できます（Lua 側とシェル側で同じ値になるようにしてください）。

## インストール

### 方法 A: WezTerm プラグインとして（標準の機構）

WezTerm の[プラグイン機構](https://wezterm.org/config/plugins.html)に準拠しています。`wezterm.lua` に:

```lua
local session_recall = wezterm.plugin.require('https://github.com/nen10/wezterm-session-recall')
```

シェルフックはプラグイン機構の対象外なので、別途リポジトリを clone して `./install.sh` を実行するか、`shell/` 以下のファイルを手動で配置して source してください。

### 方法 B: 手動インストール

```sh
./install.sh
```

以下にファイルがコピーされます:

```text
~/.config/wezterm/session_recall.lua
~/.config/wezterm/shell/wezterm-session-recall.zsh
~/.config/wezterm/shell/wezterm-session-recall.bash
```

## WezTerm の設定

`~/.config/wezterm/wezterm.lua` の `return config` より前に追加してください（方法 A の場合は `require` 行を `wezterm.plugin.require(...)` に読み替え）:

```lua
local session_recall = require 'session_recall'

session_recall.apply_to_config(config, {
  save_file = wezterm.home_dir .. '/.local/state/wezterm-session-recall/session.json',

  -- current_window | active_workspace | all_windows
  -- active_workspace は、フォーカス中の workspace に属する全 GUI ウィンドウを 1 つの JSON に保存します。
  scope = 'active_workspace',

  history_limit = 5,
  restore_history = true,

  -- standard はシェルの通常の履歴バックエンドに復元します。
  -- 通常の UP キーの挙動と一致するデフォルトです。
  -- private は pane ごとに履歴を分離するオプションです。
  restore_history_backend = 'standard',

  -- default_prog が tmux/nvim などを起動する場合は、復元 pane が
  -- 環境変数を読めるシェルで起動するようコメントを外してください。
  -- spawn_args = { '/bin/zsh', '-l' },

  keys = {
    save = { key = 'S', mods = 'CTRL|SHIFT|ALT' },
    restore = { key = 'R', mods = 'CTRL|SHIFT|ALT' },
    save_and_quit = { key = 'Q', mods = 'CTRL|SHIFT|ALT' },
  },
})
```

最小構成の完全な例はこちら:

```text
examples/wezterm.lua
```

## シェルフック

コマンド履歴の保存・復元には zsh/bash フックが必要です。フックがなくてもレイアウトと cwd の復元は動作しますが、`history` と `pane_commands` は空になります。

zsh（`~/.zshrc` に追加）:

```sh
source ~/.config/wezterm/shell/wezterm-session-recall.zsh
```

bash（`~/.bashrc` に追加）:

```sh
source ~/.config/wezterm/shell/wezterm-session-recall.bash
```

フックは OSC 1337 経由で pane ローカルな WezTerm UserVar を発行します:

```text
WEZ_RECALL_HISTORY       シェルネイティブ UP キー履歴のスナップショット
WEZ_RECALL_HISTORY_KIND  shell_up_history
WEZ_RECALL_PANE_COMMANDS この WezTerm pane で観測されたコマンド
```

## 複数ウィンドウ

デフォルト:

```text
scope = 'active_workspace'
```

フォーカス中の workspace に属する全 WezTerm GUI ウィンドウを 1 つの JSON に保存します。

その他のモード:

```text
scope = 'current_window'   フォーカス中の GUI ウィンドウのみ
scope = 'all_windows'      workspace を問わず全 mux ウィンドウ
```

scope は**保存時にどのウィンドウを対象にするか**だけを決めます。復元時の動作は 3 つとも同一で、JSON に記録されたウィンドウをすべて復元します。

## キーバインド

```text
CTRL|SHIFT|ALT+S  セッションを保存
CTRL|SHIFT|ALT+R  セッションを新しいウィンドウとして復元
CTRL|SHIFT|ALT+Q  セッションを保存して WezTerm を終了
```

## 履歴の長さ

保存・復元される履歴の長さは **`history_limit`（wezterm.lua 側）**で設定します:

```lua
session_recall.apply_to_config(config, {
  history_limit = 5,  -- pane ごとに保存・復元するコマンド数
})
```

シェルフック側は既定で pane ごとに直近 50 件まで追跡しているため、`history_limit` は 50 まではこの 1 箇所の変更だけで効きます。50 を超える長さが必要な場合のみ、フックを source する前にシェル側の追跡上限も上げてください:

```sh
export WEZ_RECALL_HISTORY_MAX=200   # フック側の追跡上限（既定 50）
source ~/.config/wezterm/shell/wezterm-session-recall.zsh
```

## 履歴のセマンティクス

2 つの概念を意図的に分離しています:

```text
history:
  このシェルが現在、通常の対話的履歴として公開しているもの。
  UP キーがたどるソースです。

pane_commands:
  このフックが、この WezTerm pane で実行されたと観測したコマンド。
  ネイティブ履歴がグローバル共有でも、pane ごとの分類に使えます。
```

zsh の `SHARE_HISTORY` / `INC_APPEND_HISTORY`、bash の `PROMPT_COMMAND='history -a; history -n'` を使っている場合、ネイティブの UP キー履歴は pane 間で共有されえます。その場合 `history` は pane 間でほぼ同一になりますが、それは標準のシェル挙動に忠実な結果です。どの pane がどのコマンドを実行したかを知りたいときは `pane_commands` を見てください。**復元時はこの理由から `pane_commands` が優先されます。**

## 復元バックエンド

デフォルト:

```lua
restore_history_backend = 'standard'
```

保存されたコマンドを、復元されたシェルの通常の対話的履歴に注入します。注入は HISTFILE 読み込み完了後（初回プロンプト直前）に行われるため、UP キーの最初の数回はその pane 固有のコマンドになり、それ以降は通常の共有履歴が続きます。

pane 分離オプション:

```lua
restore_history_backend = 'private'
```

復元時に pane 専用の一時履歴バックエンドへ切り替えます。UP キーにはその pane に復元されたコマンド**だけ**が表示され、共有 HISTFILE の内容は混ざりません。

復元を無効化:

```lua
restore_history_backend = 'off'
```

履歴の保存は行いますが、復元されたシェルへの注入は行いません。

## tmux

tmux 内で使う場合:

```tmux
set -g allow-passthrough on
```

その後 tmux をリロード:

```sh
tmux source-file ~/.tmux.conf
```

tmux 自体は 1 つの WezTerm pane の中で pane を多重化します。このヘルパーが区別するのは WezTerm pane です。tmux pane の履歴は tmux 側のツールで扱ってください。

## 外部トリガー（デフォルト無効）

`enable_external_trigger = true` を設定すると、pane 内から UserVar 経由で save/restore を起動できます:

```sh
printf '\033]1337;SetUserVar=WEZ_RECALL_TRIGGER=%s\007' "$(printf restore | base64)"
```

**デフォルトで無効**です。pane に出力を書ける何か（`cat` した悪意あるファイルの中身を含む）がこのシーケンスを発行できてしまうため、スクリプトからの自動化が必要な場合のみ有効化してください。

## デバッグ

`WEZ_RECALL_DEBUG=1` を設定してシェルを起動すると、復元ペイロードの受け渡し状況が `~/.local/state/wezterm-session-recall/runtime/spawn-debug.log` に記録されます。

保存されたウィンドウの確認:

```sh
jq '{schema, scope, window_count: (.windows|length), windows: [.windows[] | {workspace, tab_count: (.tabs|length)}]}' \
  ~/.local/state/wezterm-session-recall/session.json
```

pane ごとの履歴と分類の確認:

```sh
jq '.. | objects | select(.kind? == "pane") | {cwd, history, pane_commands, history_context}' \
  ~/.local/state/wezterm-session-recall/session.json
```

## セキュリティ

JSON 状態ファイルには cwd と直近のコマンドが平文で保存されます。秘密情報を含むコマンドは保存しないでください。

シェルフックを source する前に除外用の正規表現を設定できます:

```sh
export WEZ_RECALL_HISTORY_IGNORE_REGEX='(token|password|secret|docker login|aws configure)'
source ~/.config/wezterm/shell/wezterm-session-recall.zsh
```

この正規表現は、保存されるネイティブ履歴スナップショットと `pane_commands` の両方をフィルタします。

## ライセンス

[MIT License](LICENSE)

## 制限事項

- 復元は新しい WezTerm ウィンドウを作成します。既存ウィンドウをその場で変更することはありません。
- OS レベルのウィンドウ位置は復元されません。
- 実行中だったプロセスは復元されません。
- venv の有効化は復元されません。direnv やプロジェクトのブートストラップスクリプトを使ってください。
- シェル履歴の保存・復元には zsh/bash フックが必要です。
- 標準のシェル履歴がグローバル共有の場合、保存される `history` もその共有ビューを反映します（復元には pane 固有の `pane_commands` が使われます）。
