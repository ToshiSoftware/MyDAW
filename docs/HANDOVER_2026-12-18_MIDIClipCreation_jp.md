# 引継書: MIDI クリップをダブルクリックで作る（2026-12-18、Windows から編集）

Windows 版（MyDAW-Windows 4.1）の作業中に、Mac 版にも同じ機能を加えた。Windows 上で編集したため、**Mac 版はビルドも動作確認もコミットもしていない**。Mac で次の「確認すること」を行い、問題がなければコミットする。

## 背景

これまで MIDI クリップを作る方法は、リアルタイム録音と MIDI ファイルの読み込みだけだった（ほかは既存クリップの複製・分割・結合・貼り付け）。MIDI キーボードなしで打ち込みを始められないので、両方の版に次の操作を加えた。

- **アレンジャー**: インストゥルメントトラックのレーンの空いている所をダブルクリックすると、その小節の頭から 1 小節の空のクリップを作り（長さは録音を始めたときと同じ）、選択してピアノロールで開く。取り消しは 1 回。録音中は何もしない。
- **ピアノロール**: 矢印ツールでクリップの外（暗く表示される所）をダブルクリックすると、同じトラックのその位置にあるクリップを開く。なければ上と同じく 1 小節の空のクリップを作って開く。クリップの中のダブルクリックは今までどおりノートの追加。
  - 以前はクリップの外をダブルクリックしてもノートが追加され、範囲外なので鳴らなかった。

Windows 版では実機で確認済み（main のコミット `f3fb67c`、リリース v4.1.20261218.2156）。

## 変更したファイル

### ソース

1. **`Sources/Models/ProjectState+MIDIClips.swift`**（`// MARK: Creating` を新設。`selectedMIDIClips` の後ろ）
   - `public func createMIDIClip(trackId:atTime:)`: 秒を tick にして下を呼ぶ。
   - `public func openOrCreateMIDIClip(trackId:atTick:)`: そのトラックの `tick` を含むクリップ（後ろのもの＝上に描かれるもの）があれば `selectMIDIClip` と `openPianoRoll`。なければ下を呼ぶ。録音中は何もしない。
   - `func createMIDIClip(trackId:atTick:)`: インストゥルメントトラックだけ。`audioEngine.meter.ticksPerBar` で小節の頭に丸め、`MIDIClip(startTick:lengthTicks:)` を `beginClipEdit()`／`endClipEdit()` の間で `track.restoreMIDIClip` し、`audioEngine.syncAfterClipEdit(tracks, fxChannels:)`、`selectMIDIClip`、`openPianoRoll`。
2. **`Sources/Views/WaveformLaneView.swift`**（`body` の `.gesture(timeSelectionGesture)` と `.onTapGesture { clearSelection() }` の間）
   - `.gesture(SpatialTapGesture(count: 2).onEnded { … }, including: track.kind == .instrument ? .all : .subviews)`。
   - 中身: `clearSelection()` のあと、`midiClip(atX: value.location.x) == nil` なら `createMIDIClip(trackId:atTime: x / pixelsPerSecond)`。
   - オーディオトラックでは `.subviews` で無効にする。ダブルタップと並べるとシングルタップがダブルクリックの判定時間まで待たされるため、オーディオトラックの空き部分のクリック（選択解除）を遅らせないようにした。
   - `simultaneousGesture` にしなかったのは、クリップや [A] の点・線のジェスチャーを優先させるため。
3. **`Sources/Views/PianoRollView.swift`**（`PianoRollCanvas.mouseDown` の矢印ツール、`event.clickCount == 2` の分岐）
   - `mouseTick < clip.startTick || mouseTick >= clip.endTick` で、`projectState` と `controller.track` があれば、`drag = .none` にして `projectState.openOrCreateMIDIClip(trackId:atTick: mouseTick)` を呼び、`return`。それ以外は従来どおり `addNote`。

新しい GUI 文字列はない（`Localizable.strings` の変更なし）。

### 書類

- `docs/manual/OperationManual_jp.html`・`_en.html`:
  - 「MIDI クリップの編集」に、空き部分のダブルクリックの段落を追加した。
  - 操作一覧に「ダブルクリック（インストゥルメントトラックの空いている所）」の行を追加した。
  - 矢印ツールの説明に、クリップの外のダブルクリックを追加した。
  - **PDF はまだ作り直していない。**
