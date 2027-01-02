# MyDAW プロジェクト解析（v6.2）

> 対象バージョン: **6.2**（2027-01-01 時点。MIDI の計画と経緯は [MIDI_PLAN_jp.md](MIDI_PLAN_jp.md)、外部操作は [AI_CONTROL_PLAN_jp.md](AI_CONTROL_PLAN_jp.md)、チャットは [AI_CHAT_PLAN_jp.md](AI_CHAT_PLAN_jp.md)）
> 英語版: [PROJECT_ANALYSIS_en.md](PROJECT_ANALYSIS_en.md)
> 型・関数単位の詳細: [SOURCE_SPECIFICATION_jp.md](SOURCE_SPECIFICATION_jp.md)

本書は MyDAW のシステム全体を、構成・信号経路・スレッド設計・データ保存・設計判断・既知の制約の観点から説明します。ソースを初めて読む開発者が、どこに何があり、なぜそうなっているかを把握できることを目的とします。

---

## 1. 概要

MyDAW は Apple Silicon Mac 向けのマルチトラック・オーディオ録音／編集／ミキシング DAW です。SwiftUI（UI）と AVAudioEngine（音声処理）で構成され、VST3 ホスティングのみ C++（Steinberg VST3 SDK）で実装しています。

| 項目 | 内容 |
| --- | --- |
| 対象 | macOS 13 以上 / Apple Silicon |
| 言語 | Swift（UI・エンジン）、C++17 / Objective-C++（VST3 ブリッジ） |
| 音声基盤 | AVAudioEngine、Core Audio HAL、AUAudioUnit（v3 サブクラス） |
| 録音形式 | 24-bit Linear PCM WAV、44.1 / 48 / 88.2 / 96 kHz、モノラル／ステレオ |
| プラグイン | Audio Unit インストゥルメント（V4.0）、Audio Unit エフェクト、VST3 エフェクト（同名の AU がある VST3 は一覧から除外）、MyPlugIn の内蔵エフェクト 9 種（v3.0 で 5 種、v3.1 で MyDeEsser、v5.2 で MyExpander・MyOverDrive・MyAmbient） |
| ソース規模 | アプリの Swift 約 44,900 行、内蔵エフェクトの Swift 約 16,200 行（`Sources/BuiltIn`）／ C++ 約 900 行（`VST3Host/`） |
| ビルド | `./scripts/build.sh`（CMake で VST3 ブリッジを構築し `swiftc` でリンク） |

### 1.1 主な機能

- **録音**: トラックごとに入力チャンネル（モノ／ステレオ）を割当て、24-bit WAV へディスク直書き。録音位置はサンプル単位で補正。録音済みのトラックもモノ／ステレオを切り替え可能で、ファイルは書き換えない（モノのトラックではステレオのクリップを (L+R)/2 で再生）。
- **パンチイン／アウト**: ルーラー上のパンチ範囲だけを録音。録音は通し全体を保存し、停止時にパンチ範囲へトリミング（前後の余白を保持）。録音中はパンチ範囲内の部分だけを表示。
- **リピート再生**（V6.1、4.25）: パンチと兼用の範囲を、途切れずに繰り返し再生する。録音と書き出しでは繰り返さない。
- **録音時のロールバック**: ↺ ボタンが ON でパンチが OFF のとき、再生位置の N 小節（1〜16）前から再生し、再生位置から録音。その回だけ「再生位置でパンチイン、パンチアウトなし」のパンチ録音として実装しているので、戻った部分は余白としてファイルに残る。R キーで録音ボタンと同じく録音を開始。
- **インプットモニタリング**: トラックの `I` ボタンで、入力をトラックのインサート・フェーダー・Send を通して試聴（録音は原音）。
- **クリップ編集**: 移動（トラック間含む）、左右トリム、ゲイン、フェード（カーブを連続的に調整）、分割、複製、削除、ミュート、ノーマライズ、逆再生、無音部分をトリム、UNDO／REDO、拍スナップ。ドラッグ中はフェード長・ゲイン・カーブをツールチップ表示。
- **クリップのピッチ変更**（V6.1、4.24）: 長さを変えずに ±12 半音、1 セント単位。フォルマントの維持を選べる。録音は変えず、変換したコピーを再生する。
- **ARA プラグインでの編集**（V6.1、4.26）: クリップを Melodyne で開き、音符ごとに音程を直す。編集後の音をファイルに書いて再生するので、プラグインのない Mac でも再生できる。
- **選択と編集**: 複数選択（shift／cmd クリック、枠選択、cmd+A）、まとめて移動、範囲選択（cmd ドラッグ）による削除・切り出し・分割、カット／コピー／ペースト、option ドラッグで複製。右クリックメニューは選択中のクリップすべてに働く（選択外のクリップを右クリックするとそれを選択）。
- **トラックの並べ替え**: トラックヘッダのドラッグで並べ替え。ドラッグ中はヘッダと波形レーンが一緒にポインタに追従し、落とし先を白い線で示す。ミキサーのストリップも同じ順。
- **トラックフォルダ**（v2.1）: 1 階層のフォルダでトラックをまとめる。フォルダ内のトラックはインデント表示。開閉（閉じたフォルダのトラックは描画しない）、フォルダごとの移動、色、名前、M／S（中のトラックをトラック自身の M／S との OR で強制し、オフで元に戻る）。トラックヘッダの右クリックメニュー（トラック／フォルダの追加、トラック／フォルダの複製、ミキサーに表示）。複製はクリップ（同じファイルを参照）・ミキサーの状態・センド・プラグインとその設定をコピーし、名前の末尾の番号を進める。
- **表示**: 波形はフェード・クロスフェード・上位クリップによる隠れを反映した音量で、512／64 サンプル単位のピーク（強く拡大したときはサンプルそのもの）から 1pt ごとの最小〜最大の棒で描画。ホイール／ピンチで拡大縮小（5〜51200 px/秒）。再生中の自動スクロールは ON／OFF 可能。タイムラインは曲の長さ（クリップと終了フラグ、最低 60 秒）で、それより先は暗く表示。ルーラーは常に画面の右端まで描く。
- **重なり処理（レイヤー）**: クリップが重なると後から追加したクリップが優先。境界はクロスフェード（既定は等パワー、形は上位クリップのフェードカーブ）。
- **ミキサー**: 3 区画ストリップ（INSERT／SEND／コントロール）、dB フェーダー（最大 +6 dB）、ステレオ・ピークメーター、PAN、M／S（FX チャンネルにも。FX のソロはそのリターンだけを再生）、数値直接入力。フォルダと FX チャンネルの始まりに色の縦線（クリックで色変更。FX は全チャンネル共通の色）、カレントトラックの名前欄の反転表示、たたむボタン（v2.1）。⇧／⌘クリックで追加したチャンネルを、カレントトラックと一緒に操作（フェーダーは dB の差、パン・センドは値の差を保って動かし、M／S は同じ状態にする）。使用不可のプラグインは赤く表示し、ツールチップで「使用できません」「見つかりません」を区別。
- **エフェクト**: トラック・FX チャンネル・マスターへ AU／VST3 を挿入。ポストインサート・ポストパンの Send。トラックのインサートと FX チャンネルのプラグイン遅延補正。トランスポートの先読みで、再生位置以降の音は欠けない（3.2、4.1）。内蔵エフェクト MyReverb・MyDelay・MyChorusPan・MyChannelStrip・MyMaximizer（v3.0、3.6）、MyDeEsser（v3.1）、MyExpander・MyOverDrive・MyAmbient（v5.2）。プラグインの画面は MyDAW がアクティブな間は手前に浮き、ほかのアプリに切り替えても隠れずにそのアプリの後ろ・MyDAW の手前に残る（v3.1）。トランスポートバーから開くチューナー（MyTuner）。グラフではなく入力のタップから音を渡す（v3.1）。プラグインをほかのチャンネルのインサートへドラッグすると、同じ設定のコピーを挿入（v3.0）。OFF にしたプラグインは、プラグイン自身のバイパスに頼らず入力を素通しする（`PluginSwitchAudioUnit`、v3.0、3.2）。
- **デバイス**: 入力と出力に別々のデバイスを選択可能。起動中は macOS の既定入出力を切り替え、終了時に復元。サンプルレートはプロジェクトごとに保存し、起動中はデバイスをそのレートにして終了時に復元。バッファサイズは UserDefaults に保存し、起動時に設定し直す。デバイス・サンプルレート変更時は保存と再起動を確認（キャンセルは無し）。
- **ウインドウとキー操作**（v3.0）: メインウインドウとプラグインのウインドウは、別のウインドウ（別のアプリ）が前にあっても 1 回目のクリックで操作できる。プラグインのウインドウがキーのときも Space・R・← が効く（4.12）。
- **表示言語**: GUI は日本語・英語に対応（初期値は macOS の言語）。設定画面で切り替え、再起動後に反映。
- **MIDI**（V4.0）: インストゥルメントトラック（AU インストゥルメント、GUI、状態の保存）、MIDI 鍵盤のスルー（録音待機中のインストゥルメントトラックへ）、MIDI 録音（重ね録り／置き換え、パンチ・ロールバック対応）、SMF 0/1 の読み込み、空の MIDI クリップの作成（インストゥルメントトラックの空き部分やピアノロールのクリップの外のダブルクリック、V4.1）、MIDI クリップの編集（移動・トラック間の移動・Option コピー・トリム・分割・複製・結合・ミュート・削除・コピー／ペースト・UNDO）、ピアノロール（下部パネルでミキサーと切り替え。矢印・鉛筆・消しゴム、タブで切り替えるベロシティ・ピッチベンド・モジュレーション・アフタータッチの欄、横スクロールバー、試聴、トラックビューへの追従）、クォンタイズ（開始／終了／長さを保って開始）、固定長・重なり除去・ベロシティ（固定・比率・相対）・移調・オクターブ移動・スウィング。
- **外部操作とチャット**（V5.0）: Unix ドメインソケット上の JSON-RPC 2.0（既定は OFF）。AI クライアント（`Contents/Helpers` の MCP 中継 `mydaw-mcp`）やスクリプトから使う。トランスポート、トラック、ミキサー、クリップ、MIDI、テンポと拍子、プラグインとパラメーター（AU と VST3）、オートメーション、書き出しと分析にわたる約 110 のコマンド。内蔵の Claude チャットはユーザーの Claude Code の CLI を動かす（オーバーレイ／固定幅／フローティングウインドウ、履歴、許可の設定）。
- **曲の開始・終了フラグ**: ルーラー上に任意で設定。先頭へ戻るで開始フラグへ（もう一度で 0 へ）、終了フラグで再生・録音を停止、書き出し範囲の初期値にも使用（P が ON のときはパンチ範囲が優先）。
- **その他**: BPM・小節表示ルーラー（拍ごとに跳ねる再生位置の ●）、メトロノーム（再生・録音中も ON／OFF 可）、マスター書き出し（ダイアログでファイル名・保存先・形式を指定。WAV 16／24-bit または MP3 固定／VBR、44.1／48／96 kHz、サンプル単位で正確な範囲）、プロジェクト保存／読込、WAV 取り込み（サンプルレート・ビット数を変換）、配布用に録音ファイルを最適化（クリップごとに再生範囲だけの最小フォーマットの WAV を生成。サンプルレート・ビット数・CH 数の変換をそれぞれ選択でき、アップコンバートはしない）、未使用の録音ファイルを `Recordings/Unused` へ移動、トラック色変更、ヘルプメニューから操作マニュアル（Web の PDF）を表示。

---

## 2. ディレクトリとモジュール構成

