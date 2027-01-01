# MyDAW 外部コマンド操作（AI 連携）設計書

作成：2026-12-19　状態：**確定（2026-12-19）**　対象バージョン：V5.0 を想定（未確定）

## 1. 目的と範囲

### 1.1 目的

MyDAW の機能を、外部のプログラム、特に AI エージェント（Claude Code、Claude Desktop など）から**コマンドで操作できる**ようにする。例：

- 「120 BPM・4/4 で新しいプロジェクトを作り、ドラム・ベース・ピアノのインストゥルメントトラックを用意して」
- 「ピアノトラックの 5〜8 小節に Cmaj7 → Am7 → Dm7 → G7 を 2 分音符で入れて」
- 「ボーカルトラックに MyChannelStrip と MyDeEsser を挿して、Send A を -12 dB に」
- 「全体を書き出して、ピークとラウドネスを教えて」

### 1.2 範囲

- **入れるもの**：プロジェクト、トランスポート、トラック・フォルダ・バス・FX、オーディオクリップ、MIDI クリップとノート（ピアノロールの調整機能を含む）、ミキサー、インサートとそのパラメーター、音量オートメーション、録音の準備と録音、取り込み・書き出し、テンポ・拍子・メトロノーム、パンチ・曲の範囲、表示（ズーム・パネル）、UNDO／REDO、録音フォルダの整理、オーディオ設定。メニューとマウスでできる操作はすべて対象にする（§5 の一覧）。
- **入れないもの**：他社プラグインの GUI 内の操作（パラメーターの値は §5.9 で扱う）、ドラッグ途中の状態（プレビュー・マーキー）。ドラッグの**結果**（移動・トリム・フェード）は値を直接指定するコマンドで代わりにする。
- **当面見送るもの**：Windows 版（Mac 版で仕様が固まってから移植。§9）、AI が音を「聞く」機能（§5.14 の解析コマンドで数値として返すまで）。

## 2. 全体構成

```
 AI クライアント（Claude Code / Claude Desktop など）
        │  MCP（stdio・JSON-RPC）
        ▼
 mydaw-mcp（同梱の小さな実行ファイル。MyDAW.app/Contents/Helpers/）
        │  JSON-RPC 2.0（Unix ドメインソケット、改行区切り）
        ▼
 MyDAW.app ── ControlServer ── CommandRegistry ── 各コマンド ── ProjectState / AudioEngineManager
```

| 部品 | 役割 |
|---|---|
| **ControlServer**（アプリ内） | ソケットで要求を受け、メインスレッドでコマンドを実行して結果を返す。設定で ON のときだけ起動する |
| **CommandRegistry**（アプリ内） | コマンドの名前・引数の定義（JSON Schema）・説明・属性（変更あり／破壊的／停止中のみ など）・処理を登録する。UI と同じ `ProjectState` のメソッドを呼ぶ |
| **mydaw-mcp**（別プロセス） | AI クライアントから見た MCP サーバー。MCP のツール呼び出しをソケットの要求に変えるだけで、DAW の知識は持たない。コマンドの一覧は起動時に MyDAW から取得する |
| **mydawctl**（同じ実行ファイルの CLI モード） | `mydaw-mcp call track.add '{"kind":"audio"}'` のように端末から呼ぶ。テスト・スクリプト用 |

### 2.1 なぜこの形にするか

- **MCP を使う**：Claude Code・Claude Desktop をはじめ主要な AI クライアントがそのまま使え、引数の定義（JSON Schema）がそのまま AI への説明になる。
- **アプリ内に MCP を直接入れず、中継プロセスを分ける**：MCP の stdio はクライアントがプロセスを起動する前提で、起動中の GUI アプリとはつながらない。中継を挟めば、MyDAW が起動済みでも未起動でも（§3.4）扱え、アプリ側は MCP の仕様変更の影響を受けにくい。
- **Unix ドメインソケットにする（TCP にしない）**：ネットワークに出ないので、ファイアウォールの確認も外部からの接続もない。ソケットのファイル権限（0600）で本人だけに限れる。MyDAW はサンドボックスなし（`MyDAW.entitlements` に `app-sandbox` がない）なので制約はない。
- **UI と同じメソッドを通す**：取り消し・エンジンの同期・保存の変更フラグが UI 操作と同じになり、二重実装を避ける。UI 側に既にあるのに外から呼べない処理は、コマンドを作るときにダイアログと処理を分ける（§4.4）。

## 3. 通信の仕様

### 3.1 ソケット

- 場所：`~/Library/Application Support/MyDAW/control.sock`（権限 0600。起動時に古いファイルがあれば消して作り直す）
- 形式：JSON-RPC 2.0、1 行 1 メッセージ（UTF-8、改行区切り）
- 同時接続：複数可。ただしコマンドの実行はメインスレッドで 1 つずつ（順番は受け付け順）

### 3.2 要求と応答

```json
→ {"jsonrpc":"2.0","id":1,"method":"track.add","params":{"kind":"instrument","name":"Bass","instrument":"BassSynth"}}
← {"jsonrpc":"2.0","id":1,"result":{"trackID":"6F1C…","index":3}}
```

エラーは JSON-RPC の `error` に MyDAW の理由コードを入れる：

```json
← {"jsonrpc":"2.0","id":2,"error":{"code":-32001,"message":"Engine is running","data":{"reason":"ENGINE_RUNNING","hint":"Stop the transport first (transport.stop)."}}}
```

| reason | 意味 |
|---|---|
| `NO_PROJECT` | プロジェクトが開いていない |
| `NOT_FOUND` | 指定したトラック・クリップ・プラグインなどがない |
| `INVALID_PARAMS` | 引数の型・範囲が違う（`data.field` に項目名） |
| `ENGINE_RUNNING` | 停止中にしかできない（インストゥルメントの差し替え、サンプルレートの変更など） |
| `RECORDING` | 録音中はできない |
| `NEEDS_CONFIRMATION` | 破壊的な操作で `confirm: true` がない（§6.2） |
| `BUSY` | 書き出し・プロジェクトの読み込みなどの処理中、またはユーザーがドラッグ中 |
| `DISABLED` | 外部操作が設定で OFF |
| `INTERNAL` | その他（`message` に内容） |

