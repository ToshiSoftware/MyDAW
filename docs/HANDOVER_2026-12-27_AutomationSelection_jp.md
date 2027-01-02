# 引継書: オートメーションの点の複数選択と、時間の範囲の ⇧＋クリック（2026-12-27、Windows から編集）

Windows 版（MyDAW-Windows 5.2）のテスト中に決めた変更を、Mac 版にも入れた。Windows 上で編集した。**Mac でのビルドと自動操作での確認は 2026-12-27 に済み**（末尾の「Mac での結果」）。

## 決めたこと

一緒に選べるのは、1 つのトラック（または MASTER）の点だけにする。`fbf69e9`（Update2 for V5.2）では、別のトラックや MASTER の点も一緒に選べた。

- **⇧＋クリック**: 選択中の点と別のトラックの点は加わらない。選択も、選択中のトラックも変わらず、そのままドラッグしても何も動かない。別のトラックの点を選び始めるには、⇧ なしでクリックする。
- **ドラッグで囲む、⌘＋ドラッグの時間の範囲**: 複数のトラックにまたがっても、ドラッグを始めた側から見て最初に点のあるトラックの点だけを選ぶ（下へドラッグすれば上のトラック、上へドラッグすれば下のトラック）。
- **⇧ を押しながら囲む**: すでに選んでいるトラックの点だけが加わる。
- **MASTER**: トラックの点と一緒には選べない。
- **時間の範囲と点**（追加の変更）: ⌘＋ドラッグは、これまでどおり範囲と点の両方を選ぶ。そのあとの ⇧＋クリックは次のようにする。
  - 選ばれている点の上: その点だけが外れる。範囲は残る。
  - 選ばれていない点の上: その点が加わる。範囲は残る（以前は範囲が消えた）。そのままドラッグしても範囲は残る。
  - 範囲の中の、点のない所（クリップ、線、空いている所、テイクの下半分）: 範囲だけが外れる。点は残る。押した時点で外れるので、この押し方からクリップのドラッグや枠選択は始まらない。
- **音と点を一緒にコピー**（追加の変更）: 範囲（音あり）かクリップと点の両方が選ばれているとき、⌘C／⌘X は両方を取る（以前は音だけ）。
  - ⌘V で、互いの位置関係を保って貼り付ける。範囲（またはクリップ）の先頭が再生位置に来る。それより前の点も選ばれていれば、その点が再生位置に来る。取り消しは 1 回で両方戻る。
  - 点は、音と同じずれのトラックに入る。貼り付け先がテイクなら、点は親のトラックに入る。A が OFF なら点は入らず、音だけになる。
  - 点を右クリックした「コピー」も同じ（画面で選ばれているものをすべて取る。以前は点だけ）。点だけが選ばれているときの動作は変わらない。
- **Delete**（追加の変更）: 選ばれているクリップ（または範囲の音）と点をすべて消す（以前は音だけ）。取り消しは 1 回。右クリックの「範囲を削除」は音だけ、「選択した点をすべて削除」は点だけのまま。`deleteSelection()` を追加し、`MainDAWView` の Delete と `cutSelection` が使う。
- クリップの複数選択と、時間の範囲が複数のトラックにまたがることは、これまでどおり。

## 変更したファイル

| ファイル | 内容 |
|---|---|
| `Sources/Models/ProjectState+VolumeAutomation.swift` | `automationOwner(of:)` と `addingAutomationPoints(_:of:to:)` を追加。`selectAutomationPoint`、`updateMasterAutomationMarquee` がこれを使う。`copyAutomationPointsWithClips`、`insertCopiedAutomationPoints`、`removeSelectedAutomationPoints` を追加 |
| `Sources/Models/ProjectState+MIDIClips.swift` | `MIDIClipboardClip` の `tickOffset`、`trackOffset` を `var` に（`ClipboardClip` も同じ） |
| `Sources/Models/ProjectState+Editing.swift` | `copySelection`、`cutSelection`、`paste` で点も扱う。`isInTimeSelection` を追加、`clearClipSelection(keepsTimeSelection:)`。`updateMarquee`、`updateTimeSelection`: ドラッグを始めた側から順に見て、最初の 1 トラックの点だけを選ぶ |
| `Sources/Views/VolumeAutomationViews.swift` | `pointGesture`: 右クリックの「コピー」は `copySelection()`。⇧＋クリックで加わらなかった点は `.deselected` にして、ドラッグしない。加わった点は `.added`（範囲を残す）。`VolumeAutomationMenu.isOnPoint` を追加 |
| `Sources/Views/WaveformLaneView.swift` | `releaseTimeSelection(at:modifiers:)` と、`LaneMenuMonitor` の `press`（左クリックをジェスチャーより先に受け、使ったら消費する）を追加 |
| `docs/manual/OperationManual_jp.html`・`_en.html`、`ReleaseNotes_*.md`、`docs/SOURCE_SPECIFICATION_*.md` | 説明 |

画面の文字列（`Localizable.strings`）、ファイル形式、外部操作は変えていない。複数の線をコピーする処理（`AutomationClipboard.lines`）は残してある。選択が 1 本に限られるので、コピーされる線もいつも 1 本になる。

## Mac で行うこと

1. **ビルド**: `scripts/build.sh`。コンパイラを通していないので、特に次を見る。
   - `===`／`!==` で `any VolumeAutomationOwner` とジェネリックの `Owner` を比べている所（`VolumeAutomationOwner` は `ObservableObject` なのでクラスに限られ、通るはず）。
   - `updateMarquee` と `updateTimeSelection` の `reversed()`（型を `[AudioTrack]` と書いてある）。
   - `LaneMenuMonitor` にクロージャーの引数が 3 つになった。`LaneMenuMonitor { _ in … }` と書いている所（`ArrangerView`、`ChordTrackView`）が、これまでどおり `menu` として解釈されること。