```
MyDAW/
├── Sources/                    Swift ソース（アプリ本体）
│   ├── MyDAWApp.swift          @main、メニュー、終了処理、VST3 スキャン子プロセス分岐
│   ├── Models/                 ドメインモデル・状態・永続化
│   │   ├── ProjectState.swift      UI とエンジンの仲介（Facade）
│   │   ├── RecentProjects.swift    最近使ったプロジェクトの履歴（UserDefaults）
│   │   ├── Autosave.swift          自動保存（設定、ファイル名と個数、保存の時機）
│   │   ├── SessionRecord.swift     異常終了の検知と、次の起動での報告・復元
│   │   ├── AppLanguage.swift       GUI 言語の選択（AppleLanguages）
│   │   ├── ProjectState+Editing.swift  選択、範囲選択、クリップボード、まとめて移動、クリップ処理コマンド
│   │   ├── ProjectState+Folders.swift  トラックとフォルダの並び（rows）、フォルダの追加・削除・開閉・M／S、並べ替え、複製
│   │   ├── ProjectState+FolderGroup.swift  グループフォルダ（一緒に操作する段とクリップ、クリップのそろえ、トラックの出し入れ）
│   │   ├── ProjectState+InstrumentOutputs.swift  音源の複数出力の子チャンネル（パラアウト）と表示の開閉
│   │   ├── ProjectState+OutputRouting.swift  Bus の追加・削除と、チャンネルの送り先
│   │   ├── ProjectState+MixerGroup.swift  ミキサーのまとめて操作（⇧／⌘クリックで追加したチャンネル）
│   │   ├── TrackFolder.swift       トラックフォルダ、行（ArrangerRow）、ヘッダ列の幅（ArrangerLayout）
│   │   ├── AudioTrack.swift        トラック（+ MixerGain, ChannelMode）
│   │   ├── AudioClip.swift         クリップ（タイムライン配置とファイル範囲）
│   │   ├── ClipLayering.swift      クリップ重なり・クロスフェード計算（純粋関数）
│   │   ├── FXChannel.swift         FX チャンネルと FXSend
│   │   ├── ProjectDocument.swift   .mydaw JSON の DTO 群
│   │   ├── ExportSettings.swift    マスター書き出しの形式（WAV／MP3、レート、ビット深度、MP3 モード）
│   │   ├── StereoPeak.swift        L/R ピーク値
│   │   ├── WaveformCache.swift     波形ピークキャッシュ
│   │   ├── MIDIClip.swift          MIDI のティック（960 PPQ）、拍子（MusicalMeter）、ノート・チャンネルイベント、MIDI クリップと保存形式、重なり除去の計算（V4.0）
│   │   ├── TempoMap.swift          曲のテンポと拍子。ティック・秒・小節の換算はここだけ（V6.0）
│   │   ├── ClipTempo.swift         クリップを録ったときのテンポと、伸縮の曲線（V6.0）
│   │   ├── ClipPitchEditing.swift  ピッチ変更の画面の値と適用（V6.1）
│   │   ├── ClipARAEditing.swift    ARA の編集の開始、反映、取り消し、オンとオフ（V6.1）
│   │   ├── SnapIndicator.swift     マウスの操作がスナップしている間のボタンの点滅（V6.1）
│   │   ├── ProjectState+TempoMap.swift  テンポと拍子の変更、小節に付いた移動（V6.0）
│   │   ├── ProjectState+FollowTempo.swift  クリップの伸縮した音（V6.0）
│   │   ├── StandardMIDIFile.swift  SMF 0/1 の読み込み（V4.0）
│   │   ├── ProjectState+MIDIClips.swift  アレンジャーでの MIDI クリップの選択・移動・トリム・分割・結合・クリップボード（V4.0）
│   │   ├── DrumRollLayout.swift      ドラム音源のピアノロールの行（ドラムごとの奏法、たたみ、その他の行）（V4.0）
│   │   └── PianoRollController.swift ピアノロールの状態とノート編集・クォンタイズ・調整（V4.0）
│   ├── Audio/                  音声エンジン・デバイス・プラグイン
│   │   ├── AudioEngineManager.swift  AVAudioEngine グラフ、再生、録音、メーター
│   │   ├── AudioDiskWriter.swift     WAV 非同期書き込み
│   │   ├── ExportEncoder.swift       書き出しの変換（サンプルレート、16-bit ディザ、WAV、LAME による MP3）
│   │   ├── ClipStretching.swift      伸縮した音、ピッチを変えた音をバックグラウンドで作る。進み具合の画面（V6.0）
│   │   ├── BasePitch.swift           基準音高の検出（V6.1）
│   │   ├── ARAPluginCatalog.swift    対応する ARA プラグインの一覧（V6.1）
│   │   ├── ARAClipHost.swift         ARA のドキュメント、解析、編集後の音の書き出し（V6.1）
│   │   ├── ARAClipEditor.swift       ARA プラグインの窓（V6.1）
│   │   ├── ARAWatchdog.swift         プラグインが固まったときの見張りと再起動（V6.1）
│   │   ├── ARATempoBridge.swift      歌声音源にテンポと拍子を送る（V6.2）
│   │   ├── OfflineRendering.swift    オフライン書き出し（描画スレッド、仮想のホスト時刻）
│   │   ├── ClipAudioProcessing.swift オフライン処理（ピーク測定、無音区間の検出、逆再生、取り込み時の変換）
│   │   ├── AudioDeviceManager.swift  Core Audio HAL（デバイス・チャンネル・バッファ）
│   │   ├── DeviceSettingsRecord.swift  変更した既定デバイスとレートの記録（異常終了のあとに戻す）
│   │   ├── AudioLoadMonitor.swift    オーディオ処理負荷の計測と音飛びの検出
│   │   ├── PluginManager.swift       AU／VST3 検出（VST3 は子プロセス＋キャッシュ）
│   │   ├── BuiltInPlugins.swift      起動時に内蔵エフェクト（MyPlugInCatalog）を登録
│   │   ├── TunerHost.swift           チューナーのウィンドウと入力（MyTuner を入力のタップから描画）
│   │   ├── VST3AudioUnit.swift       VST3 を包むアプリ内 AUv3
│   │   ├── InputMonitorAudioUnit.swift 入力チャンネル抽出用アプリ内 AUv3
│   │   ├── MonoDownmixAudioUnit.swift モノラルのトラックを L/R 加算し、フェーダー音量を掛けるアプリ内 AUv3
│   │   ├── PluginSwitchAudioUnit.swift プラグインの ON／OFF（取り込み・切り替えのアプリ内 AUv3 の組）
│   │   ├── ObjCExceptionCatcher.swift AVAudioEngine が投げる ObjC 例外を捕まえる（本体は VST3Host/ObjCExceptionCatcher.mm）
│   │   ├── TrackRenderer.swift トラックの再生（AVAudioSourceNode ＋ 先読みスレッド）
│   │   ├── TransportLoop.swift 時計の時刻から曲の中の位置を求める。リピート再生の折り返し（V6.1）
│   │   ├── InstrumentHost.swift  MIDI の再生計画、音源の描画直前に MIDI を渡すフィーダー、CoreMIDI 入力、MIDI 録音のテイク（V4.0）
│   │   ├── MIDIMonitor.swift       MIDI モニター（V5.6）
│   │   ├── DelayCompensationAudioUnit.swift FX の遅延補正用の遅延アプリ内 AUv3（トラックメーターの計測も）
│   │   ├── VST3NativeInstance.swift  C++ VST3 インスタンスの Swift ラッパー
│   │   ├── VST3HostBridge.swift      VST3 列挙 API の Swift ラッパー
│   │   ├── VST3Host.swift            VST3 ホスト抽象（プロトコル）
│   │   └── GenericAUParameterView.swift  AU の汎用パラメータ UI
│   └── Views/                  SwiftUI 画面
│       ├── MainDAWView.swift         画面ルート、起動ログ、書き出しダイアログ、キー処理、最初のクリックの処理
│       ├── ProjectSelectionView.swift 起動時のプロジェクト選択
│       ├── AudioLoadIndicator.swift  ステータスバーの CPU 表示と音飛びマーク
│       ├── TransportBarView.swift    トランスポート、表示倍率、オーディオ設定
│       ├── ArrangerView.swift        タイムライン、ルーラー、パンチ範囲
│       ├── TempoTrackView.swift      ルーラーの下のテンポトラック（V6.0）
│       ├── TrackHeaderView.swift     トラックヘッダー、色パレット、M／S ボタンの表示
│       ├── FolderHeaderView.swift    フォルダのヘッダー（開閉、色、名前、G、M／S、削除）、グループの印（GroupMark）
│       ├── WaveformLaneView.swift    波形レーン、クリップ操作、重なり表示
│       ├── ClipPitchView.swift        ピッチ変更の画面（V6.1）
│       ├── WaveformCanvas.swift      波形描画（SwiftUI Canvas）
│       ├── PreviewStretch.swift      拡大・縮小中の波形の伸縮表示とトラック高さの中心点
│       ├── MixerView.swift           ミキサー（3 区画ストリップ）、下部パネルの「ミキサー｜ピアノロール」タブ
│       ├── PianoRollView.swift       ピアノロール（SwiftUI のインスペクター・ツールバーと AppKit のキャンバス、V4.0）
│       ├── MixerControls.swift       フェーダー、PAN、メーター、dB スケール
│       └── WindowCloseHandler.swift  ウィンドウを閉じたらアプリを終了（保存確認は終了処理側）、タイトルバーのダブルクリックでズーム
│   ├── Control/                外部操作（V5.0）: ControlServer（ソケット）、ControlProtocol（JSON-RPC、エラー、引数）、
│   │                           CommandRegistry（属性、1 つずつの実行）、ControlCenter（設定、ランプ、ログ）、
│   │                           ControlReferences（単位、トラックの指定）、StateSerializer、AudioAnalysis（LUFS など）、
│   │                           Commands/（分野ごとに 1 ファイル）
│   ├── Chat/                   内蔵の Claude チャット（V5.0）: ChatCenter、ClaudeProcess（stream-json の CLI）、ClaudeLocator、
│   │                           ChatHistory、ChatPanelView、ChatWindowController（フローティングウインドウ）
│   └── BuiltIn/MyPlugIn/       内蔵エフェクト。../MyPlugIn/Sources のコピー（MyPlugInCore、MyReverb、MyDelay、
│                               MyChorusPan、MyChannelStrip、MyMaximizer、MyDeEsser、MyExpander、MyOverDrive、MyAmbient、MyTuner、MyPlugInCatalog）。修正は MyPlugIn 側で行う
├── Tools/mydaw-mcp/            操作ソケット用の MCP（stdio）中継と CLI（build.sh が Contents/Helpers にビルド）
├── VST3Host/                   C++ VST3 ホストブリッジ（CMake で静的ライブラリ化）
├── ThirdParty/vst3sdk/         Steinberg VST3 SDK
├── Resources/                  翻訳（en.lproj・ja.lproj の Localizable.strings、InfoPlist.strings）
├── scripts/                    build.sh・run.sh（正式なビルド手順）、build-lame.sh（MP3 エンコーダ）、extract-strings.sh（翻訳漏れの確認）、
│                               sync-myplugin.sh（MyPlugIn のソースを Sources/BuiltIn/MyPlugIn にコピー）、
│                               make-zip.sh・pre-commit.sh（8 章）
├── docs/                       本書、ソース仕様書、マニュアル原稿
└── snapshots/                  作業ごとのソーススナップショット（手動バックアップ）
```

> **注意**: `./scripts/build.sh` でも `MyDAW.xcodeproj` でも同じアプリができます。Xcode ターゲットは「Build VST3 Bridge」スクリプトフェーズ（CMake）を実行し、`OTHER_LDFLAGS` でブリッジと SDK の静的ライブラリをリンクし、署名の前に「Strip Extended Attributes」（翻訳のコピー、`build-lame.sh` による LAME の dylib の組み込み、`xattr -cr`）を実行します。どちらも arm64 のみ、アドホック署名、Hardened Runtime なしです。`Package.swift` は現行ソースに追従していません。v3.0 時点の Xcode プロジェクトには `Sources/BuiltIn` と `BuiltInPlugins.swift` が未登録のため、v3.0 をビルドできるのは `build.sh` だけです（6 章）。

---

## 3. アーキテクチャ

### 3.1 レイヤー構成

```mermaid
flowchart TD
    subgraph UI["SwiftUI Views"]
        Main["MainDAWView"] --> Transport["TransportBarView"]
        Main --> Arranger["ArrangerView"]
        Main --> Mixer["MixerView"]
        Arranger --> Header["TrackHeaderView"]
        Arranger --> Lane["WaveformLaneView"]
    end
    UI --> State["ProjectState<br/>@MainActor Facade"]
    State --> Models["AudioTrack / AudioClip / FXChannel"]
    State --> Doc["ProjectDocument<br/>.mydaw JSON"]
    State --> Engine["AudioEngineManager"]
    State --> Device["AudioDeviceManager"]
    State --> PM["PluginManager"]
    Engine --> AVE["AVAudioEngine"]
    Engine --> Writer["AudioDiskWriter"]
    Engine --> VAU["VST3AudioUnit / InputMonitorAudioUnit"]
    VAU --> NI["VST3NativeInstance"]
    NI --> Bridge["C++ VST3 Bridge<br/>VST3PluginInstance.cpp"]
    PM -. 子プロセス .-> Scan["MyDAW --scan-vst3"]
    Models --> Layer["ClipLayering"]
    Engine --> Layer
    Lane --> Layer
```

- **UI → ProjectState**: 画面操作は原則 `ProjectState` のメソッドを呼び、`ProjectState` がモデルを更新して `AudioEngineManager.syncTracks` などでエンジンへ反映します。
- **ProjectState**: トラック・FX・マスター構成、UNDO／REDO、保存／読込、取り込み、書き出しの窓口です。選択・範囲選択・クリップボードなどの編集操作は拡張 `ProjectState+Editing.swift` にあります。
- **AudioEngineManager**: AVAudioEngine のノード構成（グラフ）と再生スケジュール、録音、メーター、プラグイン生成を担う中心クラスです（約 6,400 行）。
- **ClipLayering**: クリップ重なりとフェードカーブの計算を純粋関数として切り出したもので、再生と画面表示（波形の振幅）が同じ計算を共有します。

### 3.2 オーディオ信号経路

#### トラック

```
TrackRenderer（AVAudioSourceNode、トラックに 1 つ。先読みしたクリップの音）
 ＋ InputMonitorAudioUnit（R と I が ON のときのみ）
      │
      ▼
トラック出力ミキサー
      │
      ▼
MonoDownmixAudioUnit（モノラルのトラックは (L+R)/2、ステレオはそのまま。続けてフェーダー音量・ミュート・ソロ。チャンネルメーターの IN はフェーダーの直前）
      │
      ▼
インサート（AU / VST3AudioUnit を挿入順に直列。各プラグインは
            PluginSwitch 取り込み → プラグイン → PluginSwitch 切り替え で挟む）
      │
      ▼
PAN ミキサー（PAN を適用）
      │
      ▼
分岐ミキサー
      ├──► DelayCompensationAudioUnit（★メーター計測点：入力＝ポストインサート・ポストフェーダー・ポストパン。ドライ：D だけ遅延。FX ソロ時のドライ消音もここ）──► mainMixer ──► MASTER
      └──► Send ゲインミキサー ──► 各 FX チャンネル入力
```

プラグインの遅延補正：クリップは「トラックのインサートの遅延 ＋ D」だけ早めて予約します。D は FX チャンネルの遅延の最大値です。ドライ経路を D、各 FX のリターンを「D − その FX の遅延」だけ遅らせるので、ドライ・ウェット・メトロノームがタイムラインにそろいます。OFF のプラグインも遅延を数え（OFF の間は切り替えユニットが、取り込んだ入力をそのプラグインの遅延分遅らせて出す）、センドを受けていない FX も含めます。プラグインが kAudioUnitProperty_Latency の変更を通知したら、遅延を読み直します。

プラグインの ON／OFF：トラック・FX・マスターのどのチェーンでも、各プラグインを `PluginSwitchAudioUnit` の 2 つのユニット（取り込み → プラグイン → 切り替え）で挟みます。取り込みは入力をそのまま通しつつリングバッファに記録し、切り替えは ON ならプラグインの出力、OFF なら記録した入力（プラグインの遅延分遅らせる）を 10 ms のクロスフェードで出します。OFF にしてもプラグイン自身はバイパスせず動かし続けます。つなぎ替えをしないので、再生中でも切り替えられます。プラグイン自身のバイパスに頼らないのは、バイパス時にチャンネル構成を変えるプラグインがあるためです（他社のあるリバーブはバイパス時に左入力を左右両方へ出す。5 章）。

#### FX チャンネル

```
FX 入力ミキサー → MonoDownmixAudioUnit（FX 音量。IN はその直前）→ インサート → PAN ミキサー → DelayCompensationAudioUnit（リターン：D − 自分の遅延）→ FX 出力ミキサー（★メーター。ミュート・ソロ）→ mainMixer
```

#### マスター

```
mainMixer → MonoDownmixAudioUnit（素通し。チャンネルメーターの IN）→ マスターボリュームミキサー → マスタープラグイン（POST）→ メーター用ミキサー（★メーター）→ 出力デバイス
```

#### チャンネルメーター（V5.3）

ミキサーのメーターボタンで開く、IN｜スペクトラム｜OUT のウインドウです。IN はフェーダーの直前、OUT はチャンネルの最終出力で、表示中のチャンネルだけ、各ユニットの描画の中で `ChannelMeterCapture`（リングバッファ）へ写します。タップは使わず、グラフのつなぎ替えもしません。計算は `ChannelMeterAnalyzer` が専用のキューで行い、`ChannelMeterView`（AppKit）が 30 Hz で描きます。設計と測定結果は [CHANNEL_METER_PLAN_jp.md](CHANNEL_METER_PLAN_jp.md)。

#### 入力（録音）

```
inputNode（デバイスの全入力チャンネル）
  ├──► 入力タップ → チャンネル抽出 → AudioDiskWriter（WAV、原音）
  ├──► 入力タップ → TunerFeed → MyTuner の render block（チューナーを開いている間。グラフには入れない）
  └──► InputMonitorAudioUnit（トラックごと、I ボタン ON 時）→ トラック出力ミキサー
```

#### 入出力デバイスの選択

入力を使う AVAudioEngine は、I/O ユニットに設定したデバイス（アプリで作った集約デバイスを含む）を無視し、**macOS の既定入力＋既定出力から作る集約デバイス（`CADefaultDeviceAggregate`）**で動作します。そのため MyDAW は、選んだ入力・出力を macOS の既定入出力に設定してからエンジンを構築し、終了時（`shutdown()`）に起動前の既定へ戻します。実行中の切り替えはエンジンに反映されないため、デバイスやサンプルレートを変えたときは再起動を確認します（4.6）。