### 3.3 時間がかかるコマンド

プロジェクトを開く、インストゥルメントの読み込み（重い音源は数秒）、書き出し（実時間）などは、既定では**完了まで待ってから**応答する（最大待ち時間 `timeoutSec`、既定 600 秒）。`"async": true` を付けると `{"jobID": …}` をすぐ返し、`job.status` / `job.wait` / `job.cancel` で扱う。

### 3.4 MyDAW が起動していないとき

mydaw-mcp は、AI がツールを**呼んだとき**にソケットにつながらなければ、自分を含む MyDAW.app（なければ bundle ID）を `open` で起動し、ソケットができるまで最大 30 秒待つ。AI クライアントは会話を始めるたびに MCP サーバーを起動するので、そのとき（初期化・ツールの一覧）には MyDAW を起動しない（MyDAW と関係のない作業で MyDAW が開かないように。2026-12-19 決定）。MyDAW が動いていて外部操作が OFF のときは `DISABLED` を返し、AI に「MyDAW の設定で外部操作を ON にしてください」と伝える。

### 3.5 通知（第 2 段階）

`events.subscribe` で次の通知を送る（JSON-RPC の notification）：トランスポートの状態（再生・停止・録音）、再生位置（最大 10 回／秒）、プロジェクトの変更、書き出しの進み具合、エラー。MCP 側では当面使わず（MCP のツール呼び出しは要求と応答で足りる）、mydawctl の `watch` とテストで使う。

## 4. コマンドの層

### 4.1 名前の付け方

`領域.動作`（小文字、`_` 区切り）。例：`project.open`、`track.set_volume`、`midi.add_notes`。領域は §5 の見出しと同じ。

### 4.2 対象の指定（参照）

AI は UUID を覚えにくいので、どのコマンドも次のどれでも対象を指定できる：

| 指定 | 例 | 備考 |
|---|---|---|
| ID | `"track":"6F1C…"` | 確実。`project.get_state` が返す |
| 番号 | `"track":3` | アレンジャーの上からの順（1 始まり、フォルダ行は数えない） |
| 名前 | `"track":"Bass"` | 完全一致。同名が複数あれば `NOT_FOUND` ではなく `INVALID_PARAMS`（候補を `data` に返す） |

クリップは `{"track":…, "clip":…}`（クリップの ID、またはトラック内の番号）、プラグインは `{"track":…, "slot":1}`（インサートの位置、1 始まり）か `"plugin":"<ID>"`。MASTER と FX は `"track":"MASTER"`、`"fx":"A"`（名前か番号）。`"clip":"selected"` は画面上でユーザーが選んでいるものを対象にする（§4.4-4）。

### 4.3 単位

| 量 | 単位 | 備考 |
|---|---|---|
| 位置（共通） | `"bar:beat:tick"` 文字列、拍（数値）、秒（`{"sec": 12.5}`）のどれでも | 小節・拍は 1 始まり、ティックは 960 PPQ。拍子に沿って換算（`MusicalMeter`） |
| MIDI のノート | ティック（クリップの先頭からの相対） または `bar:beat:tick` | ピッチは数値（0〜127）か `"C4"`（C4 = 60） |
| 音量 | dB（`-inf` 可） | 内部の 0〜`MixerGain.maximum` に換算 |
| パン | -100（L）〜 +100（R） | 内部の -1〜1 に換算 |
| 長さ | 秒、拍、または `"1/16"` `"1/8T"` のような音価 | |

返す値は、位置は拍と秒の両方、音量は dB で返す。

### 4.4 実装の方針

1. コマンドの処理は `ProjectState` の既存メソッドを呼ぶだけにする。新しく必要な処理は `ProjectState` の拡張（`ProjectState+Control*.swift`）に、UI からも使える形で書く。
2. **ダイアログと処理を分ける**。今は確認や選択のダイアログと一体になっているもの（`confirmDeleteTrack`、`chooseMIDIFileToImport`、`saveProjectAs`、`moveUnusedRecordings`、`optimizeRecordings`、`confirmQuit`、書き出しダイアログなど）は、ダイアログなしで引数を受ける版を作り、UI 版はそれを呼ぶようにする（既に `deleteTrack`／`importMIDIFile(url)` のように分かれているものはそのまま使う）。
3. **ピアノロールの操作**：`PianoRollController` は画面に結び付いているので、画面を開かずに使えるノート編集の処理（クォンタイズ・長さ・ベロシティ・移調・スイングなど）を、ノートの配列を受けて返す純粋な関数に切り出し、ピアノロールとコマンドの両方から使う。
4. **選択に頼らない**（決定済み）：UI のメソッドの多くは「選択中のクリップ」を対象にする。コマンドは対象を引数で受け、選択を受けない版のメソッドを呼ぶ（無ければ作る）。画面上のユーザーの選択は変えない。選択は `selection.get` で読め、`"clip":"selected"` で選択中のものを対象にできる。
5. **取り消し**：変更するコマンドは UI と同じ取り消しの記録を作る。`batch`（§4.5）は全体で 1 回の取り消しにする。今の UNDO で取り消せない操作（トラックの削除など）は取り消せないまま、破壊的な操作として扱う（§6.2）。
6. 実行はすべて `@MainActor`。待つ処理は `async` にし、メインスレッドを止めない（クリックの遅延の改善を壊さない）。

### 4.5 共通コマンド

