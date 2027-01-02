# MyDAW ソースコード仕様書（v6.2）

> 対象バージョン: **6.2**（2027-01-01 時点）／ 英語版: [SOURCE_SPECIFICATION_en.md](SOURCE_SPECIFICATION_en.md)
> システム全体の構成・信号経路・設計判断: [PROJECT_ANALYSIS_jp.md](PROJECT_ANALYSIS_jp.md)

本書は `Sources/` と `VST3Host/` の各ファイル（MyPlugIn からコピーした `Sources/BuiltIn` の内蔵エフェクトは 3 章で概要のみ）について、責務、型、主要なプロパティとメソッドの契約、スレッド上の前提、副作用を記載します。private なメソッドは、処理の流れを理解するのに必要なものだけを掲載します。

---

## 0. 表記と共通の前提

- **@MainActor**: `ProjectState`、`AudioEngineManager`、`AudioTrack`、`AudioClip`、`FXChannel` と全 View はメインスレッドで動作します。
- **リアルタイム（RT）**: オーディオ描画スレッドで実行されるコード。メモリ確保・ロック待ち・Objective-C メッセージ送信を避けます。
- **音量**: 内部値は線形ゲイン（1.0 = 0 dB）。上限は `MixerGain.maximum`（+6 dB ≒ 1.995）。
- **PAN**: -1.0（左）〜 +1.0（右）。
- **GUI 文字列**: 英語の文言をキーとし、`Resources/{en,ja}.lproj/Localizable.strings` で表示する。SwiftUI のリテラルは自動で翻訳対象、変数や AppKit に渡す文字列は `String(localized:)` で包む。
- **時刻**: タイムライン上の秒（`Double`）。再生スケジュールは AVAudioTime（hostTime またはサンプル時刻）。MIDI の位置はティック（`Int`、1 拍 = 960、V4.0）で持ち、秒へはそのときのテンポで直す。

---

## 1. アプリケーション

### `Sources/MyDAWApp.swift`

#### `MyDAWApp: App`（`@main`）
- **`init()`**: 最初に `raiseOpenFileLimit()` で同時に開けるファイル数の上限（RLIMIT_NOFILE の soft 値、既定 256）を `kern.maxfilesperproc` と hard 値の範囲で最大 65,536 まで上げる（再生用にクリップごとに WAV を開いたままにするため、クリップが数百になると上限を超え、AppKit がメニューの部品を読めずにクラッシュした）。次に `PluginManager.runVST3ScanChildIfRequested()` を呼ぶ。起動引数に `--scan-vst3 <path>` があれば VST3 を列挙して JSON を標準出力へ書き、`exit(0)` する（子プロセスモード）。通常起動時はマイク権限を要求する。
- **`body`**: `WindowGroup` に `MainDAWView` を置き、メニューを構成する。ウィンドウは `.hiddenTitleBar`（タイトルバーは透明で、内容がその下に広がる）と `.windowResizability(.contentMinSize)`（内容の最小サイズより小さくできない）。`.handlesExternalEvents(matching: [])` で、Finder から開いたファイルごとに SwiftUI が新しいウィンドウを作るのを防ぐ。
- **Finder から開く**: Info.plist の `CFBundleDocumentTypes`／`UTExportedTypeDeclarations` で `.mydaw`（`com.tokada.mydaw.project`、`public.data`／`public.content` に準拠。`public.json` にすると Finder が中身のテキストをサムネイルにしてアイコンが出ない）を宣言し、`MyDAWApplicationDelegate.application(_:open:)` が受け取る（複数なら最後の 1 つ）。ウィンドウの `onAppear` で `openProjectFile` が設定されるまでは `pendingProjectURL` に保持し、設定後に `ProjectState.openProjectFile(_:)` を呼ぶ。`build.sh` は署名後に `lsregister -f` でビルドを LaunchServices に登録する。書類のアイコンは `DocumentIcon.icns`（`scripts/make-document-icon.swift` が `AppIcon.iconset` から、折り返し付きの白い書類の中央にアプリアイコンを角丸で描いて作る。アプリアイコンを変えたら再実行する）。
  - About（バージョン表示。Info.plist が無い場合の既定値は `3.1`）
  - File: New Project…（⌘N）、Open Project…（⌘O）、Save Project…（⌘S）、Save Project As…（⇧⌘S）、区切り線、Export Master Mix…、区切り線、Optimize Recordings to Minimum Size、Move Unused Recordings to Unused Folder
  - Edit: Undo Clip Edit（⌘Z）、Redo Clip Edit（⇧⌘Z／⌘Y）
  - Help: MyDAW Help（⌘?）。`AppLanguage.current` に応じて アプリの Resources にある `OperationManual_{jp,en}.pdf`（`scripts/build.sh` がコピー）を `NSWorkspace.open` で開く。開けないときは `https://github.com/ToshiSoftware/MyDAW/releases/latest/download/OperationManual_{jp,en}.pdf`（最新の Release に添付した PDF をブラウザがダウンロードする）
- **内蔵エフェクト**: `init()` は（VST3 スキャン子プロセスの判定の後、プラグインの検出やプロジェクトの読み込みより前に）`BuiltInPlugins.registration` を評価し、内蔵エフェクトを AU として先に登録する。
- **`requestAudioPermissions()`**: OS バージョンに応じてマイク権限 API を呼ぶ。

#### `MyDAWApplicationDelegate: NSApplicationDelegate`
- 最後のウィンドウを閉じてもアプリを終了しない。
- **`applicationShouldTerminate`**: `confirmQuit`（`ProjectState.confirmQuit()`）を呼び、キャンセルまたは保存失敗なら `.terminateCancel` を返す。終了メニュー・⌘Q・ウィンドウを閉じる操作のすべてがここを通る（`relaunch()` は確認済みのためスキップ）。
- **`applicationWillTerminate`**: まず `endSession` で異常終了の検知用の記録を消し（V5.5）、`shutdownAudioEngine` を呼び、`AudioEngineManager.shutdown()` を実行する（VST3 モジュールの正しい解放と、macOS 既定入出力デバイスの復元に必須）。

---

## 2. モデル（`Sources/Models`）

### `AudioTrack.swift`

#### `MixerGain`
全フェーダー・Send 共通のゲイン定数。`unity = 1.0`、`maximum = 10^(6/20)`（+6 dB）。

#### `ChannelMode: String, Codable, CaseIterable`
`.mono`（1ch）／`.stereo`（2ch）。`channelCount` を返す。

#### `AudioTrack: ObservableObject`（@MainActor）
| プロパティ | 内容 |
| --- | --- |
| `id`, `name`, `color` | 識別子、表示名、トラック色 |
| `channelMode`, `inputChannelIndex` | 録音チャンネル数と入力の先頭チャンネル（0 起点）。`channelMode` は再生にも使われ、モノラルのトラックではステレオのクリップをモノラル化します（`MonoDownmixAudioUnit`）。ファイルは書き換えません |
| `isRecordArmed`, `isInputMonitoring` | 録音待機（R）、インプットモニター（I） |
| `isMuted`, `isSoloed`, `volume`, `pan` | ミキサー値（`isMuted`／`isSoloed` はトラック自身のボタンの状態） |
| `folderID` | 所属するフォルダ（v2.1。`ProjectState` だけが設定する） |
| `isMutedByFolder`, `isSoloedByFolder` | フォルダの M／S で有効になっている間 true（v2.1。`applyFolderStates()` が設定） |
| `effectiveMuted`, `effectiveSoloed` | 音に効くミュート／ソロ＝トラック自身 OR フォルダ（エンジンの `audibility` が使う） |
| `trackHeight` | レーンの高さ（標準 170pt = `AudioTrack.defaultTrackHeight`。表示は × `trackHeightScale`） |
| `clips` | クリップ配列。**配列順がレイヤー順**（後ろほど上） |
| `selectedClipIDs` | 選択中のクリップ（集合）。`selectedClipId` は先頭の選択クリップを返し、設定するとそのクリップだけを選ぶ互換用の計算プロパティ |
| `plugins`, `fxSends` | インサートと FX 送り |
| `meter`（`TrackMeter`）、`currentInputPeak`, `currentOutputPeak`, `outputStereoPeak` | メーター値。値は別オブジェクト `TrackMeter` が持ち（`update(inputPeak:outputPeak:)` は変化したときだけ通知）、30 Hz の更新でトラックを監視する全ビュー（ヘッダ・波形レーン・ミキサー）が再描画されないようにしている。表示はメーター専用のサブビュー（`TrackHeaderMeter`、`TrackFaderColumn`）だけが `meter` を監視する。3 つのプロパティは読み取り専用 |

- `clips` の変更時、各クリップの `objectWillChange` をトラックへ中継する（下のクリップの重なり表示を更新するため）。
- **`addClip(startTime:fileURL:)`**、**`moveClip(id:to:)`**、**`deleteClip(id:removeFile:)`**（他から参照されないファイルのみ削除）、**`duplicateClip(id:)`**（直後に複製）、**`splitClip(id:at:)`**（左右が `minimumDuration` 未満の分割は拒否）、**`removeClipForTransfer(id:)`**、**`restoreClip(_:)`**、**`insertClip(_:below:)`**（指定クリップの直下のレイヤーへ挿入）、**`replaceClips(_:)`**（選択は残ったクリップに絞る）。
- **範囲編集**: **`clipPieces(from:to:)`**（範囲部分の複製列）、**`removeAudio(from:to:)`**（範囲内を削除し、跨ぐクリップは前後に分割）、**`cropAudio(from:to:)`**（範囲内だけ残す）、**`splitAudio(at:)`**（指定時刻で分割）。いずれもレイヤー順を保って組み替え、変更があれば true を返す。
- **`insertPlugin(_:)`／`removePlugin(id:)`／`movePlugin(id:before:)`**: インサートの編集。

### `AudioClip.swift`

#### `AudioClip: ObservableObject`（@MainActor）
タイムライン上の配置（`startTime`、`duration`）と WAV 内の再生範囲（`sourceStartTime`）を保持する非破壊クリップ。
- 追加の属性: `gainDB`（−∞〜+36。`setGainDB` は `silenceGainDB`（−72）以下を −∞ に、`maximumGainDB`（36）で上限。JSON には −∞ を書けないため `ClipDocument` は −144 で保存し、読み込みで −∞ に戻る）、`isMuted`、`fadeInDuration`／`fadeOutDuration`、`fadeInCurve`／`fadeOutCurve`（`FadeCurve`、既定 `.auto`）、`sampleRate`、`originalDuration`（ファイル全長）、`waveformCache`。
- **`loadMetadata()`**: ファイルのサンプルレートと長さを読み、波形ピークの非同期読込を開始する。`duration` は利用可能な範囲に制限。
- **`gainDB` の −∞ についての注意**: 無音は本当の `-infinity` で持つ（倍率 `pow(10, gainDB / 20)` がちょうど 0 になる）。この値を使うコードを足すときは次を守る：(1) JSON などへ直接書かない（`JSONEncoder` が例外を投げて保存に失敗する。`ClipDocument` のように有限値に置き換える）、(2) 整数へ変換しない（実行時エラーで停止する）、(3) 0 を掛ける・無限大と足し引きするなど NaN になる計算をしない（ドラッグのように、計算の起点が −∞ のときは `silenceGainDB` から始める）。表示は `isFinite` で分けて「-∞ dB」とする。
- **`setTrim(startTime:sourceStartTime:duration:)`**: 最短は `AudioClip.minimumDuration`（0.0001 秒）。
- **`setFadeInDuration`／`setFadeOutDuration`**: 0〜`duration` に制限。
- **`duplicate(at:)`**: 同じファイルを参照する複製（フェードとカーブも複製）。
- **`piece(from:to:)`**: タイムライン上の区間に当たる部分を新しいクリップとして返す（`AudioClip.minimumDuration` 0.1 ms 未満は nil。選択範囲の最短も同じ）。フェードとカーブは元のクリップと共有する端だけ引き継ぐ。

### `ClipLayering.swift`

クリップの重なりとフェードカーブを扱う純粋関数群。再生（`TrackRenderer`）と表示（`WaveformLaneView`、`WaveformCanvas`）が共有します。波形の点ごと・サンプルごとに評価するゲインは `ClipLayering.Envelope`（カーブの解決、重なる上のクリップの抽出、区間分けを一度だけ行い、plain／hidden の区間は計算せずに 1／0 を返す。`gain(_:clip:at:)` と同じ値）を使う。毎回すべてを調べていた頃は、フェード付きクリップの多いトラックの描画 1 回に 100 ms 以上かかった。

#### `FadeCurve: Codable, Equatable`（v1.6 新規）
| ケース | 内容 |
| --- | --- |
| `.auto` | 下のクリップの音と重なるときは等パワー、無音に対しては直線（`resolved(crossfade:)` で具体化） |
| `.equalPower` | sin の 1/4 周期（クロスフェードで音量感が一定） |
| `.bend(midpoint:)` | 中間点の音量 m（0.05〜0.95）を通るべき乗曲線 r^p（p = log m / log 0.5）。`linear` は m = 0.5 |

`value(_:)`（進行度 r → ゲイン）、`midpointGain`、`withMidpoint(_:)`（-3 dB と -6 dB 付近で等パワー・直線に吸着）、`title`（ツールチップ用の名前）。

#### `ClipLayerSpan`
1 クリップ分の `id`、`start`、`end`、`fadeIn`、`fadeOut`、`isMuted`、`fadeInCurve`、`fadeOutCurve`（レイヤー順に並べる）。

#### `ClipLayering`
| API | 内容 |
| --- | --- |
| `spans(for: [AudioClip])` | クリップ配列からスパン列を作る（実際に再生可能な長さで `end` を計算） |
| `gain(_:clip:at:)` | 時刻 t におけるクリップの最終エンベロープ = 自身のフェード × 上位クリップの透過率の積 |
| `segments(_:clip:)` | クリップを `.plain`（無加工）／`.hidden`（上位に完全に隠れる）／`.shaped`（エンベロープ必要）の区間へ分割 |
| `isEdgeCovered(_:clip:atStart:)` | クリップの端が上位クリップに覆われているか |
| `isFadeLocked(_:clip:atStart:duration:)` | フェードを操作できないか。端が覆われていて、フェードが 0 か全体が隠れているとき。一部でも見えていれば操作できる |
| `curveHandleProgress(_:clip:atStart:duration:)` | フェードカーブのハンドルを置く位置（0〜1）。ふつうは中央。中央が覆われているときは、見えている部分の真ん中 |
| `resolvedCurve(_:clip:atStart:)` | 描画用に `.auto` を具体化したフェードカーブ |
| `envelope(_:clip:)` | クリップ先頭からの秒数 → 最終ゲインの関数。フェードも重なりもなければ nil（波形の振幅表示に使用） |

- 上位クリップの透過率: フェード区間の進行度 r に対し、上位のフェードカーブを時間反転した `curve(1 − r)`（等パワーなら `cos(πr/2)`、直線なら `1 − r`）。
- フェードの形状: `FadeCurve` による。`.auto` はそのフェード区間に下位クリップの音があれば等パワー、なければ直線。
- ミュートされたクリップは他を覆わない。

### `FXChannel.swift`

#### `FXChannel: ObservableObject`
`id`、`name`（既定 "FX n"。n は既存の "FX 数字" の最大値 + 1）、`volume`、`pan`、`isMuted`、`isSoloed`、`plugins`、`color`、`currentOutputPeak`、`outputStereoPeak`。`insertPlugin`／`removePlugin`／`movePlugin`。

#### `FXSend: Codable`
`id`、`fxChannelID`、`level`（線形ゲイン）、`enabled`。

### `StereoPeak.swift`
L/R のピーク値。`init(buffer:)` は PCM バッファから各チャンネルの最大絶対値を計算（モノラルは両側に同じ値）。`merged(with:)`、`falling(to:by:)`（アタック即時・指数減衰。-100 dB 未満は 0 にして、無音時に値が変わり続けないようにする）、`maximum`。

### `WaveformCache.swift`
- 2 段階のピークを持つ。どちらも区間の本当の最小・最大（0 を含めない。拡大時に波のその部分の位置に描かれる）。粗い段階は `PeakPoint` の列を合成（`peaks`）とチャンネル別（`channelPeaks`）で、512 サンプル／ピーク。細かい段階は `CompactPeak` の列（`fineCombinedPeaks`、`fineChannelPeaks`、`finePeaks(for:)`）で、`fineSamplesPerPeak` = 64 サンプル／ピークを Int16 の最小・最大（4 バイト）で持つ（モノラルのファイルでは合成の列がチャンネルの列と記憶域を共有）。細かい段階は 48 kHz・800 px/秒でほぼ 1pt に 1 点。録音中のテイクは粗い段階（ライブピーク）だけ。
- **サンプルそのもの**: `requestSamples(_:)` が `sampleWindow`（`SampleWindow`：開始フレーム、チャンネル別と平均のサンプル）を指定のフレーム範囲を覆うようにし、前後に同じ長さを足して裏で読む。描画のたびに呼んでよい（すでにある範囲・読み込み中の範囲は読み直さない。1 回は 48 kHz で最大 4 秒分なので、全体を描く波形がファイルを丸ごと読むことはない。新しい要求や `loadPeaks`／`clear` は古い読み込みを無効にする）。
- **`loadPeaks(from:)`**: `Task.detached` でファイルを読み、結果をメインスレッドで公開。1 回の走査で 2 段階とも作る（粗いピーク 1 点は細かいピーク 8 点から）。ピークはファイル単位で共有する（キーはパス・サイズ・更新日時・`samplesPerPeak`）。読み込み済みならすぐ反映し、読み込み中なら完了を待つキャッシュの一覧に加わるので、分割したクリップが同じファイルを何度も読むことはない。
- **`appendLivePeaks`／`appendLiveChannelPeaks`**: 録音中のライブ波形追加。

### `ProjectDocument.swift`（`.mydaw` JSON）
| 型 | 主な内容 |
| --- | --- |
| `ProjectDocument` | `version`（8。途中のテンポ・拍子の変更か、伸縮の情報を持つクリップがあれば 9、ピッチを変えたクリップがあれば 10、ARA の編集があれば 11）、ズーム、スクロール、プレイヘッド、曲の先頭の BPM と拍子、`tempoMap`（途中の変更。なければ書かない、V6.0）、`araEdits`（クリップが参照する ARA の編集データ。なければ書かない、V6.1）、メトロノーム、マスター音量、表示倍率、トラック、フォルダ（`folders`、v2.1）、FX、マスタープラグイン、プラグイン状態、パンチ範囲、曲の範囲、マスター書き出しの設定（ファイル名・形式・保存先）、サンプルレート、自動保存だけが持つ `autosaveOf`（V5.5） |
| `TrackDocument` | 名前、チャンネル、入力、R/M/S、**I（`isInputMonitoring`）**、音量、パン、高さ、色、所属フォルダ（`folderID`、v2.1）、クリップ、プラグイン、Send |
| `TrackFolderDocument` | フォルダの ID・名前・色・開閉（`isOpen`）・M／S と、トラックとフォルダを合わせた行の中の位置 `position`。`makeFolder()` で `TrackFolder` に戻す。読み込みでは位置の小さい順にトラック列へ差し込む |
| `ClipDocument` | ID、開始位置、ソース位置、長さ、元の長さ、ゲイン、ミュート、フェード、フェードカーブ（`fadeInCurve`／`fadeOutCurve`、読めない場合は `.auto`）、ファイルパス（プロジェクトからの相対） |
| `FXChannelDocument` | FX の名前・音量・パン・ミュート・ソロ・色・プラグイン（古いプロジェクトではミュート・ソロは OFF） |
| `PluginStateDocument` | `pluginID`、`stateData`、`format`（AU は plist、VST3 は `"vst3-state"`） |
| `PunchRangeDocument` | `startBeat`、`endBeat`、`enabled`（パンチ）、`repeats`（リピート再生、V6.1。省略可。`enabled` と同時に ON にはならない） |
| `SongRangeDocument` | 曲の開始・終了フラグ。`startBeat`、`endBeat`（どちらも省略可） |
| `ProjectDocument.masterExportFileName` | マスター書き出しで最後に使ったファイル名（拡張子付き、省略可）。ダイアログには拡張子を除いて表示。無ければ `<プロジェクト名>_Master_Mix` |
| `ProjectDocument.masterExportSettings` | （v2.2）マスター書き出しで最後に使った `ExportSettings`（省略可。最初の書き出しまでは無く、そのときダイアログはハードウェアのレートが 44.1／48／96 kHz ならそれで始まる） |
| `ProjectDocument.sampleRate` | （v3.1）プロジェクトのサンプルレート（省略可。無ければ今のレートで開き、次の保存で記録）。保存時は `AudioEngineManager.deviceSampleRate` |
| `ProjectDocument.masterExportFolderPath` | （v2.2）書き出し先フォルダ（省略可。nil はプロジェクトのフォルダ）。プロジェクトのフォルダ内なら相対パス、フォルダ自体は `.`、外なら絶対パス。存在しないフォルダはプロジェクトのフォルダに戻す |
| `ColorDocument` | RGBA |

全デコーダは `decodeIfPresent` で欠落項目に既定値を補い、旧バージョンのファイルを読み込めます。

### `ProjectState.swift`

`ProjectState: ObservableObject`（@MainActor）は UI とエンジンの間の Facade です。