#### サンプルレートとバッファサイズ

- **サンプルレート**はプロジェクトに保存します（`ProjectDocument.sampleRate`）。デバイスの公称レート（`kAudioDevicePropertyNominalSampleRate`）は全アプリ共通で終了後も残るため、既定デバイスと同じく、MyDAW が最初に変える前の値を記録して `shutdown()` で戻します。
- 動作中の AVAudioEngine は、デバイスのレートを変えた直後もしばらく古いレートを返します（USB オーディオインターフェースで実測。inputNode の出力フォーマットはエンジンを再始動しても古いまま）。一方、ノードに初めて触れる前にレートを変えれば、エンジンは新しいレートを読みます。そのため、レートの違うプロジェクトを開くときは、そのレートを引数にして MyDAW を再起動し、新しいプロセスがエンジン構築前にデバイスへ設定します。保存と再起動に渡すレートは、エンジンの報告値ではなく最後にデバイスへ設定した値（`deviceSampleRate`）です。
- **バッファサイズ**（`kAudioDevicePropertyBufferFrameSize`）はプロセスごとの要求で、プロセスが終わると消えます。システム設定にも残らないため、MyDAW が UserDefaults（`MyDAW.bufferFrameSize`）に保存し、起動時に設定し直します。

#### インストゥルメントトラック（V4.0）

```
AU インストゥルメント（InstrumentMIDIFeeder が描画の直前に MIDI を渡す）
 ＋ TrackRenderer（空の計画のまま）
      │
      ▼
トラック出力ミキサー → 以降はオーディオトラックと同じ（ダウンミックス → インサート → PAN → 分岐 → …）
```

- MIDI は音源の `scheduleMIDIEventBlock` で、描画スレッドの描画直前（`token(byAddingRenderObserver:)` の PreRender）に、そのバッファ内のサンプル位置を付けて送る。鍵盤・チェイス・停止時の解放は即時、クリップのイベントは計画（`MIDIPlaybackPlan`、タイムラインのフレームで並べたもの）から送る。
- 時間の基準は TrackRenderer と同じアンカー（ホスト時刻にタイムラインのフレームが聞こえる）。開始・遅延変更時の再アンカー・停止は、TrackRenderer と同じ所から呼ぶ。トラックの先読み量（`trackPreRoll`）には、インサートに加えて音源自身の遅延を含める。

### 3.3 VST3 ホスティング

VST3 は「アプリ内 AUv3」として AVAudioEngine のグラフへ組み込みます。

1. **検出**: `PluginManager` がバンドルごとに `MyDAW --scan-vst3 <path>` を子プロセスで起動し、JSON でクラス情報を受け取ります。結果は `~/Library/Application Support/MyDAW/vst3-scan-cache.json` に更新日時付きでキャッシュします。本体プロセスには検出時点で VST3 バイナリを読み込みません。
2. **重複除外**: 同名の AU が存在する VST3 は一覧から除外します（同一メーカーの AU／VST3 を同一プロセスへ同時に読み込むと衝突するため）。
3. **生成**: `VST3NativeInstance`（C++ `MyDAWVST3Create`）がモジュールを読み込み、コンポーネント・コントローラを初期化します。
4. **処理**: `VST3AudioUnit`（`AUAudioUnit` サブクラス）の `internalRenderBlock` がオーディオスレッド上で `MyDAWVST3ProcessStereo` を直接呼びます。AU と同じチェーンに挿入順で並びます。
5. **パラメータ**: `IComponentHandler` 実装が GUI の `performEdit` を受け、次ブロックで `inputParameterChanges` としてプロセッサへ渡します。
6. **状態**: `getState`／`setState` で保存・復元し、復元時はコントローラにも `setComponentState` を渡します。
7. **終了**: アプリ終了時にエディタを外し、全インスタンスを破棄してモジュールの `bundleExit` を実行させます。

### 3.4 スレッドモデル

| スレッド | 主な処理 | 同期手段 |
| --- | --- | --- |
| メイン（@MainActor） | UI、`ProjectState`、`AudioEngineManager` の公開 API、グラフ変更 | — |
| オーディオ描画スレッド | AVAudioEngine の描画、`VST3AudioUnit`／`InputMonitorAudioUnit` の render block | ロックなし（事前確保バッファ）、VST3 側のみ `std::mutex`（競合なし） |
| 入力タップスレッド | `processInputAudioBuffer`（ピーク計算、録音データ切り出し、`TunerFeed` 経由のチューナーの描画） | `captureLock`、`recordingTimingLock`、`peakLock`、`TunerFeed` のロック（`try` のみ） |
| 書き込みキュー | `AudioDiskWriter` の WAV 書き込み | シリアル `DispatchQueue` |
| 書き出しの変換タスク | `ExportEncoder`（サンプルレート変換、WAV／MP3 の書き込み） | `Task.detached`。進捗はメインへ渡す。取り込みの一時ファイルを読むだけで共有状態なし |
| 負荷モニター Timer（10 Hz） | `AudioLoadMonitor`: 出力ユニットの render notify（描画スレッド上で処理時間を計測）の集計、音飛びの判定、CPU 表示の更新 | 描画スレッドは整列した 64 bit 値を書くだけ（ロックなし）。メイン側が累計の差分を取る |
| メーター Timer（30 Hz） | ピーク集計、通知、パンチ状態更新。公開プロパティは値が変わったときだけ代入（毎回代入すると監視ビューが常時再描画され、ツールチップが出なくなる） | `peakLock` |
| 子プロセス | VST3 スキャン | 標準出力（JSON） |
| CoreMIDI 入力スレッド（V4.0） | 鍵盤のメッセージを、録音待機中の音源のフィーダーへ入れ、録音中は時刻付きで記録 | `liveMIDILock`（`NSLock`）。フィーダーの中は `os_unfair_lock` で、描画スレッドは `trylock` のみ（取れなければ次の周期で送る） |
| MIDI 録音 Timer（30 Hz、V4.0） | 記録した鍵盤のメッセージをテイクのクリップへ移し、押している音を伸ばして描く | `liveMIDILock` |
| 外部操作サーバーのキュー（V5.0） | `ControlServer`: 接続の受け付けと行の読み書き（1 本のシリアルキュー上の `DispatchSource`） | 各行はメインキューへ渡し、コマンドはそこで届いた順に 1 つずつ実行 |
| チャットの CLI のパイプ（V5.0） | `ClaudeProcess`: CLI の stdout／stderr を読み、stream-json の行を解読 | まとめてメインスレッドへ渡す。stdin への書き込みはメインスレッドから |

### 3.5 データ保存

- プロジェクトは **`.mydaw` ファイル単位**。録音は `.mydaw` と同じ場所の `Recordings/*.wav`（例 `MySong/Ballad.mydaw` + `MySong/Recordings/`）。プロジェクトフォルダー＝`.mydaw` の親フォルダーで、名前の一致は不要（v2.0 から。v1.9 以前の「フォルダー名＝ファイル名」のプロジェクトもそのまま開ける）。
- 同じフォルダーに複数の `.mydaw` を置くと `Recordings/` を共有する。録音ファイル名は空き番号で採番するので上書きはなく、未使用ファイルの移動は同じフォルダーの全 `.mydaw` のクリップを使用中として扱う。録音ファイルの最適化は、ほかの `.mydaw` があると実行しない。「名前を変えて保存」は同じフォルダーにのみ保存する（録音ファイルをコピーせずに済み、相対パスもそのまま使えるため）。
- `.mydaw` は JSON（`ProjectDocument` バージョン 7。V4.0 でトラックの `kind`（audio／instrument）、`instrument`、`midiClips` を追加）。MIDI の位置はティック（1 拍 = 960）で持ち、ノートは `[開始, 長さ, 音高, ベロシティ, ch, ミュート]`、その他のイベントは `[tick, status, data1, data2]` の配列で短く保存する。v3.1 でバージョン 6 のファイルを開くと、インストゥルメントトラックは中身のないオーディオトラックとして読まれる。音声は WAV への相対パスで参照し、埋め込みません。
- サンプルレート（`sampleRate`、v3.1）も保存します。これより前のファイルには無く、そのときは今のレートで開いて、次の保存で記録します。
- フォルダ（v2.1、バージョン 5）は `folders`（名前・色・開閉・M／S と、トラックとフォルダを合わせた行の中の位置 `position`）と、トラックごとの `folderID` で保存します。読み込みでは、トラックの列に位置の小さい順にフォルダを差し込んで行を復元します。バージョン 4 以前のファイルはフォルダなしとして開けます。v2.0 で v2.1 のファイルを開くと、フォルダは無視されます（トラックは残る）。
- AU の状態は `fullStateForDocument` を binary plist 化、VST3 の状態は `getState` のバイト列を `format: "vst3-state"` で保存します。
- マスター書き出しのファイル名・形式（`masterExportSettings`）・保存先（`masterExportFolderPath`。プロジェクトのフォルダ内なら相対パス）も `.mydaw` に保存します。
- 新しい項目（`isInputMonitoring`、クリップの `fadeInCurve`／`fadeOutCurve` など）は `decodeIfPresent` で後方互換を保ちます。
- ミキサーの区画の高さ、ミキサーをたたんだ状態（`mixer.collapsed`）、スナップ（`MyDAW.snapToGrid`）、自動スクロール（`MyDAW.autoScroll`）、録音時のロールバック（`MyDAW.recordRollback`、`MyDAW.recordRollbackBars`）など画面設定は `UserDefaults`（アプリ共通）に保存します。
- 起動画面の「最近使ったプロジェクト」（最大 50 件、`.mydaw` のパスと最終保存日時）も `UserDefaults`（キー `MyDAW.recentProjects`）に保存します。
- 自動保存（V5.5）は `autosave/autosave_<名前>_<日時>.mydaw`。内容は `.mydaw` と同じで、元のファイル名 `autosaveOf` だけが加わる。相対パスの基準は、`autosave` ではなく元のプロジェクトフォルダー。
- 動作中だけ置くファイル（`~/Library/Application Support/MyDAW/`、V5.5）: `Sessions/<pid>.json`（開いているプロジェクトと状態）、`AudioDevices/<pid>.json`（変更前のデバイス設定）。正常に終了すると消える。

### 3.6 内蔵エフェクト（v3.0）

- **ソースの置き場所**: エフェクトは別プロジェクト MyPlugIn（`../MyPlugIn`。独自のテストとホストアプリを持つ Swift パッケージ）で開発します。`scripts/sync-myplugin.sh` がその Swift ソースを `Sources/BuiltIn/MyPlugIn` に一方向でコピーし（古いコピーは先に削除）、`build.sh` がほかのソースと一緒に MyDAW の実行ファイルへコンパイルします。MyDAW 側のコピーだけを直しても、次の同期で消えます。
- **登録**: 起動時に `BuiltInPlugins.registration` が `MyPlugInCatalog.registerAll(manufacturer: 'MyDA', vendorName: "MyDAW")` を呼び、カタログの全エフェクトを `AUAudioUnit.registerSubclass` で登録します。プラグイン一覧には「MyDAW: MyReverb」などとして表示され、ほかのプロセス内 AU と同じように挿入・保存（`fullStateForDocument`）・遅延補正されます。MyPlugIn のカタログに追加したエフェクトは、MyDAW を変更しなくても次の同期とビルドで入ります。コンポーネントのコードはプロジェクトに保存されるため変更不可です。メーカーコード 'MyDW' は MyDAW の内部ユニット用で、`PluginManager` が一覧から隠します。
- **チャンネル名**: `AudioEngineManager` は各 AU の `contextName` に、挿さっているトラック・FX チャンネルの名前か「MASTER」を設定し、名前の変更とインサートの変更に Combine で追従します（`observeChannelNames`）。内蔵エフェクトの画面は、これをエフェクト名の下に表示します。
- **エフェクト**: MyReverb（プレートリバーブ。市販のプレートリバーブのインパルス応答と比べて調整：立ち上がり約 40 ms でピーク、パンした音源は最初の 50〜100 ms その側に残る、200 Hz 以下の Side を 1.3 倍、WIDTH で残響の左右の広がり。詳細は MyPlugIn の Docs/MyReverb.md）、MyDelay、MyChorusPan（Chorus Pedal・Flanger Pedal・Auto Pan の 3 モード。パラメーターはモードごとに別に持ち、INIT でそのモードを推奨値に戻す。詳細は MyPlugIn の Docs/MyChorusPan.md）、MyChannelStrip（4 バンド EQ とコンプレッサー。順番は切り替え可。その後ろに位相反転・左右入れ替え・WIDTH 0〜200 %）、MyMaximizer（10 ms 先読みのマキシマイザー。先読みは遅延として報告。CLASSIC は ATTACK／RELEASE、MODERN は CHARACTER で調整。MODERN は戻りを速い成分と遅い成分に分け、低音の波の間はゲインを保持して歪みを抑える。モードの無い保存データは CLASSIC で開く。詳細は MyPlugIn の Docs/MyMaximizer.md）、MyDeEsser（スプリットバンドのディエッサー。LR4 クロスオーバーで分けた FREQ より上の帯域だけを、2 ms 先読みのリミッタで THRESH に抑える。STEREO LINK・LISTEN。詳細は MyPlugIn の Docs/MyDeEsser.md）、MyExpander（ノイズゲート用のエクスパンダー。左右の大きい方のピークで左右共通に下げる。遅延は LOOK AHEAD の ON/OFF によらず 2 ms。詳細は MyPlugIn の Docs/MyExpander.md）、MyOverDrive（4 倍オーバーサンプリングのクリップ、ビットクラッシュ、LOW CUT・TONE。原音も同じだけ遅らせて混ぜる。遅延は 37 サンプル。詳細は MyPlugIn の Docs/MyOverDrive.md）。MyTuner（Chromatic／ギターのチューナー。針またはストロボ表示。12 kHz に間引いた信号に対し、エディタ側で YIN 法のピッチ検出。詳細は MyPlugIn の Docs/MyTuner.md）はインサートの一覧に出さず、トランスポートバーの音叉ボタンで開く。`TunerHost` が入力のタップから描画するので、開いても動作中のエンジンをつなぎ替えない。画面とパラメーターは操作マニュアル第 11 章で説明しています。

---

## 4. 主要処理フロー

### 4.1 再生開始