| コマンド | 内容 |
|---|---|
| `system.ping` | 生存確認。MyDAW のバージョン、プロトコルのバージョン、プロジェクトが開いているか |
| `system.list_commands` | 全コマンドの名前・説明・引数の定義・属性 |
| `system.describe` | 単位・参照の書き方・注意点の説明文（AI が最初に読む） |
| `batch` | コマンドの配列を順に実行。途中で失敗したら、それまでの変更を取り消して止める（`atomic: true`、既定）。取り消しは 1 回 |
| `job.status` / `job.wait` / `job.cancel` | §3.3 |
| `events.subscribe` / `events.unsubscribe` | §3.5（第 2 段階） |

## 5. コマンドの一覧

属性：**M** 変更あり（取り消しの対象）、**D** 破壊的（`confirm` が必要）、**S** 停止中のみ、**L** 時間がかかる（§3.3）。

### 5.1 プロジェクト（`project.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `project.get_state` | | プロジェクト全体の要約（§7）。`detail`: `summary` / `full`、`include`: トラック・クリップ・ノートなど |
| `project.new` | D L | 新規作成（場所・名前・BPM・拍子・サンプルレート）。今のプロジェクトに未保存の変更があれば `D` |
| `project.open` | D L | `.mydaw` を開く。未保存の変更があれば `D` |
| `project.save` / `project.save_as` | M | 保存／別名保存（パス指定） |
| `project.close` | D | 閉じる |
| `project.list_recent` | | 最近のプロジェクト |
| `project.get_tempo_map` | | 曲のすべてのテンポと拍子 |
| `project.set_tempo` / `project.set_meter` | M | BPM（`at` の位置から、`gradual` で連続変化）、拍子（1〜16 / 4・8、`bar` の小節から） |
| `project.delete_tempo` / `project.delete_meter` | M S | 変更点を削除 |
| `project.set_song_range` | M | 曲の開始・終了フラグ |
| `project.set_punch_range` | M | パンチの範囲と ON／OFF。`repeat` で、同じ範囲のリピート再生の ON／OFF（V6.1。パンチと同時には ON にできない） |
| `project.optimize_recordings` | D L | 録音の最適化（今のメニューと同じ） |
| `project.move_unused_recordings` | D | 未使用の録音を Unused へ |

### 5.2 トランスポート（`transport.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `transport.get` | | 再生中か、録音中か、再生位置（拍・秒・`bar:beat:tick`） |
| `transport.play` / `transport.stop` | | 再生／停止。`play` は `from` と `until`（指定位置で止める）を受ける |
| `transport.record` | D | 録音開始（録音待機のトラックが必要） |
| `transport.locate` | | 再生位置の移動（`rewindToSongStart` 相当も `to: "song_start"` で） |
| `transport.set_metronome` | M | ON／OFF、音量、タイミング補正 |
| `transport.set_record_options` | | ロールバック（ON／小節数）、MIDI の録音モード（重ね録り／置き換え）、自動スクロール、スナップ |

### 5.3 トラック・フォルダ・バス（`track.*`、`folder.*`、`bus.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `track.list` | | トラックの一覧（ID・名前・種別・フォルダ・M／S・音量・パン・出力先） |
| `track.add` | M | オーディオ／インストゥルメント。名前、位置、フォルダ、インストゥルメント（§5.9 の指定）、チャンネル（モノ／ステレオ）、色 |
| `track.delete` | D | 削除（今は取り消せない） |
| `track.duplicate` / `track.move` | M | 複製、並べ替え（位置・フォルダ） |
| `track.set` | M | 名前・色・高さ・チャンネルモード・入力チャンネル・出力先をまとめて |
| `track.set_volume` / `track.set_pan` | M | ミキサーのグループ操作（`setMixerVolume` など）と同じ扱い。`group: false` で単独 |
| `track.set_mute` / `track.set_solo` | M | 値を指定（トグルではなく true／false） |
| `track.set_record_arm` / `track.set_input_monitor` | | 録音待機、インプットモニター |
| `track.set_instrument` | M S L | インストゥルメントの差し替え |
| `track.set_instrument_output` | M | マルチアウトの出力の表示と割り当て |
| `folder.add` / `folder.delete` / `folder.duplicate` / `folder.move` / `folder.set` | M（delete は D） | フォルダ。`set` は名前・開閉・M／S・グループ（§5.17） |
| `bus.add` / `bus.delete` | M（delete は D） | バス |

### 5.4 FX チャンネル・Send（`fx.*`、`send.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `fx.add` / `fx.delete` / `fx.rename` | M（delete は D） | FX チャンネル |
| `fx.set` | M | 音量・パン・ミュート・ソロ・色 |
| `send.set` | M | トラック → FX の Send 量（dB）。0 なら -inf |

### 5.5 オーディオクリップ（`clip.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `clip.list` | | トラックのクリップ（ID・位置・長さ・ゲイン・フェード・ミュート・ファイル）。Melodyne など ARA プラグインで編集したクリップには `editedWith`（V6.1。編集はコマンドではできない） |
| `clip.import_audio` | M S L | オーディオファイル（`path`）を、指定したオーディオトラック（`track`）の位置（`at`、例 `"9:1:0"`）に貼り付ける。プロジェクトの Recordings にコピーし、レート・ビット深度が違えば今のレートの 24-bit WAV に変換する（元のファイルは後で消してよい）。外部で作った WAV を貼る用途を想定 |
| `clip.move` | M | 位置・トラックを指定して移動（複数可） |
| `clip.trim` | M | 開始・終了を指定 |
| `clip.split` | M | 位置で分割（複数クリップ・複数位置可） |
| `clip.bring_to_top` | M | クリップをトラックのいちばん上の層にする（番号＝層の順なので番号が変わる） |
| `clip.delete` / `clip.duplicate` / `clip.copy` / `clip.cut` / `clip.paste` | M | 既存の編集と同じ（paste は位置・トラックを指定） |
| `clip.set` | M | ゲイン（dB）、フェードイン／アウトの長さと曲線、ミュート |
| `clip.set_pitch` | M L | 長さを変えずにピッチを変える（V6.1）。`semitones`（−12〜12、0.01 単位）、`keep_formants`。グループのクリップは一緒に変わる |
| `clip.normalize` / `clip.reverse` / `clip.strip_silence` | M L | 既存の処理（strip_silence はしきい値などの引数） |
| `range.split` / `range.delete` / `range.crop` | M | 時間範囲（＋トラック）に対する分割・削除・切り抜き（今のタイムセレクションの操作） |