- **公開状態**: `rows`（トラックとフォルダの行。並びの唯一の正。v2.1）、`tracks`（`rows` のトラックだけ。`rows` の `didSet` で更新）、`mixerScrollRequests`（「ミキサーに表示」の行 ID を送る `PassthroughSubject`）、`fxChannels`、`masterPlugins`、`selectedTrackId`、`pixelsPerSecond` と `trackHeightScale`（値は別オブジェクト `timelineGeometry`（`TimelineGeometry`）が持つ。操作のたびに ProjectState 全体を通知するとミキサーを含む全画面が再描画されるため。タイムラインの部品（`ArrangerView`、ルーラーの各部品、`WaveformLaneView`、`AudioClipView`、`TrackHeaderView`、`TransportBarView`）だけが環境オブジェクトとして監視する）。`pixelsPerSecond`（5〜800、`minimumPixelsPerSecond`／`maximumPixelsPerSecond`。スライダーは対数）、`timelineScrollTime`（値は別オブジェクト `timelineScroll`（`TimelineScrollPosition`）が持つ。スクロールのたびに ProjectState 全体を通知すると全トラックのヘッダとレーンが再描画されるため。ルーラーのずらし（`TimelineScrollOffset`）と横スクロールバー（`TimelineScrollBar`）だけが監視し、トラック側は、値が変わった直後に `TimelineScrollPosition.onChange`（ArrangerView が登録する `followScrollTime`）が同期的にスクロールするので、ルーラーと同じフレームで動く）、`punchRange`、`showsBeats`、`snapToGrid`（UserDefaults 保存）、`autoScrollEnabled`（UserDefaults `MyDAW.autoScroll`）、`waveformVerticalScale`（1〜256、`maximumWaveformVerticalScale`。スライダーは対数。はみ出す波形は `WaveformCanvas` がレーン内に収める）、`trackHeightScale`（`TrackHeaderView.minimumRowHeight` 56pt ÷ 170 ≒ 0.33 〜 3。スライダーと ⌥＋ホイールは `setTrackHeightScale` 経由で、全トラックの `trackHeight` を標準値に戻してから倍率を設定）、`timeSelection`（範囲選択）、`marqueeRect`（枠選択中の矩形）、`clipboard`、書き出しダイアログ状態、起動ログ、`pluginManager`、`audioEngine`、`deviceManager`。
- **初期化**: デバイスとバッファサイズをエンジンへ適用、ピーク通知を購読、既定トラック 2 本を作成、プラグイン検出を開始。
- **トラック**: `addTrack`（カレントの下。位置は `newTrackPlace()`、追加は `insertNewTrack(name:mode:isArmed:at:)`。フォルダ内ならフォルダの色、閉じたフォルダなら開く）、`deleteTrack`（UI からは確認ダイアログ付きの `confirmDeleteTrack` 経由）、並べ替えとフォルダは `ProjectState+Folders.swift`、`toggleRecordArm`、`toggleInputMonitoring`、`toggleMute`／`toggleSolo`（フォルダで有効になっている間は何もしない）、`setInputRouting(for:channelMode:inputChannelIndex:)`（変更後に即エンジン同期）。
- **クリップ**: `selectClip`（そのクリップだけを選択し、範囲選択を解除）、`moveClip`（トラック間移動）、`deleteSelectedClip`（範囲選択があれば範囲内を削除、なければ選択クリップすべてを削除）、`splitSelectedClip`／`splitClip`、ドラッグプレビュー（`ClipDragPreview`：移動中のクリップ ID の集合、縦の移動量、移動先までのトラック数。`beginClipDragPreview()`／`updateClipDragPreview(verticalOffset:trackDelta:)`／`endClipDragPreview()`。移動先がないクリップがあるときトラック数は 0）。選択・範囲・クリップボード・まとめて移動は `ProjectState+Editing.swift`。
- **UNDO/REDO**: `beginClipEdit()` で編集前スナップショット（クリップの位置・範囲・ゲイン・ミュート・フェードとカーブ・ファイル、各トラックの選択）を取り、`endClipEdit()` で履歴に積む。クリップが変わっていなければ積まない（ハンドルをクリックしただけの場合など）。`undo()`／`redo()` は再生・録音中と、録音停止後にテイクが確定するまで（`isRecordingLocked`）は無効。録音（エンジンがテイクを加える直前の `onRecordingWillAddTakes`）と WAV の取り込みも、それぞれ 1 手順として積む。スナップショットの後に追加したトラックは、復元で空にせずそのまま残す。
- **パンチ**: `setPunchRange`、`setPunchStartBeat`、`setPunchEndBeat`、`setPunchEnabled`。
- **リピート再生**（V6.1）: 範囲はパンチと兼用。`setRepeatEnabled`（ON にするとパンチを OFF）、`useTimeSelection(repeating:)`（範囲選択をリピートかパンチの範囲にする。スナップが ON なら `widenedToGrid` で拍まで広げる）。どちらも `AudioEngineManager.setRepeatRange(_:entering:)` へ渡す。
- **録音時のロールバック**: `recordRollbackEnabled`（UserDefaults `MyDAW.recordRollback`）と `recordRollbackBars`（`MyDAW.recordRollbackBars`、初期値 2、`recordRollbackBarsRange` 1...16）。`toggleTransport` が「小節数 × 4 × 1 拍の秒数」（OFF なら 0）をエンジンの `recordRollbackDuration` に渡す。
- **未使用の録音ファイル**: `moveUnusedRecordings()`（ファイルメニュー。`canMoveUnusedRecordings` はプロジェクトが開いていて、停止中で、録音の確定処理中でないこと）。まず保存の確認（プロジェクトを保存して実行／キャンセル）を出して保存し、そのあと Recordings 直下の WAV のうち、クリップとクリップボードのどちらからも参照されていないものを `Recordings/Unused` へ移動し（同名は番号付き）、NSAlert で一覧を表示します。同じフォルダーのほかの `.mydaw`（`clipPathsOfOtherProjects()` で `ProjectDocument` をデコード）のクリップも使用中として扱い、読めないファイルがあれば何も移動せずにエラーを表示します。移動したファイルが Undo／Redo のスナップショットに含まれていた場合は、両方の履歴を消去します。
- **録音ファイルの最適化**: `optimizeRecordings()`（ファイルメニュー。`canOptimizeRecordings` は `canMoveUnusedRecordings` と同じ）。同じフォルダーにほかの `.mydaw` があれば（`otherProjectFileNames()`）、Recordings を共有しているため何もせずに警告します。確認（実行／キャンセル。アクセサリにチェックボックス 3 つ — サンプリング周波数、ビット数、CH 数。毎回すべて ON から始まる — と、アップコンバートしない旨の注記）のあと保存し、全トラックのクリップについて、`ClipAudioProcessing.extractDecision()`（`.nothing`／`.keep`／`.extract(ExtractPlan)`）で、元ファイルの再生範囲（`sourceStartTime` の切り捨て〜終端の切り上げのフレーム）、チャンネル数（モノラルトラックは 1、ステレオトラックは元ファイルの数で最大 2）、サンプルレート（`hardwareSampleRate` より高いときだけ下げる）、ビット数（24-bit 以下の整数はそのまま、それ以外は 24-bit 整数）を決めます。チェックを外した項目（`reducesSampleRate`／`reducesBitDepth`／`reducesChannels`）は元ファイルの値を保ちます（ビット数は浮動小数点も含めて元の形式のまま。`writeExtract` の `isFloat`）。どの項目もアップコンバートはしません。これらが元ファイルと同じでファイル全体を使うクリップはそのまま残し、ほかは `RecordingExtract`（元ファイル・範囲・チャンネル数が同じなら共有）ごとに `ClipAudioProcessing.writeExtract()` で `Optimized_NNN.wav` を書きます。モノラル化は再生と同じ (L+R)/2、SRC は `AVAudioConverter`（品質 max）。書き込みはバックグラウンドで行い、キャンセルできる進捗パネル（`RecordingOptimizeProgress`、`NSApp.runModal`）を表示します。失敗・キャンセル時は書いたファイルをすべて消して何も変えません。成功したら各クリップの `sourceStartTime` を 1 サンプル未満の端数にしてファイルを差し替え、Undo／Redo とクリップボードを消去し、`syncTracks` して保存します。そのあと、使われなくなった元ファイル（Recordings 直下のもの）を `moveToUnusedFolder()` で `Recordings/Unused` へ移動し、生成数と処理前後の合計サイズを表示します。
- **開始・終了フラグ**: `songRange`（変更時にエンジンの `songEndTime` を更新）、`songStartTime`／`songEndTime`（秒）、`setSongStart(time:)`／`setSongEnd(time:)`（nil で削除。`minimumSongLengthBeats` 以上離す）、`canPlaceSongStart(at:)`／`canPlaceSongEnd(at:)`。`toggleTransport(recordArmedTracks:)` はパンチ範囲・ロールバック・終了位置をエンジンに渡して再生／録音を開始・一時停止します（再生・録音ボタン、Space、R から）。`rewindToSongStart()` は開始フラグへ、フラグ上かそれより前なら 0 へ戻ります。エンジンの `onReachSongEnd` から `stop(tracks:)` を呼びます。
- **プラグイン**: トラック用 `insertPlugin(_:into:)`／`removePlugin(_:from:)`／`togglePlugin(_:on:)`、FX 用 `…intoFX:`／`…fromFX:`／`…onFX:`、マスター用 `insertMasterPlugin`／`removeMasterPlugin`／`toggleMasterPlugin`、`openPluginUI`。
- **プラグインの移動とコピー**（v3.0。`movePlugin`／`moveMasterPlugin` を置き換え）: `dropPlugin(_:before:on:)` は、ドラッグされたプラグインの ID、その前に入れるプラグイン（nil は末尾）、落とした先の `PluginChain`（`.track(UUID)`、`.fx(UUID)`、`.master`）を受け取る。`pluginChain(containing:)` で元のチェーンを探し、同じチェーンなら移動、別のチェーンなら `audioEngine.copyPluginStates([元: コピー])` の後に `newInstance()` のコピーを挿入して元は残す。最後に `setPlugins(_:on:)` と `syncTracks`。再生中・録音中は何もしない。
- **FX**: `addFXChannel()`（名前は既存の "FX 数字" の最大値 + 1、色は最初の FX と同じ）、`renameFXChannel(id:to:)`（空欄は無視）、`removeFXChannel(id:)`（UI からは `confirmRemoveFXChannel(id:)` 経由。確認は NSAlert で、Return／Esc はキャンセル側）、`setSend(trackID:fxChannelID:level:)`。
- **ファイル**: `createNewProject`（NSSavePanel で保存先と名前を指定。`canCreateDirectories`、展開表示、拡張子 `.mydaw`。選んだフォルダーに `.mydaw` と `Recordings/` を作成）、`loadProject`（NSOpenPanel で `.mydaw` ファイルを選び、その親フォルダーをプロジェクトフォルダーとする）。両パネルの初期位置は直前のプロジェクトのフォルダーの 1 つ上（`projectPanelStartDirectory`）。`openRecentProject(_:)`（ファイルの存在を確認し、そのフォルダーで `loadProject(from:projectFolderURL:)`）、`saveProject`（書き込みに成功すると `RecentProjects.noteSaved`。`loadProject(from:)` は成功時に `noteOpened`）、`saveProjectAndShowConfirmation`、`openProjectFile(_:)`（Finder から開く。アプリを前面に出し、同じファイルが開いていれば何もしない。再生・録音中はエラー。プロジェクトが開いていれば保存／保存しない／キャンセルを確認してから `loadProject(from:projectFolderURL:)`）、`saveProjectAs()`（NSAlert のテキスト欄で名前だけを入力し、同じフォルダーの `<名前>.mydaw` へ保存して `currentProjectURL` を切り替える。空・「.」始まり・「/」「:」を含む名前は拒否、既存ファイルは置き換えを確認、失敗時は元の URL に戻す）、`importAudioFile(_:intoTrackId:)`（今のサンプルレートの 24-bit 整数 PCM ならそのままコピー、それ以外は `ClipAudioProcessing.writeConverted` で変換して `Recordings/` へ保存）、`locateClipFile`（サンプルレートが一致するファイルのみ）。
- **再起動**: `promptRestartForAudioSettings()`（デバイス・サンプルレート・言語の変更後に Save and Restart／Restart Without Saving を確認。Cancel は無い。保存に失敗したら再度確認）、`relaunch(projectURL:sampleRate:)`（オーディオを `shutdown(restoresDevices: false)` で止め、`/usr/bin/open -n` でプロジェクト・`--sample-rate`・元のデバイス設定・`--parent-pid` を引数に新しいプロセスを起動。新しいプロセスの分散通知 `com.tokada.MyDAW.relaunched` か 15 秒で終了。その間ウィンドウはクリックを受けない）、`notifyRelaunchingProcess()`（`MainDAWView` の初回 `onAppear` から。`--parent-pid` があれば 0.3 秒後に通知）。
- **プロジェクトのサンプルレート**: `launchArguments()` が起動引数の `.mydaw` と `--sample-rate`（無ければその `.mydaw` の `sampleRate`）を読み、`AudioEngineManager` の生成時に渡す。`loadProject(from:)` は読み込んだ直後に `prepareSampleRate(for:at:)` を呼び、保存されたレートが今のレートと違えば、デバイスが対応していれば（`supportsSampleRate`）そのレートで再起動して `false`（読み込み中止）、対応していなければ警告して今のレートで続ける。起動引数のプロジェクト（パスは合成済みの正規化で比較）は 1 回だけ再起動の対象外で、起動時に指定されたレートへの再起動もしない（デバイスが切り替わらないときのループ防止）。再起動を始めたあとは `isRelaunching` でプロジェクトの読み込みを止め、ローカルのイベントモニターでキーとクリックを捨て、エンジンは `shutdown()` 後の再生開始を拒否する（`isShutDown`）。
- **書き出し**: `beginMasterExportDialog`（保存パネルを出さず、ダイアログを直接開く）、`masterExportSettings`／`masterExportBaseName`／`masterExportFolder`（ダイアログの選択内容）、`chooseMasterExportFolder`（NSOpenPanel、フォルダのみ）、`exportMasterMix(startTime:endTime:)`、`cancelMasterExport`。`exportMasterMix` は名前を確認し（「別名で保存」と同じ規則。入力された .wav／.mp3 は除く）、形式の拡張子を付け、同名ファイルがあれば置き換えを確認してから、(1) `AudioEngineManager.exportMasterMix` でマスターを一時ファイル（`NSTemporaryDirectory` の 32-bit float CAF）へ取り込み（既定はオフライン、`rendersInRealTime` ならリアルタイム）、(2) 切り離したタスクで `ExportEncoder.encode` を実行する。`masterExportStage`（`.loadingInstruments`／`.capturing`／`.converting`）と `masterExportProgress`（0〜1）がダイアログの進捗バーに使われる。キャンセル・失敗時は書きかけの出力を削除し、一時ファイルは常に削除する。
- **表示**: `zoomIn`、`zoomOut`、`setPixelsPerSecond(_:)`（再生位置を基準）、`setPixelsPerSecond(_:anchorOffset:)`（ポインター位置を基準、ホイール・ピンチ用。どちらもスクロール時刻が変わらなくても `setScrollTimeAfterZoom` でトラックをスクロールする）、`minimumPixelsPerSecond`／`maximumPixelsPerSecond`（5／51200）、`snappedTimelineTime`（1 拍単位）。

### `ExportSettings.swift`（v2.2 新規）
マスター書き出しの形式（Codable。`ProjectDocument.masterExportSettings` に保存）: `format`（`.wav`／`.mp3`）、`sampleRate`（44.1／48／96 kHz。MP3 は MPEG-1 Layer III の上限により 44.1／48 kHz）、`wavBitDepth`（16／24）、`mp3Mode`（`.constant`／`.variable`）、`mp3Bitrate`（128／192／256／320 kbps）、`mp3VBRQuality`（V0／V2／V4）。初期値は WAV、48 kHz、24-bit、MP3 は固定 320 kbps、V0。`normalize()` は選択肢にない値を戻す（例: MP3 で 96 kHz → 48 kHz）。デコード時にも呼ぶ。

### `RecentProjects.swift`（v1.8 新規）
- **`RecentProject: Codable, Identifiable`**: `path`（`.mydaw` ファイルのパス。正規化済みで `id` を兼ねる）、`lastSavedAt`。派生値 `url`、`name`（拡張子を除いたファイル名）、`exists`。
- **`RecentProjects: ObservableObject`**（`shared`）: `entries` は新しい順で最大 `maxCount`（50）件。UserDefaults のキー `MyDAW.recentProjects` に JSON で保存。`noteSaved(_:)` は現在時刻で先頭へ、`noteOpened(_:)` はファイルの更新日時（＝最終保存）で先頭へ移動。`remove(_:)` で 1 件削除。ファイルが見つからない項目も残す（Google Drive がオフラインの場合があるため）。表示は灰色。

### `Autosave.swift`（V5.5 新規）
- **`AutosaveSettings`**: `intervalMinutes`（1〜60、初期値 5）、`fileCount`（5〜99、初期値 20）。UserDefaults の `MyDAW.autosaveIntervalMinutes`、`MyDAW.autosaveFileCount`。範囲外は端の値にする。
- **`AutosaveFiles`**: `write(_:projectName:in:date:keeping:)` は書き込んでから古いものを消す。`files(projectName:in:)` は名前の形式が完全に一致するものだけを古い順に返す。`source(of:)` は自動保存のファイルから元のプロジェクトの URL と日時を求める。名前は 200 バイトまでに縮め、全体は `autosaveOf` に持つ。プロジェクトフォルダーがなくなっていれば作らずに失敗する。
- **`AutosaveController`**（@MainActor）: `saveIfDue()`、`projectSaved(_:isNewlyOpened:)`。失敗は、次に成功するまで一度だけ知らせる。

### `SessionRecord.swift`（V5.5 新規）
- **`SessionRecord`**: プロセス ID と開始時刻、プロジェクトのパス、開いた日時、`activity`（`opening`／`stopped`／`playing`／`recording`）、`recoveredFrom`。
- **`SessionLog`**（@MainActor）: `begin`、`setActivity`、`setProject`、`end`、`abandonedRecord()`、`removeAbandoned()`。`opening` は、プラグインの読み込みが終わって 5 秒後まで続く（`ProjectState.updateSessionActivity`）。
- **`RecoveryPlan`**: 記録とファイルから、使う自動保存、手動保存の日時、使われていない録音、クラッシュレポート、標準のボタンを決める。
- **`RecoveryReport`**: 報告の `NSAlert` を作る。シートで表示し、表示中も終了できる（`preventsApplicationTerminationWhenModal = false`）。答えずに終了すると、次の起動でまた表示する。

### `AppLanguage.swift`（v1.6 新規）
GUI 言語（`english = "en"`／`japanese = "ja"`）。`displayName` は各言語自身の表記（English／日本語）。`current` は起動中のアプリが読み込んだ言語（`Bundle.main.preferredLocalizations`）。`select(_:)` はアプリの `AppleLanguages` 既定値に保存し、次回起動から反映。未選択時は macOS の優先言語（どちらでもなければ英語）。

### `ProjectState+Editing.swift`（v1.6 新規）

`ProjectState` の拡張。選択と編集操作をまとめます。

| 型／API | 内容 |
| --- | --- |
| `TimeSelection` | 範囲選択（`start`、`end`、上から順の `trackIDs`） |
| `ClipboardClip` | コピーしたクリップの値（ファイル、ソース位置、長さ、ゲイン、ミュート、フェードとカーブ、ブロック先頭からの時間とトラックのオフセット） |
| `hasSelection`、`canPaste` | 削除ボタンやメニューの有効判定 |
| `toggleClipSelection`、`selectAllClips`、`clearSelection` | クリップ選択の操作 |
| `rowTopY(for:)`、`trackTopY(for:)`、`trackID(atTimelineY:)` | `timelineScroll` 座標系での行の位置。`visibleRows`（閉じたフォルダのトラックを除く）で数え、フォルダの行の上では `trackID` は nil |
| `beginMarquee(at:additive:)`、`updateMarquee(from:to:)`、`endMarquee()` | 枠選択。矩形に触れるクリップを選択（additive なら既存選択に追加） |
| `beginTimeSelection`、`updateTimeSelection`、`endTimeSelection` | 範囲選択（時刻は拍にスナップ、トラックは隣接範囲） |
| `deleteTimeSelection`、`cropToTimeSelection`、`splitAtTimeSelection` | 範囲編集（1 回の UNDO 手順）。MIDI クリップも対象（V6.2。`AudioTrack` の `removeMIDI(in:)`、`cropMIDI(to:)`、`splitMIDI(atEdgesOf:)`、コピーは `midiPieces(in:)`。範囲は `ticks(of:)` でティックにし、クリップの端から 10 ティック未満の境目は端とみなす） |
| `deleteSelectedClips` | 選択クリップをまとめて削除 |
| `copySelection`、`cutSelection`、`paste()` | クリップボード。ペーストは再生位置と選択トラック基準（足りないトラックは最終トラックへ）。トラックのオフセットは `visibleTracks` で数え、選択トラックが隠れているときはその下で最初に見えるトラックから（`pasteBaseIndex(in:)`） |
| `menuTargets`、`selectForMenu`、`splittableMenuTargets` | 右クリックの対象: 右クリックしたクリップが選択に含まれていれば選択全体、そうでなければそのクリップ（`selectForMenu` で選択）。`splittableMenuTargets` はそのうち再生位置が内側にあるもの |
| `toggleMuteMenuTargets`、`duplicateMenuTargets`、`splitMenuTargets`、`deleteMenuTargets` | 右クリックの対象への処理。ミュートは 1 つでも未ミュートがあれば全ミュート、なければ全解除。複製は対象をかたまりのまま先頭を再生位置へ置き、複製を選択。分割は再生位置にかかる対象を分割し両側を選択。いずれも 1 回の UNDO 手順（ミュートを除く） |
| `normalizeClips`、`reverseClips` | 右クリックの対象（選択に含まれていれば選択全体）に対する処理。ノーマライズはファイル全体のピークで 0 dBFS になるゲインを設定、逆再生は `Reverse_<トラック名>_NNN.wav`（`RecordingFileName`）を作って差し替え、フェードの前後を入れ替える |
| `showStripSilence` / `applyStripSilence` / `cancelStripSilence`（SilenceStripping.swift） | 結果を画面で確かめながら行う無音部の切り取り。`showStripSilence` はメニューの対象クリップ（`groupedClips`。グループのクリップは、全部が無音の所を同じ位置で切る）から `SilencePreview` を作り、モーダルでない `SilenceStripWindow` を開く。`ClipLevels` は、波形の細かいピーク（64 サンプル単位）ごとの全チャンネルの絶対値の最大にクリップのゲインを掛けた値を持つ。`keptPieces` は、しきい値以下が最短の長さ以上続く区間を求め、切る端だけ音のある区間をフェードの長さぶん外へ広げる（フェードで埋まる無音は切らない。ピースは 20 ms 以上）。OK まではクリップを変えず、レーンには代わりに `SilencePreviewClipView` を描く。OK で `AudioTrack.replaceClip(id:with:)` により 1 回の取り消し単位で差し替える。元のクリップと共有する端は元のフェードを保ち、自動のフェードは付けない（`endClipEdit(keepingFadesOf:)`）。できたピースは選択される。別の編集・取り消し・プロジェクトを開く操作では、何も変えずに閉じる。最後に OK した値を UserDefaults の `MyDAW.stripSilenceThresholdDB`（既定 −72 dB、−90〜0）、`MyDAW.stripSilenceMinimumDuration`（既定 1 秒、0.05〜5）、`MyDAW.stripSilenceFadeMilliseconds`（既定 10、0〜500）、`MyDAW.stripSilenceFadeMidpoint`（既定 0.5）に保存する。音声ファイルは変更しない |
| `beginGroupDrag`、`updateGroupDrag(delta:)`、`endGroupDrag(trackDelta:)` | 選択クリップのまとめて移動（0 秒より前に出さない。トラック間は全クリップの移動先がある場合のみ＝`canMoveSelectedClips(trackDelta:)`。トラック数は `visibleTracks` で数える） |
| `layeringClips(for:)` | レーンの重なり計算に使うクリップ列。別トラックへのドラッグ中は、移動中のクリップを移動元から外し、移動先の最上位に加える |
| `duplicateSelectedClipsInPlace` | option ドラッグ開始時に、元の位置へ複製を残す（元の直下のレイヤー） |

### `TrackFolder.swift`（v2.1 新規）
| 型 | 内容 |
| --- | --- |
| `TrackFolder: ObservableObject`（@MainActor） | `id`、`name`、`color`、`isOpen`、`isMuted`、`isSoloed`、`isGroup`（V5.4。`isOpen` 以降は `ProjectState` からだけ変更）。`rowHeight`（28pt、縦の拡大に追従しない） |
| `ArrangerRow: Identifiable` | 行。`.track(AudioTrack)`／`.folder(TrackFolder)`。`id`、`track`、`folder` |
| `ArrangerLayout` | `headerWidth`（230）、`folderIndent`（18、フォルダの開閉ボタンの幅）、`headerColumnWidth`（248。フォルダの有無で波形エリアの幅が変わらないよう常にこの幅） |

### `ProjectState+InstrumentOutputs.swift`、`ProjectState+OutputRouting.swift`（V4.0 新規）