1. `startPlayOrRecord` → プラグイングラフの準備完了を待つ（`isPluginGraphReady`）。
2. 各トラックのレンダラー（`TrackRenderer`）に開始位置を伝え（`prepare`）、バックグラウンドの `TrackStreamer` が開始位置からのブロックをファイルから読み、ゲイン・フェード・クロスフェードを掛けてミックスするのを待つ（24 トラックで数 ms）。区間分けは `ClipLayering.segments`（隠れる区間は読まない）。 レートの違うファイルは、両方のレートでちょうどフレームの境目になる位置（44.1 → 48 kHz では 160 フレームごと）まで、512 フレーム以上手前に戻って変換を始め、余分を捨てる。読み始める場所が違うトラックどうしでも、位相がずれない。
3. 開始時刻を決める：エンジンの計算済み区間の先（`lastRenderTime` から IO バッファ 2 つ分、最低 50 ms）に P を足す（P はトランスポートの先読み、D は FX の遅延補正。3.2 参照）。
4. 開始時に準備が必要なもの（メトロノーム、録音）を先に開始する（`beforePlayersStart`）。
5. 各レンダラーを開始する。各トラックは「自分のインサートの遅延 ＋ D」だけ早く音を出す。プレイヘッドタイマー・メトロノーム・録音はトランスポート開始時刻を基準にする。クリップごとのプレイヤーや `play(at:)` を使わないので、開始時にメインスレッドやエンジンが待たされない。再生中の編集は、レンダラーが再生位置の少し先から読み直して反映する。

### 4.2 録音

1. 録音ボタン → 4.1 と同じ手順で先読みと開始時刻の決定を行い、レンダラーを開始する前に、armed トラックごとに `AudioDiskWriter` と新規クリップを作成して入力の取り込みを始める。
2. 入力タップ（約 100 ms 単位のバッファ）ごとに、バッファの hostTime から各サンプルのタイムライン位置を計算し、再生開始前の部分をサンプル単位で切り捨てて WAV に書き込む。
3. 録音中は録音対象トラックの既存クリップをミュート（パンチ時は範囲内のみ）。
   録音時のロールバック（`recordRollbackDuration` > 0 でパンチ範囲なし）: `beginPlayOrRecord` が一時的なパンチイン（再生位置）とパンチアウト（+∞）を設定し（`isRollbackPass`）、再生位置をロールバック分戻す。以後はパンチ録音と同じに動く。この回の間は `setPunchRange` を無視し、`stop` で一時的な範囲を消す。録音中のテイクの表示範囲は、プロジェクトのパンチ範囲ではなくエンジンの `recordingTakePunchIn`／`recordingTakePunchOut` から取る。
4. 停止 → writer を確定し、クリップのメタデータを読み込む。パンチ録音なら範囲へトリミングし 10 ms のフェードを付与。
5. クリップ位置 = 開始位置 − 録音遅延補正（入出力遅延 + バッファ + 手動補正 + マスタープラグイン遅延）。

### 4.3 クリップの重なり（ClipLayering）

- トラック内のクリップ配列の後ろ（後から追加）ほど上のレイヤー。
- 上のクリップが鳴っている区間では下のクリップは無音。上のフェードイン／アウトの区間は下が逆のカーブで出入りするクロスフェードになる。
- フェードの形は `FadeCurve`: `.auto`（下のクリップの音と重なるときは等パワー sin、無音に対しては直線）、`.equalPower`、`.bend(midpoint:)`（中間点の音量 m を通るべき乗曲線 r^p、p = log m / log 0.5）。
- 下のクリップの透過率は、上のフェードカーブを時間反転した値 `curve(1 − r)`（等パワーなら cos、直線なら 1 − r）。
- 重なっている側の下のクリップのフェードハンドルは表示しない（操作不可）。
- 上下の順は「このクリップを最上位にする」（`bringMenuTargetsToTop`、AI は `clip.bring_to_top`）で変えられる。複数選択では互いの順を保ち、右クリックしたクリップを最後（いちばん上）に置く（分割直後は両側が選択されているため）。
- クリップの左上の番号は `ClipLayering.layerNumbers`。重なりの有無に関係なく、トラック内の全クリップを下から 1、2、3… と数えた通し番号。AI の `clip` 番号（配列順）と同じ。フェードの点の当たり範囲（上端から 8 pt）より下に、すべてのハンドルの下の層として描き、クリックは受けない。MIDI クリップにも同じ番号と最上位にする操作（`bringMIDIClipsToTop`）があるが、MIDI は重なってもすべて鳴るので、変わるのは表示とクリックの順だけ。
- 編集で新しくできたつなぎ目（`ClipLayering.seams` が編集の前後で異なる端）にフェードがなければ、`endClipEdit` が 10 ms を付ける（同じ UNDO の手順）。分割だけの端、編集の前からあるフェードなしのつなぎ目、すでにあるフェードは変えない。両側が同じ音の続き（分割した同じ録音）なら、等パワーでは音量が膨らむので直線にする。
- すべて位置から毎回計算するため、上のクリップを移動・削除すると下は自動的に元に戻る。
- 画面の波形は `ClipLayering.envelope` の音量で振幅を描くため、フェード・クロスフェードの形と、完全に隠れた区間（平らな線＋暗い表示）が再生音と一致する。

### 4.4 選択と編集操作（`ProjectState+Editing`）

- **選択**: 各トラックの `selectedClipIDs`（集合）。`selectedClipId` は互換用の計算プロパティ。範囲選択 `timeSelection`（開始・終了・トラック列）とクリップ選択は排他。
- **枠選択**: 空き領域のドラッグで `marqueeRect` を描き、矩形に触れるクリップを選択（shift で既存選択に追加）。
- **範囲編集**: `AudioClip.piece(from:to:)`（範囲部分の新クリップ。共有する端だけフェードを引き継ぐ）を基に、`AudioTrack.removeAudio`／`cropAudio`／`splitAudio` がクリップ列をレイヤー順のまま組み替える。
- **クリップボード**: `ClipboardClip`（ファイル・範囲・ゲイン・フェード・先頭からの時間とトラックのオフセット）。ペーストは再生位置と選択トラックを基準に新規クリップを作る。
- **まとめて移動**: ドラッグ開始時に選択クリップの開始位置を記録し、同じ時間差で移動（0 秒より前には出さない）。トラック間移動は全クリップの移動先があるときのみ。option ドラッグは開始時に元の位置へ複製を挿入（元クリップの直下のレイヤー）。ドラッグ中、選択クリップは元のレーンでは隠し、`clipDragPreview`（選択全体・縦の移動量・移動先までのトラック数）を基に、各クリップを自分のトラックから縦の移動量だけずらしてかたまりで描く。別のトラックへ移す途中は `layeringClips(for:)` が移動中のクリップを移動元の重なりから外し、移動先では最上位として数える（移動元に誤った「隠れ」の黒塗りを出さず、移動先のクロスフェードを先に見せる）。
- **トラックの並べ替え**: `ProjectState.moveTrack(id:beforeRowID:folderID:)`／`moveFolder(id:beforeRowID:)` が行（`rows`）の順を入れ替えるだけ（4.10）。オーディオグラフはトラック ID で引くため、つなぎ直しは不要。範囲選択は隣接トラックが前提のため解除する。ドラッグ中の落とし先は `ArrangerView.reorderDropTarget()`（行の間のうちポインタに最も近い所。フォルダの最後のトラックの下は、ポインタがその行の上ならフォルダ内、下の行にかかればフォルダ外）。
- **見えているトラックだけが対象**: 範囲選択、トラック間のクリップ移動、ペースト（トラックのオフセット）、cmd+A、枠選択は `visibleTracks`（閉じたフォルダのトラックを除いた並び）で数える。フォルダを閉じると、その中のクリップ選択と範囲選択は解除し、UNDO も隠れたトラックの選択は戻さない。カレントトラックが隠れているときのペーストは、その下で最初に見えるトラックから貼る。
- **クリップ処理**: ノーマライズはファイル全体のピークを測りクリップゲインを設定（非破壊）。逆再生はクリップ範囲を逆順に書いた WAV を作り、クリップを差し替える（元ファイルは残るため UNDO で戻る）。無音部分をトリムは、サンプル値が無音レベル（既定 −72 dB）以下のまま指定秒数以上続く区間の前後でクリップを分割して無音のクリップを削除し、短いフェードを付ける（非破壊）。
- **右クリックメニュー**: 対象は `menuTargets`（右クリックしたクリップが選択中なら選択全体、そうでなければそのクリップ）。ミュートは 1 つでも未ミュートがあれば全ミュート、複製は対象をかたまりのまま先頭を再生位置へ、分割は再生位置にかかる対象だけ。範囲選択の内側では範囲メニュー。
- **UNDO**: すべて `beginClipEdit()`／`endClipEdit()` で 1 手順にまとめ、クリップの状態が変わらなかった場合は履歴に積まない。録音と WAV の取り込みも 1 手順（取り消すとクリップが消え、ファイルは残る）。復元はスナップショット全体で行うため、これらを手順にしないと、その前の編集を取り消したときに後から録音・取り込んだクリップまで消えていた。
- **録音中のロック**（`AudioEngineManager.isRecordingLocked`＝録音中またはテイクの確定待ち）: R、録音しているトラックの入力・モノ／ステレオ・削除、テイクの編集、UNDO、プロジェクトの保存・開く・新規を止める。録音中のテイクかどうかは R ではなくエンジン（`isRecordingTake`）に問い合わせる。確定処理は録音開始時のトラック一覧でエンジンを同期し直すため、確定待ちの間に別のプロジェクトを開くと、グラフが前のプロジェクトのまま組まれる。

### 4.5 WAV 取り込み

`importAudioFile` は、ファイルが今のサンプルレートの 24-bit 整数 PCM ならそのまま `Recordings/` へコピーし、そうでなければ `ClipAudioProcessing.writeConverted`（AVAudioConverter、最高品質のサンプルレート変換）で 24-bit WAV に変換して保存する。

### 4.6 デバイス変更と再起動

1. 設定画面で入出力デバイス・サンプルレート・言語のいずれかを変えて Apply → デバイスとサンプルレートは `applyAudioDevices`（デバイスのサンプルレート設定、macOS 既定入出力の切り替え）、言語は `AppLanguage.select`。
2. 成功したら `ProjectState.promptRestartForAudioSettings` が Save and Restart／Restart Without Saving を確認する。Apply の時点で新しい設定はデバイスとエンジンに入っており、再起動しないと正しく動かないため、キャンセルは無い。
3. `relaunch(projectURL:sampleRate:)` は、まず自分のオーディオを止め（`shutdown(restoresDevices: false)`）、`open -n MyDAW.app --args <project.mydaw> --sample-rate <Hz> --original-default-devices … --original-sample-rates … --parent-pid <pid>` で新しいプロセスを起動する。元の既定デバイスとサンプルレートは戻さずに引数で引き継ぎ、最後に終了したプロセスが戻す。
4. 旧プロセスのウィンドウは、新しいプロセスがウィンドウを表示して分散通知（`com.tokada.MyDAW.relaunched`）を送るまで残す（最長 15 秒）。画面が一瞬消えないようにするため。
5. 新しいプロセスは、エンジン構築前に引数のサンプルレート（無ければ引数のプロジェクトに保存されたレート）をデバイスに設定し、そのプロジェクトを開く。
6. プロジェクトを開くとき（`loadProject(from:)`）、保存されたレートが今のレートと違い、デバイスが対応していれば、同じ方法で再起動して開き直す。対応していなければ警告して今のレートで開く。

### 4.7 インプットモニターと Send の配線

- 入力（inputNode）→ `InputMonitorAudioUnit` → トラック出力の接続は、エンジン停止中にしか安全に組み替えられない。再生中に I を切り替えた場合は停止まで保留する。
- 停止時は、保留した組み替え（インプットモニター、Send 追加に伴う分岐）をすぐには行わず、`applyDeferredRewiresWhenQuiet` がマスター出力が -60 dB を下回る（最大 8 秒）のを待ってから行う。エンジンの一時停止で FX の残響が切れるのを防ぐため。待機中に `syncTracks` が呼ばれても、組み替えは待機側に任せる。
- 停止時の録音確定処理は、実際に録音したファイルがあるときだけ `syncTracks` を呼ぶ（録音なしの停止で即座に組み替えが走るのを防ぐ）。
- Send のゲインミキサーは同期のたびにつなぎ直さず、`wireSend` が接続先の FX 入力が変わったときだけ接続する（`wiredSendTargets`）。

### 4.8 多言語対応

- GUI の文字列は英語をキーとし、`Resources/{en,ja}.lproj/Localizable.strings` で表示文言を与える。SwiftUI の文字列リテラル（`Text("…")`、`.help("…")` など）はそのまま翻訳対象になり、変数・NSAlert・パネル・ログの文字列は `String(localized:)` で包む。
- 言語はアプリ専用の `AppleLanguages` 既定値で決まる（`AppLanguage`）。未設定なら macOS の優先言語、どちらでもなければ英語。起動時にしか読まれないため、変更は再起動で反映。
- `scripts/extract-strings.sh` はコンパイラの `-emit-localized-strings` でソースから翻訳対象を抽出し、`ja.lproj` の不足・未使用キーを表示する。日英対照表は `docs/UI_Strings_en_ja.csv`。
- ミキサーの MASTER・STEREO OUT、メーターの REC IN/OUT、M/S/R/I/P などの記号的な表記は英語のまま。

### 4.9 ミキサー操作

- フェーダー・PAN・Send の変更は `updateMixerLevels`／`setSend` から各ノードへ即時反映。トラックと FX のフェーダーは `MonoDownmixAudioUnit.gain`（5 ms で滑らかに変わる）。
- 音量変更時はミキサーを `reset()` して音量の移行（ランプ）を即時完了させる（無音の入力でランプが止まり、次の発音で旧音量が漏れる問題への対策）。
- ソロ・ミュートはトラック出力ミキサーの音量で実現。判定には `AudioTrack.effectiveMuted`／`effectiveSoloed`（トラック自身の M／S とフォルダの M／S の OR）を使う。
- ストリップの並びは `rows` から作り（閉じたフォルダも隠さない）、フォルダの始まりに `FolderEdgeLine`、最初の FX の前に `FXEdgeLine` を置く。線のクリックで色パレットを開き、FX の線の色は全 FX チャンネルに設定する（新しい FX もその色で作る）。ヘッダの「ミキサーに表示」は `ProjectState.mixerScrollRequests` で ID を送り、ミキサーが `ScrollViewReader` でその位置へスクロールする（たたんでいるときは開いてから）。
- **まとめて操作**: `mixerGroupTrackIDs`（カレント以外の追加分。カレントが変わると空になる）。フェーダー・パン・センドの最初の変更で `MixerGroupEdit` に全対象の開始値を記録し、操作したチャンネルの開始値からの変化を、ほかの対象の開始値に加える（上下限で止まっても、戻せば相対差が戻る）。ドラッグの終わりで `endMixerGroupEdit`。インサートは対象外。
- **使用不可のプラグイン**: 生成に失敗した、またはチェーンのフォーマット（ステレオ）を受け付けない AU は `unavailablePluginIDs` に入れてチェーンから外し、インサートの名前を赤く表示する。ツールチップは `TrackPluginDescriptor.isInstalled` で「使用できません」と「見つかりません」を分ける。
- **プラグインの移動とコピー**（v3.0）: プラグイン名はその ID（テキスト）としてドラッグする。`ProjectState.dropPlugin(_:before:on:)` は、落とした先のチェーン（`PluginChain`: `.track`、`.fx`、`.master`）と、その前に入れるプラグイン（nil は一覧の空いているところ＝末尾）を受け取る。同じチェーン内なら移動、別のチェーンなら `newInstance()` のコピーを挿入して元は残す。コピーには、インスタンス生成の前に `AudioEngineManager.copyPluginStates` で元の現在の状態を渡す。停止中のみ。
- ミキサー全体の高さの最小値は「上部の固定部分 + INSERT + SEND + 240pt」（SEND とフェーダー部の境目から下端まで 240pt を保つ）。最大値は、アレンジャーが 180pt 残る高さ（1000pt 以下）。ウィンドウの最小の高さは、ミキサーの高さに合わせて変わる。区画の境目と全体の境界は `VerticalResizeHandle`。