### 5.6 MIDI クリップ（`midiclip.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `midiclip.list` | | クリップの一覧（ID・位置・長さ・ミュート・ノート数） |
| `midiclip.create` | M | 空のクリップを作る（トラック・位置・長さ）。`notes` を一緒に渡せる |
| `midiclip.move` / `midiclip.trim` / `midiclip.split` / `midiclip.merge` | M | 既存の編集 |
| `midiclip.delete` / `midiclip.duplicate` / `midiclip.copy` / `midiclip.paste` | M | |
| `midiclip.set_mute` | M | |
| `midiclip.import_smf` | M L | SMF を取り込む（テンポを使うか） |
| `midiclip.export_smf` | | クリップを SMF に書き出す（新規。AI が作った内容を他で使うため、第 6 段階） |

### 5.7 ノート（`midi.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `midi.get_notes` | | クリップのノート（範囲・ピッチで絞り込み可） |
| `midi.add_notes` | M | ノートの配列 `{start, length, pitch, velocity, channel}`。和音名の展開はしない（AI 側で行う） |
| `midi.set_notes` | M | 範囲内のノートをまとめて置き換える（空にもできる） |
| `midi.edit_notes` | M | ID（クリップ内の番号）で指定したノートの位置・長さ・ピッチ・ベロシティ・ミュートを変える |
| `midi.delete_notes` | M | 番号または範囲・ピッチで |
| `midi.quantize` | M | グリッド・強さ・開始／終了・長さを保つか（ピアノロールと同じ） |
| `midi.transpose` | M | 半音単位 |
| `midi.set_length` | M | 固定長・レガート・重なりの除去 |
| `midi.set_velocity` | M | 固定・比率・相対 |
| `midi.swing` | M | スイング |
| `midi.get_events` / `midi.set_events` | M | CC・ピッチベンド・アフタータッチ・プログラムチェンジ |
| `midi.drum_map` | | ドラムマップ（ノート番号と名前。ドラムの音源のとき） |

ノートを指定する対象は `{track, clip}`。`clip` を省くと `at`（位置）を含むクリップ、なければ `midiclip.create` を自動で行うかを `createClip: true` で選べる。

### 5.8 ミキサー・MASTER（`mixer.*`、`master.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `mixer.get` | | 全チャンネルの音量・パン・M／S・Send・インサート |
| `mixer.get_levels` | | 現在のメーター値（トラック・FX・MASTER のピーク、dB） |
| `master.set_volume` | M | MASTER の音量 |

### 5.9 プラグイン（`plugin.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `plugin.list_available` | | 使えるエフェクト／インストゥルメント（名前・メーカー・種類・形式 AU／VST3・内蔵か） |
| `plugin.insert` | M L | トラック・FX・MASTER のスロットに挿す。指定は名前（`"MyChannelStrip"`）か `{type, subType, manufacturer}` |
| `plugin.remove` / `plugin.move` | M | 外す、並べ替え |
| `plugin.set_enabled` | M | ON／OFF（`PluginSwitchAudioUnit` を通す今の仕組み） |
| `plugin.list_params` | | パラメーターの一覧（アドレス・名前・単位・範囲・現在値・値の名前） |
| `plugin.get_param` / `plugin.set_param` | M | 値の取得と設定（実際の単位で。`normalized: true` で 0〜1） |
| `plugin.list_presets` / `plugin.load_preset` | M | AU の factory／user プリセット |
| `plugin.get_state` / `plugin.set_state` | M | 状態（今の保存形式と同じ、base64） |
| `plugin.open_ui` / `plugin.close_ui` | | GUI を開く／閉じる |

- AU のパラメーターは `AUParameterTree` で読み書きする。内蔵の MyPlugIn エフェクトは AU なのでこれで全部扱える。
- VST3 は `VST3AudioUnit` がパラメーターを AU 側に見せているかを実装の最初に調べる（見せていなければ `VST3NativeInstance` 経由で読み書きを足す。§10 の未確定事項）。
- パラメーターの変更は、ユーザーが GUI で動かしたときと同じく UNDO の対象にはしない（今の動作と同じ）。代わりに `plugin.get_state` で保存しておけば戻せることを `system.describe` に書く。

### 5.10 音量オートメーション（`automation.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `automation.get` | | トラック／MASTER の点の一覧と ON／OFF |
| `automation.set_enabled` | M | [A] の ON／OFF |
| `automation.set_points` | M | 点の配列でまとめて置き換え（位置・dB・curve：次の点までの曲がり具合 -1〜1、0 は直線、正は上にふくらむ） |
| `automation.add_point` / `automation.move_point` / `automation.delete_point` | M | |

### 5.11 録音・入出力（`record.*`、`audio.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `audio.get_devices` | | 入出力デバイスの一覧、今の設定、サンプルレート、バッファサイズ |
| `audio.set_devices` | S D | デバイス・サンプルレート・バッファサイズ（再起動が必要な場合も確認は AI 側） |
| `audio.set_recording_compensation` | M | 録音の手動補正（ms） |
| `record.set_input` | M | トラックの入力チャンネル（`setInputRouting`） |

録音そのものは `track.set_record_arm` と `transport.record` で行う。AI が勝手に録音を始めないよう、`transport.record` は `confirm` を求める（§6.2）。

### 5.12 書き出し・取り込み（`export.*`、`import.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `export.mix` | L | マスターの書き出し。形式（WAV／MP3）・ビット深度・サンプルレート・範囲（曲の範囲／指定）・保存先とファイル名。上書きは `D` |
| `import.audio` | M L | `clip.import_audio` と同じ |
| `import.midi` | M L | `midiclip.import_smf` と同じ（新しいトラックを作る形） |