- **種類**: `TrackKind` に `.instrumentOutput`（音源の出力ごとの子チャンネル。`parentTrackID` と `outputBus` を持つ）と `.bus` を追加。どちらも `isMixerOnly` で、アレンジャーには出さない。
- **出力**: `setInstrumentOutput`、`setAllInstrumentOutputs`、`toggleOutputChannelsHidden`（親の `areOutputChannelsHidden`）。子チャンネルは親の直後の行に置く。音声は `AudioEngineManager.syncInstrumentOutputs` がつなぐ。
- **送り先**: `outputDestinationID`（nil は MASTER）。`outputDestinations` は循環になる候補を除く。`setOutputDestination`、`addBus`、`confirmDeleteBus`、`resetMissingOutputDestinations`。
- **エンジン**: 接続の変更はエンジン停止中に行う。子チャンネルと親のメインは遅延をそろえる（`trackAlignDelayNodes`、`instrumentMainDelayNodes`）。

### `ProjectState+Folders.swift`（v2.1 新規）

`ProjectState` の拡張。トラックとフォルダの並びを扱います。

| API | 内容 |
| --- | --- |
| `folders`、`folder(withID:)`、`tracks(in:)` | フォルダの一覧と検索、フォルダ内のトラック |
| `visibleRows`、`visibleTracks`、`isTrackVisible(_:)` | 閉じたフォルダのトラックを除いた行・トラック。アレンジャーはこれだけを描く |
| `rowHeight(_:)` | 行の表示の高さ（トラックは `TrackHeaderView.rowHeight(for:scale:)`＝`trackHeight × trackHeightScale`、ただし最小 28pt、フォルダは `TrackFolder.rowHeight`） |
| `rowsDidChange()` | `rows` の `didSet`。フォルダのブロック（ヘッダ直後の連続した行）の外にあるトラックの `folderID` を外し、`tracks` を更新する |
| `applyFolderStates()` | フォルダの M／S を各トラックの `isMutedByFolder`／`isSoloedByFolder` に反映。変化があれば true |
| `newTrackPlace()` | 「＋」のトラックの位置：カレントの下（そのフォルダ内）。閉じたフォルダならその末尾。カレントがなければ末尾 |
| `addFolder()` | カレントの上（カレントがフォルダ内ならそのフォルダの上）に空のフォルダ。名前 "Folder n"（翻訳あり） |
| `addTrack(above:)`、`addFolder(above:)` | ヘッダの右クリックメニューから。クリックした行の上（フォルダの行ではトラックをフォルダの先頭へ）。フォルダ内のトラックの上にはフォルダを作らない |
| `duplicateTrack(id:)`、`duplicateFolder(id:)`、`duplicateName(of:taken:)` | ヘッダの右クリックメニューから。トラックは直下（同じフォルダ内）に複製してカレントにし、フォルダは中のトラックごと元のフォルダの最後の行の後に複製する。`makeCopy` は設定・ミキサー状態・センド・クリップ（`AudioClip.duplicate`、同じファイルを参照）・プラグイン（`newInstance()` で新 ID、`audioEngine.copyPluginStates` で今の状態を `savedPluginStates` に写し、構築時に復元）をコピー。名前は末尾の「 数字」を 1 増やし（無ければ「 2」）、既存の名前と重ならない番号まで進める |
| `confirmDeleteFolder(id:)`、`deleteFolder(id:)` | 確認ダイアログ（中のトラックは削除されない旨）の後、ヘッダだけを消す。中のトラックはその位置に残り、フォルダから出る |
| `toggleFolderOpen(_:)` | 開閉。閉じるときは中のクリップ選択と、中を含む範囲選択を解除 |
| `toggleMute(for:)`、`toggleSolo(for:)`（`TrackFolder`） | フォルダの M／S。空のフォルダでは何もしない。トラック自身の値は変えない |
| `moveTrack(id:beforeRowID:folderID:)` | トラックを行 `beforeRowID` の前（nil は末尾）へ移し、`folderID` のフォルダに入れる（ブロック外なら `rowsDidChange` が外す）。範囲選択を解除し、M／S の効き方が変われば音量を更新 |
| `moveFolder(id:beforeRowID:)` | フォルダを中のトラックごと移す。移動先が別のフォルダのブロックの中なら何もしない |

---

### V4.0（MIDI）で変わった既存のモデル
- **`AudioTrack`**: `kind: TrackKind`（`.audio`／`.instrument`、作成時に決まる）、`instrument: TrackPluginDescriptor?`、`midiClips`（各クリップの変更をトラックへ中継）、`selectedMIDIClipIDs`、`isInstrumentLoading`（エンジンが設定）、`isAudioRecordArmed`（R かつオーディオトラック。オーディオの録音・入力メーター・モニターはこちらを見る）。`restoreMIDIClip`／`replaceMIDIClips`／`removeMIDIClip`／`insertMIDIClip(_:below:)`／`insertMIDIClip(_:above:)`。
- **`ProjectDocument`**: バージョン 7（`parentTrackID`、`outputBus`、`outputDestinationID`、`areOutputChannelsHidden` を追加）。`TrackDocument` に `kind`（無ければ audio、知らない値も audio）、`instrument`、`midiClips: [MIDIClipDocument]`。
- **`ProjectState`**: インストゥルメントトラック（`addInstrumentTrack(_:above:)`、`setInstrument(_:for:)`、`openInstrumentUI(for:)`、`canChangeInstrument`＝停止中、`trackName(forInstrument:)` は「メーカー: 」と「 (0->2)」を除く）、SMF の読み込み（`chooseMIDIFileToImport()`、`importMIDIFile(_:intoTrackId:)`、テンポの採用確認）、`midiRecordMode`（UserDefaults `MyDAW.midiRecordMode`）、下部パネル（`bottomPanel`、`pianoRoll`、`openPianoRoll(trackId:clipId:)`、`bottomPanelOpenRequests`）、`masterExportDefaultRange`（P が ON ならパンチ範囲、次にフラグ、無ければ 0〜最後のクリップの終わり。MIDI クリップも含む）。UNDO のスナップショット（`ClipEditSnapshot`）は MIDI クリップをノートごと持つ。オーディオ専用の操作（WAV の取り込み、クリップの移動・貼り付け）はオーディオトラックだけを対象にする。

### `MIDIClip.swift`（V4.0 新規）
- **`MIDITiming`**: `ticksPerBeat = 960`、`seconds(ticks:bpm:)`／`ticks(seconds:bpm:)`（テンポは 20〜400 に制限）。
- **`MusicalMeter`**: 拍子（`beatsPerBar`、`beatUnit`）。`common`＝4/4。`ticksPerBeat`、`ticksPerBar`、`position(ofTick:)`（小節・拍・拍内ティック、0 起点）、`secondsPerBeat(bpm:)`、`secondsPerBar(bpm:)`、`isSelectable`。曲の拍子は `TempoMap` が持ち（V6.0）、先頭のものをプロジェクトに `meter` として保存する（ない、または選べない値なら 4/4）。ルーラー、位置表示、再生ヘッドの弾み、スナップ、メトロノーム（拍子の 1 拍ごと。x/8 では 8 分音符）、ロールバック小節、MIDI 録音、クリップの小節丸め、ピアノロール、`HostMusicalContext` はこれを通す。BPM は 4 分音符のままで、`swingStepTicks` は固定の音価のまま。`MIDITiming.maximumTicks` はファイルから読む値の上限で、位置と長さの足し算があふれないようにする。
- **`MIDINote`**: `startTick`（クリップの内容の原点から）、`lengthTicks`（1 以上）、`pitch`、`velocity`（1〜127）、`channel`（0〜15）、`isMuted`。`[開始, 長さ, 音高, ベロシティ, ch, ミュート]` の配列でエンコード（末尾 2 つは省略可）。`overlapFixes(_:)`: 同じ音高・チャンネルで重なるノートの新しい長さと、同時に始まる同音のうち短いもの（削除）を返す。
- **`MIDIChannelEvent`**: ノート以外のチャンネルメッセージを生のバイトで（`tick`、`status`、`data1`、`data2`）。`[tick, status, data1, data2]` でエンコード。
- **`MIDIClip: ObservableObject`**（@MainActor）: `startTick`（タイムライン上の左端）、`lengthTicks`、`contentOffsetTicks`（左端に当たる内容のティック。左のトリムで変わり、負もありうる）、`isMuted`、`notes`、`events`。`timelineTick(ofContentTick:)`、`audibleNotes`（開始が見えている範囲にあるノート）、`duplicate(at:)`。
- **`MIDIClipDocument`**: 保存形式。`makeClip()`。

### `MIDIMonitor.swift`（V5.6 新規）
MIDI モニター。`MIDIMonitorFeed` は `MIDIInputManager.receive` から CoreMIDI スレッドで UMP（システム・チャンネル・SysEx）を受け取り、ウインドウが開いていて一時停止でない間だけ溜める（クロックとアクティブセンシングは表示中のみ、SysEx は断片をつないで先頭 64 バイトを残す）。`MIDIMonitorHost`（`AudioEngineManager.midiMonitor`）が 20 Hz で取り出し、`MIDIMonitorLine` にして `MIDIMonitorView`（`NSTableView`、最新 2,000 行）に加える。ウインドウはプラグイン画面と同じ扱い。開くのはステータスバーの MIDI 表示（`toggle`）とウインドウメニュー（`show`）。

### `StandardMIDIFile.swift`（V4.0 新規）
SMF（Format 0/1、拍単位の分解能）を読み、960 PPQ に直す。`tracks`（ノートかイベントのあるトラックだけ。複数チャンネルの Format 0 はチャンネルごとに分ける）、`tempo`（最初のテンポ、BPM）、`meter`（最初の拍子）。ランニングステータス、ベロシティ 0 のノートオン（ノートオフ扱い）、閉じていないノート（トラックの終わりで閉じる）に対応。SMPTE 時間のファイルは `ReadError.unsupportedTiming`。

書き出し（V5.6）: `OutputTrack` にクリップを `add(_:origin:)` で加え（ミュートノートを除き、クリップの終わりでノートを切る。同じ tick ではノートオフ、コントローラー、ノートオンの順）、`data` で、すべてのテンポと拍子を含むファイルにする（V6.0。徐々に変わるテンポは 1/16 音符ごとの段階にする）。`ProjectState.exportMIDIFiles()`（ファイルメニュー）はインストゥルメントトラックごとに Format 1 で `midi/[番号]_[フォルダ名または NoFolder]_[トラック名].mid`（`midiFileName(number:folder:track:)`。ファイル名に使えない文字は `-`）へ、`midiclip.export_smf` は Format 0 で書く。番号は `ControlReferences.arrangerTracks` の順。

### `ProjectState+MIDIClips.swift`（V4.0 新規）
アレンジャーでの MIDI クリップ操作。`selectMIDIClip(trackId:clipId:toggle:)`、`createMIDIClip(trackId:atTime:)`（インストゥルメントトラックのレーンの空き部分のダブルクリック。その小節から 1 小節の空のクリップを作って選択し、ピアノロールで開く。録音中は何もしない）、`openOrCreateMIDIClip(trackId:atTick:)`（ピアノロールのクリップの外のダブルクリック。そこにあるクリップを開き、なければ `createMIDIClip`）、ドラッグ（`beginMIDIClipDrag(copy:)`、`updateMIDIClipDrag(deltaTicks:)`、`endMIDIClipDrag(trackDelta:)`。上下の移動はインストゥルメントトラックの間だけ、`midiDragVerticalOffset` の間はアレンジャーが全レーンの上に描く）、トリム（`trimMIDIClipStart/End`、最短 1/16）、右クリックの対象（選択に入っていればその選択）に対する `toggleMuteMIDIClips`、`duplicateMIDIClips`（再生位置へ）、`splitMIDIClips`、`deleteMIDIClips`、`mergeSelectedMIDIClips()`（トラックごとに 1 つへ。鳴っている内容のまま、ミュートしたクリップのノートはミュートノートに）、クリップボード（`copySelectedMIDIClips`、`pasteMIDIClipboard`）。いずれも `beginClipEdit`／`endClipEdit` で UNDO に入る。

**サスティンをノートに反映**（V5.6、`applySustainToNotes`）: `sustainConversion()` が計算、`applySustainConversion(_:)` が 1 回の UNDO で書き込む。ペダル（CC 64、64 以上が ON）と同じ音の打ち直しは、再生と同じく、トラックのミュートされていないクリップ全体で見る（チャンネルごと）。ON の間にノートオフが来るノートを、OFF か次の同音の開始まで伸ばす。OFF がクリップの終わりから 2 小節以内にトラックになければ、そのクリップの終わりの後ろに隠れた OFF を使う。クリップは最後のノートの終わりまで伸び、そこに現れる隠れたノート・イベントは削除する。選択クリップの見えている CC 64 を削除するが、選択していないクリップの ON を終わらせる OFF は残す。伸びたノートのある ON の OFF がクリップの終わりから 2 小節より後か、OFF がないときは（クリップ内で OFF になれば長さは問わない） 2 つ目の確認を出す（OFF がなければクリップの終わりまで）。

### `DrumMap.swift`（V4.0 新規）

`~/Documents/MyDAW/DrumMaps/*.json` のドラムマップ（`subtype`、`manufacturer`、`drums`、任意の `outputBusPanAddresses`）。起動ごとに 1 回読む。`DrumMap.map(subtype:manufacturer:)` で引く。MyDAW には付属しない。ピアノロールのドラム表示と、パラアウトの初期パンに使う。

### `DrumRollLayout.swift`（V4.0 新規）

ドラム音源のピアノロールの行。`groups`（ドラム）と `rows`（奏法。たたんだドラムは 1 行で、ピッチは最初の奏法）。`row(ofPitch:)`、`hitName(ofPitch:)`、`fullName(ofPitch:)`、`variation(from:step:crossesDrums:)`（同じ音の行と Choke を飛ばす）。キットにないピッチは末尾の「その他」の行にする。

### `PianoRollController.swift`（V4.0 新規）
ピアノロールの状態と編集（@MainActor、`ObservableObject`）。対象は `trackID`／`clipID` で、`clip` は毎回 ID で引く（UNDO はクリップのオブジェクトを作り直すため）。`tool`（arrow／pencil／eraser）、グリッド（`gridDivision` 1〜32、`isTripletGrid`、`gridTicks`、`snapped`／`snappedDown`）、`defaultVelocity`、`auditionsNotes`、`selection`（クリップの `notes` の添字）、ズーム（`pixelsPerTick`、`rowHeight`）、`followsArranger`、`scrollRequest`（開いたときにキャンバスがクリップに合わせる。`followsArranger` が ON なら縦だけ）。
- **編集の枠**: `beginEdit()`／`endEdit()`。終わりに、その編集で追加・変更したノートが入るようクリップを小節単位で広げ（トリムで隠れたノートは対象外）、内容が変わったときだけ再生計画を同期する。
- **表示するノート**: 開いているクリップの範囲内のノートと、ドラッグ中のノートだけ（`PianoRollCanvas.shownNotes`。クリック、囲み、ベロシティ欄も同じ）。トリムや分割で隠れたノートは描かない（クリップと一緒に動くので、隣のクリップのノートがずれて見えた）。同じトラックの他のクリップ（`otherClips`）のノートは、鳴る位置に灰色で描く（`drawOtherClips`、編集不可）。トラックにクリップがない範囲は行の縞を塗りつぶす（`drawEmptyRanges`）。他のクリップの変化は 1/30 秒のタイマーで見て描き直す。コントローラーの欄にも他のクリップのグラフを灰色で描く（`drawLaneGraph`、開いているクリップの下、編集不可。V5.6）。開いているクリップのトリムや分割で隠れたイベントは薄い灰色の破線（`hiddenLaneEvents`。ノートと違って描く）。
- **ノート**: `addNote(atTimelineTick:pitch:lengthTicks:velocity:)`、`deleteNotes(_:)`（選択の添字を詰め直す）、`deleteSelection()`、`transposeSelection(by:)`（全体が収まる量まで）、`selectAll()`（見えている範囲のノートだけ）、`setSelectionMuted(_:)`、クリップボード（`copySelection`、`cutSelection`、`paste`＝再生位置のグリッドへ）、`handle(...)`（キーを持つ間の編集キー）。
- **クォンタイズ**: `quantizesStart`／`quantizesEnd`／`quantizeKeepsLength`（`toggle...` で排他を守る）、`quantize()`（選択のみ。最も近いグリッドへ。終了が開始に届けば 1 グリッドの長さ）。`quantizeSwing`（V6.2、0〜50%。1 グリッドに対する遅れの割合で、33 はちょうど 1/3 とする）は、小節の頭から 2 グリッドずつの組で、2 本目の線を遅らせる（`TempoMap.gridLine(nearestToTick:step:swing:)`）。相手のない最後の線、3 連のグリッド、小節を割り切れないグリッドは跳ねない。`midi.quantize` も同じ関数を使う（`swing`）。
- **点のコピー**（V6.2）: `copySelection`／`paste` は、下の欄の点が選ばれていれば点を扱う（`pointClipboard`。ノートとは最後にコピーしたほうだけを持つ）。貼り付け先は開いている欄（ベロシティなら元の欄）で、範囲内の同じチャンネルの点を置き換え、クリップの外は捨てる。ピッチベンド（14 ビット）と他（7 ビット）の間は、中央を 64 に合わせて換算する。
- **コードとの比較**（V6.2）: `marksNotesOutsideChords`、`coloursByChord`。`ChordName.pitchClasses(of:)`（`ChordTones.swift`）がコード名を音の集合に直す（読めなければ nil）。`ChordTones.holds` は、ノートの始まり（60 ティックまでの早めの演奏は許す）のコードで判定する。
- **移動・複製・強さ**（V5.6）: `moveSelection(byTicks:)`（← →。グリッド、⇧ で小節、⌥ で `fineMoveTicks`＝10）、`duplicateSelection()`（⌘D。長さに応じて小節・拍・グリッド単位の間隔で後ろへ、複製を選択）、`quantizeStrength`（%）。`PianoRollCanvas.takesArrowKeys` が真の間だけ、`MainDAWView` のキー処理は ← を先頭へ戻るに使わず通す。ベロシティ欄の矢印ツールは `velocityBand`（●が枠内のノートを選択）、選択中のノートの●のドラッグは選択全部を同じ比率で変更（`velocityNote` の `originals`＝押した時点の値から計算、1〜127 に制限）、鉛筆は従来のなぞり。
- **調整**（選択のみ、1 回の UNDO）: `applyLegato()`（次の選択ノートの始まりまで。1/32 未満のずれは和音とみなす）、`applyFixedLength()`、`removeOverlaps()`、`applyFixedVelocity()`、`applyVelocityScale()`、`applyVelocityOffset()`、`applySwing()`（ベロシティと開始を範囲内でランダムに。開始は 1/128 小節単位、ノートはクリップの範囲を出ない。最後に重なり除去）。
- **試聴**: `audition(pitch:velocity:)`（`auditionsNotes` のときだけ 0.3 秒）、`startAudition`／`stopAudition`（鍵盤。常に鳴る）。エンジンの `sendLiveMIDI` を使う。

### `TempoMap.swift`、`ClipTempo.swift`（V6.0 新規）

- `TempoMap`（不変、Sendable）: `TempoPoint`（ティック、BPM、徐々に変わるか）と `MeterChange`（小節番号、拍子）。ティック・秒・小節の換算はここだけで行う。読むときにロックもメモリの確保もしないので、オーディオのスレッドでも使える。
- `ClipTempo`: クリップを録ったときのテンポ。`ClipWarp`: 録音の時間から聞こえる時間への曲線。`fileName` が伸縮した音のファイル名を決める（Windows 版と同じ）。`ClipPitch`（`ClipTempo.pitch`）: ピッチの変更量（セント、0 以外）と、フォルマントを保つか。変えていなければ nil。`ClipARAEdit`（`ClipTempo.ara`、V6.1）: プラグインの固定の名前（`celemony.melodyne`）、保存形式の識別子、編集データ。`id` は内容のハッシュ。

### `ProjectState+TempoMap.swift`、`ProjectState+FollowTempo.swift`（V6.0 新規）

- `changeTempoMap(to:)`: テンポと拍子を変える唯一の入口。クリップ、オートメーション、表示を同じ拍に保つ。`setTempo(_:atTick:isGradual:)`、`deleteTempo`、`setMeter(_:atBar:)`、`deleteMeter`、`AtPlayhead` の付くものはこれを通る。
- `setFollowTempo`、`noteRecordedTempos()`、`refreshStretchedClips()`（クリップに必要な音を作る）、`restoreMissingStretchedFiles`、`deleteUnusedStretchedFiles`（プロジェクトを開くとき）。
- `Sources/Audio/ClipStretching.swift`: `ClipStretcher` がバックグラウンドで音を作る。進み具合の画面からキャンセルできる。動いている間（`isRunning`）は、Finder からのプロジェクトを開く操作と終了を待たせ（`whenIdle`）、外部操作には `BUSY` を返し、ショートカットは無視する。`VST3Host/TimeStretch.cpp` は Signalsmith Stretch（`VST3Host/signalsmith`、MIT）を呼ぶ。
- `Sources/Views/TempoTrackView.swift`: ルーラーの下のテンポトラック。

### `ClipPitchEditing.swift`、`ClipPitchView.swift`、`BasePitch.swift`（V6.1 新規）

- `ClipPitchEditor`: ピッチ変更の画面の値（`semitones`、`cents`、`keepsFormants`）。クリップの値が違う項目は nil で、適用しても各クリップの値を残す。対象は ID で持つ。
- `ProjectState.showClipPitch`／`applyClipPitch`（1 回が 1 つの UNDO。画面は開いたまま）／`closeClipPitch`。別の編集や取り消しで画面は閉じる。録音中は使えない（`canChangeClipPitch`）。
- `setPitch(of:to:)`（`ProjectState+FollowTempo.swift`）: 画面と `clip.set_pitch` の共通の入口。グループのクリップは一緒に変える。
- `ClipPitchWindow`／`ClipPitchView`: モーダルでない画面。スライダーは離したとき、チェックと「0 に戻す」は押したときに適用する。
- `BasePitch`: フォルマントを保つための基準音高と、画面に出す今の音程（`steadyPitch`）を求める。

### ARA（`ARAPluginCatalog.swift`、`ARAClipHost.swift`、`ARAClipEditor.swift`、`ARAWatchdog.swift`、`ClipARAEditing.swift`、V6.1 新規）

- `ARAPlugin`: 対応プラグイン（`all`、`named(_:)`、`isInstalled`）。
- `ARAClipHost`: オンとオフ（`isOn`）、編集データを使えるか（`canUse`）、`render(_:wait:)`（編集後の音を書く。`ClipStretcher` から呼ぶ）、`closeAll()`。`ARADocument` は 1 つのプラグインのドキュメント（録音の解析、編集の取り出しと復元）。エラーは `ARAClipError`。
- `ARAClipEditor.shared`: 窓は 1 つ。`open(_:on:plugin:in:)`、`close()`、`isOpen`。編集を `setARAEdit` でクリップに反映し、曲の変更をプラグインに伝える。
- `ARAWatchdog`: プラグインの処理中か窓が開いている間、メインスレッドを見張る。10 秒戻らなければ尋ねる（`CFUserNotification`）。
- `ProjectState`: `canEditWithARA`、`editWithARA`、`setARAEdit`（1 回が 1 つの UNDO）、`removeARAEdits`、`setUsesARA`（設定）。
- `VST3Host/ARAHost.{h,mm}`: ARA SDK 2.3.0（`VST3Host/ara`、Apache 2.0）とのやり取り。Swift には C の関数として見せ、例外は中で受け止める。

### `ARATempoBridge.swift`（V6.2 新規）