2. **動作確認**（2 つのオーディオトラックと MASTER の A を ON にし、それぞれに点を 2 つ以上置く）
   - トラック 1 の点をクリックし、同じトラックの点を ⇧＋クリック: 両方が選ばれる。もう一度 ⇧＋クリックで外れる。
   - そのままトラック 2 と MASTER の点を ⇧＋クリック: 何も変わらない。⇧ を押したままその点をドラッグしても、どの点も動かない。
   - トラック 2 の点を ⇧ なしでクリック: 選択がトラック 2 に移る。
   - 選択をすべて外したあとは、⇧＋クリックで別のトラックの点から選び始められる。
   - 2 つのトラックにまたがって囲む: 下へドラッグすると上のトラック、上へドラッグすると下のトラックの点だけが選ばれる。⌘＋ドラッグの時間の範囲でも同じ。
   - トラック 1 の点を選んだまま、⇧ を押しながらトラック 2 まで囲む、MASTER の行を囲む: トラック 1 の点だけのまま。
   - クリップの上に点を 3 つ以上置き、⌘＋ドラッグで 2 つを含む範囲を選ぶ: 範囲と点の両方が選ばれる。⇧＋クリックで、選ばれた点を外す、範囲の外の点を加える: 範囲は残る。範囲の中のクリップの上、線の上を ⇧＋クリック: 範囲だけが外れ、点は残り、線の上に新しい点はできない。
   - クリップと点を ⌘＋ドラッグで一緒に選び、⌘C、再生位置を動かして ⌘V: 音と点の両方が、同じ間隔で入る。⌘Z 1 回で両方消える。⌘X と Delete でも両方が消え、⌘Z 1 回で両方戻る（消したあとの再生で、音量も変わっている）。別のトラック（A が ON と OFF）にも貼り付けてみる。
   - 範囲がないときの ⇧＋クリック（クリップの追加選択）、⇧＋ドラッグ（時間を変えない移動、枠選択の追加）がこれまでどおり動く。
   - チャットをアレンジャーに重ねて表示し、下に選んだ範囲があるとき、チャットの上の ⇧＋クリックが範囲に取られないか見る（ウインドウのモニターで受けるため）。
   - 選んだ点の移動、Delete、⌘C／⌘X／⌘V（別のトラックと MASTER への貼り付けも）、取り消しがこれまでどおり動く。
3. **マニュアルの PDF**: `OperationManual_jp.pdf`・`_en.pdf` を HTML から作り直す（HTML だけ直してある。古いままだと `scripts/check-public.sh` が「is older than its source」で止まる）。
4. **コミット**: いつもの手順で（`scripts/check-public.sh`、`scripts/pre-commit.sh`）。Windows からは git の本体（`~/GitRepos/MyDAW.git`）に届かないので、差分の確認も Mac で行う。コミットメッセージの例:

   ```
   Automation dots: select several on one track only

   Shift-click, the rubber band and the time range no longer mix dots of
   several tracks or MASTER in one selection.
   ```

## Windows 版での確認結果

同じ規則を Windows 版に入れ、クリック・囲み・時間の範囲と、⇧＋クリックの規則を、アプリの選択処理に模擬の操作を送って確認した（すべて期待どおり）。実際のマウスでの操作はまだ。該当する場所は `Source/Models/ProjectStateMixer.cpp`（`addToAutomationSelection`）、`Source/Models/ProjectStateEditing.cpp`、`Source/Views/VolumeAutomationLane.cpp`。Mac で不具合を直したときは、Windows 版にも同じ修正を入れる。

## Mac 版に入れていない Windows 版の修正（参考）

- **拡大して再生すると再生カーソルが写らない**: Windows 版は再生位置の前後だけを描き直していて、拡大すると線がその範囲の外に出ていた。Mac 版の `PlayheadLine` はビューごと動かすので、コードを読む限り同じ問題は起きない。変更はしていない。気になれば、時間軸を大きく拡大して（V52Test では約 683 px/秒）再生し、カーソルが見えることを確かめる。

## Mac での結果（2026-12-27）

ビルドし、起動したアプリにマウスとキーの操作を送って、上の確認項目を試した。直した所は 3 つ。

- **コンパイルエラー**: `WaveformLaneView.releaseTimeSelection` から `rowHeight` が見えなかった。引数で渡すようにした。
- **範囲の中の ⇧＋クリックが止まらない**: 範囲は外れるが、同じクリックがそのままクリップや線に届き、クリップが選択される、線の上に点が増えるという動きになっていた。`LaneMenuMonitor` のモニターが `self?.handle(event) ?? event` で、`nil`（使ったクリック）も元のイベントに戻していたため。左クリックは `usesPress` で別に判定し、使ったら `nil` を返す。右クリックの流れは変えていない。
- **チャットを重ねているとき**: チャットの上の ⇧＋クリックが、下の範囲に取られていた。`ChatOverlayHost.covers(x:in:)` で、チャットに隠れた所のクリック（右クリックも）を受けないようにした。

Windows 版は行のコンポーネントが直接クリックを受けるので、後の 2 つは起きない（コードで確認）。

MIDI クリップやオーディオクリップを ⇧＋クリックすると、点の選択は外れる（両方の版とも以前から）。クリップと点を一緒に選ぶには、囲むか、時間の範囲を使う。囲みで選べるクリップはオーディオだけ。