書き出しは 2026-12-26 から既定でオフライン。`real_time: true` で実時間になる。MyDAW 自身の音源が音色を読み込んでいる間は `export.status` の stage が `loading_instruments` になり、終わってから書き出しを始める。

### 5.13 表示（`view.*`）

| コマンド | 内容 |
|---|---|
| `view.zoom` | 横（ピクセル／秒）・縦（トラックの高さ）、範囲に合わせる |
| `view.show_panel` | 下のパネル（ミキサー／ピアノロール） |
| `view.open_piano_roll` | 指定クリップをピアノロールで開く |
| `view.scroll_to` | 位置・トラックへスクロール |
| `view.show_tuner` | チューナーの表示 |
| `view.screenshot` | メインウインドウの画像（PNG のパス）。AI が画面を確かめるため（第 6 段階） |

### 5.14 解析（`analyze.*`、第 6 段階）

AI は音を聞けないので、数値で返す：

| コマンド | 内容 |
|---|---|
| `analyze.file` | オーディオファイルのピーク・True Peak・RMS・ラウドネス（LUFS、短期の最大）・長さ |
| `analyze.mix` | `export.mix` で一時ファイルに書き出してから `analyze.file`（実時間がかかる） |
| `analyze.clip` | クリップの範囲のピーク・RMS・無音区間 |

### 5.15 UNDO・選択・アプリ（`edit.*`、`selection.*`、`app.*`）

| コマンド | 属性 | 内容 |
|---|---|---|
| `edit.undo` / `edit.redo` | | |
| `edit.can_undo` | | 取り消しと、やり直しができるか |
| `selection.get` | | 画面上で選択中のトラック・クリップ・ノート・時間範囲（読むだけ。変えるコマンドはない） |
| `app.check_for_updates` | | 更新の確認 |
| `app.quit` | D | 終了（未保存なら保存するかを引数で） |

### 5.16 テイク（`take.*`、V5.2）

テイクは `track` と `take`（番号。TAKE 01 なら 1）で指定する。トラック番号には数えない。

| コマンド | 属性 | 内容 |
|---|---|---|
| `take.list` | | テイクの番号、R、S、クリップ |
| `take.enable` | M S D | テイクモードを ON にする（OFF に戻せず、UNDO の履歴が消える） |
| `take.add` | M S | 空のテイクを追加 |
| `take.delete` | M S D | テイクとそのクリップを削除 |
| `take.set_record_arm` | | テイクの R |
| `take.set_solo` | M | テイクの S |
| `take.copy_to_track` | M L | 範囲（`start`、`end`）をトラックへコピー（UNDO 1 回分） |

`clip.*` は、テイクのクリップにも ID か「`track`＋`take`＋番号」で使える。`clip.move`／`clip.duplicate` は `to_take`、`clip.import_audio`／`range.*` は `take` を受け取る。クリップの情報には `take`（入っているテイク）と `sourceTake`（コピー元のテイク）が付き、`selection.get` の範囲にもテイク番号が付く。

### 5.17 グループフォルダ（V5.4）

- `folder.set` の `group` で ON／OFF。中のトラックにテイクがあれば `INVALID_PARAMS`（トラック名を返す）。クリップがそろっていなければ `NEEDS_CONFIRMATION`、`confirm: true` で無音を埋めてそろえる。
- `track.duplicate`／`folder.duplicate` の `without_takes: true` で、テイクを除いて複製。
- `clip.*`（`import_audio` を除く）、`range.*`、`take.*`、`track.set_record_arm`、`track.set_input_monitor` は、1 つのトラックへの命令をグループの全オーディオトラックに適用する。変わった相手は結果の `group` で返す（`range.*` は `tracks`）。全トラックへ続けて送ると二重に適用されるので、1 つにだけ送る。
- グループのクリップは、別のトラックへ移動・複製できない。`clip.duplicate` の `to_take` は、それぞれのトラックの同じ番号のテイクへ入れる。
- 元に戻せない操作（テイクのあるグループの解除・フォルダの削除・トラックの出し入れ）は `NEEDS_CONFIRMATION`。それ以外では `confirm` は要らない。
- 状態の JSON では、フォルダに `group`、グループのオーディオトラックに `group: true` が付く。

## 6. 安全と使い勝手

### 6.1 有効にする操作

- 設定（オーディオ設定と同じ画面に「外部操作（AI）」の欄）で ON にしたときだけソケットを開く。**既定は OFF**。
- ON の間は、トランスポートバーに小さな表示（例：「AI」のランプ）を出し、外からコマンドを受けている間は点灯する。クリックすると最近のコマンドの記録を表示する。
- 記録は `~/Library/Logs/MyDAW/Control.log`（日時・コマンド・結果。1 MB で古い分を捨てる、`MeterRecovery.log` と同じ方式）。

### 6.2 破壊的な操作

- 属性 **D** のコマンドは `confirm: true` がなければ実行せず `NEEDS_CONFIRMATION` を返す。`data` に「何が失われるか」を入れ、AI がユーザーに確かめてから付け直す流れにする（MCP のツールの説明にもそう書く）。
- **MyDAW はダイアログを出さない**（2026-12-19 決定）。外部のコマンドの実行中は、確認・選択・完了の通知などのモーダルなダイアログやシートを一切出さない（AI から操作している間に MyDAW の画面で止まらないようにするため）。確認が必要なことはすべて `NEEDS_CONFIRMATION` で AI に返し、AI 側でユーザーに確かめる。今の処理の中で出るダイアログ（オーディオ設定の再起動の確認、書き出しの完了、録音フォルダの整理の結果など）は、外部のコマンドから呼んだときは出さず、その内容を応答の `result` に入れて返す。
- ファイルを書くコマンド（保存・書き出し・別名保存）の書き先は、プロジェクトのフォルダ、`~/Documents/MyDAW`、`~/Music`、`~/Desktop` の下だけにする。それ以外は `confirm` が必要。