- `ARATempoPair`: 楽器と ARA プラグインの組、表示名、接続口の番号。`isPortFree` は、ほかのアプリが使っていないか。
- `ARATempoBridge`（`AudioEngineManager.araTempoBridge`）: 楽器とテンポの変更を受け取り、停止中に送る。`sendBeforeStart()` は未送信の変更を送り、待つ秒数を返す（`startPlayOrRecord` と `exportMasterMix` が呼ぶ）。`onPortTaken` は接続口が使われていたとき。
- `FloatingNotice`: 操作を止めない知らせのウィンドウ。
- `ARAWatchdog.during(_:_:)`: 1 回の呼び出しの間だけ見張る。

### `SnapIndicator.swift`（V6.1 新規）

- `noteSnap()`: `snappedTimelineTime`、`snappedChordBeat`、ピアノロールの `snapped`／`snappedDown`、テンポトラックの `newTempoTick` が呼ぶ。マウスのボタンが押されている間、0.2 秒間隔で `isDimmed` を切り替える。`SnapBlink` がトランスポートバーとピアノロールのスナップのボタンを薄くする。

## 3. 音声・デバイス・プラグイン（`Sources/Audio`）

### `ChordTrack.swift`、`ProjectState+ChordTrack.swift`、`ChordTrackView.swift`（V5.0 新規）

- `ChordEvent`（`id`、`startBeat`、`lengthBeats`、`name`）: 位置と長さは四分音符の拍数。テンポを変えても小節に付いたまま。`ChordTrackDocument` は `ProjectDocument.chordTrack`（無ければ nil）に保存し、読むときに並べ替えと重なりの除去をする。
- `ChordTrack`（`ObservableObject`）: `chords`、`selectedIDs`、`editingID`。高さは `laneHeight` = 26 で固定。`ProjectState.chordTrack` は 1 プロジェクトに 1 つ。
- `ProjectState+ChordTrack`: 表示・非表示（コードは残る、V6.0）、`addChord`（1 小節、次のコードまでに切り詰め）、`placeChord`（重なるコードは短くするか消す）、名前の変更、削除。スナップは拍子の拍（4 / 分母）。変更は `beginClipEdit`／`endClipEdit` で取り消しに入る（`ClipEditSnapshot.chords`）。
- `ChordTrackLane`（`ArrangerView` のルーラーの下、縦スクロールの外）: ヘッダーと `ChordLaneCanvas`（NSView）。選択、移動・長さの変更（空いている範囲に制限）、ダブルクリックで追加・名前の編集（NSTextField）、右クリックのメニュー。ピアノロールの上では `PianoRollChordLane` が同じ `ChordLaneCanvas` をティックの目盛り（`Scale.ticks`）で使う（V6.2）。`PianoRollCanvas` が `controller.chordLane` にスクロール・ズーム・再生位置を渡す。2 つのレーンは `ChordTrack` を共有し、もう一方のレーンのクリックでは選択を外さない（`lanes`）。`updateNSView` が呼ばれるように、コードと選択は値のコピーで渡す（AI からの変更をすぐに描くため）。

### `ProjectState+Takes.swift`、`TakeHeaderView.swift`（V5.2 新規）

- `ProjectState+Takes`: `takes(of:)`、`parentTrack(ofTake:)`、`turnOnTakeMode(for:)`（UNDO の履歴を消す）、`addTake`、`deleteTake`（再生中・録音中は不可）、`toggleRecordArm(forTake:)`、`toggleSolo(forTake:)`、`soloRecordedTake`（録音後に S を ON）、`copyToTrack(from:start:end:)`（V6.0: `heardPieces` のクリップを並べる。無音はコピーしない）、`makeClip(from:…)`（共有するか、WAV を作るかを決める）、`takeNumbers(in:)`（5.1 以前が保存したファイルのテイクを見分ける）。
- `TakeHeaderView`: 番号、R、S、↑、✕。`TakeModeControls`: トラックヘッダの ▼／▶、TAKE、＋。
- `AudioTrack`: `armedTake`、`soloedTake`、`playedClips`、`recordingTarget`、`followParent`（色とチャンネルモード）。`AudioClip.sourceTakeNumber`: トラックのクリップがどのテイクから来たか（保存する。テイクの中のクリップでは nil）。
- `ProjectDocument` v8: `TrackDocument.areTakesShown`、`armedTakeNumber`、`ClipDocument.sourceTakeNumber`。
- `TrackRenderer.swift`: `TrackPlaybackPlan.mix`（再生とコピーで共通）、`untouchedClip`、`write`。

### `ProjectState+FolderGroup.swift`（V5.4 新規）

- 構成: `groupFolder(of:)`、`audioTracks(in:)`、`setGroup(_:for:)`、`confirmToggleGroup`（条件の説明と確認）、`tracksWithTakes(in:)`、`validateGroups()`（開くとき）。
- そろえ: `areClipsAligned`、`alignClips(in:)`（無音で埋めた `Align_…` を作る。UNDO 1 回分。失敗時は何も変えない）。
- 相手: `groupLanes(of:)`（一緒に操作する段。グループ外では自分だけ）、`groupClips(of:on:)`（先頭が自分）、`groupedClips(_:)`（まとめごとに分ける）。
- `ClipHandleEdit`: フェード、カーブ、ゲイン（dB の差を保つ）、端（最初に当たるファイルの端で全員が止まる）。端のドラッグは `beginClipTrim` で始める。その端に、同じファイルの続きを鳴らすクリップ（分割の片割れ）が同じゲインで接していて、つなぎ目の両側にフェードがなければ（グループでは全トラックで）、隣の端も同じだけ動く。両方の長さの限界で止まり、`endClipEdit` でフェードは付けない。外部操作の `clip.trim` は指定したクリップだけを動かす。分割の片割れの一方だけゲインが変わると、音程の変更と同じく `settlePitchSeams` が隣を延ばしてクロスフェードにする（同じ音なので、形の指定がなければ直線）。ゲインがそろうと元に戻す。
- 出し入れと貼り付け: `groupMoveRefusal`、`groupMoveQuestion`（画面と外部操作で共通）、`confirmMove`、`matchToGroup`、`isPasteBlocked`、`groupPasteLanes`。録音後: `matchRecordedClips`。
- `GroupMark`（`FolderHeaderView.swift`）: 名前の前の緑色の四角。フォルダを直接監視する。

### `VolumeAutomation.swift`、`ProjectState+VolumeAutomation.swift`、`VolumeAutomationAudioUnit.swift`、`VolumeAutomationViews.swift`（V4.0 新規）

- `VolumeAutomationPoint`（`time`、`level`）と `VolumeAutomationScale`（レベル 1 = +12 dB、0 = -∞。+12〜-60 dB は dB で直線、その下は無音へ）。線は最初の点の前と最後の点の後で平ら。点がなければ 0 dB。
- `VolumeAutomationOwner`: 線を持つもの。`AudioTrack` と `MasterVolumeAutomation`（`AudioEngineManager.masterAutomation`）。編集関数と `VolumeAutomationOverlay`、`VolumeAutomationReadout` はこれに対してジェネリック。
- `VolumeAutomationAudioUnit`（'vaut'）: フェーダーとは別のゲイン。64 フレームごとに線を読み、間はランプ。停止中は再生位置の値を保つ。曲線が nil なら素通し。マスターのユニットは、チャンネルメーターの OUT も取り込む（V5.3）。
- トラックではインサートの後、PAN の前（`trackAutomationNodes`）。インストゥルメントの出力チャンネルは親トラックの線に従う（出力が親のフェーダーを通るときを除く）。読む位置は、その点より後に残るレイテンシー分だけ再生位置より先。
- MASTER では `masterOutputNode` → プラグイン → `masterAutomationNode` → `masterMeterNode`。メーターのタップ（書き出し）に含まれ、クリックと入力モニターも通る。読む位置はマスタープラグインのレイテンシー分だけ再生位置より後。レーンは `ArrangerView` の `MasterAutomationLane`（トラックのスクロール領域の外に固定、[A] が ON の間だけ）。
- 点の複数選択（`AutomationSelection`、V5.2）は 1 本の線（1 つのトラックか MASTER）の中だけ。`addingAutomationPoints(_:of:to:)` が、選択中の点と別の線の点を加えない。枠と時間の範囲では、ドラッグを始めた側から見て最初に点のあるトラックの点を選ぶ。時間の範囲があるとき、⇧＋クリックは点の上ならその点だけを外す／加え（範囲は残る）、範囲の中の点のない所なら範囲だけを外す（点は残る。`WaveformLaneView.releaseTimeSelection`、`LaneMenuMonitor` の `press` がジェスチャーより先に受け、使ったクリックは先へ流さない。重ねたチャットに隠れた所は `ChatOverlayHost.covers` で除く）。
- 点は取り消しのスナップショットに含まれる。トラックは `TrackDocument`、MASTER は `ProjectDocument` の `isMasterVolumeAutomationEnabled`、`masterVolumeAutomation` に保存。

### `AudioEngineManager.swift`

AVAudioEngine のグラフ、再生、録音、メトロノーム、メーター、プラグイン生成と GUI、書き出しを管理する中心クラス（@MainActor、`NSWindowDelegate`）。

#### 公開状態（抜粋）
`engine`、`isPlaying`、`isRecording`、`isPunchRecording`、`isRecordPass`（v3.1。録音を始めてから停止するまで true。パンチインを待つ間も含む）、`currentTime`（値は別オブジェクト `transportClock`（`TransportClock`）が持つ。再生中は毎秒 60 回変わり、エンジンから通知するとエンジンを監視する全ビュー（アレンジ・ミキサー・トランスポート）が再描画されるため。監視するのは `PlayheadLine`、`PlayheadBall`、`TransportTimeText`、録音中のテイク（`LiveRecordingClipView`）だけで、自動スクロールは `onReceive` で受け取る）、`bpm`、メトロノーム（有効・発音タイミング補正・音量）、`hardwareSampleRate`、`isTunerVisible`（v3.1。`tunerHost` でチューナーを表示／非表示）、`masterVolume`（値は別オブジェクト `masterVolumeState`。ドラッグのたびにエンジン全体を通知しないため。`MasterFaderColumn` だけが監視）、`masterPeak`、`masterStereoPeak`（どちらも値が変わったときだけ更新）、`recordingsDirectory`、`inputBufferFrameSize`、`manualRecordingCompensationMs`、選択中の入出力デバイス。`loadMonitor`（`AudioLoadMonitor`。更新がエンジン全体の再通知にならないよう別の `ObservableObject`）。

#### ノード構成（トラックごと）
| 辞書 | 役割 |
| --- | --- |
| `trackRenderers` | トラック 1 つにつき 1 つの `TrackRenderer`（`AVAudioSourceNode`）。トラック出力ミキサーのバス 0 につなぐ。サンプルレートが変わると作り直す |
| `trackOutputNodes` | トラック出力ミキサー（音量は固定。V5.3 でフェーダー音量・ソロ・ミュートは `trackDownmixNodes` の `gain` へ移した）。ミュート・ソロは `audibility(tracks:fxChannels:)` で決まります（トラックの `effectiveMuted`／`effectiveSoloed`＝フォルダの M／S を含む）。トラックをソロにすると送り先の FX も聞こえます。FX をソロにするとその FX のリターンだけが聞こえます（送り元トラックはセンドへは送り続け、splitter → mainMixer の接続音量だけを `setTrackDryAudible` で 0 にします） |
| `trackDownmixNodes` | 各トラックのチェーン先頭（インサートの前）にある `MonoDownmixAudioUnit`。`gain` がフェーダー音量・ソロ・ミュート（5 ms で変化） |
| `fxFaderNodes`／`masterInputNode` | FX の入力ミキサーの直後でフェーダー音量を掛ける `MonoDownmixAudioUnit` ／ マスター音量の前の素通しの `MonoDownmixAudioUnit`（チャンネルメーターの IN。V5.3） |
| `channelMeter` | `ChannelMeterHost`。`channelMeterUnits(_:)` が、チャンネルの IN と OUT を取り込むユニットを返す（V5.3） |
| `trackDryDelayNodes`／`fxReturnDelayNodes` | 各トラックのドライ経路（分岐 → mainMixer。遅延 D。FX ソロ時のドライ消音も担当）と各 FX のリターン（PAN → 出力。遅延 D − 自分の遅延）にある `DelayCompensationAudioUnit`。`updateLatencyCompensation()` が設定 |
| `trackPluginNodes` | インサート（AU／`VST3AudioUnit`） |
| `pluginSwitches`／`pluginEnabledStates` | チェーンの各プラグイン（トラック・FX・マスター共通。キーはプラグインノードの `ObjectIdentifier`）を挟む `PluginSwitchAudioUnit` の取り込み・切り替えユニットの組と、そのプラグインの ON／OFF |
| `trackPanNodes` | PAN ミキサー（インサートの後） |
| `trackSplitterNodes` | 分岐ミキサー（mainMixer と Send へ 1 対多接続） |
| `trackMeters` | トラックごとの `RenderPeakMeter`。ドライ経路の `DelayCompensationAudioUnit` が描画のたびに入力（＝分岐の出力。ポストインサート・ポストフェーダー・ポストパン、ドライ消音の前）のピークを記録し、30 Hz タイマーが `take()` で読む。以前は分岐ミキサーのタップだったが、FX へのプラグイン挿入（他社のリバーブ）の後に全トラックのタップが呼ばれなくなり、付け直しても戻らないことがあったため、タップを使わない |
| `sendGainNodes` | Send ごとのゲインミキサー |
| `inputMonitorNodes` | `InputMonitorAudioUnit`（I 有効時） |
| `fxInputNodes`／`fxPluginNodes`／`fxPanNodes`／`fxOutputNodes` | FX チャンネルの入力・インサート・PAN・出力（メーター。ミュート時とソロで外れたときは音量 0） |
| `masterOutputNode`／`masterPluginNodes`／`masterMeterNode` | マスターボリューム・POST プラグイン・最終メーター |

#### 主な公開メソッド
- **グラフ同期**: `syncTracks(_:fxChannels:)`（トラック・FX・マスター・Send・インプットモニターを差分更新）、`syncTracks(_:fxChannels:masterPlugins:)`、`syncMasterPlugins`、`syncAfterClipEdit`（再生中は `rescheduleEditedClips` で、`ClipScheduleSignature` が変わったクリップと、それに重なるクリップだけを、再開時刻の再生位置から予約し直します。先に全トラックで「なくなったクリップ」のプレイヤーを止めてから予約するため、上のトラックへ移したクリップも止められません。ほかのクリップは鳴り続けます）、`updateMixerLevels`（音量・PAN・Send・FX）、`updateSendLevel`、`setClipMuted`、`setPluginEnabled`。
- **入力の有無**（V5.5）: `hasInput(for:)` は、トラックの入力チャンネルが今の機器にあるかを返す。ないトラックが録音待機中なら、録音を始めずに `onRecordingStartFailed(.missingInputs)` で知らせる（割り当ては変えない）。
- **トランスポート**: `startPlayOrRecord(tracks:fxChannels:recordArmedTracks:)`（再生／録音開始。再生中なら停止）、`stop(tracks:)`、`rewind(tracks:to:)`、`seek(to:)`、`setPunchRange`（ロールバックの回の間は無視）。`recordRollbackDuration`（秒。`toggleTransport` が設定）: armed トラックがありパンチ範囲がない録音のとき、`beginPlayOrRecord` がその回を「再生位置でパンチイン、パンチアウト +∞」の録音にし（`isRollbackPass`）、再生位置をその分戻す。`stop` で一時的な範囲を消す。`recordingTakePunchIn`／`recordingTakePunchOut`: 録音中のテイクのパンチ範囲（`recordingTakePunchTrim`）。ファイル確定まで保持し、波形レーンはその範囲内だけを描く。`songEndTime`: 再生位置タイマーがこれをまたぐと `onReachSongEnd` を呼びます（それより前から再生を始めた場合のみ）。この停止では、録音したクリップを終了位置で切り揃え、再生位置を終了位置に置きます。
- **デバイス**: `init(inputDeviceID:outputDeviceID:sampleRate:)`（`--original-*` 引数で前のプロセスの元設定を引き継ぎ、`bindIODevice` のあと、ノードに触れる前にサンプルレートを設定）、`applyAudioDevices(inputDeviceID:outputDeviceID:sampleRate:)`（`setDeviceSampleRate` でデバイスのサンプルレートを設定し、デバイスが変わった場合は `bindIODevice`。成功したレートを `requestedSampleRate` に記録）、`deviceSampleRate`（最後にデバイスへ設定したレート。無ければ `hardwareSampleRate`。動作中のエンジンは変更後もしばらく古いレートを返すため、保存・再起動・設定画面はこちらを使う）、`supportsSampleRate`（`kAudioDevicePropertyAvailableNominalSampleRates`）、`applyInputBufferFrameSize`、`applyAutomaticTimingCompensation`。
- **エンジンの起動と機器の変化**（V6.2）: `AudioDeviceListWatch` が機器一覧の変化を見張り、`startEngine`・`applyAudioDevices`・`shutdown` は、変化が 0.3 秒収まるまで（最長 2 秒）待つ。別プロセスの AU を確保・解放している最中に変化の通知が届くと、macOS の中でロックの待ち合いになり、固まるため。設定画面からの変更は必ず再起動するので、`beforeRestart: true` でエンジンを起動しない。
- **プラグイン**: `openPluginUI(pluginID:)`、`isPluginUnavailable`、`capturePluginStates`、`setSavedPluginStates`、`prepareForPluginGraphRestore`、`copyPluginStates(_:)`（元の現在の状態（動いているインスタンスを優先、無ければ保存済みのもの）を、コピーの ID で `savedPluginStates` に入れる。コピーのインスタンスは生成時にこれを読み込む）。
- **`pluginWindowIdentifier`**（static、v3.0）: すべてのプラグインのウインドウに付ける `NSUserInterfaceItemIdentifier`。`MainDAWView` のモニターが見分けるのに使う。
- **その他**: `exportMasterMix(to:startTime:endTime:tracks:fxChannels:inRealTime:progress:)`（マスター経路をオフラインまたは実時間でハードウェアのレートの 32-bit float ファイルへ。取り込んだ割合を通知し、レートを返す）、`shutdown()`（エンジン停止、VST3 解放、macOS 既定入出力デバイスの復元）、録音フォルダ関連。

#### 主な内部処理
| メソッド | 内容 |
| --- | --- |
| `startMetronome(at:)` | クリックを 256 拍分予約し、最後のクリックで続きを予約。トランスポート開始時はその開始時刻と位置から、再生中の ON・BPM 変更・続きの予約では、頭が欠けずに鳴らせる最も早い時刻（`earliestPlayerStartHostTime`）とその時刻のトランスポート位置（`transportPosition(atHostTime:)`）から、次の拍に合わせる |
| `setupEngine()` | 入力フォーマット取得、マスター経路と最終メーターの構築（2 回目以降はマスター用ミキサーと最終メーターを作り直さずに使い、マスターのプラグインのチェーンを `reconnectPluginChain` でつなぎ直す。バッファサイズの変更などで呼ばれる）、クリック、入力タップ、インプットモニター接続、スライス上限引上げ、エンジン開始 |
| `bindIODevice(inputDeviceID:outputDeviceID:)` | 選択デバイスを macOS の既定入力・既定出力に設定する（入力を使う AVAudioEngine は既定入出力の集約デバイスで動作するため）。初回に元の既定を記録し、`restoreOriginalDefaultDevices()` が `shutdown()` で戻す |
| `setDeviceSampleRate(_:deviceIDs:)` | デバイスの公称レートを設定し、デバイスごとに最初に変える前のレートを `originalNominalSampleRates` に記録する。変更は非同期なので、読み返して一致するまで最大 2 秒待つ。`restoreOriginalSampleRates()` が `shutdown()` で戻す |
| `originalDeviceSettingsArguments()`／`restoreOriginalDeviceSettings()` | 再起動先へ渡す元の既定デバイスとレート（`--original-default-devices`、`--original-sample-rates`）／その両方を戻す（再起動に失敗したとき）。`shutdown(restoresDevices: false)` は戻さずに忘れる |
| `startMeterTimer` | 30 Hz でピークを集計し通知。マスターのレベルは別オブジェクト `masterMeter`（`TrackMeter`）が持ち、変わったときだけ通知する（`MasterFaderColumn` だけが監視）。`masterPeak` は通知しない内部値 |
| `checkTrackMeters`、`noteGraphEvent`、`writeMeterRecoveryLog` | トラックメーターの監視。30 Hz タイマーで、再生・録音中かつエンジンが動作中で、マスターのタップ回数が直近 0.5 秒以内に増えているときに、`RenderPeakMeter` の描画回数（無音でも増える）が 1 秒以上増えないトラックがあれば、状態と直近 60 件のエンジン・配線のイベント（エンジンの停止／開始、`AVAudioEngineConfigurationChange`、`setupEngine`、`syncTracks`、分岐の配線のやり直し・延期など）を `~/Library/Logs/MyDAW/MeterRecovery.log` に追記する（記録のみ。1 回の再生でトラックごとに 1 回。1 MB を超えたら古い分を捨てて約 0.5 MB に） |
| `wireSend` | Send のゲインミキサーを FX 入力へ接続。`wiredSendTargets` で接続先を覚え、変わったときだけつなぎ直す（毎回の再接続はインプットモニター有効時に `mixingDest` 例外になるため） |
| `applyDeferredRewiresWhenQuiet` | 停止時に、保留した分岐の組み替えとインプットモニターの接続を、マスター出力が -60 dB 未満になるまで（最大 8 秒）待ってから行う。待機中は `isWaitingForQuietRewire` が立ち、`syncTracks` も組み替えをこちらに任せる。再生が始まれば中止し、次の停止で再試行 |
| 停止時の録音確定（`stop` 内のタスク） | writer を確定してクリップを読み込む。録音したファイルがあるときだけ `syncTracks` を呼ぶ |
| `installAudioUnits`／`installFXAudioUnits`／`installMasterAudioUnits` | プラグインを非同期生成し、挿入順に直列接続。VST3 は `VST3AudioUnit` を生成してインスタンスを結び付ける |
| `connectTrackChainTail` | チェーン末尾 → PAN → 分岐 → mainMixer＋Send の配線。1 対多接続は**エンジン停止中のみ**（再生中は `pendingSplitterRewires` で停止時まで保留） |
| `connectChainPlugin`／`chainOutput`／`updatePluginSwitch`／`detachPluginSwitch` | 前段 → 取り込み → プラグイン → 切り替え の配線（切り替えユニットを返し、次のプラグインの前段にする）、プラグインの出力を担うノード、切り替えへの ON／OFF と遅延（`auAudioUnit.latency` × サンプルレート）の反映（プラグイン自身のバイパスは外す）、プラグインを外すときの組の取り外し（`safeDetach` からも呼ぶ）。`setAUBypass` は組があれば切り替えを操作し、まだ配線前ならプラグイン自身のバイパスを使う |
| `connectReformatting` | 接続先／元の AU が描画リソース確保済みでフォーマットが変わる場合、先に解放してから接続（-10865 例外の回避）。接続の前に両端の AU を `acceptsChainFormat` で確かめ、拒否されたら接続しない |
| `acceptsChainFormat` | AU の入出力バス 0 に `AUAudioUnitBus.setFormat` でチェーンのフォーマットを設定してみる（描画リソース未確保なら毎回、確保済みならフォーマットが違うときだけ）。拒否はエラーとして返るので false（`engine.connect` に任せると捕まえられない ObjC 例外で異常終了する。例: モノラル専用の「(m)」版をステレオのチェーンへ）。`installAudioUnits`／`installFXAudioUnits`／`installMasterAudioUnits` は生成直後にこれで確かめ、拒否された AU は生成失敗と同じく `markPluginUnavailable` にしてチェーンから外す。`nonisolated`（FX は生成のコールバックのスレッドで呼ぶ） |
| `setMixerVolume` | 音量変更後にミキサーを `reset()`（無音入力で音量ランプが止まる問題の回避） |
| `syncTracks` の再生計画 | トラックごとに `TrackPlaybackPlan.make(for:)`（ファイルのあるミュートでないクリップ、`ClipLayering.segments` の hidden を除いた区間、`spans`）を作り、`setPlan` で渡す。再生中でも再起動はしない。`setClipMuted` も計画を作り直す |
| `startPlayback` | 全レンダラーを `prepare(renderFrom:)` し、開始位置のブロックが読み終わるのを待ってから（24 トラックで数 ms、最大 2 秒）、開始時刻（`nextTransportStartTime`。メトロノームの `play(at:)` 2 回分だけ余裕を足す）を決め、`beforePlayersStart`（録音・メトロノーム）の後に各レンダラーを `start(anchorHost:anchorFrame:)`。anchorFrame は「開始位置 ＋ そのトラックの先読み（自分のインサートの遅延 ＋ D）」。`play(at:)` を使わないので、エンジンのロックを長く握ることも、メインスレッドが待たされることもない。停止は `stopRenderers`（先読みが間に合わなかったサイクル数をログに出す） |
| `processInputAudioBuffer` | 入力タップ。ピーク計算、hostTime によるサンプル単位のトリミング、armed トラックのチャンネル抽出と書き込み |
| `startRecording`／`stop` | writer 作成、録音中クリップのミュート、パンチ時は通し録音 → 停止時 `trimToPunchRange`（10 ms フェード付与） |
| `updatePunchRecordingState` | 30 Hz タイマーでパンチ範囲の入退出を判定し、範囲内のみ既存クリップをミュート |
| `applyInputMonitoringIfNeeded`／`connectInputMonitors` | I ボタン状態に合わせて inputNode → `InputMonitorAudioUnit` → トラック出力を接続（エンジン停止中に実施） |
| `raiseMaximumFramesPerSlice` | 入出力ユニットのスライス上限を 4096 に上げる（全ノードに反映される） |
| `releaseVST3Instances` | 終了時にエディタを閉じ、ラッパーから参照を外し、VST3 インスタンスを破棄 |
| `observeChannelNames`／`setChannelName`（v3.0） | `syncTracks` のたびに、各トラック・FX チャンネルの `$name` と `$plugins` を Combine で購読し、そのプラグインの `auAudioUnit.contextName` にチャンネル名を設定する。`syncMasterPlugins` は「MASTER」を設定する。名前は `pluginChannelNames` に保持し、`replacePluginAudioUnit` でも設定し直す |
| `configurePluginWindow` | すべてのプラグインのウインドウに、デリゲート、`pluginWindowIdentifier`、`.floating` レベル（MyDAW が非アクティブなら `.normal`）、`.moveToActiveSpace` を設定 |
| `setPluginWindowsFloating(_:)` | アプリのアクティブ／非アクティブの通知で呼ぶ（`observeAppActivationForPluginWindows`）。非アクティブになったら、プラグインのウインドウ（チューナーを含む）を隠さず `.normal` に下げ、MyDAW の手前のウインドウのすぐ上に並べる（重なりは 他のアプリ → プラグイン → MyDAW）。アクティブに戻ったら `.floating` に戻す |
| プラグイン GUI 群 | `requestOriginalPluginUI`、`presentPluginViewController`（ウィンドウをビューの実寸に合わせ、以後のサイズ変更に追従）、`presentGenericPluginView`、`openVST3PluginUI` |
| `windowShouldClose` | AU のプラグインウィンドウの閉じるボタン（⌘W も）はウィンドウを `orderOut` で隠すだけにし、`pluginWindows` に残す。次の `openPluginUI` はそのウィンドウを表示し直す（閉じるたびにキャッシュしたビューコントローラーを新しいウィンドウへ移すと、一部のプラグインのビューは数回で中身が空白になった）。VST3 は従来どおり閉じ、`windowWillClose` でエディタを外す。ホストからの `window.close()`（プラグインの削除、プロジェクトを閉じる）はこれを通らない。`replacePluginAudioUnit` は、表示中のウィンドウだけを新しい AU で開き直す |