### 4.10 トラックフォルダ（`ProjectState+Folders`、v2.1）

- **データ**: トラックとフォルダのヘッダを合わせた行 `rows: [ArrangerRow]`（`.track` / `.folder`）が並びの唯一の正。`tracks` は `rows` からトラックだけを取り出したもので、`rows` の `didSet`（`rowsDidChange`）で更新する。トラックの所属は `AudioTrack.folderID`。フォルダのトラックはヘッダの直後に連続して並ぶ（ブロック）。`rowsDidChange` はブロックの外に出たトラックの `folderID` を外すので、どの操作の後も「フォルダは 1 階層・トラックは連続」が保たれる。
- **追加の位置**: 「＋」のトラックはカレントの下（フォルダ内ならフォルダ内、閉じたフォルダならその末尾に入れて開く）、フォルダはカレントの上（カレントがフォルダ内ならそのフォルダの上）。右クリックメニューからはクリックした行の上（フォルダの行ではトラックはフォルダの先頭）。
- **M／S**: フォルダは自分の `isMuted`／`isSoloed` を持ち、`applyFolderStates()` が中のトラックの `isMutedByFolder`／`isSoloedByFolder` を設定する。トラック自身の `isMuted`／`isSoloed` は書き換えないので、フォルダの M／S をオフにすると元の状態に戻る。フォルダで有効になっている間、トラックの M／S はグレーで点灯して押せない。空のフォルダの M／S は押せない。トラックをフォルダに出し入れすると、効き方が変わればミキサーの音量を更新する。
- **表示**: アレンジャーは `visibleRows`（閉じたフォルダのトラックを除く）だけを描く。フォルダの行は高さ固定（`TrackFolder.rowHeight` = 28pt、縦の拡大に追従しない）、レーンは空のまま。ヘッダ列は常に 230 + 18pt（`ArrangerLayout`）で、フォルダ内のトラックは 18pt 右へずらす。
- **フォルダはカレントにならない**: クリック、ドラッグ、右クリックのいずれでも `selectedTrackId` を変えない。

### 4.11 マスター書き出し（v2.2）

1. メニュー → `beginMasterExportDialog` がダイアログを直接開く（保存パネルは使わない）。ファイル名・保存先・形式（`ExportSettings`）はプロジェクトに保存した前回の値で始まる。
2. 「書き出し」→ `ProjectState.exportMasterMix` が名前を確認し、形式の拡張子を付け、同名ファイルがあれば置き換えを確認する。
3. **取り込み**: `AudioEngineManager.exportMasterMix` が、範囲を一時ファイル（ハードウェアのレートの 32-bit float CAF）へ書く。方法は `ExportSettings.rendersInRealTime` で選ぶ。
   - **オフライン（既定）**: エンジンを止めて `AVAudioEngine` のオフライン手動レンダリングに切り替え、同じグラフ・同じプラグインのまま `OfflineMasterRender` が専用スレッドで計算する。音は出ない。AU には `isRenderingOffline`、VST3 には `kOffline` を伝える。この間のタイムスタンプにはホスト時刻がないので、レンダラー・MIDI・オートメーション・テンポ同期は `RenderHostClock` の仮想の時刻を使う。計算がディスクを追い越すので、毎サイクル、先読みを待つ。開始前に 0.5 秒と先読み分を空回しして捨てる。終わると出力デバイスに戻し、`setupEngine` で組み直す。
   - **リアルタイム**: マスター経路の最後のノードにタップを付け、通常の再生と同じ手順で範囲を再生し、`ExportWindow` でサンプル単位に切り出して一時ファイルへ書く。
   - どちらでも再生ヘッドは進み（終了フラグでは止まらない）、`ProjectState.captureMasterMix` が自動スクロール ON のとき開始位置を画面に出し、終わったら表示位置を戻す。途中で停止やシークをすると `MasterExportInterrupted` で失敗し、ファイルは残さない。
4. **変換**: 切り離したタスクで `ExportEncoder.encode` が一時ファイルを読み、必要ならサンプルレートを変換し（`AVAudioConverter`、Mastering）、WAV（16-bit は TPDF ディザ）または MP3（LAME）で書く。
5. 一時ファイルは常に削除。キャンセル・失敗が変換中なら書きかけの出力も削除する。

---

### 4.12 ウインドウをまたぐ最初のクリックとショートカット（v3.0）

- **最初のクリック**: キーでないウインドウ（または MyDAW が非アクティブなとき）へのクリックは、クリックされたビューの `acceptsFirstMouse` が true のときだけ届く。SwiftUI のホスティングビューや多くのプラグインのビューは false を返すため、最初のクリックはウインドウを前に出すだけだった。`MainDAWView`（`SpacebarHandler`）の `leftMouseDown` ローカルモニターは、ウインドウがクリックを配る前に動く。メインウインドウとプラグインのウインドウでは、クリック位置のビューを hitTest し、そのビューが最初のクリックを断る場合は、そのクラスの `acceptsFirstMouse` を true を返す実装に置き換える（`FirstMouse`、クラスごとに 1 回）。
- **プラグインのウインドウでのショートカット**: プラグインのウインドウには識別子 `AudioEngineManager.pluginWindowIdentifier` を付ける。`keyDown` モニターは以前から全ウインドウで R と ← を処理していたが、Space は再生ボタンの SwiftUI `keyboardShortcut` だけで、メインウインドウがキーのときしか効かなかった。プラグインのウインドウでは、モニターが Space を処理する。編集可能なテキストフィールド・テキストビューがファーストレスポンダーのときだけ、キーを文字入力に回す（`isEditingText`）。

### 4.13 録音状態の表示（v3.1）

- R が ON のトラックは、トラックヘッダーと波形レーンの背景を薄い赤にし、録音を待つ間は R を赤く点滅させる。そのトラックの録音中（パンチなら範囲内、エンジンの `isRecording`）は R が点灯する。
- 録音ボタンを押してから停止するまで（エンジンの `isRecordPass`。パンチインを待つ間も true）は P を押せない。パンチが ON なら、その間 P とルーラーのパンチ範囲は、範囲外で点滅・範囲内の録音中（`isPunchRecording`）は点灯する。
- 点滅は共通の `Blinking`（`TimelineView`）で描く。更新を基準時刻からの 0.5 秒の区切りにそろえ、点灯・消灯を時計から求めるので、あとから点滅し始めた部品も含めてすべて同時に切り替わる。

### 4.14 MIDI の再生（V4.0）

1. `syncTracks` がインストゥルメントトラックごとにフィーダーを用意し、`MIDIPlaybackPlan.make` でクリップをタイムラインのフレームに展開して渡す（クリップの終わりでノートを切る。同じフレームではノートオフ → その他 → ノートオンの順）。テンポの変更でも作り直す。
2. `startPlayback` が、TrackRenderer と同じアンカーと先読み量でフィーダーを開始する。開始位置より前のプログラム・CC・ピッチベンド・プレッシャーを先に送る（チェイス）。
3. 描画直前のコールバックが、そのバッファに入るイベントをサンプル単位のオフセットで送る。忙しくてロックが取れなかった周期のイベントは、次の周期の先頭で送る。
4. 再生中の編集（新しい計画）では、鳴っているノートのうち、新しい計画でも離されるものは鳴らし続け、離されないもの（削除・移動）だけをすぐ止める。鍵盤の音は数えない。
5. 停止で、計画が鳴らしているノートを止め、全チャンネルにサスティンオフと All Notes Off を送る。

### 4.15 MIDI 録音（V4.0）

1. 録音ボタンで、R が ON のインストゥルメントトラックがあれば（オーディオがなくても）録音になる。オーディオの録音と同じ開始時刻・パンチ・ロールバックを使う。
2. CoreMIDI のパケットの時刻をトランスポートの時計で位置に直し、出力の遅延（`outputNode.presentationLatency`）とマスタープラグインの遅延だけ前へずらして記録する（鍵盤は聞こえた音に合わせて弾くため）。
3. テイクのクリップは開始（パンチイン）の小節から作り、30 Hz で伸ばす。パンチ範囲外の打鍵は捨て、範囲内で押した鍵の離鍵は範囲外でも受ける。
4. 停止で、押したままの音を閉じ、クリップを最後のノートの次の小節までにする。空のテイクは消す。置き換えモードでは、録音範囲にある同じトラックの既存のノートを消す。UNDO の記録はオーディオのテイクと同じ（`onRecordingWillAddTakes`）。

### 4.16 SMF の読み込みとピアノロール（V4.0）

- 音源にドラムマップ（`DrumMap`、`~/Documents/MyDAW/DrumMaps` の JSON。AU のサブタイプとメーカーで対応付け）があるトラックでは、`DrumRollLayout` が行を決める。マップは MyDAW には付属しない。ノート番号は変えず、表示の順番だけを変える。

- `StandardMIDIFile` が SMF 0/1 を 960 PPQ に直して読む（ランニングステータス、ベロシティ 0 のノートオフ、閉じていないノートはトラックの終わりで閉じる）。複数チャンネルの Format 0 はチャンネルごとのトラックに分ける。クリップは最初のイベントの小節から最後のイベントの次の小節まで。テンポが違えば採用を確認する。
- ピアノロールは `PianoRollController`（対象のクリップは ID で引く。UNDO はクリップ編集のスナップショットにノートごと記録）と、AppKit の `PianoRollCanvas`（鍵盤・ルーラー・ノート・下の欄を 1 つのビューで描き、スクロール・ズームも自前）。ノートの選択はクリップの `notes` の添字。下の欄はタブでベロシティ（ノートの値）とピッチベンド・アフタータッチ（チャンネルプレッシャー）・CC（いずれもクリップの `events`。表示する CC は三本線のタブのダイアログで選ぶ）を切り替え、イベントは点と線のグラフで描いて鉛筆・消しゴム・矢印で編集する。横スクロールは下の `PanelScrollBar`（ミキサーと共通、トラックと同じ形）。
- 編集の終わりにクリップをノートに合わせて広げるが、対象はその編集で追加・変更したノートだけ（トリムで隠れたノートは隠れたまま）。変化がなければ再生計画を作り直さない（再生中のクリックで音が切れないように）。
- ピアノロールがキーを持つ間（キャンバスがファーストレスポンダー）は、アプリ全体のキー処理が ⌘X／⌘C／⌘V／⌘A／Esc／⌘M をピアノロールへ渡す（クリップ用の ⌘T／⌘D／⌘J はその間は働かない）。キャンバス以外をクリックするとファーストレスポンダーを外す（SwiftUI のアレンジャーはフォーカスを取らないため）。

### 4.17 外部操作（V5.0）

- `ControlCenter` が設定（`MyDAW.externalControlEnabled`、既定 OFF）を持ち、`~/Library/Application Support/MyDAW/control.sock`（モード 0600。ネットワークには出ない）で `ControlServer` を起動し、AI ランプを表示する。サンプルレートの違いによる再起動では、子プロセスを起動する前にサーバーを止める。子は古いソケットが残っている間、30 秒まで再試行する。
- `CommandRegistry` はコマンドをメインアクター上で 1 つずつ実行する。属性: 変更する、破壊的（`confirm: true` が必要）、停止中のみ、時間がかかる、プロジェクトが必要。ユーザーがドラッグしている間は変更するコマンドに `BUSY` を返す。`export.mix` で始めた書き出しの間は、変更するコマンドとトランスポートも `BUSY`。
- 決まり: コマンドに対して MyDAW はダイアログを出さない（確認は AI がユーザーと行う）。コマンドは画面の選択を変えない（`selection.get` は読むだけ）。エラーには理由のコードと、AI が読むためのメッセージを付ける。
- 単位: 位置は `"小節:拍:tick"`（960 PPQ）、四分音符の拍数、`{sec|beat|tick|bbt}`。トラックは ID、アレンジャーの 1 から数えた番号、名前。音の高さは番号か音名（C3 = 60）。
- UNDO: クリップ・MIDI・オートメーションの編集は `beginClipEdit`／`endClipEdit` を使う。`batch` は `ProjectState.clipEditHoldDepth` を上げて、まとめて 1 回の UNDO にする（`atomic` なら失敗時に戻す）。トラック・ミキサー・プラグインの変更は、UI と同じく UNDO できない。
- VST3 のパラメーターは新しいブリッジ関数（`MyDAWVST3GetParameterCount` など）を通す。設定は `IEditController::setParamNormalized` と `performEdit` を呼び、GUI の操作と同じく処理側へ渡す。
- `analyze.*`（`AudioAnalysis`）はメインスレッドの外でファイルを読む: サンプルピーク、RMS、BS.1770-4 のゲート付きの統合ラウドネス、短期の最大、ラウドネスレンジ、無音区間。
- `mydaw-mcp` はコマンドを MCP のツールとして並べ（`transport.play` → `transport_play`）、呼び出しをそのまま渡す。MyDAW を起動することもできる。

### 4.18 内蔵チャット（V5.0）

- `ChatCenter` はユーザーの Claude Code の CLI（`ClaudeLocator` で探す。MyDAW には含まない）を、`-p --input-format stream-json --output-format stream-json`、`--permission-prompt-tool stdio`（許可の問い合わせが制御要求として戻り、チャットに表示される）、同梱の中継を指す `--mcp-config`、セッションの `--resume` で起動する。作業ディレクトリはプロジェクトのフォルダ（セッションはディレクトリごとに保存されるため）。
- 設定により `--allowedTools` を加える: `mcp__mydaw`（MyDAW の操作を確認しない）と、ファイル・コマンドのツール（Bash、Read、Edit、Write など）。設定を変えると、次に手が空いたときに CLI を起動し直す。
- 会話は `~/Library/Application Support/MyDAW/ChatHistory` に JSON で保存し（最大 200）、開き直せる。別のプロジェクトの会話は新しい CLI のセッションで始める。
- 表示の形（`ChatLayout`）: オーバーレイ、固定幅（`MainDAWView` の HStack の中）、フローティングウインドウ（`ChatWindowController`。プラグインのウインドウと識別子を共有し、同じ重なり方をする）。入力欄のフォーカスで再生ボタンの Space を止めるのは、メインウインドウの中にあるときだけ。

### 4.19 コードトラック（V5.0）

- ルーラーの下に高さ固定で置く 1 本の行（`ChordTrack`、`ChordTrackLane`）。コードは四分音符の拍数で持ち、音は出さない。編集はクリップと同じ取り消しのスナップショットに入る。AI からは `chord.*` コマンドで読み書きする（`project.get_state` の `chords` にも出る）。
- ルーラーの拍の番号は拍の線の真上に中央揃えで描き、表示倍率が 25 px/秒以下では描かない。