### 6.3 ユーザーの操作との関係

- 外部のコマンドは、ユーザーの操作と同じメインスレッドで 1 つずつ動くので、状態が壊れることはない。ただし、ユーザーがドラッグ中（`clipDragPreview`、マーキー、フェーダー、ピアノロールのノート）は、変更するコマンドを `BUSY` で断る。
- 外部の変更も UNDO の履歴に入る（UNDO のメニューで取り消せる）。

## 7. 状態の返し方（`project.get_state`）

AI が少ないトークンで全体を把握できるよう、既定は要約で返す：

```json
{
  "project": {"name":"Song1","path":"~/Music/Song1/Song1.mydaw","bpm":120,"meter":"4/4","sampleRate":48000,
              "songRange":{"start":"1:1:0","end":"33:1:0"},"dirty":true},
  "transport": {"playing":false,"recording":false,"position":{"bbt":"1:1:0","beat":0,"sec":0}},
  "tracks": [
    {"index":1,"id":"6F1C…","name":"Drums","kind":"instrument","instrument":"DrumKit","folder":null,
     "volumeDB":0.0,"pan":0,"mute":false,"solo":false,"output":"Master",
     "inserts":["MyChannelStrip"],"sends":{"A":-12.0},"clips":4,"range":{"start":"1:1:0","end":"33:1:0"}}
  ],
  "fx": [{"index":1,"name":"A","inserts":["MyReverb"],"volumeDB":0.0}],
  "master": {"volumeDB":0.0,"inserts":["MyMaximizer"]}
}
```

`detail: "full"` でクリップとプラグインの詳細を、ノートは `midi.get_notes` で別に取る（ノートは数が多いため）。

## 8. 実装の配置

| 場所 | 内容 |
|---|---|
| `Sources/Control/ControlServer.swift` | ソケットの待ち受け（`socket`／`bind`／`listen`、ディスパッチキューで受け、メインアクターで実行）、改行区切りの読み書き |
| `Sources/Control/ControlProtocol.swift` | JSON-RPC の型、エラーの理由コード |
| `Sources/Control/CommandRegistry.swift` | 登録・検索・引数の検証・属性の確認（D／S／BUSY）・取り消しのまとめ |
| `Sources/Control/ControlReferences.swift` | 参照（ID／番号／名前）と単位（`bar:beat:tick`、dB、音名）の変換 |
| `Sources/Control/StateSerializer.swift` | §7 の状態の組み立て |
| `Sources/Control/Commands/*.swift` | 領域ごとのコマンド（`ProjectCommands.swift`、`TrackCommands.swift`、`MIDICommands.swift` …） |
| `Sources/Control/ControlLog.swift` | §6.1 の記録 |
| `Sources/Models/ProjectState+Control*.swift` | ダイアログと分けた処理、選択に頼らない版（§4.4） |
| `Sources/Models/MIDINoteOperations.swift` | ピアノロールから切り出したノート編集の純粋関数 |
| `Tools/mydaw-mcp/main.swift` ほか | 中継（MCP と CLI）。Foundation だけで書き、外部ライブラリは使わない |

- `scripts/build.sh` は `Sources/*` をまとめて 1 つにコンパイルしているので、中継は `Sources` の外（`Tools/`）に置き、別に `swiftc` でビルドして `MyDAW.app/Contents/Helpers/mydaw-mcp` にコピーする手順を足す。署名も同じ手順で行う。
- 新しいソースは `MyDAW.xcodeproj`（`project.pbxproj`）にも追加する。
- 中継は公開版のリリースの MyDAW.app にも同梱する（§10）。
- AI クライアントへの登録は、マニュアルに Claude Code（`claude mcp add mydaw -- /Applications/MyDAW.app/Contents/Helpers/mydaw-mcp`）と Claude Desktop（設定ファイルの例）の手順を書く。設定画面に「登録用のコマンドをコピー」ボタンを置く。

### 8.1 MCP のツールの見せ方

コマンドは 150 前後になるため、全部を MCP のツールにすると AI の文脈を圧迫する。次の 2 段にする：

コマンドの属性 `core` で決める（MyDAW 側で付け、中継は `system.list_commands` から読むだけ）。ツール名はコマンド名の `.` を `_` に替えたもの（`transport.play` → `transport_play`）。MyDAW が動いていないときのツールの一覧は汎用のツールだけで、最初の呼び出しで MyDAW とつながったあと `notifications/tools/list_changed` で個別のツールを知らせる。

1. **よく使うものは個別のツール**（約 15）：`get_state`、`transport`（play／stop／locate）、`add_track`、`set_mixer`、`add_notes`、`get_notes`、`insert_plugin`、`set_plugin_param`、`export_mix`、`undo` など。
2. **残りは汎用のツール**：`mydaw_describe`、`mydaw_list_commands`（領域で絞り込み）、`mydaw_run_command(command, params)`。`batch` は第 3 段階でコマンドとして入れ、`mydaw_run_command` から呼ぶ。

どれを個別にするかは試用して決める（第 7 段階で見直す）。

## 9. Windows 版

Mac 版の仕様（コマンドの名前・引数・応答）が固まってから移植する。通信は名前付きパイプ（`\\.\pipe\MyDAW-control`）に替え、中継（mydaw-mcp.exe）とコマンドの定義は同じものにする。コマンドの定義を JSON（`system.list_commands` の出力）として保存し、両方の版で同じか確かめるテストを作る。

## 10. 決定事項・調べること

決定済み（2026-12-19）：

- **公開版に入れる**。GitHub の公開版（MIT）に含める。既定は OFF（§6.1）。中継の `mydaw-mcp` もリリースの MyDAW.app に同梱する。
- **確認はすべて AI 側**。MyDAW はダイアログを出さない（§6.2）。
- **選択は変えない**。外部の操作は対象を引数で直接指定し、画面上のユーザーの選択は変えない（§4.4-4）。AI は選択を読める（`selection.get`、`"clip":"selected"` の指定）が、変えはしない。