#### スレッド・ロック
`captureLock`（録音設定・writer）、`recordingTimingLock`（開始時刻）、`peakLock`（ピーク）。タップと Timer はこれらを介してメインスレッドと値を交換します。

### `OfflineRendering.swift`（V5.1 新規）

- **`RenderHostClock`**: タイムスタンプにホスト時刻がないときの「いまのサイクルの時刻」。ふだんは `mach_absolute_time()`、オフライン描画中はサイクルごとに設定した仮想の時刻（アトミック）。`TrackRenderer`・`InstrumentMIDIFeeder`・`VolumeAutomationKernel`・`HostMusicalContext` が使う。
- **音色の読み込み待ち**: `ProjectState.captureMasterMix` は最初に、`tracksWithOwnInstruments`（音源のベンダーコードが MyDAW の音源トラック）を渡して `AudioEngineManager.waitForInstrumentSounds(of:onWait:)` を呼ぶ。設定の復元を待ってから、AU のメッセージチャンネル `MyDAW.soundLoading`（`InstrumentSoundLoading`、返事は `["loading": Bool]`）で各ユニットに尋ねる。待つのは最長 5 分。該当するトラックがなければ、何も尋ねず、待たない。
- **`OfflineMasterRender`**: 専用スレッドで `renderOffline` を 512 フレームずつ呼び、先頭の `skipFrames` を捨てて `frameCount` をファイルへ書く。先頭の空回し（0.5 秒）は 512 の倍数に切り上げる。サイクルの頭から決まった間隔（Dexed は 64 フレーム）で音を置く音源で、曲頭の音がずれないため。毎サイクル `TrackRenderer.hasAudioAhead` を待つ（最長 30 秒）。編集などでエンジンが止まったり始め直されたりしたら `MasterExportInterrupted`。`cancelAndWait()` は、スレッドがエンジンに触れなくなるまで待つ。
- 切り替えは `AudioEngineManager` の `renderMasterOffline`／`enterOfflineRendering`／`leaveOfflineRendering`。その間 `isPlaying` は true で、`AudioLoadMonitor` は休む。

### `ExportEncoder.swift`（v2.2 新規）
取り込んだファイルを、書き出す形式に変換する（`encode(source:to:settings:progress:)`。メインスレッド外で実行し、チャンクごとに `Task.isCancelled` を確認）。
- 取り込みファイルを 32,768 フレームずつ読む。書き出しのレートが取り込みのレートと違えば `AVAudioConverter`（品質 max、`AVSampleRateConverterAlgorithm_Mastering`）で変換する。
- **WAV**: 24-bit は float のまま `AVAudioFile` に変換させる。16-bit はここで量子化する：±1 LSB の TPDF ディザ（xorshift32 の一様乱数 2 つの差）を加え、丸めて Int16 にクリップ。
- **MP3**: LAME（`Contents/Frameworks` の `libmp3lame.0.dylib`。初回使用時に `dlopen`／`dlsym` で読み込むので、LGPL のライブラリを差し替えられ、無くてもアプリは動く。その場合 `isMP3Available` が false になり、ダイアログで MP3 を無効にする）。ジョイントステレオ、`lame_set_quality(2)`。固定は `lame_set_brate`、VBR は `vbr_mtrh` と `lame_set_VBR_q` 0／2／4。`lame_encode_buffer_ieee_float` でエンコードしてフラッシュし、最後に `lame_get_lametag_frame`（長さとエンコーダ遅延を持つ Xing／LAME ヘッダ）を先頭フレームに上書きする。ID3 タグは付けない。

### `ClipAudioProcessing.swift`（v1.6 新規）
クリップが参照するファイル範囲に対するオフライン処理（メインスレッドで同期実行）。
- **`peakAmplitude(of:sourceStartTime:duration:)`**: 全チャンネルの最大絶対値（ノーマライズ用）。
- **`writeReversed(from:sourceStartTime:duration:to:)`**: 範囲を末尾から 65,536 フレーム単位で読み、各チャンクを反転して 32-bit float WAV へ書く。
- **`is24BitPCM(_:sampleRate:)`**: 指定レートの 24-bit 整数 PCM かどうか（取り込み時に変換が必要かの判定）。
- **`writeConverted(from:to:sampleRate:)`**: AVAudioConverter（最高品質のサンプルレート変換）でファイル全体を指定レートの 24-bit 整数 WAV に変換（チャンネル数は維持）。

### `VST3AudioUnit.swift`
VST3 インスタンスを AVAudioEngine グラフへ組み込むアプリ内 AUv3（`aufx`/`vst3`/`MyDW`）。
- **`registration`**: `AUAudioUnit.registerSubclass` を 1 回実行。
- **`attach(_:)`／`detachInstance()`**: 処理対象の `VST3NativeInstance` を結び付け／外す（停止中のみ）。
- **`shouldBypassEffect`**: 変更をカーネルのバイパスフラグへ反映。
- **`latency`**: VST3 の `latencySamples` を秒で返す（トラックの遅延補正に使用）。
- **`internalRenderBlock`**（RT）: 入力を事前確保バッファへ pull、出力が入力と重ならないバッファを用意して `processStereo` を呼ぶ。同一サンプル時刻で 2 回呼ばれた場合は前回結果を再生（状態の二重進行を防ぐ）。処理失敗・バイパス時は入力を素通し。

### `InputMonitorAudioUnit.swift`
多チャンネル入力から、トラックの入力チャンネル（モノは L/R 両方へ複製）を抽出するアプリ内 AUv3（`aufx`/`inmn`/`MyDW`）。`configure(channelOffset:isStereo:)` は停止中に設定。入力バス数はデバイスのチャンネル数に合わせて確保します。

### `TunerHost.swift`（v3.1 新規）
トランスポートバーの音叉ボタンで開くチューナー（設計は MyPlugIn の `Docs/MyTuner.md` §4）。
- **`TunerHost`**（@MainActor、`NSWindowDelegate`）: 最初に開いたときに `MyTunerAudioUnit` を 1 つ作って保持する。ウィンドウ（タイトル「Tuner」、手前に浮く、MyDAW が非アクティブの間もプラグインのウインドウと同じく表示したまま、プラグインウィンドウの識別子なので Space でトランスポートが動く、位置は自動保存）には、AU 自身のエディタの上に `TunerInputRow`（マイクのマークとハードウェア入力の `MyFXMenuPicker`、入力がなければ「入力なし」）を置く。閉じるボタンはウィンドウを隠して `onClose` を呼ぶだけ（`AudioEngineManager.isTunerVisible` を false に戻す）。`select(channel:)` で入力を設定。入力（`TunerInputChannel`）とパラメーターの値（`TunerParameters`）は UserDefaults に保存し、プロジェクトには保存しない。
- **`TunerFeed`**: AU はエンジンにアタッチしない。`processInputAudioBuffer`（入力タップのスレッド）が `process(_:)` を呼び、ウィンドウが開いている間、選んだチャンネルを最大 1,024 フレームずつコピーして、それを返す pull ブロックとともに AU の `renderBlock` を呼ぶ。最初のバッファと、タップのレートが変わったときに、両バスをそのレートのモノラルにして描画リソースを確保する。設定はメインスレッドから `NSLock` の下で変え、タップは `try()` だけを使い、ロック中はそのバッファを飛ばす。

### `TrackRenderer.swift`（v2.0 新規）
トラックのクリップを再生する仕組み。以前はクリップ 1 つにつき 1 つの `AVAudioPlayerNode` を使っていたが、`play(at:)` は 1 回ごとにレンダー 1 回分待たされ、その間エンジンのロックを握るため、クリップが多いと再生開始時に UI 全体（カーソル・メーター）が止まった。

- **`TrackPlaybackPlan`**: メインスレッドでクリップから作る値（ファイル、位置、ゲイン、区間、`spans`）。読み込みスレッドは `AudioClip` に触れない。
- **`TrackRenderer`**: `AVAudioSourceNode` を 1 つ持つ（描画クロージャはレンダラーを弱参照で持ち、解放後に呼ばれたら無音を返す。切り離した後にエンジンがもう 1 回呼ぶことがあるため）。描画スレッドは、先読み済みのブロック（4,096 フレーム × 48 スロット、約 4 秒）から自分の位置の分をコピーするだけ。タイムラインのフレーム位置は「`anchorFrame` が `anchorHost` に聞こえる」対応を、最初のサイクルでサンプル時刻に換算して求める。スロットは連番（書き込み中は奇数）で守り、描画スレッドは待たず、書きかけのブロックは鳴らさない（無音にして `underruns` を数える）。録音中のミュートは約 5 ms のランプ。
- **`TrackStreamer`**: 全レンダラーを順番に回るバックグラウンドスレッド（1 回に各トラック最大 4 ブロック）。再生位置の先のブロックを、計画に従ってファイルから読み、ゲインとフェード・クロスフェード（`ClipLayering.Envelope`）を掛けてミックスする。計画が変わると、再生位置の 2 ブロック先以降を読み直す（直前のブロックは書き換えない）。ファイルは先読みの範囲で使うものだけを開く。
- **`ClipReader`**: ファイルを出力レートのステレオとして読む。レートが違うファイルは `AVAudioConverter` で連続的に変換する。
- **アトミック操作**: Swift の Atomics は macOS 15 以降のため、`VST3Host/RealtimeAtomics.cpp` の `MyDAWAtomicLoad64`／`MyDAWAtomicStore64`／`MyDAWMemoryFence` を `@_silgen_name` で呼ぶ。

### `TransportLoop.swift`（V6.1 新規）
- `TransportLoop`: トランスポートの時計から曲の中の位置を求める値（`offset`、`start`、`end`）。`position(_:)`、`framesLeft(from:)`、`isRepeating`。`TrackRenderer`、`InstrumentMIDIFeeder`、`VolumeAutomationAudioUnit`、メトロノーム、再生位置がこれを使う。
- `AudioEngineManager.setRepeatRange(_:entering:)` → `updateTransportLoop` が、再生中の変更をそのまま反映するか、`seek` で再生し直す。働くのは普通の再生だけ（`isRepeatablePass`）。`InstrumentMIDIFeeder` は折り返しで、`MIDIPlaybackPlan.returnMessages(to:from:)` のメッセージを送る。

### `InstrumentHost.swift`（V4.0 新規）
- **`MIDIPlaybackPlan`**（Sendable）: インストゥルメントトラックの MIDI を、タイムラインのフレーム（出力レート）と詰めたメッセージ（status | data1 << 8 | data2 << 16 | length << 24）の配列にしたもの。`make(for:bpm:sampleRate:)`（メイン。ミュートしたクリップ・ノートを除き、ノートはクリップの終わりで切る。同じフレームでは ノートオフ → その他 → ノートオン）、`chase(before:)`（その位置までのプログラム・CC（120 未満）・ピッチベンド・プレッシャー。後でベンドするチャンネルは中央から）。
- **`InstrumentMIDIFeeder`**: 1 つの音源へ MIDI を渡す。`attach(to:sampleRate:)` で `scheduleMIDIEventBlock` を取り、レンダーオブザーバー（PreRender、サイクルで最初に引かれたバス）を付ける。即時のキュー（`enqueue`、`silence`＝全チャンネルのサスティンオフと All Notes Off）と計画の再生（`setPlan`、`start(anchorHost:anchorFrame:renderFrom:chase:)`、`setAnchorFrame`、`stop`）。描画側は `os_unfair_lock_trylock` だけで、取れない周期は次へ回す。計画のノートだけを数え（鍵盤の音は数えない）、新しい計画では鳴っているノートのうち以降で離されないものだけを止め（`reconcileActiveNotes`）、停止で全部止める。
- **`MIDIInputManager`**: CoreMIDI のクライアントと入力ポート（MIDI 1.0 プロトコル）。全ソースに接続し、構成の変化で接続し直す。チャンネルボイスメッセージ（UMP の type 2）を、パケットのホスト時刻と一緒に `onMessage` へ渡す（CoreMIDI のスレッド）。
- **`MIDIRecordMode`**: `.overdub`／`.replace`。
- **`MIDIRecordingTake`**（@MainActor）: 録音中の 1 トラック分。`receive(_:at:range:bpm:)`（ノートオンは範囲内だけ、押している音の離鍵は常に）、`grow(to:bpm:)`、`closeHeldNotes(at:bpm:)`。

### V4.0（MIDI）で変わった既存の音声コード
- **`AudioEngineManager`**: インストゥルメントトラックごとに音源（`instrumentUnits`、`instrumentPluginIDs`）とフィーダー（`instrumentFeeders`）を持つ。`syncInstrument`（非同期に作り、出力バスに形式を設定し、トラック出力ミキサーの空きバスへつなぐ。新しい選択が来たら古い作成は捨てる）、`removeInstrument`、`updateLiveMIDITargets`（R が ON のインストゥルメントトラックの音源へ鍵盤を流し、外れた音源は鳴りやませる）、`sendLiveMIDI(to:status:data1:data2:)`、`updateMIDIPlans()`（テンポ変更時）。`startPlayback`／`updateRendererAnchors`／`stopRenderers` がフィーダーも開始・再アンカー・停止する。遅延補正のトラック遅延に音源の遅延を加える。MIDI 録音は `beginMIDICapture`／`drainMIDICapture`（30 Hz）／`finishMIDICapture`（`stop` の最初、トランスポートの時計がまだ有効なうちに）。`replacePluginAudioUnit` は `contextName` に nil を代入しない（他社の一部の音源が落ちる）。AU の生成（`AVAudioUnit.instantiate`）は、音源・インサート・FX・マスターのすべてをメインスレッドで行う。プロセス内の AU はコンストラクターが呼び出し元のスレッドで動き、プラグインによってはそこで `WKWebViewConfiguration` を作るため、メインスレッド以外だと WebKit の初期化で異常終了する。読み込み中は UI が止まる（実測は 1 個あたり最長約 1.6 秒）。
- **`HostMusicalContext`**: AU へ渡す `musicalContextBlock` と `transportStateBlock` は、テンポ・拍位置に加えて `samplePosition`（再生位置のサンプル数）を返す。歌声合成のように自分のタイムラインを持つプラグインは、拍位置ではなくこの値に従う。停止中の位置は再生ヘッド（`currentTime` の setter が `playheadSeconds` に書く）で、サンプルレートは `setupEngine` が設定する。
- **`PluginManager`**: `availableInstruments`（`kAudioUnitType_MusicDevice`）をエフェクトとは別に検出する。VST3 の除外判定には音源の AU 名も使う。

### `DelayCompensationAudioUnit.swift`（v1.8 新規）
`StereoDelayLine`（レンダースレッド用のリングバッファ。保持できない遅延は素通し）と、`delayFrames`・`isMuted`（約 5 ms のランプ）・`meter` を持つアプリ内 AUv3（`aufx`/`dlcp`/`MyDW`）。`RenderPeakMeter` はトラックのドライ経路で入力のピークと描画回数を記録する（レンダースレッドは `os_unfair_lock_trylock` が取れたときだけ渡し、取れなければ次の回へ持ち越すので待たない）。最大 1 秒まで。自身のレイテンシーは 0 と報告します。V5.3 からは、入力をチャンネルメーターの OUT として取り込みます。FX は後段のミキサーでミュートするため、`isMeteredSilent` のときは無音として取り込みます。`VST3AudioUnit` も `StereoDelayLine` を使い、バイパス時の出力をプラグインのレイテンシー分だけ遅らせます。

`AudioEngineManager.updateLatencyCompensation()` は各チェーンの `auAudioUnit.latency` を合計し（OFF のプラグインも含む。OFF の間は `PluginSwitchAudioUnit` が素通し音を同じだけ遅らせる）、D = FX チャンネルの遅延の最大値を求めて遅延ノードに設定し、全プラグインに `kAudioUnitProperty_Latency` のリスナーを付け、再生中に値が変わったら各レンダラーの `anchorFrame` を合わせ直します（`updateRendererAnchors`）。`transportPreRoll` P = D ＋ トラックのインサートの遅延の最大値。トランスポートの開始時刻はエンジンの計算済み区間の先（`lastRenderTime` から IO バッファ 2 つ分・最低 50 ms）に P を足した時刻で、各トラックのレンダラーは自分の先読み（自分の遅延 ＋ D）だけ早く音を出すので、開始位置以降の音は欠けません。録音は、開始時刻が決まった後・レンダラーの開始前に呼ばれる `beforePlayersStart` で、テイクのファイル作成と入力の取り込みを始めます。`exportMasterMix` はエンジンの処理開始を待ってから、同じ方法でトランスポートを始め、`ExportWindow` で「開始位置の音が聞こえるホストタイム（＋マスタープラグインの遅延）」から `end − start` 秒分のフレームだけをタップから切り出します。範囲を取り込みきれなかったときはエラーにします。

### `PluginSwitchAudioUnit.swift`（v3.0 で追加）
チェーンの各プラグインの ON／OFF を、プラグイン自身のバイパスに頼らずに行うアプリ内 AUv3 の組（取り込み `aufx`/`pscc`/`MyDW`、切り替え `aufx`/`pswo`/`MyDW`。どちらも同じクラスで、`role` で動作が変わる）。2 つは `PluginSwitchKernel` を共有する。
- **取り込み**（プラグインの前）: 入力をそのまま通し、リングバッファ（最大 1 秒＋1 回分）に記録する。
- **切り替え**（プラグインの後）: `isEnabled` なら入力（＝プラグインの出力）をそのまま、OFF なら同じ描画回に記録した入力を `latencyFrames` だけ遅らせて出す。切り替えは 10 ms のクロスフェード。プラグインは同じフレーム数で前段を引くので、取り込みと切り替えの位置はそろう。
- フラグを変えるだけでつなぎ替えないので、再生中でも切り替えられる。OFF のプラグインはバイパスせずに動かし続ける（CPU は下がらない）。
- 導入の理由: 他社のあるリバーブはバイパス時に左入力を左右両方へ出し、同じチェーンの前にあるプラグイン（MyReverb）までモノラルにしていた。

### `ObjCExceptionCatcher.swift`（v3.0 で追加）
AVAudioEngine は、接続できないノードやフォーマットを渡されると ObjC 例外を投げる。Swift では捕まえられず、アプリが異常終了していた。`ObjCExceptionCatcher.run { … }` は、C++ ライブラリ側の `MyDAWCatchObjCException`（`VST3Host/ObjCExceptionCatcher.mm`、`@try`／`@catch`）を `@_silgen_name` で呼び、例外が出たら「名前: 理由」を返す。`value(_:_:)` は戻り値のある呼び出し用（例外時は代わりの値）。例外で中断されたクロージャが保持していたものは解放されない（漏れる）ため、`withoutActuallyEscaping` は使わない。グラフの呼び出しのほか、`engine.start` と `prepare`、メトロノームとウォームアップのプレイヤー、プラグインの `fullStateForDocument` の読み書きも保護する。MainActor のタスク中の例外を AppKit が飲み込むと、次の `MainActor.assumeIsolated` が原因と離れた場所で落ちる（テストプログラムで確認）。そのため MyDAW 自身のメインスレッドのタイマーと監視は、そのチェックを省いた同じ呼び出しの `onMainThread { … }` を使う（SwiftUI 内部の呼び出しは残る）。`Int64(saturating:)` は、何が来るかわからない Double を変換する（NaN は 0、±1e15 に収める）。秒をフレームやティックに直す箇所で使う。