- `docs/SOURCE_SPECIFICATION_jp.md`・`_en.md`:
  - 263 行目付近（アレンジャーでの MIDI クリップ操作）に `createMIDIClip`・`openOrCreateMIDIClip` を追加した。
  - 569 行目付近（`PianoRollCanvas`）にクリップの外のダブルクリックを追加した。
  - 573 行目付近（`WaveformLaneView`）にレーンのダブルクリックを追加した。

## 確認すること（Mac で）

1. **ビルド**: `scripts/build.sh`。新しく使った API は `SpatialTapGesture` と `gesture(_:including:)`（どちらも macOS 13 以降。`Package.swift` も macOS 13）。ほかは既存の関数だけ。
2. **アレンジャー**
   - インストゥルメントトラックの空き部分をダブルクリックすると、クリックした小節に 1 小節のクリップができ、選択され、下のパネルがピアノロールに切り替わってそのクリップが開く。
   - 作る位置が合っているか（`SpatialTapGesture` の座標がレーンの左端＝0 秒からの x になっているか。`laneMenu(atX:)` と同じ基準のはず）。横にスクロールした状態でも確かめる。
   - 取り消し（⌘Z）1 回でクリップが消える。やり直しで戻る。
   - 既存の MIDI クリップのダブルクリックは今までどおり（選択中ならピアノロールで開く）で、新しいクリップは作られない。
   - [A] の線・点の上のダブルクリックでクリップができない（点の追加・ドラッグなど、今までどおりの動き）。
   - オーディオトラックの空き部分のクリックで、選択解除が遅れない。範囲選択・枠選択のドラッグも今までどおり。
   - 録音中は作られない。
3. **ピアノロール**
   - 縮小してクリップの外（暗い所）を出し、矢印ツールでダブルクリックすると、その小節に新しいクリップができて開く。
   - 同じトラックの別のクリップがある所では、新しく作らずにそのクリップが開く。
   - クリップの中のダブルクリックは、今までどおりノートの追加（ドラッグで長さ）。
   - 鉛筆・消しゴムツールの動きは変わらない。
4. **書類**: 手引き書の PDF を作り直す。いつもの手順で行い、`scripts/pdf-text.swift` で確認する。
5. **コミット**: `scripts/pre-commit.sh`（`check-public.sh`）を通してコミットする。コミットメッセージの例:

   ```
   MIDI clips: create an empty one by double-click

   A double-click on an empty part of an instrument lane makes an empty
   one-bar clip from that bar and opens it in the piano roll. In the piano
   roll, a double-click outside the clip opens the track's clip there, or
   makes one. Until now clips came only from recording and MIDI files.
   ```

## 気をつけること

- ピアノロールでクリップを切り替えると、`mouseDown` の途中で `controller.clip` が変わる。`drag = .none` にして直ちに `return` しているので、その後の `mouseDragged`／`mouseUp` で古いクリップを触ることはないはずだが、ダブルクリック後にそのままドラッグしたときに変な動きがないか見る。
- 新しいクリップが既存のクリップと一部重なることがある（クリックした小節の途中から既存のクリップが始まる場合）。録音で作るクリップと同じ扱いで、後から作ったものが上になる。
- 不具合があって直したときは、Windows 版（`Source/Models/ProjectStateMIDI.cpp` の `createMIDIClipAtTick`・`openOrCreateMIDIClip`、`Source/Views/ArrangerView.cpp` の `mouseDoubleClick`、`Source/Views/PianoRollView.cpp`）にも同じ修正を入れる。Mac 版が仕様。

## Mac 版に入れていない Windows 版の変更（参考）

- **起動画面:** ASIO ドライバーを開くのに時間がかかる環境への対策。Windows だけのもの。
- **最大まで拡大したときの波形を生のサンプルで描く:** Mac 版の `WaveformCache.SampleWindow` を Windows 版に移植したもの。Mac 版はもともとこの動き。
- **ビルド日時付きのバージョン表示と、Release のタグ（v4.1.YYYYMMDD.HHMM）:** Mac 版の `scripts/build.sh` の形に合わせたもの。Windows 版はこの機会に 4.1 に上げた。