### 4.20 テイク（V5.2）

計画と経緯は `docs/TAKES_PLAN_jp.md`。

- **データ**: テイクは `TrackKind.take` の `AudioTrack`。`parentTrackID` が親トラック、`outputBus` がテイク番号。`rows`／`tracks` に入るので、UNDO・保存・未使用ファイルの整理・録音の最適化がそのまま効く。エンジンには渡さない（`AudioEngineManager.channels(_:)` で除く）。
- **録音と再生**: 親が `armedTake` と `soloedTake` を持つ。録音は親のチャンネルで行い、クリップだけを `recordingTarget` に入れる。再生は `TrackPlaybackPlan` を `playedClips`（S のテイク、なければ親自身のクリップ）から作る。
- **トラックへコピー**（V6.0 で変更）: 範囲内のテイクのクリップを、同じファイルのまま並べる。テンポを変えても、コピーはテイクと同じ音のまま。クリップだけをコピーし、無音はコピーしない。範囲の中にクリップがない所では、トラックの元のクリップがそのまま聞こえる。V5.6 までは、範囲を 1 つの新しい WAV にまとめていた。
- **範囲選択**: レーンの下半分に `TakeRangeArea` を重ね、既存の `TimeSelection` を使う。反転は差の合成で描く。
- **旧バージョン**: 5.1 以前はテイクをミュートされたオーディオトラックとして読み書きするが、`parentTrackID` と `outputBus` は残すので、新しいバージョンで開くとテイクに戻る。
- **外部操作**: `take.*`。トラック番号にテイクは数えない。

### 4.21 グループフォルダ（V5.4）

計画と経緯は `docs/FOLDER_GROUP_PLAN_jp.md`。

- **データ**: 保存するのは `TrackFolder.isGroup` だけ。クリップやテイクに印は付けず、相手は毎回、場所から探す。同じ段（トラック自身か同じ番号のテイク）にあり、開始と終了の差が 1 ms 以内のクリップが相手になる（同じ場所に複数あれば重なりの順で対応）。
- **不変条件**: グループの全オーディオトラックは、同じ番号の組のテイクを持つ。テイクを含むトラックは入れず、テイクのあるグループに入ったトラックには空のテイクを付ける。開くときに崩れていれば、グループを OFF にする。
- **編集**: 選択を相手まで広げるので、選択に対する操作はそのまま共通になる。つまみのドラッグは `ClipHandleEdit` が開始時の値から全員に適用する。UNDO は 1 回分。
- **録音**: 取り込みは従来どおりトラックごと。終了時に、長さがわずかに違えば最も短いクリップにそろえる。
- **トラックへコピー**: 全トラックのクリップを先に作り、すべてできてから置く。素材とプロジェクトのレートが違うときは、再生がレート変換の開始位置を素材の 1 サンプル単位に丸めるため、新しいファイルに書いたクリップは約 1 サンプル以内でずれることがある（グループ以外のコピーも同じ）。
- **外部操作**: `clip.*`／`range.*`／`take.*`／R・I は、1 つのトラックへの命令を全員に適用し、変わった相手を `group` で返す。画面で確認する操作は `NEEDS_CONFIRMATION` になる。

### 4.22 自動保存と復元（V5.5）

計画と経緯は `docs/AUTOSAVE_PLAN_jp.md`。

- **時機**: `AutosaveController` が 1 秒ごとと再生・録音の停止時に、間隔が過ぎたか、`ProjectState.canAutosave` を満たすか（停止中、書き出しやドラッグの途中でない、確認の表示中でない）を調べる。満たさなければ予定を残す。
- **割り込みの防止**: 書類の作成、書き込み、古いファイルの削除をメインスレッドで続けて行う。再生・録音・編集・AI のコマンドもメインスレッドで動くので、途中で始まらない。41 クリップ、プラグイン 13 個で約 0.01 秒。
- **変更の判定**: 再生位置・スクロール・ズーム・選択を除いた JSON（`contentData()`）を、前回の保存と比べる。
- **異常終了の検知**: 動作中だけ置く記録が、プロセスのないまま残っていれば異常終了。プロセス ID は使い回されるので、開始時刻も比べる。終了が決まったら、プラグインの解放より先に消す。
- **復元**: `loadProject(from:projectFolderURL:autosaveURL:)` が、内容は自動保存から読み、プロジェクトの URL は元のものを使う。レートが違うときの再起動には `--recover` で渡す。対象は、その回に作った自動保存と、その回に開いた自動保存だけ。
- **デバイス設定**: 変更の直前に元の値と変えた値を UID で記録する。次の起動で引き継ぎ、終了時に戻す。今の値が MyDAW の変えた値でなければ、利用者の選択とみなして変えない。

### 4.23 テンポ・拍子の途中変更（V6.0）

計画と経緯は `docs/TEMPO_MAP_PLAN_jp.md`。

- **換算**: ティック・秒・小節の換算は `TempoMap`（不変の値）だけで行う。長さは場所によって変わるので、始まりと終わりを別々に換算する。テンポが 1 つの曲では、結果は以前と同じ。
- **変更**: `ProjectState.changeTempoMap(to:)` が、クリップ、オートメーション、表示を小節に付いて動かし、必要な伸縮した音を作る。取り消しは 1 回。停止中だけ行える。
- **伸縮**: 録ったときのテンポが今と違うクリップは、`Recordings/Stretched` の伸縮した音（Signalsmith Stretch、32 bit float）を再生する。録音したファイルは変えない。一緒に録ったトラックは、位相を保つためにまとめて伸縮する。ファイル名は録音と曲線から決まるので、なければプロジェクトを開くときに作り直し、使っていないものはそのとき消す。クリップごとに外せる。
- **ディスクの使用量**: テンポを変えるたびに全長の音を書く。前のものは、元に戻すときに使うので、次にプロジェクトを開くまで残る。
- **プロジェクトの形式**: 途中の変更か、伸縮の情報を持つクリップがあるときだけ version 9、それ以外は 8（ピッチを変えたクリップがあれば 10、ARA の編集があれば 11。4.24、4.26）。V5.6 以前では変更が無視され、保存すると失われる。

### 4.24 クリップのピッチ変更（V6.1）

計画と経緯、測定の結果は `docs/CLIP_PITCH_PLAN_jp.md`。

- **方式**: 4.23 の伸縮と同じく、変換したコピーを `Recordings/Stretched` に作って再生する。音程は再サンプリングで変え、長さの変化を Signalsmith Stretch の伸縮で戻す。テンポの伸縮も同じ 1 回で行い、いつも元の録音から変換する。ライブラリ自体のピッチ変更は、低い音で最大 22 セントずれるので使わない。
- **範囲**: 録音全体ではなく、クリップが使う範囲の前後に 5 秒ずつ足した部分だけを変換する。クリップの端を余裕の近くまで伸ばすと、新しい範囲で作り直す。
- **フォルマント**: 保つときは、検出した基準音高をライブラリに渡す（`BasePitch`）。自動検出に任せると音が壊れることがあった。
- **グループ**: 一緒に録ったクリップは同じ値・同じ範囲で一緒に変換し、マイクどうしの位相を保つ。
- **つなぎ目**: 分割した片方だけを変えると音が続かなくなるので、隣のクリップを自動フェードの長さだけ延ばして重ね、上のクリップのフェードで交差させる（`settlePitchSeams`）。
- **プロジェクトの形式**: ピッチを変えたクリップがあるときだけ version 10。V6.0 では警告が出る（それより前の版では出ないことがある）。そこで編集するとピッチが戻るか、音の位置がずれることがある。

### 4.25 リピート再生（V6.1）

- **しくみ**: トランスポートの時計（出力レートのフレーム）は止めず、戻しもしない。`TransportLoop` が時計の時刻から曲の中の位置を求め、範囲の終わりで先頭へ折り返す。トラック、音源、オートメーション、クリック、再生位置がそれぞれ同じ計算をするので、全部が同じフレームで折り返す。
- **トラック**: 先読みのブロックの中で折り返し、終わりの直前 5 ms を、範囲の先頭の直前の音とクロスフェードする。そのほかのフレームは、普通に再生した音と一致する。
- **音源**: 折り返しで鳴っているノートを止め、範囲の先頭でのプログラム・CC などに戻す。
- **再生中の変更**: 先読みとプラグインが進んだ分より先の変更は、途切れずに反映する。それより手前に関わる変更では、今の位置（または範囲の先頭）から再生し直す。
- **範囲**: パンチと同じ `PunchRangeDocument` を使い、`enabled`（パンチ）と `repeats` は同時に ON にならない。50 ms 未満の範囲は繰り返さない。
- **対象**: 普通の再生だけ。録音と書き出しでは繰り返さない。繰り返している間は、曲の終了フラグで止まらない。

### 4.26 ARA プラグインでの編集（V6.1）

計画、調査と試験の結果は `docs/ARA_MELODYNE_PLAN_jp.md`。正式な対応は Melodyne（AU）だけ。

- **方式**: プラグインを再生の経路に入れず、クリップの範囲 ± 5 秒を 32 bit 浮動小数の WAV で `Recordings/ARA` に書き、それを再生する。順序は、録音 → ARA → ピッチ変更・テンポの伸縮。編集した音符の外でも波形の位相が変わるので、毎回、範囲全体を書き直す。
- **編集の単位**: `ClipTempo.ara` がクリップと一緒に動くので、分割、複製、貼り付け、テイク、UNDO で引き継がれる。プラグインでの 1 回の操作が 1 つの UNDO になる。
- **保存**: 編集データは圧縮して `.mydaw` に入れ（`araEdits`）、そのときだけ version 11 にする。解析データと編集後の音は `Recordings/ARA` に置き、失われていれば作り直す。プラグインがなければ編集データはそのまま残す。
- **スレッド**: ARA の操作はメインスレッド、レンダリングは別スレッド。例外は受け止め、固まったレンダリングは打ち切って、再起動までそのプラグインを使わない。メインスレッドが 10 秒戻らなければ、`ARAWatchdog` が別スレッドから「待つ」か「ARAをオフにして再起動」を尋ねる。
- **ライセンス**: Melodyne はライセンスがないとき、エラーを返さずに誤った音を書く。このため、使う前に必ず `isLicensedForCapabilities` で調べる。
- **使えないとき**: 録音中、書き出し中、録音の最適化中（`canEditWithARA`）。窓は閉じる。

### 4.27 スナップのボタンの点滅（V6.1）

位置をグリッドに合わせる関数が `SnapIndicator.noteSnap()` を呼び、マウスのボタンが押されていれば、離すまで点滅する。操作ごとに判定を書かないので、スナップが働かない操作では点滅しない。点滅を監視するのはボタンの `SnapBlink` だけで、ほかのビューは描き直さない。

### 4.28 歌声音源のテンポ追従（V6.2）

計画、調査と試験の結果は `docs/ARA_TEMPO_PLAN_jp.md`。

- **方式**: 歌声音源の楽器版は、ホストの途中のテンポの変更を読まない。別に入っている ARA プラグインを MyDAW が画面なしで開き、テンポと拍子の表を渡すと、プラグイン同士の通信（localhost の 40219）で楽器版に届く。音は楽器版から出るので、再生の経路は変わらない。
- **送る時**: 停止中だけ。再生中に送ると音が途切れる。再生や書き出しを始める前に未送信の変更があれば、送って、届くまで（約 0.4 秒。新しい楽器があれば約 1 秒）待つ。
- **取り合い**: 接続口は Mac に 1 つ。ほかのアプリが使っていれば開かず、1 回だけ知らせる。
- **音源の破棄**: 歌声音源を 1 つ破棄すると、残ったほうがそれを参照して落ちることがある。`parkInstrument` が、外した歌声音源を設定と画面ごと取っておき（設定は新品の状態に戻す）、次のトラックが `adoptEditor` で画面も引き継ぐ。破棄は、使っているものがなくなってから 3 秒後（再生、録音、書き出し、読み込みの間は待つ）。ほかの音源はこれまでどおり、外したときに手放す。設定を戻した後は `instrumentRestored` でテンポを送り直し、再生の開始はそれを待つ。

## 5. 設計判断と得られた知見

v1.4〜1.9 の開発で判明した AVAudioEngine／プラグインの落とし穴と、その対策です。改修時に同じ問題を再発させないために記録します。