`AudioEngineManager` のグラフ操作はすべてこれを通す: `engineConnect`（3 種類）、`engineDisconnectOutput`／`engineDisconnectInput`、`engineAttach`／`engineDetach`、`engineOutputPoints`（例外時は空）、`installTapGuarded`。失敗は `guardedEngineCall` が `print` と `noteGraphEvent` に記録し、処理は続ける。

### `MonoDownmixAudioUnit.swift`
各トラックの出力ミキサーの直後に置くアプリ内 AUv3（`aufx`/`mndx`/`MyDW`）。`isMono`（トラックがモノラル）のときは `(L + R) / 2` を L/R 両方に書き、それ以外はそのまま通します。モノラルのクリップは `TrackRenderer` が L = R に展開して届けるので、どちらの場合も変化しません。V5.3 からは `gain`（フェーダー音量。5 ms で滑らかに変わる）も掛けます。FX のフェーダーと、マスター音量の前（素通し）にも同じユニットを使います。チャンネルメーターの IN は、`gain` を掛ける直前の信号を取り込みます。

### `VST3NativeInstance.swift`
C++ ブリッジのハンドルを保持する Swift ラッパー（`@unchecked Sendable`）。
- **`init?(descriptor:sampleRate:maxFrames:)`**: モジュール読込とコンポーネント初期化。
- **`processStereo(...)`**（RT）: `maxFrames` 単位に分割して処理。
- **`captureState()`／`restoreState(_:)`**、**`attachEditor(to:)`**（`resizeView` コールバック登録）、**`currentEditorSize()`**、**`removeEditor()`**、`latencySamples`。
- **deinit**: エディタを外して `MyDAWVST3Destroy`。

### `ChannelMeterCapture.swift`、`ChannelMeterAnalyzer.swift`、`ChannelMeterHost.swift`、`ChannelMeterView.swift`（V5.3 新規）
- `ChannelMeterCapture`: 描画スレッドが書き、計算のキューが読むステレオのリングバッファ。
- `ChannelLevelDetector`: PEAK・VU（0 VU = −18 dBFS の正弦波）・RMS・ラウドネス（M／S／I）を同時に測る。`ChannelSpectrum`: 1/24 オクターブ幅の帯域のスペクトラムとピークカーブ。`ChannelMeterAnalyzer` が両方を専用のキューで動かす。
- `ChannelMeterHost`: ウインドウ（780 × 430）、対象のチャンネル、位置と設定の保存。
- `ChannelMeterView`: AppKit の描画。動かない部分と動く部分（`LevelsView`）を分ける。

### `AudioLoadMonitor.swift`（v1.8 新規）
ステータスバー用のオーディオ処理負荷と音飛びの検出（`@MainActor`。`AudioEngineManager.loadMonitor` が保持し、`init` で `start(engine:)`、`shutdown` で `stop()`）。
- **負荷**: `engine.outputNode.audioUnit` に `AudioUnitAddRenderNotify`（バス 0 のみ）を付け、pre／post render の間を `mach_absolute_time` で計測。負荷＝描画時間 ÷ 1 サイクルの長さ（`frames / sampleRate`）。描画スレッドは事前確保した `RenderStats` に累計とピークを書くだけ（ロック・メモリ確保なし）。
- **音飛び**（0.3 秒以内の重複は 1 回）: 負荷 > 1 のサイクル、デバイスのサンプル時刻が先へ飛んだとき（サイクルの抜け）、出力ユニットの現在のデバイス（`kAudioOutputUnitProperty_CurrentDevice`）からの `kAudioDeviceProcessorOverload`。入力使用時はこれが入出力の集約デバイスなので `inputNode` には触れない（入力のないエンジンで触れると構成が変わるため）。 通知は専用のキュー `overloadQueue` で受ける。Core Audio は I/O スレッドから同期的に呼ぶので、メインのキューで受けると、エンジンの停止・開始を待つメインスレッドと互いに待ち合い、15 秒の時間切れまで止まる（v5.3 で修正）。
- **再起動の扱い**: 0.25 秒を超える空白、またはサンプル時刻の巻き戻りを再起動とみなし、続く 16 サイクルは計測も判定もしない。デバイスのオーバーロード通知は 1 秒間無視。
- **メイン側**（10 Hz Timer）: 公開するのは `load`（区間のピーク。上昇は即時、下降は 0.75 の平滑化、0.5% 単位）と `isShowingDropout`（最後の音飛びから 3 秒、`dropoutDisplaySeconds`）だけ。`averageLoad`・`peakLoad`（直近 1 秒）、`processCPU`（`getrusage`、全コア比）、`dropoutCount`、`lastDropoutDate` はツールチップ用の通常プロパティ。1 秒ごとに出力ユニットやデバイスの変化を確認し、付け直す。
- **テスト用**: UserDefaults の `MyDAW.loadTestOffset`（%）を描画スレッドで各サイクルの負荷に加算し、色や音飛び表示の経路を確認できる（`open MyDAW.app --args -MyDAW.loadTestOffset 70`、または `defaults write com.tokada.MyDAW MyDAW.loadTestOffset -int 70`。`defaults delete …` で解除）。有効な間は黄色の「TEST +n%」を表示。

### `PluginManager.swift`
- **`TrackPluginDescriptor`**: ID、名前、種類（AU／VST3）、bundle パス、VST3 UID、AU コンポーネント記述、有効状態、UI 互換性。`isInstalled` はプラグインがこの Mac にあるか（AU は `AudioComponentFindNext` で登録を確認、VST3 は保存した bundle パスの存在）。使用不可のインサートのツールチップで「見つかりません」と「使用できません」を分けるのに使う。
- **`discoverAvailablePlugins(onLog:completion:)`**: バックグラウンドで AU（`AudioComponentFindNext`）と VST3 を検出。**同名の AU がある VST3 は除外**。MyDAW 自身が登録する内部 AU（メーカーコード `MyDW`：Mono Downmix、VST3 Host、Delay Compensation、Input Monitor）は一覧に出さない。内蔵エフェクト（メーカーコード `MyDA`）は通常の AU と同じく一覧に出す。ただし MyTuner は出さない（`BuiltInPlugins.isHiddenFromInserts`、v3.1）。
- **VST3 検出**: `scanVST3Bundle` → キャッシュ（パスと更新日時）を確認 → なければ `runScanChild`（`MyDAW --scan-vst3 <path>`、60 秒でタイムアウト、クラッシュ時は空結果をキャッシュ）。
- **`runVST3ScanChildIfRequested()`**: 子プロセス側の処理（列挙して `MYDAW_VST3_SCAN_RESULT:` 付き JSON を出力）。

### `BuiltInPlugins.swift`（v3.0 で追加）
- **`BuiltInPlugins.manufacturer`**: 内蔵エフェクト（「MyDAW: MyReverb」など）のメーカーコード `'MyDA'`。プロジェクトに保存されるため変更不可。`PluginManager` が隠す `'MyDW'` にしてはいけない。
- **`BuiltInPlugins.registration`**: 最初に参照されたときに一度だけ `MyPlugInCatalog.registerAll(manufacturer:vendorName: "MyDAW")` を呼ぶ static。`MyPlugInCatalog.plugIns` の全エフェクトを `AUAudioUnit.registerSubclass` でプロセス内に登録する。
- **`BuiltInPlugins.isHiddenFromInserts(_:)`**（v3.1）: MyTuner（`MyDA`/`MTun`）なら true。トランスポートバーから開くため。

### `Sources/BuiltIn/MyPlugIn/`（v3.0 で追加）
`scripts/sync-myplugin.sh` が作る `../MyPlugIn/Sources` のコピー（Swift ファイルのみ。同期のたびにフォルダを削除して作り直す）。ここでは編集しないこと。詳しい仕様は MyPlugIn 側（`Docs/My*.md`）にある。
- **`MyPlugInCore`**: `MyFXAudioUnit`（共通の `AUAudioUnit` 基底クラス。パラメーター、状態、遅延、エディタ）、`MyFXParameter`、`MyFXExtensionViewController`（MyPlugIn の AUv3 アプリ拡張の principal class。MyDAW のプロセス内では使わない）、共通エディタ（`MyFXEditor`。`MyFXEditorViewController` が SwiftUI のエディタを `NSHostingView` で表示。`contextName` から取ったチャンネル名のヘッダー、IN／OUT メーター、フェーダー、つまみ、`MyFXEditableValue`）、描画まわりの補助。
- **エフェクト**: `MyReverb`、`MyDelay`、`MyChorusPan`、`MyChannelStrip`、`MyMaximizer`、`MyDeEsser`、`MyExpander`、`MyOverDrive`、`MyAmbient`、`MyTuner`。それぞれ `…AudioUnit`、カーネル（DSP）、パラメーター、エディタからなる。MyReverb のパラメーターは HPF・LPF・RT・PD・MIX・WIDTH（アドレス 0〜5。WIDTH は後から追加したアドレスで、WIDTH を含まない保存データでは 100 %）。エディタの絵（v5.2）は `ReverbDecayGraph`・`ReverbFilterGraph`・`ReverbWidthPicture` で、ドラッグは共通の `ReverbPictureDrag`。MyDelay の `DelayPatternGraph`（v5.2）は、`DelayPattern` が設定から求めたエコーを描く（カーネルの出力と一致することをテストで確認）。MyChorusPan のパラメーターはモードごとに 10 番台（Chorus Pedal 10〜、Flanger Pedal 30〜、Auto Pan 40〜。0 はモード。モード番号の 1 と 20 番台は削除した機能の欠番で、保存データの 1 は Chorus Pedal で開く）。カーネルは `ChorusPanKernel`、LFO は `ChorusPanLFO`、エディタは INIT・ボタンの行・SPEED ランプ（`ChorusPanLampModel` が 60 Hz でカーネルの LFO 位相を読む）を持つ。MyMaximizer のパラメーターは input_gain 0、mode 1（0 = CLASSIC、1 = MODERN）、upward 10、output_level 20、threshold 22、character 24、release 30、attack 31。`MaximizerKernel` が CLASSIC（`MaximizerUpward`・`MaximizerLimiter`）と MODERN（`MaximizerModernUpward`・`MaximizerModernLimiter`）を切り替え、どちらも遅延は 10 ms。切り替えは 20 ms の助走の後に 10 ms のクロスフェード。mode を含まない保存データは `MyMaximizerAudioUnit.fullState` が CLASSIC で開く。MyDeEsser（v3.1。input_gain 0、frequency 10、threshold 20、attack 21、release 22、stereo_link 23、listen 30）は `DeEsserCrossover`（TPT SVF による LR4）で分けた高域だけを `DeEsserGainChain`（最小値ホールド → ATTACK/RELEASE → 平均、2 ms 先読み）で THRESH に抑え、`latencySamples` で 2 ms を報告する。エディタは帯域グラフ・SIB／GR メーター（`DeEsserDisplayModel`、30 Hz）を持つ。MyChannelStrip の位相・入れ替え・WIDTH（v5.2。phase_l 210、phase_r 211、swap_lr 212、width 213）は `ChannelStripStereo` が 1 つの 2×2 行列として平滑しながら掛け、これらを含まない保存データでは初期値（素通し）になる。MyExpander（v5.2。threshold 0、ratio 1、range 2、attack 10、hold 11、release 12、look_ahead 20）は `ExpanderCurve` の静特性に、直近 10 ms のピーク（`ExpanderPeakWindow`）を入れてゲインを決める。MyAmbient（v5.2。type 0、size 1、mic 2、decay 10、tone 11、low_cut 12、width 13、room 20、room_only 21）は `AmbientRoom` が作る片側 24 本（BOOTH は 16 本）の不規則な反射を拡散し、8 本の FDN の短い余韻につなぐ。原音はそのままで、ROOM の量だけ足す。グラフも同じ反射の表から描く。MyOverDrive（v5.2。gain 0、threshold 1、softness 2、asymmetry 3、crush_on 10、crush_bits 11、crush_rate 12、low_cut 20、tone 21、level 30、mix 31）は `OverDriveOversampler`（直線位相ハーフバンド 2 段、4 倍）の中で `OverDriveShaper` を掛け、エディタの絵も同じ `OverDriveShaper`・`OverDriveQuantizer` で描く。MyTuner（v3.1。calibration 0、mode 1、strobe 2）は音を素通しする。`TunerKernel` はエディタが見えている間だけ、モノラルの和をローパスして約 12 kHz に間引き、リングに書く。エディタの `TunerDisplayModel` が 60 Hz で `TunerAnalyzer`（`TunerPitchDetector` の YIN 法）を動かし、`TunerDisplayState`（針・保持・フェード・ストロボの位相）を持つ。
- **`MyPlugInCatalog`**: `plugIns`（メニュー順のエフェクト一覧）と `registerAll(manufacturer:vendorName:)`。エフェクトは `#if canImport(…)` で import するので、同じファイルが MyPlugIn のパッケージでも MyDAW の単一モジュールでもビルドできる。

### `VST3HostBridge.swift` / `VST3Host.swift`
`VST3HostBridge.enumerate(bundleURL:)` は C++ の `MyDAWVST3EnumerateAudioEffects` を呼び、UID・名前・ベンダー・バージョンを返す（子プロセスでのみ使用）。`VST3Host.swift` はホスト抽象のプロトコルと未対応実装。

### `AudioDeviceManager.swift`
Core Audio HAL から入出力デバイス、入力チャンネル（モノ／ステレオ候補）、サンプルレート、バッファサイズを取得・設定。選択デバイスは UID で UserDefaults に保存。バッファサイズはプロセスごとの要求で終了とともに消えるため、`setBufferFrameSize` が成功したら UserDefaults（`MyDAW.bufferFrameSize`）に保存し、`ProjectState` の初期化で `restoreSavedBufferFrameSize()` が設定し直す。エンジンへの実際の割り当ては `AudioEngineManager.bindIODevice`（macOS 既定デバイスの切り替え）が行う。

### `DeviceSettingsRecord.swift`（V5.5 新規）
MyDAW が変えた既定の入出力デバイス（UID）とサンプルレートを、元の値と変えた値の組で記録する。`AudioEngineManager` が変更の直前に `write`、元に戻したときと再起動で引き継いだときに `removeOwn`。起動時は `adoptSettingsLeftByAbnormalEnd()` が、残った記録の元の値を引き継ぐ。`Change.original(ifStill:)` は、今の値が変えた値のままのときだけ元の値を返す。

### `AudioDiskWriter.swift`
録音バッファをコピーしてシリアルキューで 24-bit WAV へ書き込む。ファイル名（`RecordingFileName`）は `<トラック名>_<テイク番号>.wav`（例 `Bass_001.wav`）。トラック名は、どの言語の文字も残し（NFC に正規化）、空白と `_` の連続は `_` 1つにまとめ、その他の記号は取り除き、40 文字で切ります（何も残らなければ `Track`）。テイク番号は、Recordings と Recordings/Unused で使われている最大の番号 ＋ 1。ファイルは `init` で作られるので、同じ名前のトラックを同時に録音しても番号は重なりません。逆再生は `Reverse_<トラック名>`、取り込みは `Import` を元にした名前（`Import_001.wav`）。（v1.8 より前は `Rec_<トラック名>_<ID6桁>_<ch>ch_<rate>_24bit_<日時>.wav`、`Import_<名前>_<16進8桁>.wav`、`Reverse_<ファイル名>_<16進8桁>.wav`）`finalize()` で確定して URL を返す。

### `GenericAUParameterView.swift`
AU のパラメータツリーからスライダー一覧を生成する汎用 UI（カスタム GUI が無い／使えない場合）。

---

## 4. ビュー（`Sources/Views`）

### `MainDAWView.swift`
上からトランスポート、アレンジャー、ミキサー、ステータスバー（デバイス、MIDI 入力、`AudioLoadIndicator`、ショートカットの案内）を配置。タイトルバーの帯（`.hiddenTitleBar` で標準のタイトルは非表示）の中央に `ProjectState.openProjectName` をオーバーレイで表示する（帯の高さは GeometryReader の `frame(in: .global).minY`＝内容の上端までの距離。その分だけ上にずらして表示し、クリックは通す。`ignoresSafeArea` した GeometryReader の `safeAreaInsets.top` はこの環境では 0 になり使えなかった）。ウィンドウのタイトル（`navigationTitle`）も「MyDAW - <名前>」にする（Window メニュー・Mission Control 用。プラグインのウィンドウとは「MyDAW」で始まるかで区別している）。`currentProjectURL` は表示を更新するため `@Published`。起動ログ（プラグイン検出の進捗。表示を終えたらビュー階層から外す）、マスター書き出しダイアログ、ウィンドウを閉じる時の確認、キー処理（`SpacebarHandler`: ⌘Z／⇧⌘Z／⌘Y、← で先頭へ、R で録音（`toggleTransport(recordArmedTracks: true)`。録音ボタンと同じ。キーリピートは無視）、⌘X／⌘C／⌘V／⌘A と、右クリックメニューのクリップ操作 ⌘T（分割）／⌘D（複製）／⌘J（MIDI クリップの結合）／⌘M（ミュート）を `EditCommand` として処理、Esc で選択解除（イベントは通過させる）。テキスト入力中は処理しない）を含む。
- **`MasterExportDialog`**: ファイル名欄（拡張子は形式に合わせて表示）、保存先と**変更…**、形式、サンプルレート（MP3 は 44.1／48 のみ）、続いて WAV ならビット深度、MP3 ならモードとビットレート／VBR 品質、開始・終了（秒）、2 段階の進捗バー。設定を変えると `ExportSettings.normalize` で正し、「完了」表示を消す。`ExportEncoder.isMP3Available` が false なら MP3 を無効にする。
- **最小サイズ**: 外枠は `.frame(minWidth: 800)` だけで、高さの下限は付けない（付けると内容の最小の高さが隠れ、ウィンドウが内容より小さくなってトランスポートとミキサーが切れる）。ウィンドウの最小の高さ＝トランスポート＋アレンジャーの最小（`minimumArrangerHeight` = 180pt）＋ミキサー＋ステータスバー。
- **アレンジャーの高さ**: `arrangerHeight` を読み取り、`MixerView` へ `growthLimit`（アレンジャーが最小になるまでの余り）として渡す。
- **`TitleBarZoomHandler`** を背景に置く（`WindowCloseHandler.swift`）。
- **`SpacebarHandler`**（背景の `NSViewRepresentable`）がアプリ全体のローカルモニターを置く。`keyDown`: ⌘Z／⇧⌘Z／⌘Y、⌘X／⌘C／⌘V／⌘A、⌫／⌦（削除。`deleteSelectedClip`、ピアノロールがキーを持つ間はノート。アレンジャーはフォーカスを取らず `onDeleteCommand` が届かないため、ここで受ける）、⌘T／⌘D／⌘J／⌘M（メインウインドウだけ。プラグインのウインドウではキーを通し、⌘M はそのウインドウをしまう。ウインドウメニューの「しまう」は `MyDAWApp` の `CommandGroup(replacing: .windowSize)` でキーなしにしてある）、R（録音）、←（巻き戻し）、Esc（選択解除。イベントは先へ渡す）、プラグインのウインドウ（`pluginWindowIdentifier`）での Space（メインウインドウでは再生ボタンの `keyboardShortcut`）。編集可能な `NSTextView`／`NSTextField` がファーストレスポンダーの間はキーをそのまま通す（`isEditingText`）。`leftMouseDown`: メインウインドウ（この representable のウインドウ）とプラグインのウインドウでは、まず `FirstMouse.enable(for:in:)` を呼び、その後、ファーストレスポンダーの外をクリックしたときはファーストレスポンダーを外す。
- **`FirstMouse`**（v3.0）: ウインドウがキーでないかアプリが非アクティブのとき、コンテンツビュー内のクリック位置のビューを hitTest し、そのビューが `acceptsFirstMouse` を断る場合は、そのクラス（`object_getClass`）のメソッドを true を返す実装に置き換える（`class_replaceMethod`、クラスごとに 1 回）。AppKit がクリックを配る前に行う。
- **`refreshToolTips()`**: プロジェクトを開いたとき・起動ログが消えたときに、メインウィンドウの幅を 1pt 変えて戻し、ツールチップ領域を再登録させる（オーバーレイが消えただけでは SwiftUI が再登録しないため）。

### `ProjectSelectionView.swift`
起動画面。New Project（保存パネルで指定）と Open Project（⌘O、`.mydaw` を選択）。バージョン表示。ボタンの下に「最近使ったプロジェクト」一覧（`RecentProjects.shared`、スクロール可、520 × 240 pt）。各行 `RecentProjectRow` は名前をオレンジのリンクで表示（ホバーで下線と指カーソル、ツールチップにパス、クリックで `onOpenRecent`）し、右に最終保存日時。ファイルがない項目は取り消し線付きでクリック不可。右クリックメニューに Remove from List。

### `AudioLoadIndicator.swift`（v1.8 新規）
ステータスバーの「CPU [バー] 34% ●音飛び」。`AudioLoadMonitor` を監視（再描画はこのビューだけで最大 10 Hz）。バー（64 × 7 pt のカプセル、0.1 秒のリニアアニメーション）の色は緑（0）→黄（0.6）→オレンジ（0.8）→赤（1.0）を補間。数値は 100% を超えることもある。音飛びマークは非表示でも場所を確保（opacity）し、表示がずれない。ツールチップは表示時に文字列を作る AppKit のツールチップ（`DynamicToolTip`、`NSViewToolTipOwner`）で、頻繁な再描画でも表示される。

### `TransportBarView.swift`
- ボタン（左から）: 設定、Undo、Redo、Rewind、リピート（`setRepeatEnabled`。録音中は無効で、ON ならボタンとルーラーの範囲をグレーで表示、V6.1）、Play／Pause（Space）、Record（armed トラックを録音。R キー）、P（パンチ有効化）、ロールバック（↺ と小節数。`recordRollbackEnabled` を切り替え。パンチ ON の間は薄く表示、再生中は無効。ツールチップは `rollbackHelp`）、メトロノーム（再生・録音中も切り替え可。右クリック（`RightClickCatcher`：ローカルイベントモニター）でクリックの音量の縦フェーダー `ClickVolumeFader` をポップオーバーで開き、`metronomeVolume` を再生中も即時変更）、チューナー（v3.1。音叉。`isTunerVisible` を切り替え。開くとき、選択中のトラックが録音待機ならその入力をチューナーの入力にする）、保存、開く、スナップ、自動スクロール（`ProjectState.autoScrollEnabled`。UserDefaults `MyDAW.autoScroll` に保存）。ツールチップは標準 `.help`。 P は `isRecordPass` の間は無効で、パンチが ON ならその間、パンチ範囲のバーと同じく、範囲外では `Blinking` で点滅し、範囲内の録音中（`isPunchRecording`）は点灯する（v3.1）。
- 表示: TIME（時間／小節・拍。V5.3 からクリックで `showsBeats` を切り替え、ルーラーも変わる。専用のボタンは廃止）、TEMPO（BPM 入力 20〜400）、FORMAT（24-bit WAV とサンプルレート）。幅は中身に合わせる。
- 幅が足りないとき（`TransportBarLayout`。`GeometryReader` で幅を受け取る）: 右側の 3 本のスライダーを 40 まで縮め、それでも足りなければ波形、トラックの高さ、時間軸ズームのスライダー、FORMAT、METER、拡大・縮小ボタン、AI ランプ、TEMPO の順に隠す（`Part` の並び順）。左のボタン、TIME、チャットボタンはいつも残る。バーの高さは 62 で固定。Windows 版と同じ規則（TEMPO を隠すのは Mac 版だけ）。
- 右側: 時間軸ズーム、トラック高さ倍率、波形縦倍率（v2.1 でマスター音量のスライダーは削除。マスター音量はミキサーの MASTER フェーダーで操作）。
- **`BufferSettingsView`**（歯車、見出し「Settings」。`projectState` も受け取る）: `Divider` で区切った大項目ごとに `sectionHeader` と説明文（`note`）— 環境（言語、`AppLanguage`）、オーディオ（録音フォルダ、入力／出力デバイス、サンプルレート 44.1〜96 kHz、バッファサイズ）、補正（録音遅延（オプション）、クリックタイミング）、その他（クリックの音量、録音時のロールバックの小節数。`commitRollbackBars` が Return か適用で 1〜16 に収める）。言語・デバイス・サンプルレートの変更が適用されると `onAudioDevicesChanged` で再起動の確認を呼ぶ。