- **ピアノロールで開いているクリップを外から変えたとき**：開いているピアノロールにすぐ反映する（画面は閉じない）。ユーザーがピアノロールでドラッグしている間だけ、変更するコマンドを `BUSY` で断る（AI は待ってからやり直す）。外部の変更も UNDO の履歴に入る。

調べること：

- **VST3 のパラメーター**（2026-12-19 調査済み）：`VST3AudioUnit` は `parameterTree` を持たず、C++ のブリッジ（`VST3Host/VST3HostBridge`）にもパラメーターの関数がない。第 4 段階で、ブリッジに IEditController の一覧・取得・設定と、処理への値の受け渡し（IParameterChanges）を足す。

## 11. 開発段階

| 段階 | 内容 | 確認方法 | 目安 |
|---|---|---|---|
| 1. 土台 | ControlServer、CommandRegistry、参照と単位の変換、`system.*`、`project.get_state`、`transport.*`、設定の ON／OFF と表示、記録、mydawctl。VST3 のパラメーターの調査 | mydawctl で再生・停止・状態の取得。OFF で `DISABLED` | 2〜3 日 |
| 2. 中継（MCP） | mydaw-mcp、自動起動、ツールの 2 段の見せ方、ビルド手順と同梱 | Claude Code から登録し、状態を読んで再生・停止 | 1〜2 日 |
| 3. 編集 | トラック・フォルダ・バス・FX・Send・ミキサー・クリップ・MIDI クリップ・ノート、`batch` と取り消し、ダイアログの分離 | AI に 4 小節の曲を作らせ、UNDO で全部戻せる | 4〜5 日 |
| 4. プラグイン・オートメーション | 挿す・外す・パラメーター・プリセット・状態、音量オートメーション、インストゥルメントの差し替え | 内蔵エフェクトと他社 AU／VST3 で値の読み書き | 3 日 |
| 5. 録音・書き出し・設定 | 録音、書き出し、取り込み、オーディオ設定、録音の整理、破壊的な操作の確認 | AI から書き出しまで通し | 2 日 |
| 6. 解析・通知・表示 | `analyze.*`、`events.*`、`view.*`（スクリーンショット含む）、SMF 書き出し | 書き出した曲の LUFS を AI が報告 | 2〜3 日 |
| 7. 仕上げ | マニュアル（日英）、ソース仕様書・分析書の更新、リリースノート、ツールの見せ方の見直し | | 1〜2 日 |

### 進み具合

- 2026-12-19：第 1 段階を実装（build 4.1.20261219.1332、ユーザーの確認待ち）。`Sources/Control/`（ソケットのサーバー、コマンドの登録、参照と単位、状態、ログ、AI ランプ、設定の欄）、`Tools/mydaw-mcp`（CLI モード）、`scripts/build.sh` で `Contents/Helpers/mydaw-mcp` を作る。コマンドは `system.ping`／`system.list_commands`／`system.describe`／`project.get_state`／`transport.get`／`transport.play`（from・until）／`transport.stop`／`transport.locate`。ソケット部分は単体試験済み（まとめて届く・分かれて届く行、壊れた JSON、5 MB の行、同時接続、0600、停止時の削除）。`project.get_state` に「未保存の変更」の項目はまだない（MyDAW が未保存の変更を記録していないため、第 3 段階で足す）。

- 2026-12-19：第 1 段階はユーザーが確認済み。第 2 段階を実装：`Tools/mydaw-mcp/MCPServer.swift`（引数なしで MCP サーバー。initialize・tools/list・tools/call・ping、ツールの呼び出し時だけ MyDAW を起動、再起動した MyDAW へのつなぎ直し）、コマンドの属性 `core`、設定の「Claude Code 用の登録コマンドをコピー」（`claude mcp add --scope user mydaw -- <Helpers/mydaw-mcp>`）。MCP の受け答えは動作中の MyDAW（第 1 段階のビルド）に対して読み取りのコマンドで確認済み。