| 事象 | 原因 | 対策 |
| --- | --- | --- |
| 途中再生で VST3 トラックが約 400 ms 遅れる | `at: nil` で予約したバッファが開始時刻を過ぎて届くとずれたまま鳴る。メインスレッドの大量 `play(at:)` とロック競合 | 全チャンクを明示時刻で予約。その後 VST3 をアプリ内 AUv3 化してリアルタイム処理へ移行 |
| 起動時にまれに異常終了（-10865） | 描画リソース確保済みの AU に異なるフォーマットで再接続 | `connectReformatting` で先に `deallocateRenderResources` |
| AU／VST3 同居で衝突・異常終了 | 同一メーカーの AU と VST3 が同じ ObjC クラスや共有ライブラリを持つ | VST3 スキャンは子プロセス、同名 AU がある VST3 は非表示 |
| VST3 の GUI 変更が音に反映されない | `IComponentHandler` 未実装で `inputParameterChanges` を渡していなかった | ハンドラを実装し毎ブロック受け渡し |
| インプットモニターで入力が止まる | 実行中の 1 対多接続がフォーマットを無視し 44.1 kHz のミキサーが残る → 513 フレームの描画要求を入力が拒否 | 分岐の張り替えはエンジン停止中に行う（再生中は停止時まで保留） |
| ソロ時に一瞬音が漏れる | 無音入力ではミキサーの音量ランプが進まない | 音量変更後にミキサーを `reset()` |
| 録音が約 100 ms 遅れる | 最初のタップバッファの再生開始前部分を丸ごと書き込んでいた | hostTime からサンプル単位でトリミング |
| PAN がメーター・インサート付きトラックに効かない | AVAudioMixing の PAN はミキサーへの接続にしか効かない | インサート後に PAN 専用ミキサーを配置 |
| 終了時に VST3 プラグインが異常終了 | VST3 モジュールの `bundleExit` 未実行のまま `exit()` | 終了時に VST3 インスタンスを破棄 |
| 終了時にときどきクラッシュ（一部のプラグイン） | プラグインのスレッド（JUCE のタイマー、メーカーのサービス）がインスタンス破棄後も動き続け、`exit()` が破棄した静的オブジェクトを使う | `shutdown()` の後、`_exit(0)` で終了（C++ の静的デストラクタを実行しない） |
| 再生開始位置のアタックがしばしば欠ける | `AVAudioPlayerNode.play(at:)` は呼ぶたびにレンダー 1 回分待たされる。クリップ用プレイヤーが多いと後半の呼び出しが開始時刻を過ぎ、遅れたプレイヤーはタイミングを保つため頭を捨てる | 音が始まる順にプレイヤーを開始し、予約後に「各プレイヤーが最初の音の前に呼ばれる」開始時刻を決める |
| 遅延のある FX プラグインを挿すと開始直後が欠ける | 開始位置直後の音は、トランスポートより前に流し始める必要があり、予約されていなかった | トランスポートの先読み：プレイヤーを最大レイテンシー分だけ再生位置・メトロノーム・録音より早く開始 |
| 入出力デバイスの選択が効かず、既定デバイスで鳴る・録音される | 入力を使う AVAudioEngine は I/O ユニットに設定したデバイスやアプリ作成の集約デバイスを受け付けず、既定入出力の集約（`CADefaultDeviceAggregate`）に置き換える。後から設定すると入力フォーマットが 0ch のまま更新されず、タップ作成で例外 | macOS の既定入出力を選択デバイスへ切り替えてからエンジンを構築し、終了時に復元。変更は再起動で反映 |
| トランスポートバーのツールチップが出ない | メーター Timer が停止中も 30 Hz で `masterPeak`／`masterStereoPeak` を代入し、`AudioEngineManager` を監視するビューが常時再描画 | 値が変わったときだけ代入。減衰したメーター値は -100 dB 未満で 0 にする |
| プロジェクトを開いた直後にツールチップが出ない（ウィンドウのサイズを変えると出る） | 画面全体を覆うオーバーレイ（起動画面、透明のまま残るプラグイン検出ログ）が消えても下のレイアウトは変わらず、SwiftUI がツールチップ領域を登録し直さない | 検出ログは非表示時にビュー階層から外す。オーバーレイが消えた時点でウィンドウ幅を 1pt 変えて戻す（`refreshToolTips`） |
| インプットモニターの I で操作不能・異常終了 | インプットモニター有効時、`syncTracks` が毎回 Send を FX 入力から外してつなぎ直し、AVAudioEngine が `required condition is false: mixingDest` を投げる。ボタン操作内の ObjC 例外は AppKit に握りつぶされ、Swift の状態が壊れて以後のボタン操作で異常終了 | Send は接続先が変わったときだけ配線（`wireSend`）。調査は環境変数付きの一時的なテストフックでボタン操作の外から再現し、例外内容を取得 |
| MyReverb がモノラルに聞こえ、トラックのパンを動かしても響きが変わらない | ① MyReverb の立ち上がり用タップが 8 本のライン全部を左右両方へ混ぜていた ② 聞き比べのため同じ FX に直列にした他社のリバーブを OFF（AU のバイパス）にすると、左入力を左右両方へ出していた（音がモノラルになる） | ① 各側は自分の入力が入るラインだけをタップ ② OFF をプラグインのバイパスに頼らず、`PluginSwitchAudioUnit` で入力を素通し。オフラインで AU を読み込みインパルス応答を測って原因を切り分けた |
| 設定でバッファサイズだけを変えると、マスターのプラグイン（MyMaximizer など）が効かなくなる（コードの点検で発見） | `setupEngine()` が毎回マスター用ミキサーを作り直し、マスターのプラグインは古いミキサーにつながったまま残った。`syncMasterPlugins` は構成が同じなのでつなぎ直さない | マスター用ミキサーは作り直さずに使い続け、`setupEngine()` の中でマスターのプラグインのチェーンをつなぎ直す |
| AVAudioEngine の接続の失敗でアプリが異常終了しうる（コードの点検で発見） | AVAudioEngine は接続できない場合に ObjC 例外を投げ、Swift では捕まえられない | グラフ操作（接続・切断・attach・detach・接続先の問い合わせ・タップ）をすべて `ObjCExceptionCatcher` 経由にし、失敗はその操作を諦めて記録する |
| 極端な値でアプリが異常終了しうる（5.4 の更新前の点検、2026-12-28） | Swift は、大きすぎる Double の Int への変換と Int のあふれで停止する。AI コマンドの位置とプロジェクトファイルの拍に上限がなかった。終了したチャット用 CLI への書き込みで SIGPIPE が出た。一部のコールバックに `MainActor.assumeIsolated` が残っていた | 値が入るところで制限（`ProjectFileLimits`、`ControlUnits`、`ControlParams`、再生位置）。`Int(saturating:)`、`F_SETNOSIGPIPE`、すべて `onMainThread` に統一。VST3 プラグインの C++ 例外は、オーディオスレッド以外ではブリッジで捕まえる。コマンド 14,172 回と、値を変えたプロジェクトファイル 1,032 個で確認 |
| 録音と保存の失敗に気付けない（Windows 版の点検から、2026-12-29） | 録音の書き込み、録音の開始、最適化後の保存、逆再生の失敗を、記録するだけか無視していた。録音中の終了は保存を断って取り消された。`AVAudioFile` は閉じるまで WAV の長さを書かない | 録音ファイルは再生を始める前に全部作り、作れなければ始めない（`makeTakeWriters`）。書き込みの失敗は `AudioDiskWriter.hasFailed` に残し、止めて知らせる。長さは 5 秒ごとにヘッダーへ書く。終了時は `finishRecordingNow` でクリップを仕上げてから保存する。最適化中の外部コマンドは `BUSY`。いっぱいのディスク、書き込み禁止、入力なし、強制終了で確認 |
| 再生中に I をオンにして停止すると FX の残響が切れ、同じブロックが再生されたような音になる | 停止時に保留していたインプットモニターの組み替えがエンジンを一時停止していた。さらに録音確定処理が録音なしでも `syncTracks` を呼び、即座に組み替えていた | 組み替えはマスター出力が -60 dB 未満になるまで待つ。録音確定後の同期は録音時のみ。停止前後のマスター出力を記録して減衰を比較し検証 |
| Rewind 後に開始フラグが画面に映らないことがある（自動スクロール直後の停止時） | `ScrollViewReader.scrollTo` はその時点のレイアウトで目標を探す。Rewind で再生位置が戻るとタイムライン幅も縮むが、反映前の古いレイアウトで位置が決まり、表示が元の位置に残る | トラックの横スクロールは `NSClipView` を直接スクロールし、新しい幅のレイアウト後にもう一度合わせ直す（`setTrackScrollOffset`） |
| 境界線でリサイズ用ポインタになったりならなかったりする（矢印のままでもドラッグできる） | SwiftUI の `onHover` による `NSCursor.push()`／`pop()` は対応がずれやすく、ほかのビューのカーソル設定に上書きされる | 境界は AppKit の `VerticalResizeHandle`（カーソル矩形とドラッグを同じ `NSView` で扱う） |
| ウィンドウを縮めるとトランスポートバーとミキサーが切れる | 画面の外枠の `.frame(minHeight: 450)` が内容の最小の高さを隠し、ウィンドウが内容より小さくなれた（`.windowResizability(.contentMinSize)` を付けても 450 のまま） | 外枠の高さの下限を外し、ウィンドウの最小の高さを内容から決める。起動画面でウィンドウを縮めて最小サイズを確認した |
| 右クリックした「クリップを削除」が選択中ではないクリップに働く／複数選択に働かない | SwiftUI の `.contextMenu` は右クリックの前に中身が作られ、開く直前に処理を挟めない。各項目は右クリックしたクリップだけを対象にしていた | レーンの `LaneMenuMonitor`（右クリックのローカルモニター）でクリックしたクリップを選択してから AppKit の `NSMenu` を組み立てる。対象は `menuTargets` で一元化 |
| 範囲選択・枠選択の始点が、どこで押してもトラック 1 になる | スクロール同期の修正で、波形レーン全体の `.coordinateSpace(name: "timelineScroll")` が抜け落ちた。存在しない名前の座標空間は警告なしで各レーン内の座標になり、縦位置が常に先頭トラックの範囲に入る | 宣言を元の位置（レーン全体の ZStack）へ戻した。`trackTopY`／`trackID(atTimelineY:)`、枠選択、クリップのトラック間移動はすべてこの座標空間に依存する |
| トラック間で移したクリップが鳴らない | クリップのプレイヤーはクリップ ID で使い回され、トラックの出力ミキサーが新しいときしかつなぎ直さなかった。移したクリップは移動元トラックの経路で鳴り、移動元が録音待機やミュートだと無音 | プレイヤーごとに接続先の出力ミキサーを `clipPlayerOutputs` に記録し、今のトラックと違えばつなぎ直す |
| 再生中、下のトラックから上のトラックへ移したクリップだけが鳴らない | 再生中の再予約はトラックを上から順に処理し、各トラックで「なくなったクリップ」のプレイヤーを止めていた。移動先（上）が鳴らし直した後に、移動元（下）が同じプレイヤーを止めていた | `rescheduleEditedClips` を 2 段階にし、全トラックの「なくなったクリップ」を止めてから再予約する |
| 再生開始時にカーソル・メーターなど UI 全体が 0.5 秒ほど止まる（クリップが多いとき） | クリップごとの `AVAudioPlayerNode` の `play(at:)` は 1 回ごとにレンダー 1 回分（バッファ 1024 で約 23 ms）待ち、その間エンジンのロックを握る。バックグラウンドで呼んでも、メインスレッドがエンジンの API を 1 つ呼ぶだけで全部終わるまで待たされた（実測 約 440 ms） | v2.0 でトラックごとの `TrackRenderer`（`AVAudioSourceNode` ＋ 先読みスレッド）に置き換え。開始は数 ms、サンプル単位で揃う |
| クリップの開始・終了をつかもうとすると、フェードのつまみが反応することがある | フェードの点の当たり判定（`contentShape(Rectangle().size(...))`）が点の位置から右下へ広がり、トリムのつまみの上部を覆っていた。後から重ねたオーバーレイが優先される | トリムのつまみは描かず、クリップ左右の 10 pt の帯で受ける。フェードの点は点を中心とした 16 pt 四方だけで受ける。どの操作部かはポインタの形で示す（開始側 →、終了側 ←、フェードの点とカーブ 指、ゲイン 上下矢印） |
| ハンドルに重ねたポインタの形が一瞬で矢印に戻る | `onHover` で `NSCursor.push()` した形は、NSHostingView のカーソル更新ですぐ矢印に戻される | macOS 15 以降は SwiftUI の `pointerStyle`（`.columnResize(directions:)`／`.link`／`.rowResize`）。それより前は `onContinuousHover` で移動のたびに `NSCursor.set()` |
| 横の拡大・縮小やトラックの高さの変更が 5 fps 程度に落ちる | `sample` で見るとメインスレッドはほぼ SwiftUI 自身（グラフ更新、NSView の追加、レイアウト）。未使用の `@Published` がタイムライン全体を作り直させ、各クリップのつまみやグリッドも毎回作り直されていた。スライダーの操作中に `NSClipView` をスクロールすると SwiftUI のグラフが同期で更新される | 未使用の `@Published zoomRevision` を削除。波形を描く倍率と表示倍率が違う間はつまみを省き、グリッドは描画範囲だけ描く。修正後はメインスレッドに約 2 割の空きが出た。スライダー操作中の同期スクロール（約 2 割）は残している |
| クリップの左端を録音の先頭より左へドラッグすると、クリップごと動く | 左端トリムは移動量をファイルの先頭（と最短長）で制限していたが、クリップの開始位置には制限前のマウス位置を使っていた | 開始位置を「元の開始位置＋制限後の移動量」にし、ファイルの先頭で端が止まるようにした |
| 拡大した波形が粗い（外形だけで、1 周期ずつが見えない） | 512 サンプル（10.7 ms）ごとに 1 点で、点を直線で結んだ外形を描いていた。拡大しても外形が引き伸ばされるだけ | 64 サンプル単位のピークを追加し、それより細かいときは見えている範囲のサンプルを読む。1pt ごとの最小〜最大の棒で描く |
| 拡大すると棒がすべて中心線から伸びる | ピーク（と描画）の最小・最大の初期値が 0 で、どの区間も 0 を含んでいた | 区間の本当の最小・最大を取る |
| ズームスライダーの操作後に波形が消える・半分しか描かれない、次のレイアウトでルーラーが飛ぶ | ズーム後は内容の幅が数回のレイアウトの後に広がり、トラックのスクロールが手前で止められ、再試行は 1 回であきらめていた。またスクロール時刻が変わらない場合（再生位置が左端など）はトラックをまったく動かしていなかった（ズーム後は同じ時刻でもスクロール量が違う） | 内容の大きさが変わるたびにスクロールし直し、0.5 秒で届かなければトラックの実際の位置に合わせる。pt で比べ、ズーム後は必ずスクロールする。ルーラーはトラックの実際の位置でずらす |
| 縮小した状態でルーラーの右端をクリックすると曲の長さが 2 倍になる | タイムラインは（自動スクロールのため）常に再生位置の 1 画面先まであり、縮めることがなかった。縮小時は 1 画面が数分 | 曲の長さはクリップと終了フラグだけで決める。1 画面先までの延長は再生・録音中だけにし、停止で戻す。ルーラーは曲を延ばさずに画面を埋める |
| モノラル専用の AU（「(m)」版）を挿すと異常終了 | チェーンはモノラルのトラックでもステレオのフォーマットで、AU が `setFormat` を拒否すると `engine.connect` が捕まえられない ObjC 例外を投げる | 生成直後に `acceptsChainFormat` で入出力バスに `AUAudioUnitBus.setFormat` を試し（拒否は Swift のエラーとして返る）、拒否された AU は使用不可にしてチェーンから外す |
| 使用不可にしたプラグインが、再生するまで赤くならない | ミキサーの `TrackStripView` が `AudioEngineManager` を監視しておらず、`unavailablePluginIDs` の変化で描き直されなかった（FX・マスターのストリップは監視していた） | `TrackStripView` も `audioEngine` を `@ObservedObject` で受け取る |
| 一部の AU の GUI を 5、6 回開け閉めすると中身が空白になる | 閉じるたびにウィンドウを破棄し、キャッシュしたビューコントローラーを次の新しいウィンドウへ移していた。そうしたビューは、何度か移されると描画しなくなる | AU のウィンドウは閉じるボタンで隠すだけにし（`windowShouldClose`）、次は同じウィンドウを表示する。VST3 は開くたびにエディタを作り直すので従来どおり |
| ミキサーの上で、下に隠れたトラックの R／M などのツールチップが出る | SwiftUI の `.help` が、縦スクロールで見えなくなったヘッダの領域でも有効なまま（クリックは届かない） | ヘッダのツールチップは `trackRowHelp` で付け、ポインタがトラック行の中にある間だけ出す（`TrackRowsPointer`） |
| 別のウインドウが前にあると、メインウインドウやプラグインのウインドウのフェーダー・ボタンが 2 回目のクリックでしか効かない | SwiftUI のホスティングビュー（と多くのプラグインのビュー）が最初のクリックを受け取らず、1 回目はウインドウをキーにするだけだった | クリックの配送前に、クリックされたビューのクラスの `acceptsFirstMouse` を置き換える（`FirstMouse`、4.12） |
| プラグインのウインドウが前にあると Space で再生できない | 再生ボタンの `keyboardShortcut(.space)` はキーウインドウの中でしか効かない | ローカルの `keyDown` モニターが、プラグインのウインドウでの Space を処理する |
| macOS だけでは MP3 を書き出せない | AVFoundation／Audio Toolbox の MP3 は読み込み（デコード）のみ | LAME 3.100 を dylib としてアプリに同梱し、`dlopen` で読み込む（LGPL のため差し替え可能な別ファイルにする）。MPEG-1 Layer III は 48 kHz までなので、MP3 では 96 kHz を選べなくした |
| 他社の音源に差し替えるとクラッシュ（V4.0） | 音源にトラック名（`contextName`）として nil を渡していた。そのプラグインは nil を確かめずに読む | `contextName` には nil を代入しない。音源にもトラック名を渡す |
| MIDI を別スレッドから音源へ送ると安全か（V4.0） | `scheduleMIDIEventBlock` を描画スレッド以外から呼ぶ動作は音源によって保証されない | 描画直前のレンダーオブザーバーの中で送る。キューへの追加はどのスレッドからでもよく、描画側は `trylock` だけ |
| ピアノロールでノートをクリックするとトリムが解除された（V4.0） | 編集の終わりの「ノートが入るようクリップを広げる」処理が、トリムで隠れたノートも対象にしていた | その編集で追加・変更したノートだけを対象にする |
| ミキサー・ピアノロールを横にスクロールできない（V4.0） | ミキサーの横スクロールは標準のオーバーレイのスクロールバーで、スクロールするまで隠れ、マウスの縦ホイールでは横に動かない。ピアノロールには横スクロールバーがなかった | トラックと同じ形の常に見えるスクロールバー（`PanelScrollBar`）を両方に付けた |
| トラックの横ズームで MIDI クリップの箱が遅れて動く（V4.0） | ズーム（`TimelineGeometry`）の変化は `ProjectState` から通知されない。レーンは描き直されるが、`MIDIClipView` は入力が変わらないので SwiftUI が描き直しを省いていた | `MIDIClipView` も `TimelineGeometry` を直接監視する（オーディオクリップと同じ） |
| 逆再生で音が約 1.4 秒ごとに最大約 20 ms 抜ける（2027-01-01） | モノラルの 32 bit 浮動小数のファイルを 16384 フレーム以上ずつ読むと、`AVAudioFile.read` が、頼んだ数より最大 1023 フレーム少なく返すことがある。対象は変換した音と逆再生済みの音で、録音と再生（4096 ずつ）には影響しない | そろうまで読む `AVAudioFile.readFully(into:frameCount:)` を使う（逆再生、波形、`BasePitch`） |
| ピアノロールの空いた所の右クリックでミキサーの「FX を追加」が出た（V4.0） | 下部パネル全体に付けた SwiftUI の `contextMenu` が、AppKit のキャンバスの上でも開く | パネルのメニューはミキサー表示のときだけにし、キャンバスは `menu(for:)`／`rightMouseDown` で自前のメニューを出す |