### `ArrangerView.swift`
トラックヘッダーと波形レーンの並び（`visibleRows`。フォルダの行は `FolderHeaderView` と空のレーン `FolderLaneView`。フォルダ内のトラックは `folderIndent` だけ右へずらし、左にフォルダ色の線 `FolderIndentGuide`）、ルーラー（秒または小節・拍、クリックでシーク。再生中のシークは再生のまま、録音パス中だけ録音を続ける）、プレイヘッド、パンチ範囲（ルーラー上の左右ハンドルを拍単位でドラッグ）、＋メニュー（オーディオトラックを追加／フォルダを追加）、自動スクロール（`autoScrollEnabled` が ON のときだけ、再生位置が右端 10% に入ると先へ送る）、枠選択の矩形と範囲選択の帯の表示。 パンチ範囲のバー（`PunchRangeOverlay`）は、`isRecordPass` の間、パンチイン前・パンチアウト後は点滅し、範囲内で録音中（`isPunchRecording`）は点灯する（v3.1）。パンチが ON なら赤で「パンチ」、リピートが ON なら緑で「リピート」、どちらも OFF なら灰色で文字なし（V6.1）。R が ON のトラックの波形レーン（`WaveformLaneView`）は背景を赤みのある色にする。
- **ヘッダのツールチップ（`TrackRowsPointer`、`trackRowHelp`）**: SwiftUI は、縦スクロールでミキサーの下に隠れたヘッダの `.help` を、ミキサーの上にポインタがあるときにも出す。トラック行のスクロールビューの `onHover` で `TrackRowsPointer.isInside` を設定し、環境値 `trackRowsPointer` で渡す。`TrackHeaderView`／`FolderHeaderView` のツールチップは `.trackRowHelp` で付け、ポインタが行の中にある間だけ出す（外では空文字）。`TrackRowsPointer` は `ObservableObject` で `@State` に保持し、出入りで更新されるのはツールチップの部分だけ（アレンジャー全体は作り直さない）。
- **座標空間 `timelineScroll`**: 波形レーン全体の ZStack に付ける。`trackTopY`、`trackID(atTimelineY:)`、枠選択、範囲選択、クリップのドラッグはこの座標で測る。
- **クリップのドラッグ表示**: `clipDragPreviews` が `clipDragPreview` の全クリップを、自分のトラックの位置から縦の移動量だけずらして描く（波形・フェードは移動先の重なりで表示）。
- **トラックとフォルダの並べ替え**: 波形レーンの領域は表示域の下端まで広げてあり、最後のトラックより下へドラッグしたレーンも切れない。ヘッダの `DragGesture`（`reorderGesture`、4pt 以上、ヘッダ列の座標空間 `trackHeaderColumn`）。フォルダをドラッグすると中のトラックも一緒に動く（`reorderMovingIDs`）。`reorderDropTarget()` が落とし先（`RowDropTarget`：前に入る行、入るフォルダ、線の高さ、インデントの有無、閉じたフォルダ）を決める：動かす行を除いた行の間のうちポインタに最も近い所。トラックは、下の行がフォルダ内のトラックならそのフォルダ内。開いたフォルダのヘッダ・最後のトラックの直下は、ポインタがまだその行の上ならフォルダ内、下の行にかかればフォルダ外。閉じたフォルダのヘッダの中央半分の上ではそのフォルダの末尾。フォルダは、下の行がフォルダ・フォルダ外のトラック・末尾の所にだけ落とせる。`dropIndicator` が白い線（フォルダ内はインデント）か閉じたフォルダの枠を描く。`ReorderLift` はドラッグ中の行に枠・影を付けて手前に出す。離すと `moveTrack`／`moveFolder` をアニメーション付きで実行。
- **ヘッダの右クリックメニュー**（`headerMenu(for:)`）: `LaneMenuMonitor` で開く `NSMenu`。トラックならカレントにする。オーディオトラックを追加（`addTrack(above:)`）、フォルダを追加（フォルダ内のトラックでは出さない）、区切り線、トラックを複製／フォルダを複製（`canDuplicateRows`: 再生・録音中は無効）、区切り線、ミキサーに表示（`mixerScrollRequests` へ行 ID を送る）。
- **横スクロール**: `timelineScrollTime` の変更は `setTrackScrollOffset` でトラックの `NSClipView` を直接スクロールし（`followScrollTime`。クリップビューがすでにその位置なら何もしない。ズーム後は同じ時刻でもスクロール量が変わるので、時刻でなく pt で比べる）、次のメインキューで新しいレイアウトの後にもう一度合わせ直す（`scrollTo` は古いレイアウトで位置を決めることがあるため）。ズーム後は内容の幅が数回のレイアウトの後に広がり、それまでスクロールが手前で止められるので、`ScrollOffsetObserver` は内容（documentView）の大きさの変化も監視し、届いていない位置へ広がるたびにスクロールし直す。0.5 秒たっても届かなければ、`timelineScrollTime` をトラックの実際の位置に合わせる。`ScrollOffsetObserver` はユーザーのスクロールを `timelineScrollTime` へ戻し、毎回の位置を `TimelineScrollPosition.trackOffset` に知らせる。
- **ルーラーの位置**: ルーラーはトラックの実際のスクロール量でずらす（`TimelineScrollOffset` が `trackOffset` を使う。なければ `time × pixelsPerSecond`）。ズームでトラックが一瞬止められても、ボールと再生位置の線は一致する。
- **タイムラインの長さと幅**: `songLength()` ＝ 60 秒、最後のクリップの終わり＋5 秒、終了フラグ＋5 秒のうち最大。ルーラーのクリックや再生しっぱなしでは延びない。`timelineWidth(viewportWidth:)` ＝ 表示幅と、（曲の長さ・`parkedPlayheadTime`・`playheadExtentTime` の最大）× 拡大率の大きいほう。`playheadExtentTime` は再生・録音中だけ再生位置の 1 画面＋30 秒先まで上げ（自動スクロールに 1 画面先の内容が要る）、停止で 0 に戻す。`parkedPlayheadTime` は、停止中に曲の終わりより先にある再生位置を残す（それ以外は 0。クロックから更新するので、先頭へ戻すと幅も戻る）。`pastSongShade` が曲の終わりより先のルーラーとレーンを暗くする（黒 28%、操作は受けない）。
- **`ScrollThumbBar`**（V5.3）: スクロールバー（`axis` で横か縦）。つまみの位置と長さが見えている範囲を示す。ドラッグで動き、つまみの横のクリックで 0.9 画面分動く。`TimelineScrollBar`（トラック）と `PanelScrollBar`（ミキサー、ピアノロール）、縦の `PanelVerticalScrollBar`（トラックの右端。`trackRowsScroll`、`VerticalScrollObserver` が位置を知らせる。ピアノロールの右端。`PianoRollController.verticalScrollPosition`、単位はポイント。ルーラーと下の欄の横には出さない）が使う。`NSScroller` は、操作中の実行ループが再生位置とメーターのタイマーを止めるため使わない。
- **`ArrangerWheelMonitor`**: アレンジャー全体（ルーラー含む）でのスクロールホイールとピンチをローカルイベントモニターで受ける。ルーラー上のホイールとピンチはポインター位置を基準に時間方向ズーム、⌥＋ホイールはトラック高さ（ポインター位置を中心）、Ctrl⇧＋ホイールは波形縦倍率（shift による横スクロール変換にも対応）。処理したイベントはスクロールビューへ渡さない。

### `TrackHeaderView.swift`
幅は `ArrangerLayout.headerWidth`。左端のカラーバー（クリックで `TrackColorPalette`：16 色プリセット＋カスタム。フォルダとミキサーの線でも使う）、名前（ダブルクリックで編集。カレントトラックは白地に黒で反転表示、編集中は通常表示）、R／M／S／I（M／S の表示は `HeaderToggleLabel`：フォルダで有効な間はグレーで点灯し、ボタンは無効）、削除（ここまでが 1 段目で、最小の高さ `minimumRowHeight` 28pt でもすべて見える）、2 段目（`controlsRowHeight` 56pt 以上で表示）の `TakeModeControls`、モノ／ステレオ切替、A と音量、入力チャンネル選択、メーター（録音待機時は入力、それ以外は出力）、下端ドラッグで高さ変更（`VerticalResizeHandle`。画面座標で測り、倍率で割って `trackHeight` に反映。表示の高さは `minimumRowHeight` 以上）。中身は上詰めで、低いときはメーターから下が不透明な下端の帯の裏に隠れる。それ以外の所のドラッグはトラックの並べ替え（ジェスチャーは `ArrangerView` が付ける）。（v3.1）R が ON のトラックは背景を赤みのある色にし（選択中は少し明るく）、R のボタン面（`RecordArmLabel`）は録音を待つ間 `Blinking` で赤く点滅し、そのトラックの録音中（エンジンの `isRecording`。パンチなら範囲内だけ）は点灯する（録音中も半透明にしない）。`Blinking` は表示の時刻ではなく基準時刻からの 0.5 秒の区切りで更新し、点灯・消灯も時計から決めるため、R・P・パンチ範囲の点滅はすべて同時に切り替わる。

### `FolderHeaderView.swift`（v2.1 新規）
フォルダの行（幅 230pt、高さ `TrackFolder.rowHeight` 固定）。左端のカラーバー（`TrackColorPalette`）、▼／▶（`toggleFolderOpen`、幅は `folderIndent`）、フォルダアイコン、名前（ダブルクリックで編集）、M／S（`HeaderToggleLabel`、空のフォルダでは無効）、✕（`confirmDeleteFolder`）。背景にフォルダの色を薄く重ねる。クリックしてもカレントにならない。ドラッグと右クリックは `ArrangerView` が付ける。

### `WaveformLaneView.swift`
1 トラック分のレーン。
- **レーン**: 空き領域のドラッグで枠選択（⌘ で範囲選択）、クリックで選択解除、Finder からの WAV ドロップで取り込み。
- **`AudioClipView`**: クリック（⇧／⌘ で追加・解除）、ドラッグで選択クリップをまとめて移動（⌥ で複製、⌘ で範囲選択）、左右トリム（左端はファイルの先頭で止まる。開始位置は「元の開始位置＋制限後の移動量」なので、クリップ自体は動かない）、ゲイン（上辺中央）、フェードイン／アウト（左上・右上）、フェードカーブ（フェード線中央のひし形。上下ドラッグで `FadeCurve.withMidpoint`、ダブルクリックで `.auto`）。ゲイン・フェード・カーブのハンドルは押した時点からドラッグとして扱い、値を `EditValueTooltip` で表示。トリムのハンドルは描かず、クリップ左右の幅 10 pt の透明な帯で受け、ポインタを矢印にする（開始側は右向き、終了側は左向きのみ）。上のクリップに隠れた下のクリップの端は、上のクリップの側に帯を置いて受ける（`CoveredEdge`、`coveredTrimHandles`。上のクリップの本体より上、自身のハンドルより下。ドラッグ中の端は重なりの外へ出ても帯を残す。MIDI は `MIDIClipView.coveredEdges`）。フェードの点はその点を中心とした 16 pt 四方だけで受け、ポインタを指の形にする（カーブのひし形も同じ。ゲインの線は 24×13 pt で受け、上下矢印。ファイル末尾の `hoverCursor`。macOS 15 以降は `pointerStyle`（`.columnResize(directions: .trailing／.leading)`／`.link`／`.rowResize`）、それより前は `onContinuousHover` で移動のたびに `NSCursor.set()`（`resizeRight`／`resizeLeft`／`pointingHand`／`resizeUpDown`）。`onHover` で push した形はホストビューにすぐ矢印へ戻される）。
- **右クリックメニュー**: `LaneMenuMonitor`（右クリック／Control クリックのローカルモニター。`ClosureMenuItem` とともにトラックヘッダーのメニューでも使う）がクリック位置で AppKit の `NSMenu` を組み立てる（SwiftUI のメニューは開く前に作られ、直前の選択変更を反映できないため）。範囲選択の内側なら範囲メニュー、クリップ上なら `selectForMenu` で選択してからクリップメニュー、それ以外は Cut／Copy／Paste のメニュー（`LaneMenu`）。クリップメニュー: ファイル名と形式・サイズ（`fileDescription()`。例 `Guitar_001.wav, mono 24bit 44.1kHz 7.8MB`。サンプルレートは kHz で、端数の 0 は省く。ファイルが無い・読めないときは名前のみ。複数なら個数）、Cut／Copy／Paste、Normalize、Reverse、Strip Silence、ピッチ変更、ARA で編集（`addARAItem`。対応プラグインか編集があるときだけ。プラグインを開くのは 1 つのときのみ）、ファイル選択（1 つのときのみ）、ミュート、複製、分割、削除。複数のときは項目名に個数を付ける。
- **表示**: 波形は `ClipLayering.envelope` の音量で描画し、上位クリップに完全に隠れた区間だけを暗くする。覆われた端のフェードハンドルは非表示。

### `PreviewStretch.swift`（v2.0 新規）
**横の拡大・縮小とトラックの縦幅**: ルーラー・ヘッダ・クリップの箱はすぐに新しい値で描くが、波形だけは `ProjectState.waveformRenderPixelsPerSecond`／`waveformRenderTrackHeightScale`（波形を描く倍率）で描いたまま、`scaleEffect` で今の箱の大きさに伸縮する。`WaveformCanvas` は `Equatable`（`.equatable()`。エンベロープは値型の `ClipLayering.Envelope`）なので、入力が変わらなければ描き直さない。倍率の変更が 0.1 秒止まると `syncWaveformRender` が描く倍率を合わせ、波形を正しく描き直す（描画範囲 `drawWindow` もこのときに合わせ直す）。プロジェクトを開いたときはすぐに合わせる。この 2 つの倍率がずれている間（変更中）は、`AudioClipView` がトリム・ゲイン・フェード・カーブのハンドルを作らない（クリップごとに何個もの部品を毎ステップ動かさずに済む）。レーンのグリッド線も `drawWindow` の中だけ描く。`ArrangerView` がスクロール追従のために持つ値（最後に読んだスクロール時刻、向かっている位置）は `@State` でなく参照型の `ScrollFollow` に置く：ズームの 1 ステップごとに書くので、`@State` だとそのたびにアレンジャー全体がもう一度作り直されていた。**波形の縦倍率**（スライダー、Ctrl⇧＋ホイール）は `previewWaveformVerticalScale` を呼び、操作中は値を変えずに `waveformScalePreview` の `scale` だけを変えて、描画済みの波形を `VerticalStretch`（中心基準）で伸縮する。0.1 秒止まると `commitPreviews` が本当の値を設定する。

**トラック高さの中心点**: `ArrangerView.zoomTrackHeight` が、倍率を変える前に基準点を「行と、その行の高さに対する割合」として覚え、変更後にその点が画面上の同じ高さに来るよう縦の `NSScrollView` をスクロールする。スライダーは `ProjectState.zoomTrackHeightAroundCurrentTrack`（アレンジャーが登録するクロージャ）経由でカレントトラックの中央を、⌥＋ホイールはポインター位置を基準にする。内容の高さの反映が遅れて目標位置まで届かない間は、`VerticalScrollObserver` が内容のリサイズ時に再適用する。カレントトラックが表示されていない場合は従来どおり上端基準。

### `WaveformCanvas.swift`
波形を SwiftUI `Canvas` で描画（チャンネル別、ゲイン倍率、`envelope` による振幅）。1pt 幅の列ごとに、その列に入るサンプルの最小〜最大の縦の棒を塗る（最低 1pt。値の位置を中心に）。元にするデータは 1 列に入るサンプル数で変わる：粗いピークが 1 列に収まる間は粗いピーク、それより拡大（48 kHz で約 94 px/秒）すると細かいピーク、細かいピークより細かく（約 750 px/秒）なると見えている範囲のサンプルそのもの（`WaveformCache.requestSamples`。隣の列とつながるよう 1 つ前のサンプルも含める。届くまでは細かいピークで描く）。描くのは `drawWindow`（`ProjectState.waveformDrawWindow`（`DrawWindowState`）：見えている範囲と左右 2 画面分。`ProjectState.refreshDrawWindow` が、見えている範囲が端から半画面以内に近づいたときと、波形を描く倍率・表示幅が変わったときだけ動かす）の中だけなので、拡大・高さ変更の描き直しは曲全体でなく数画面分で済み、スクロール中もほとんど描き直さない。`WaveformLaneView` はこの範囲（と選択中・録音中のクリップ）以外のクリップの部品を作らない。
- **`FadeLinesOverlay`**: フェードイン／アウトの線をクリップの高さ全体にカーブの形で描く（ステレオでも 1 本）。

### `MixerView.swift`
ミキサー。
- **全体**: タイトルバーの ▼／▲ でたたむ・開く（`isCollapsed`、UserDefaults `mixer.collapsed`。たたむとタイトルバーだけの 23pt）。「ミキサーに表示」（`mixerScrollRequests`）は `ScrollViewReader` でその行の ID を左端へスクロールする（たたんでいれば開いてから、`pendingScrollID` で表示後に）。ストリップの並びは `mixerItems`（`rows` から。閉じたフォルダも隠さない）で、フォルダの始まりに `FolderEdgeLine`、最初の FX の前に `FXEdgeLine`（どちらも `MixerEdgeLine`：幅 6pt の色の線。クリックで `TrackColorPalette`。FX の線の色は全 FX チャンネルに設定）。上端ドラッグで高さ変更（SEND とフェーダー部の境目からミキサー下端までが 240pt 以上残る高さ〜1000pt。さらに、ドラッグ開始時の `growthLimit` を超えては広げない＝アレンジャーを 180pt 未満にしない。境界は AppKit の `VerticalResizeHandle` でカーソル形状とドラッグ範囲が一致）、横スクロールするトラック／FX ストリップ（下にトラックと同じ形の横スクロールバー `PanelScrollBar`。標準のオーバーレイのスクロールバーはスクロールするまで隠れ、マウスの縦ホイールでは横に動かないため。`StripsScrollFinder` がストリップの `NSScrollView` を見つけて位置を `PanelScrollPosition` に知らせ、バーからはクリップビューを直接スクロール）、右端固定の MASTER、右クリックで Add FX。
- **`StripSections`**: INSERT／SEND／コントロールの 3 区画（見出しは `SectionHeader`。`LocalizedStringKey` で翻訳される）と、区画の高さを変える境界（全ストリップ共通・UserDefaults 保存）。
- **`PluginRow`／`PluginNameButton`**: インサートの 1 行。`isPluginUnavailable` のプラグインは名前を赤で表示し、ツールチップを「（`menuDisplayName`）-このプラグインは使用できません」（`isInstalled` のとき）または「…-このプラグインは見つかりません」にする。赤い行はクリックで GUI を開かず、ドロップも受けない（ツールチップを出すため `allowsHitTesting` は切らず、各ハンドラで止める）。名前はプラグイン ID（テキスト）としてドラッグする。名前の上へのドロップは `onDropPlugin`（→ `dropPlugin(_:before:on:)`）を呼び、各ストリップの INSERT 一覧の領域も末尾に追加する `pluginDropTarget`（`before: nil`）になっている。再生中・録音中のドロップは受けない。
- **`TrackStripView`**: `audioEngine` も監視し、インサートが使用不可になった時点で赤く表示する。INSERT（＋メニュー、緑丸で ON/OFF、名前クリックで GUI、ドラッグで並べ替え（別のストリップへドラッグでコピー）、× で削除）、SEND（FX ごとのレベルバーと dB 値）、PAN、M／S（フォルダで有効な間はグレーで点灯し無効）、フェーダー値、目盛り・フェーダー・ステレオメーター、名前（クリックで選択。カレントトラックは `StripFooter` の `isCurrent` で白地に黒文字）。
- **まとめて操作（`ProjectState+MixerGroup.swift`）**: チャンネルの操作部以外のクリックは `clickMixerChannel`（修飾キーなしでカレントにして `mixerGroupTrackIDs` を空に、⇧／⌘ で追加・解除）。`selectedTrackId` が変わると `mixerGroupTrackIDs` は空になる。対象（`isMixerTarget`: カレント＋追加分）は背景が明るく、名前の反転はカレントのみ。フェーダー・パン・センドは `setMixerVolume`／`setMixerPan`／`setMixerSend` を通り、最初の変更で `MixerGroupEdit` に全対象の開始値を記録し、操作したチャンネルの開始値からの変化（dB。-∞ は -96 dB として扱う。パンは値の差）をほかの対象の開始値に加える（上下限で止まっても、戻せば相対差が戻る）。-∞ のほかの対象は、操作したチャンネルも -∞ から始めたときだけ動かす。ドラッグ終了・⌥クリック・数値入力の後に `endMixerGroupEdit`。M／S は `toggleMixerMute`／`toggleMixerSolo` で、ほかの対象を同じ状態にする（フォルダで保持中のものを除く）。インサートは対象外。フェーダー・パン・センドバーは `DragGesture(minimumDistance: 0)`、数値ラベルは空のシングルタップを持ち、クリックがチャンネルの選択に届かないようにしている。
- **`FXStripView`**: INSERT、（SEND 区画は空欄。位置合わせのためだけに残す）、PAN、「FX」表示、フェーダー、名前（ダブルクリックで改名）。右クリックメニューは「FX を追加」「（FX 名）を削除」（削除は `confirmRemoveFXChannel` で確認ダイアログを経由）（ストリップ上ではミキサー全体のメニューより優先されるため、FX を追加も併記）。
- **`ChannelMeterButton`**（V5.3）: 各ストリップのメーターボタン。`ChannelMeterHost` のウインドウを開く・切り替える・閉じる。
- **`MasterStripView`**: POST プラグイン、フェーダー、ステレオメーター。
- **`MixerLevelMeter`**: トラックヘッダー用の横型メーター（一般的な DAW と同様のスケール）。

### `MixerControls.swift`
| 型 | 内容 |
| --- | --- |
| `MixerScale` | dB⇔ゲイン変換、フェーダー／メーター共通の区分線形テーパー（0 dB = 84%、+6 dB = 上端）、表示文字列（`-3.5`、`0dB`、`-∞`、`<C>`、`L56`）と入力の解析 |
| `EditableValueText` | ダブルクリックで入力欄になる数値表示（Return 確定、Esc 取消） |
| `VolumeFader` | 縦フェーダー。相対ドラッグ、⌘で微調整、⌥クリックで 0 dB |
| `FaderScale` | dB 目盛り（+6〜-72） |
| `StereoMeter` | L/R メーター（-12 dB／-6 dB で色分け、1.5 秒ピークホールド） |
| `PanControl` | 横 PAN バー（⌥クリックでセンター） |
| `SendLevelBar` | 横 Send レベル（dB テーパー、⌥クリックで 0 dB） |