- 2026-12-19：第 2 段階はユーザーが確認済み（build 4.1.20261219.1407。Claude Code に user スコープで登録し、新しい会話から操作）。登録コマンドのコピーは `claude` の場所を探してフルパスで入れる（VS Code の拡張機能だけを使う環境ではシェルに `claude` がないため）。
- 2026-12-19：第 3 段階の (1) トラック・フォルダー・バス・FX・センド・ミキサーを実装（`Sources/Control/Commands/TrackCommands.swift`、ダイアログと選択を使わない版は `ProjectState+Control.swift`）。コマンド：track.list / add / delete(D) / duplicate(S) / move / set（名前・色・mono/stereo・入力・出力）/ set_volume / set_pan / set_mute / set_solo / set_record_arm / set_input_monitor / set_instrument(S)、folder.add / delete / duplicate(S) / move / set、bus.add(S) / delete(D,S)、fx.add / delete(D) / set、send.set、mixer.get / get_levels、master.set_volume。フェーダーは最大 +6 dB。
- 2026-12-19：第 3 段階の (2) オーディオクリップを実装（`ClipCommands.swift`）。clip.list / import_audio(S・L) / move（位置・別トラック）/ trim（開始・終了）/ split（複数位置）/ delete（ファイルは残す）/ duplicate（位置・別トラック）/ set（ゲイン・フェードの長さと曲線・ミュート）/ normalize / reverse、range.split / delete / crop（時間範囲＋トラック）、edit.undo / redo / can_undo。クリップの編集はそれぞれ UI と同じ取り消し 1 回分。ミュートは UI と同じく取り消しの対象外。クリップは ID か、トラック＋番号（重なりの順）で指す。録音中は不可、再生中の編集は UI と同じく可（取り込みは停止中のみ）。正規化・逆再生は UI の処理を 1 クリップ用の関数に分けて共用。clip.copy / cut / paste は clip.duplicate（位置・トラック指定）で足りるため作らない。strip_silence は引数の設計とあわせて後回し。
- 2026-12-19：第 3 段階の (3)(4) を実装し、第 3 段階を一通り終えた。(3) `MIDICommands.swift`：midiclip.list / create（ノートも一緒に）/ move / trim / split(S) / delete / duplicate / set_mute / import_smf(S：既定はファイルの全パートを 1 つのクリップに、`file_track` で 1 パートだけ、`at` で位置、テンポ・拍子は `use_tempo`／`use_meter` のときだけ採用。ダイアログなし)、midi.get_notes / add_notes（`track` だけならそこのクリップ、なければ小節単位で新しいクリップ）/ set_notes / edit_notes / delete_notes / transpose / quantize（グリッド・強さ・開始／終了・長さを保つ）/ set_velocity（固定・比率・加算）/ set_length（固定長・重なりの除去）/ drum_map。ノートの位置はタイムライン上の位置、ピッチは数値か名前（C3 = 60、MyDAW のピアノロールと同じ）、長さは拍数・音価（"1/8"、"1/16t"、"1/4."）・tick。ノートの編集でクリップは小節単位で広がる（ピアノロールと同じ）。開いているピアノロールにはそのまま反映し、ノート数が変わったときはピアノロールのノート選択を外す。(4) `batch`（ControlCommands.swift）：コマンドを順に実行し、クリップ・MIDI・オートメーションの編集を取り消し 1 回にまとめる（`ProjectState.clipEditHoldDepth` の間は endClipEdit が閉じない）。`atomic`（既定 true）で失敗したらそこまでの編集を取り消す（トラック・ミキサーの変更は戻らない）。ほかに project.save（停止中、ファイルのあるプロジェクトのみ、エラーはダイアログでなく応答で返す：`saveProject(onError:)`）、selection.get（画面の選択を読むだけ）。未保存の変更の記録は作らない（MyDAW は終了時に必ず保存を聞くため）。後回し：midi.swing、midi.get_events / set_events、clip.strip_silence。
- 2026-12-19：第 4〜6 段階を実装（build 4.1.20261219.1726）。テンポ等（`SettingsCommands.swift`）：project.set_tempo（20〜400、MIDI は小節に付いたまま、オーディオは秒のまま：UI と同じ）/ set_meter / set_song_range / set_punch_range、transport.set_metronome / set_record_options。第 4 段階（`PluginCommands.swift`）：plugin.list_available / list / insert(S) / remove(D,S) / move(S) / set_enabled / open_ui / close_ui / list_params / get_param / set_param（複数可、AU は単位どおりの値、VST3 は 0〜1、選択肢は文字でも可）/ list_presets / load_preset（AU のみ）/ get_state / set_state（base64）。インストゥルメントは `track` + `instrument: true`。VST3 のパラメーターは C++ ブリッジに MyDAWVST3GetParameterCount / GetParameterInfo / GetParamNormalized / SetParamNormalized / ParamToString を追加（設定は IEditController::setParamNormalized と、GUI 操作と同じ componentHandler.performEdit で処理側へ渡す）。オートメーション（`AutomationCommands.swift`）：automation.get / set_enabled / set_points（範囲の置き換え）/ add_points / delete_points（設計の add_point / move_point / delete_point を、まとめて扱える形に変更）。第 5 段階（`ExportCommands.swift`）：export.mix（実時間で裏で実行してすぐ返る。export.status で進み具合、export.cancel。上書きは overwrite: true）、transport.record(D)、audio.get_devices（変更は MyDAW の設定画面で行う）。書き出し中は変更のコマンドとトランスポートを BUSY にする。第 6 段階（`AnalyzeViewCommands.swift`、`AudioAnalysis.swift`）：analyze.file / analyze.clip（サンプルピーク、RMS、統合ラウドネス LUFS（BS.1770-4 のゲート）、短期最大、ラウドネスレンジ、無音区間。1 kHz の正弦波で単体確認済み）、view.open_piano_roll / show_panel / zoom / screenshot（自分のウインドウを PNG に）、midiclip.export_smf（フォーマット 0、テンポと拍子入り。MyDAW の読み込み処理で読み戻して確認済み）。作らなかったもの：project.new / open / close / save_as（ダイアログやサンプルレートの再起動と絡むため）、audio.set_devices、events.*、analyze.mix（export.mix → analyze.file で同じことができる）、True Peak。
- 2026-12-21：AI がプリセットを短時間で選べるように、plugin.list_presets の結果に「guide」（各プリセットの音の特徴のリスト）を付けた。中身は `~/Documents/MyDAW/AIGuides/<プラグイン名（「メーカー: 」を除く）>.md` で、プラグイン側が入れる（MyDAW は持たない）。mydaw_describe に「list_presets → load_preset。guide があればそこから選び、ファイルやほかのプロジェクトを探さない」と追記。きっかけ：内蔵チャットが MyPoly-10 の Brass を探すのに、空の一覧からバンクのバックアップや別プロジェクトの状態データまで掘っていた。build 4.2.20261221.1152。
- 2026-12-21：MySamplePlayer（セットとバリエーションをプリセットとして出す）と MyDrums（プリセットは無く、ノート番号の割り当てを guide に）にも guide を用意。mydaw_describe に「初めて使う楽器（特にドラム）にノートを書く前に plugin.list_presets を呼ぶ。guide にノートの割り当てや音域がある」と追記。build 4.2.20261221.1203。

## 12. テスト

- **コマンドごとの往復テスト**：mydawctl のスクリプトで、変更 → `project.get_state` → 期待値の比較 → `edit.undo` → 元に戻ったかの比較。
- **保存の往復**：外部操作で作ったプロジェクトを保存して開き直し、状態が同じか。
- **同時操作**：再生中にミキサーとノートを連続で変更しても、音が途切れず、エンジンの例外（保留された接続など）が出ないか。
- **乱暴な入力**：存在しない参照、範囲外の値、壊れた JSON、途中で切れた接続で異常終了しないか。