---

### 外部 AUv3 拡張機能のインスツルメント（2026-11-06）

MyDAW には音源は付属しない。インストールされた Audio Unit・VST3 の音源を使う。公開する zip とマニュアルは、リリース前に `scripts/check-public.sh` で検査する。

AUv3 の拡張機能の音源は常に別プロセスで動く（`.loadInProcess` は効かない）。測って分かったこと:

- **MIDI**: 描画サイクルの最初のバスより後に送った MIDI は失われる。パラアウトのある音源ではバス 0 が最後に引かれるので、`InstrumentMIDIFeeder` はサイクルで最初に引かれたバスの直前に送る。
- **エディタのサイズ**: 拡張機能が `loadView` で報告した値が使われ、後の変更はホストに届かない。
- **読み込み**: エディタを表示している間、ホストのメインスレッドは拡張機能の応答を同期で待つことがある。拡張機能がサンプルの読み込みで GCD のワーカーを使い切ると応答が遅れ、1 回に最大 3.6 秒止まった（実測）。読み込みをコア数 − 2 に抑えると 0.3 秒になった。
- **保存データ**: `fullState` の `data` は AUAudioUnit によるパラメータツリーの記録で、今のツリーと違うと例外になる。MyPlugIn の基底クラスは今の `data` に差し替えてから渡す。値は `stateKey` から復元するので、パラメータを削除しても古いプロジェクトを開ける。

## 6. 既知の制約

- **ビルド**: `Package.swift` は現行ソースに追従していない。`./scripts/build.sh` か `MyDAW.xcodeproj` を使用すること。`MyDAW.xcodeproj` はソースファイルを個別に登録しているため、Swift ファイルを追加したら `project.pbxproj` にも登録すること（v1.6〜2.1 の間に 8 ファイルの登録が漏れ、Xcode ビルドが失敗していた）。
- **Xcode プロジェクトと内蔵エフェクト**: `project.pbxproj` に `Sources/BuiltIn/MyPlugIn` と `BuiltInPlugins.swift` が未登録のため、Xcode ではビルドに失敗する。v3.0 は `./scripts/build.sh` でビルドすること。MyPlugIn がファイルを追加するたびに、同期後に Xcode プロジェクトへの登録も必要になる。
- **最初のクリックの処理**: `FirstMouse` は、クリックされたビュー 1 つではなく、そのクラス全体の `acceptsFirstMouse` を（アプリ全体で、終了まで）変更する。
- **デバイス・サンプルレートの変更**: エンジンと VST3 インスタンスは起動時のデバイスとサンプルレートで構築されるため、変更は再起動後に反映される（変更時に再起動を確認する）。レートの違うプロジェクトを開くときも再起動が 1 回入る。
- **macOS の既定デバイス**: MyDAW の起動中は選択デバイスが macOS の既定入出力になり、デバイスのサンプルレートもプロジェクトのレートになる。ほかのアプリにも影響する。異常終了時はどちらも元に戻らない。
- **異なるレートの素材の整形区間**: 取り込み時は変換されるが、サンプルレート変更前に録音したクリップなどデバイスと異なるレートの素材では、整形区間とそれ以外で変換処理が分かれるため継ぎ目にごく小さな段差が出る可能性がある。
- **書き出し**: プラグインの保存済み設定は、プロジェクトを開いて約 0.5 秒後に戻る。その前に始めた書き出し（外部操作でだけ起こりうる）は、プラグインの初期設定の音になる。オフラインで正しく動かないプラグインがあれば、リアルタイムを選ぶ（曲の長さと同じ時間がかかる）。MP3 に ID3 タグ（曲名など）は付けない。
- **重い処理のメインスレッド実行**: 取り込み時の変換と逆再生はメインスレッドで同期実行するため、長いファイルでは画面が一時停止する。
- **再生中のインプットモニター**: 再生中の I の切り替えは停止後に反映される。オンにした場合は停止して残響が消えてから（最大 8 秒）、オフにした場合は停止まで入力が聞こえ続ける。
- **ツールチップの再登録**: オーバーレイが消えたときのツールチップ再登録は、ウィンドウ幅を一瞬変える回避策に頼っている。
- **プラグイン GUI**: 専用画面がない、または専用画面の要求が 3 秒以内に応答しない場合は Generic UI（`presentGenericPluginView`）で表示する。特定のプラグインを名指しした例外処理はない（`PluginCompatibilityProfile` は現在すべて `.automatic`）。
- **モノラル専用のプラグイン**: チェーンはモノラルのトラックでもステレオなので、モノラル入出力だけの AU（「(m)」と付いた版など）は使用不可になる。ステレオ版（「(s)」）を使う。モノラル⇔ステレオの変換を挟む仕組みはない。
- **AU のプラグインウィンドウ**: 閉じるボタンでは隠すだけなので、プラグインを削除するかプロジェクトを閉じるまで、ウィンドウ（とプラグインの画面）はメモリに残る。
- **トラックメーターの停止**: 全トラックのメーターだけが止まる（音・マスター・FX は正常）事象は、FX へのプラグイン挿入（他社のリバーブ）の後に分岐ミキサーのタップが呼ばれなくなっていた（付け直しても戻らない）。根本原因は不明で、単独のテストでは再現しない。トラックメーターはタップをやめ、ドライ経路の遅延ユニットの描画の中で測る。それでもユニットが描画されなくなった場合は `~/Library/Logs/MyDAW/MeterRecovery.log` に記録する。
- **インストゥルメント**（V4.0）: AU インストゥルメント（`aumu`）のみ。VST3 インストゥルメントとミュージックエフェクト（`aumf`）は対象外。複数の出力は子チャンネル（`.instrumentOutput`）で受ける。チャンネルの送り先は MASTER または Bus で、変更は停止中のみ。Bus へ送るチャンネルの FX センドは、Bus のインサートの遅延の分だけ早く届く。音源の差し替えは停止中のみ。
- **MIDI の編集**（V4.0）: 編集できるのはピッチベンド・アフタータッチ（チャンネルプレッシャー）と CC（V5.6。`Lane.all` の 29 種類と、トラックに入っているもの。それまでは CC1 だけ）。ポリフォニックプレッシャー・プログラムチェンジは保存・再生するが、編集する画面はない。範囲選択（⌘ドラッグ）での MIDI クリップの編集、SMF 読み込みの UNDO はない。SMF の書き出しは、トラックごと（ファイルメニュー、V5.6）と、外部操作でのクリップ 1 つ（`midiclip.export_smf`、V5.0）。テンポと拍子（分子 1〜16、分母 4 か 8）はプロジェクトに 1 つで、曲の途中では変えられない。
- **MIDI 録音のタイミング**（V4.0）: 補正量は出力の遅延とマスタープラグインの遅延から求める（手動の調整値はない）。鍵盤のスルーは次の描画周期の先頭で鳴る（バッファサイズ分の揺れがある）。
- **インプットモニターの遅延**: バッファサイズに依存（48 kHz・512 フレームで往復約 25〜30 ms）。ギター用途では 128〜256 を推奨。オーディオインターフェースのダイレクトモニターとの併用は二重に聞こえる。
- **ミキサー変更と再生中のグラフ変更**: プラグインの挿入・削除・並べ替え・コピーは停止中のみ。
- **トラックの並べ替え・フォルダ操作**: UNDO の対象外（UNDO はクリップ編集のみ）。ドラッグ中に画面の端へ寄せても縦にはスクロールしない。
- **フォルダとファイルの互換**: フォルダを含むプロジェクトを v2.0 で開いて保存すると、フォルダの情報は失われる（トラックはそのまま）。
- **FX の遅延とモニター**: ドライ経路を D（FX チャンネルの遅延の最大値）だけ遅らせるため、録音待機中の入力モニターも D だけ遅れ、再生の開始もその分遅くなる。
- **プラグインの遅延の変化**: AU の遅延の変化には追従する（プロパティリスナー）。VST3 の遅延は作成時に 1 回だけ読む。
- **ObjC 例外の捕捉**: AVAudioEngine の操作が例外を投げると、その操作だけを諦めて続行する（該当する経路は無音になる。ログと `graphEventHistory` に記録）。例外で中断された処理が確保していたメモリーは解放されない（まれな失敗に限るので許容）。
- **OFF のプラグイン**: OFF の間もプラグインは動き続けるので、CPU の負荷は下がらない。OFF のときの素通し音は遅延分遅らせる（最大 1 秒。それを超える遅延のプラグインでは OFF 時にずれる）。プラグインが途中で遅延を変えた場合、遅らせる量は次の ON／OFF かつなぎ直しまで古い値のまま。
- **再生中の編集**: レンダラーは再生位置の 2 ブロック先（約 0.1〜0.2 秒先）から読み直すので、編集が聞こえるまでにその分の遅れがある。
- **先読みとディスク**: 各トラック約 4 秒分を先読みする。ディスクが追いつかないと無音になり、停止時にログ（`[Playback] … render cycles found no audio read ahead`）に出る。
- **外部操作**（V5.0）: プロジェクトの新規作成・開く・閉じる・別名保存（ダイアログとサンプルレートの再起動が絡む）と、オーディオデバイスの変更のコマンドはない。`analyze.*` はサンプルピークを測り、トゥルーピークは測らない。CC1 以外の CC のレーン、スウィング、無音の削除はコマンドにない。チャットには Claude Code と Claude のプランが必要で、ほかの AI にはまだ対応していない。

- **ARA**（V6.1）: 対応は Melodyne の AU 版だけ（一覧は `ARAPluginCatalog`）。プラグインは同じプロセスで動くので、プラグイン自身のスレッドでの例外やメモリー破壊では MyDAW も終了する。編集のたびに編集後の音のファイルが増え、使わないものは次にプロジェクトを開いたときに消す。AI からプラグインの編集はできない。容量不足のときの動作は試験していない。

---

## 7. 改善候補

### 優先度高
1. `Package.swift` の更新または削除。内蔵エフェクト（`Sources/BuiltIn`、`BuiltInPlugins.swift`）の Xcode プロジェクトへの登録（同期したファイルを手で登録しなくて済むよう、フォルダ参照が望ましい）。
2. 再起動なしでのデバイス・サンプルレート・言語の変更（エンジンと VST3 インスタンスの作り直し、表示言語の即時切り替え）。
3. 自動テストの整備（`ClipLayering`、`FadeCurve`、範囲編集、dB 変換、録音トリミングなど純粋ロジックから）。
4. 取り込み時の変換と逆再生のバックグラウンド実行（進捗表示付き）。

### 優先度中
1. `AudioEngineManager`（約 6,400 行）の分割（グラフ構築、再生スケジュール、録音、メーターを別型へ）。
2. プロジェクト保存の堅牢化（原子的書き込み、自動保存、未保存の変更の判定）。
3. システムのクリップボードとの連携。トラックの並べ替えの UNDO と、並べ替えドラッグ中の縦の自動スクロール。
4. 整形区間の変換を一本化し、異なるサンプルレート素材の継ぎ目を解消。
5. 再生中もトランスポートバーのツールチップが出るよう、メーター表示を独立したビューに分離。

### 優先度低
1. MIDI の残り：VST3 インストゥルメント、曲の途中でのテンポと拍子の変更。
2. オートメーション（音量以外。音量はトラックと MASTER で実装済み）。
3. プラグインの別プロセス実行（衝突・クラッシュ耐性）。

---

## 8. 開発・検証の進め方

- 変更前後で `snapshots/<名前>-<日時>/` にソースを保存する運用。2026-10-06 からは Git リポジトリでもある（VS Code からコミット。git ディレクトリは Google Drive の外）。
- 内蔵エフェクトは `../MyPlugIn` で並行して開発している。修正はそちらで行い、MyDAW をビルドする前に `scripts/sync-myplugin.sh` を実行する。
- ビルドは `./scripts/build.sh`。`build/MyDAW.zip` は作らない。git の pre-commit フック（`scripts/pre-commit.sh`、main のみ）が、ステージしたソースが `build/MyDAW.app` より新しいコミットを止め、`scripts/make-zip.sh` で ZIP を作り直す（ZIP はコミットせず、`scripts/make-release.sh` で GitHub Releases に公開する）。git ディレクトリ側のフックはスクリプトを呼ぶだけなので、新しいクローンでは作り直すこと。Google Drive 上でビルドする場合、署名前に拡張属性を除去する処理を含む。
- 実行時ログの取得: 標準出力はバッファされ、異常終了時に末尾が失われる。診断は標準エラー（`FileHandle.standardError`）かファイル出力が確実。`NSLog` はシステムログで読めない場合がある。
- 音声タイミングの問題は、推測で直さず、共通時計でのタイムスタンプ計測やグラフ構成のダンプで事実を確認してから修正する。