### `WindowCloseHandler.swift`
ウィンドウを閉じると `NSApp.terminate` を呼ぶ。保存確認は `applicationShouldTerminate`（`ProjectState.confirmQuit()`）で行うため、終了メニューや ⌘Q と同じ確認になる。

**`TitleBarZoomHandler`**: タイトルバーの帯（`contentLayoutRect` より上。赤黄緑のボタンの上を除く）でのダブルクリックをローカルモニターで受け、`window.zoom(nil)` でメニューバーと Dock を残した画面全体表示と元の大きさを切り替える（タイトルバーが隠れているため、そのままでは内容のビューにクリックが届き、標準の動作にならない）。フルスクリーン中は何もしない。

---

### `PianoRollView.swift`（V4.0 新規）
- **ドラム表示**: `controller.drumKit` があるとき、`PianoRollCanvas` は `drumLayout` で行を決め、鍵盤の代わりに幅 164 の列を描く。↑↓ は `moveSelectionToVariation`（⌥ で `crossesDrums`）。ドラッグは行単位で、移動中はレイアウトを固定する。インスペクターの移調とオクターブ移動は隠す。
- **`PianoRollView`**: インスペクター（`PianoRollInspector`：デフォルト値／ノート長調整／ベロシティ調整／移調／オクターブ移動／スウィング調整。数値は `NumberField`＝Return か欄を離れたときに確定、範囲外は端、数でなければ元に戻す）、ツールバー（`PianoRollToolbar`：ツール、試聴、Qtz とモード、スナップ、追従、ズーム）、キャンバス（`PianoRollCanvasHost` が `PianoRollCanvas` を包み、クリップ・トラック・コントローラーの変化で再描画）。
- **`PianoRollCanvas: NSView`**: 鍵盤（幅 52）・ルーラー（高さ 22）・ノート・ベロシティレーン（標準の高さ 80。タブの右の空き `laneTabLayout.handle` のドラッグで 40〜160。`PianoRollController.laneHeight`、UserDefaults `pianoRoll.laneHeight`。低いパネルでは `shownLaneHeight` が標準の高さを下限に縮める）を 1 つのビューで描く。スクロール（`scrollTick`、`scrollY`）とズームは自前（ホイール、⌘ホイール・ルーラー上のホイールで横、⌥ホイールで縦。下に横スクロールバー `PanelScrollBar`（`PianoRollController.scrollPosition`、範囲はクリップの終わり＋半画面まで）。ベロシティ欄の上にタブ（`PianoRollController.lane`：`Lane` は `velocity`／`pitchBend`／`aftertouch`＝チャンネルプレッシャー／`control(番号)`。`Lane.all` が選べる全レーン（タブの並び順）、`Lane.defaults` が初期の 5 つ、`shownLanes`（UserDefaults `pianoRoll.lanes`、`setShownLanes`）が常に表示するもの。`usedLanes`（表示中のトラックのクリップにあるもの。`refreshUsedLanes` がクリップを開いたときと内容が変わったときに調べる）はタブに「＊」を付けて自動で加え、`Lane.all` にない CC も「CC 091」のように出す。別のトラックを開いて表示中のレーンのタブがなくなればベロシティへ。値の対応は `Lane.shows`・`value(of:)`・`event(tick:value:channel:)`。CC64〜69 は `isSwitch`：階段で描き、鉛筆は 0／127 を変わり目だけに置く（⌥ の直線と矢印は途中の値も、`allowsHalfPedal`）。タブの配置は `laneTabLayout`：左端の三本線が `LaneSetupView` のシートを開き、並びきらないときは ◀ ▶ とホイールで送る）。コントローラーの欄は `clip.events` を点と線で描き、鉛筆（`laneDraw`、⌥で `laneLine`。`setLaneLine` が範囲の同種・同チャンネルのイベントを 3pt ごとの直線に置き換える）、消しゴム（`laneErase`）、矢印（`laneBand` で囲んで `PianoRollController.selectedLanePoints` に選択、`lanePoints` で移動。最初の 3 pt の向きで時間（`moveLanePoints`）か値（`changeLanePoints`）に決め、押した時点のイベントから計算。隣り合う選択点はひとまとまりで動き、着いた範囲の点を置き換える。ノートの選択とは同時に持たず、ほかの方法でイベントが変わると選択は外れる）で編集。マウスは `Drag` の状態で処理（移動・左右の端・枠選択・消しゴム・鍵盤・ベロシティのフリーハンドと ⌥ の直線・ルーラー）。`menu(for:)`／`rightMouseDown` で自前の右クリックメニュー。キー（↑↓、Q。Delete はメインウインドウのキー処理から `handle(delete:)` で届く）。ファーストレスポンダーの間は `hasKeyFocus`、キャンバスの外のクリックで外す。30 Hz の Timer で再生位置と、追従中はアレンジャーの範囲に合わせる。ノートの上ではポインターの横に音名とベロシティを描く。矢印ツールの空き部分のダブルクリックはノートの追加。ただしクリップの外（暗い所）では `ProjectState.openOrCreateMIDIClip` で、そこにあるクリップを開くか、なければ 1 小節の空のクリップを作って開く。

### V4.0（MIDI）で変わった既存のビュー
- **`TrackHeaderView`**: インストゥルメントトラックでは、モノ／ステレオと I を出さず、入力の代わりに `InstrumentSelector`（音源名で GUI、▼で差し替え）。メーターは `isAudioRecordArmed` で入力／出力を切り替える。
- **`WaveformLaneView`**: `MIDIClipView`（クリック・⇧／⌘、上半分のドラッグで移動（⌥ でコピー、上下でトラック移動）、下半分のドラッグか ⌘ドラッグで範囲選択（V6.2、`AudioClipView` と同じ）、両端のトリム、選択中のクリップのダブルクリックでピアノロール。インストゥルメントトラックのレーンの空き部分のダブルクリックで `createMIDIClip`（`SpatialTapGesture(count: 2)`。オーディオトラックでは `including: .subviews` で無効にし、空き部分のシングルタップを待たせない）。選択はマウスを押した時点で行う（`onPress`。選択済みのクリップは離した時点で単独選択にして、複数選択のままドラッグできるようにする。タップジェスチャーは離すまで、ダブルタップと並べると判定時間まで待つため使わない）。オーディオクリップ（`AudioClipView`）も同じく押した時点で選択（⌘ は ⌘ドラッグの範囲選択と区別するため離した時点））、`MIDIClipPreview`（ノートの縮小図）、`MIDIClipDragImage`。右クリックは `LaneMenu.midiClipMenu`。.mid のドロップは SMF の読み込み。
- **`ArrangerView`**: 「インストゥルメントトラックを追加」（＋とヘッダーの右クリック）、別トラックへドラッグ中の MIDI クリップの描画（`midiClipDragPreviews`）、曲の長さに MIDI クリップを含める。
- **`MixerView`**: 下部パネルの `BottomPanelTab`（ミキサー／ピアノロール）、インストゥルメントの欄（`InstrumentRow`）。パネル全体の右クリック（FX を追加）はミキサー表示のときだけ。
- **`TransportBarView`**: MIDI 録音の重ね録り／置き換えボタン。録音ボタンの点灯はインストゥルメントトラックの R も数える。
- **`MainDAWView`**: 編集キー（⌘X／⌘C／⌘V／⌘A／Esc／⌘M）は、ピアノロールがキーを持つ間はピアノロールへ（⌘M はノートのミュート）。⌘T／⌘D／⌘J はピアノロールがキーを持つ間は何もしない。右クリックメニューの項目は `ClosureMenuItem` の `shortcut`（`MenuShortcut`）でキーを表示するだけで、キーそのものはこのキー処理とピアノロールが受け持つ（範囲選択中は ⌫・⌘T を範囲の項目に表示）。ファイルメニュー「MIDI ファイルを読み込む…」は `MyDAWApp`。

## 5. C++ VST3 ブリッジ（`VST3Host/`）

CMake（`VST3Host/CMakeLists.txt`）で `MyDAWVST3Bridge` 静的ライブラリを作り、`sdk_hosting` などと共に Swift へリンクします。

| 関数 | 内容 |
| --- | --- |
| `MyDAWVST3EnumerateAudioEffects` | バンドルを読み込み、`kVstAudioEffectClass` のクラスを列挙 |
| `MyDAWVST3Create` | モジュール読込、`PlugProvider` 初期化、`IComponentHandler` 登録、ステレオバス設定、`setupProcessing`／`setActive`／`setProcessing` |
| `MyDAWVST3ProcessStereo` | RT 用。非インターリーブの入出力ポインタで `process()` を呼ぶ。`inputParameterChanges`／`outputParameterChanges` を毎ブロック渡す |
| `MyDAWVST3ProcessInterleaved` | インターリーブ版（プローブ用に残存） |
| `MyDAWVST3GetState`／`SetState` | コンポーネント状態の保存・復元（復元時はコントローラにも `setComponentState`） |
| `MyDAWVST3AttachEditor`／`GetEditorSize`／`SetResizeCallback`／`RemoveEditor` | NSView エディタの接続とサイズ追従 |
| `MyDAWVST3GetLatencySamples` | 処理遅延 |
| `MyDAWVST3GetParameterCount`／`GetParameterInfo`／`GetParamNormalized`／`SetParamNormalized`／`ParamToString` | 外部操作用のパラメーター（V5.0）: `IEditController` から情報を得る（名前と単位は UTF-16 から変換）。値は 0〜1。設定ではコンポーネントハンドラーの `performEdit` も呼び、GUI の操作と同じく処理側へ渡す |
| `MyDAWVST3Destroy` | 処理停止、ハンドラ解除、エディタ・コンポーネント・モジュールの解放（モジュール解放時に `bundleExit`） |

`MyDAWVST3ComponentHandler`: GUI の `performEdit` をパラメータ ID ごとに集約して保持し、オーディオスレッドが `try_lock` で取り出して `ParameterChanges` へ詰めます（待ちは発生しません）。

---

## 6. 代表的なシーケンス

### 6.1 プラグイン挿入（トラック）
1. `ProjectState.insertPlugin(_:into:)` → `AudioEngineManager.syncTracks`。
2. VST3 なら `syncVST3Instances` がインスタンスを生成（状態があれば復元）。
3. チェーン署名が変わったトラックは再構築: 末尾を仮接続 → `installAudioUnits` が非同期に AU／`VST3AudioUnit` を生成 → エンジン停止 → `connectReformatting` で接続 → 次のプラグインへ → 末尾で `connectTrackChainTail`。

### 6.2 保存／読込
1. `saveProject` → `ProjectDocument`（`makeProjectDocument`。自動保存と共用。プラグイン状態は `capturePluginStates`）→ JSON 書き込み。
2. `loadProject(from:)` → DTO 復元 → `AudioClip.loadMetadata` → `setSavedPluginStates` → `syncTracks` でグラフ再構築（AU は非同期で状態復元、VST3 はインスタンス生成時に復元）。

### 6.3 終了
`applicationShouldTerminate` → `ProjectState.confirmQuit()`（プロジェクトを開いていれば Save／Don't Save／Cancel を確認。確認済みの `relaunch()` からはスキップ）→ `applicationWillTerminate` → `shutdown()` → エンジン停止 → `releaseVST3Instances`（エディタを閉じる → ラッパーから参照を外す → インスタンス破棄 → `bundleExit`）→ `restoreOriginalSampleRates`（デバイスのサンプルレートを戻す）→ `restoreOriginalDefaultDevices`（macOS 既定入出力を起動前に戻す）。再起動のときは、これらを戻さずに新しいプロセスへ引き継ぐ。

### 6.4 デバイス変更と再起動
1. `BufferSettingsView` の Apply → 言語が変わっていれば `AppLanguage.select`、デバイスかサンプルレートが変わっていれば `AudioEngineManager.applyAudioDevices`（サンプルレート設定、`bindIODevice`）→ 成功時 `AudioDeviceManager.setSelectedDeviceIDs`。
2. シートを閉じた後、`ProjectState.promptRestartForAudioSettings` が保存と再起動を確認（キャンセル無し）。
3. `relaunch(projectURL:sampleRate:)` がオーディオを止め（デバイスは戻さない）、`open -n` で新しいプロセスを起動 → 新しいプロセスが元の設定を引き継ぎ、既定デバイスとサンプルレートを設定してからエンジンを構築 → `MainDAWView` が通知を送り、引数の `.mydaw` を開く → 旧プロセスが通知を受けて終了。
4. レートの違うプロジェクトを開いたときも、`prepareSampleRate` から同じ手順で再起動する。

---

## 7. 外部操作とチャット（V5.0）

設計とコマンドの一覧: [AI_CONTROL_PLAN_jp.md](AI_CONTROL_PLAN_jp.md)、[AI_CHAT_PLAN_jp.md](AI_CHAT_PLAN_jp.md)。`system.describe`（または `mydaw-mcp list`）で、すべてのコマンドと引数を表示できる。

### `Sources/Control/ControlProtocol.swift`
- `ControlProtocol`: ソケットのパス（`~/Library/Application Support/MyDAW/control.sock`）、JSON-RPC 2.0 の区切り（1 行に 1 つの JSON）。
- `ControlError`: `reason`（`NO_PROJECT`、`NOT_FOUND`、`INVALID_PARAMS`、`ENGINE_RUNNING`、`RECORDING`、`NEEDS_CONFIRMATION`、`BUSY`、`DISABLED`、`METHOD_NOT_FOUND`、`PARSE_ERROR`、`INTERNAL`）、`message`、任意の `data`。
- `ControlParams`: 型付きの取り出し（`string`、`requiredString`、`int`、`double`、`bool`、`object`、`array` など）。合わなければ `INVALID_PARAMS` を投げる。

### `Sources/Control/ControlServer.swift`
- `ControlServer`（`@unchecked Sendable`）: Unix ドメインソケット（モード 0600）。1 本のシリアルキュー上の `DispatchSource` で読む。行がそろうたびにメインキューの `onLine` へ届いた順に渡し、返事は同じ接続へ書く。ほかの MyDAW がソケットに応答するときは `ServerError.alreadyRunning`。

### `Sources/Control/CommandRegistry.swift`
- `ControlCommandAttributes`: `mutating`、`destructive`（`confirm: true` が必要。無ければ `NEEDS_CONFIRMATION`）、`stoppedOnly`、`longRunning`、`needsProject`、`core`（AI クライアントに先に並べる）。
- `ControlCommand`: 名前、説明、引数のスキーマ、属性、ハンドラー `(ControlContext) throws -> Any`。
- `CommandRegistry`: `register`、`enqueue`（ソケットからの 1 行）、`run(_:params:state:)`（`batch` も使う）。要求は 1 つずつ実行する。ユーザーのドラッグ中（変更するコマンド）と `state.isExportingMasterMix` の間（変更するコマンドと `transport.*`）は `BUSY` を返す。

### `Sources/Control/ControlCenter.swift`
- `ControlCenter`（`@MainActor`、`ObservableObject`、シングルトン）: `isEnabled`（UserDefaults）、`setEnabled`、`startServer`（`alreadyRunning` なら 1 秒ごとに 30 回まで再試行）、`shutdown`（終了時と再起動の前）、`serverError`、`claudeCodeRegistrationCommand`、`relayURL`。
- `ControlActivity`: AI ランプの点灯と最近のコマンド（ランプのポップオーバーに表示）。
- `ControlLog`: `~/Library/Logs/MyDAW/Control.log`（1 MB を超えたら古い半分を捨てる）。

### `Sources/Control/ControlReferences.swift`
- `ControlUnits`: 位置（`"小節:拍:tick"`、四分音符の拍数、`{sec|beat|tick|bbt}`）とプロジェクトの拍子での秒・拍・tick の変換。長さ（`"1/8"`、`"1/16t"`、`"1/4."`、拍数、`{tick}`）。音名（C3 = 60）。
- `ControlReferences`: トラック（ID、アレンジャーの 1 から数えた番号、名前）、FX チャンネル、フォルダを探す。

### `Sources/Control/StateSerializer.swift`
- `project.get_state` と一覧のコマンド用に、プロジェクトを JSON にする（要約は小さく、`full` でクリップとプラグインも）。ARA で編集したクリップには `editedWith`（プラグイン名）が付く。

### `Sources/Control/AudioAnalysis.swift`
- `AudioAnalysis.analyze(url:start:duration:)`: サンプルピーク、RMS、統合ラウドネス（BS.1770-4: K 特性、75 % 重なりの 400 ms ブロック、−70 LUFS の絶対ゲートと −10 LU の相対ゲート）、短期の最大（3 秒の窓）、ラウドネスレンジ、無音区間（−60 dBFS 未満が 0.5 秒以上）。`Task.detached` で実行。

### `Sources/Control/Commands/`
分野ごとに `register(in:)` を持つ `enum` が 1 つ。`ControlCommands.registerAll` がすべてを登録する。

| ファイル | コマンド |
| --- | --- |
| `ControlCommands.swift` | `system.describe`／`list_commands`／`ping`、`batch`（複数のコマンドを 1 回の UNDO に。`atomic` なら失敗時に戻す） |
| `TransportCommands.swift` | `transport.play`／`stop`／`locate`／`get`、`project.get_state`／`save`、`selection.get` |
| `TrackCommands.swift` | `track.*`、`folder.*`、`bus.*`、`fx.*`、`send.set`、`mixer.get`／`get_levels`、`master.set_volume` |
| `ClipCommands.swift` | `clip.*`（import_audio、move、trim、split、delete、duplicate、set、set_pitch、normalize、reverse など）、`range.*`、`edit.undo`／`redo`／`can_undo` |
| `MIDICommands.swift` | `midiclip.*`（create、move、trim、split、delete、duplicate、set_mute、import_smf）、`midi.*`（ノート: get、add、set、edit、delete、transpose、quantize、set_velocity、set_length、drum_map） |
| `ChordCommands.swift` | `chordtrack.show`（表示／非表示。コードは残る）、`chord.list`／`add`（`chords` の配列で一度に。トラックが無ければ作る）／`set`／`delete` |
| `TakeCommands.swift` | `take.list`／`enable`／`add`／`delete`／`set_record_arm`／`set_solo`／`copy_to_track`（`track` と `take`＝番号で指定。`clip.*` と `range.*` も `take` を受け取る） |
| `SettingsCommands.swift` | `project.get_tempo_map`／`set_tempo`／`delete_tempo`／`set_meter`／`delete_meter`／`set_song_range`／`set_punch_range`、`transport.set_metronome`／`set_record_options` |
| `PluginCommands.swift` | `plugin.*`（list_available、list、insert、remove、move、set_enabled、open_ui、close_ui、list_params、get_param、set_param、list_presets、load_preset、get_state、set_state） |
| `AutomationCommands.swift` | `automation.get`／`set_enabled`／`set_points`／`add_points`／`delete_points` |
| `ExportCommands.swift` | `export.mix`（裏で実行）／`status`／`cancel`、`transport.record`、`audio.get_devices` |
| `AnalyzeViewCommands.swift` | `analyze.file`／`clip`、`view.open_piano_roll`／`show_panel`／`zoom`／`screenshot`、`midiclip.export_smf` |

### 外部操作のために変えた既存のコード
- `ProjectState`: `clipEditHoldDepth`（0 より大きい間は `endClipEdit` が編集を閉じず、バッチを 1 回の UNDO にする）、`undoStepCount`、`saveProject(onError:)`（アラートを出さずに知らせる）。`relaunch` は子を起動する前に `ChatCenter` と `ControlCenter` を止める。`managedRecordingURL`／`convertedRecordingURL` は internal に。
- `ProjectState+Control.swift`（新規）: UI と同じ処理を、ダイアログや選択の変更なしに行う `control…` メソッド（トラック・フォルダ・FX チャンネル・バス・音源の追加、ミュート／ソロ／音量／パン、1 回の UNDO でのオーディオの取り込み、ボリュームオートメーションの更新）。
- `ProjectState+Editing`: 1 つのクリップ用の `normalizeGain(of:)` と `reverseAudio(of:)`。
- `AudioEngineManager`: `controlAudioUnit(for:)`、`controlVST3Instance(for:)`、`controlStateData(for:)`、`controlRestoreState(_:for:)`、`controlOpenPluginWindowIDs`、`controlClosePluginUI(pluginID:)`。
- `VST3NativeInstance`: `ParameterInfo`、`parameters()`、`normalizedValue(of:)`、`setNormalizedValue(_:of:)`、`displayText(of:normalized:)`。
- `TransportBarView`: AI ランプ（`ControlLampView`。最近のコマンドのポップオーバー）、チャットボタン、設定の「外部操作（AI）」。

### `Sources/Chat/`
- `ClaudeLocator`: `claude` の実行ファイルを探す（ログインシェルの PATH、ネイティブインストーラー、VS Code 拡張機能の同梱分）。`shellEnvironment`。
- `ClaudeProcess`: stream-json での CLI の 1 回の実行。`Options`（実行ファイル、作業ディレクトリ、MCP の設定、追加のシステムプロンプト、再開するセッション、権限のモード、`allowedTools`）。stdout をメインスレッドの外で読み、解読したメッセージをまとめて渡す。`start`、`send(_:)`（ユーザーのメッセージと、許可の要求への制御応答）、`stop`、`kill`。
- `ChatCenter`（`@MainActor`、シングルトン）: 項目、`isResponding`、モデル、使用量と費用、`draft`、`layout`（`ChatLayout`、UserDefaults `MyDAW.chatLayout`）、`isVisible`。`sendDraft`、`interrupt`、`newConversation`、履歴（`refreshHistory`、`openConversation`、`deleteConversation`）、許可への回答。自動許可の設定（`MyDAW.chatAutoAllowMyDAW`、`MyDAW.chatAutoAllowAll`）を変えると CLI を起動し直す。CLI はプロジェクトのフォルダで動かす。
- `ChatHistory`: 会話ごとに 1 つの JSON を `~/Library/Application Support/MyDAW/ChatHistory` に保存（最大 200）。
- `ChatPanelView`: ヘッダー（文字の大きさ、履歴、表示方法のメニュー、新しい会話、閉じる）、会話（`ChatItemView`、`ToolCallView`、`PermissionView`）、入力欄（`NSTextView` の `ChatTextView`。Enter で送信、Shift／Option＋Enter で改行。`ChatInputScrollView` が幅を表示に合わせて折り返させる）、フッター。`ChatOverlayHost` がオーバーレイと固定幅で表示し、`ChatButtonView` がトランスポートバーのボタン（⇧⌘C）。
- `ChatWindowController`: フローティングウインドウ（位置と大きさは `MyDAW.ChatWindow` に保存。プラグインのウインドウの識別子を使うので、`AudioEngineManager.setPluginWindowsFloating` が重なり方を扱う）。
- `MainDAWView`: 固定幅はアレンジャーとミキサーの横の HStack に、オーバーレイはトランスポートバーの下に `.overlay(alignment: .topTrailing)` で置く。

### `Tools/mydaw-mcp/`
- `main.swift`: CLI の形（`ping`、`list`、`call`、`state`）と `MyDAWConnection`（ソケットのクライアント）。
- `MCPServer.swift`: stdio の MCP（initialize、`system.describe` からの tools/list、tools/call → JSON-RPC）。`Launcher` は MyDAW が動いていなければ、自分が入っている MyDAW.app を起動する。
