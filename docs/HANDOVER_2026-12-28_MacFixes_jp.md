# 引き継ぎ: Mac 版で直すこと（録音と保存の失敗への備え）

2026-12-28、Windows 版のソースを、異常終了と例外処理を中心に総点検して直した（コミット `e7af90b`、公開版 v5.4.20261228.2341）。見つかった問題が Mac 版にもあるかを Mac 版 5.4 のソースで調べ、**同じように直すもの**をここにまとめる。

Mac 版はソースを読んで調べただけで、動かして確かめてはいない。Mac 版のファイルには何も変更を加えていない。行番号は調べた時点のもの。

## まとめ

| | 問題 | Mac 版の場所 | 優先 |
|---|---|---|---|
| 1 | 最適化で、保存に失敗しても元の録音を `Unused` へ移す | `Models/ProjectState.swift` 2733 行 | 高 |
| 2 | 録音の書き込みに失敗しても知らせない | `Audio/AudioDiskWriter.swift` 79〜83 行 | 高 |
| 3 | 入力がない、ファイルを作れないときも、録音中の表示になる | `Audio/AudioEngineManager.swift` 5297 行、5367〜5389 行 | 高 |
| 4 | 録音中に終了で「保存」を選ぶと、何も言わずに終了が取り消される | `Models/ProjectState.swift` 1753 行、1958 行 | 中 |
| 5 | 逆再生に失敗しても知らせない | `Models/ProjectState+Editing.swift` 744 行 | 低 |

「確かめてから決めること」がほかに 3 つある（下）。

## 直すこと

### 1. 最適化: 保存できなかったら、元の録音を移さない

`optimizeRecordings` は、クリップを新しいファイルに付け替えたあと `_ = saveProject()` と結果を捨て、そのまま元の録音を `Unused` へ移す。保存に失敗すると、ディスク上の `.mydaw` は移したあとのファイルを指したままになり、次に開くとクリップのファイルが見つからない（録音そのものは `Unused` に残る）。最適化は新しいファイルを書くので、ディスクがいっぱいになりやすい場面でもある。

- 直し方: `guard saveProject() else { … return }` とし、元の録音を移さずに、下の文言 A で知らせる。画面のプロジェクトは新しいファイルを使ったままなので、あとで保存し直せる。
- Windows 版: `ProjectStateFiles.cpp` の `finishOptimizingRecordings`。

### 2. 録音: 書き込みの失敗を知らせる

`AudioDiskWriter.write` は、失敗を `print` するだけで録音を続ける。ディスクがいっぱいになると、録音できているように見えたまま、その先の音が残らない。

- 直し方: 失敗を覚えておき（`writeQueue` で書き、メインから読むので、ロックなどで守る）、再生位置のタイマーなどで見て、失敗したら録音を止める。書けたところまではクリップとして残し、下の文言 B で知らせる。
- バッファの複製（`buffer.copy()`）に失敗したときも、音が抜けるので同じ扱いにする。
- Windows 版: `Source/Audio/CheckedWriter.h`、`AudioEngine::timerCallback`、`AudioEngine::stop`、`onRecordingWriteFailed`。

### 3. 録音: 録音できないなら始めない

- **入力がない**: `setupEngine` は入力のない機器（`hasInput` が false）を考えてあるが、録音を始めるときには見ていない。録音中の表示になり、中身のないファイルとクリップができるはず。
- **ファイルを作れない**: `beginCapture` は、`AudioDiskWriter` を作れなかったトラックを `print` だけで飛ばす。ほかのトラックの録音は始まり、作れなかったトラックには何も残らない。

直し方:

- オーディオトラックが録音待機のとき、入力がなければ始めず、文言 C で知らせる（`inputCaptureFormat == nil` で分かる）。
- 1 つでもファイルを作れなければ、作ったファイルを消して始めず、文言 D で知らせる。再生を始めてからでは戻すのが難しいので、ファイルは `startPlayback` の前に作るとよい。ロールバックの設定（`isRollbackPass`、`punchInTime`、`punchOutTime`、`currentTime`）を変える前に確かめること。
- キーボード（MIDI）だけの録音は、入力がなくても始められるままにする。
- 外部操作（AI）の `transport.record` は、ダイアログを出さず、エラーとして返す。
- Windows 版: `AudioEngine::start`、`createSession`、`ProjectState::toggleTransport`。

### 4. 録音中の終了: 止めてから保存する

`saveProject` は再生・録音中に何も言わず `false` を返す。このため、再生・録音中に終了しようとして「保存」を選ぶと、保存も終了もされず、理由も分からない。録音は失われない。

- 直し方: `confirmQuit` で「保存」を選んだら、先に停止し、録音のクリップができるのを待ってから保存する。**Mac 版の停止は、ファイルを閉じてクリップを仕上げる処理が非同期**（`recordingFinalizationTask`）なので、それが終わる前に保存しないこと。待つのが難しければ、`applicationShouldTerminate` で `.terminateLater` を返す。
- 機器や言語を変えて再起動するときの保存（`promptRestartForAudioSettings`、1953 行）も同じ。保存に失敗すると同じ質問を繰り返すので、再生・録音中に出た場合、「保存して再起動」を何度選んでも進まないはず。質問を出す前に停止する。
- Windows 版: `ProjectState::stopRecordingAndSave`。Windows 版では、録音中の保存（Ctrl+S）には「先に再生または録音を停止してください。」と出す。

### 5. 逆再生: 失敗を知らせる

`reverseClips` は失敗を `print` するだけなので、押しても何も起きないように見える。

- 直し方: 失敗したものを集めて、文言 E で知らせる。途中まで書いた `Reverse_…` のファイルも消す（いまは残る）。
- Windows 版: `ProjectStateEditing.cpp` の `reverseClips`。

## 文言

英語と日本語とも Windows 版と同じにする。Mac 版の `Localizable.strings` に入れて Windows 版へ写したら、Windows 版の `Resources/ja.lproj/Windows.strings` から同じ行を消す。

| | 英語 | 日本語 |
|---|---|---|
| A | The original recordings were left in place, since the project could not be saved. Save the project again; the files can then be moved with "Move Unused Recordings to Unused Folder". | プロジェクトを保存できなかったため、元の録音ファイルは移動していません。もう一度プロジェクトを保存してください。そのあと「未使用の録音ファイルを Unused フォルダへ移動」で移動できます。 |
| B | The recording could not be written to the disk completely. Check the free space on the disk. What was written is on the track. | 録音をディスクに最後まで書き込めませんでした。ディスクの空き容量を確認してください。書き込めた部分はトラックに残っています。 |
| C | Recording could not start: the audio device has no input. Choose a device with an input in the settings. | 録音を開始できません。オーディオデバイスに入力がありません。設定で、入力のあるデバイスを選んでください。 |
| D | Recording could not start: no file could be made in the Recordings folder.\n\n%@ | 録音を開始できません。Recordings フォルダにファイルを作成できませんでした。\n\n%@ |
| E | Some clips could not be reversed. | 逆再生にできなかったクリップがあります。 |

## 確かめてから決めること

- **録音中の異常終了**: 録音の途中で MyDAW が落ちたとき、その WAV を開けるか。Windows 版ではヘッダーの長さが 0 のまま残ったので、約 5 秒ごとに書くようにした。`AVAudioFile` が途中で長さを書くかは分からない。確かめ方: 使い捨てのプロジェクトで 10 秒ほど録音し、録音中にアクティビティモニタで強制終了して、`Recordings` の WAV を開く。長さが 0 なら対応する。
- **最適化中の AI の操作**: 進行状況の窓を出している間に、AI からのクリップの編集が通るか。通るなら、終わるまで `BUSY` を返す（Windows 版の `CommandRegistry::run`）。
- **壊れたプロジェクト**: 入れ子が極端に深い JSON（`[` が 20 万個など）を開いても落ちないか。

## 直さなくてよいもの

- **ディスクがいっぱいのときの保存**: Mac 版は `write(to:options: .atomic)` で書き、失敗すればエラーになる。元のファイルは残る。
- **録音中に別のプロジェクトを開く**: Mac 版は断っている（Windows 版をこれに合わせた）。
- **書き出しの書き込みの失敗**: 実時間、オフラインとも、エラーとして扱っている。
- **壊れた内蔵エフェクトの設定**: Mac 版は OS の `PropertyListSerialization` で読む。Windows 版の不具合は、自前の読み取り（`BinaryPlist.cpp`）にあった。
- **終了時のプラグイン**: Mac 版は `_exit(0)` で終えている（Windows 版をこれに合わせた）。

## 直したあとの確認

使い捨てのプロジェクトで行う。

1. 小さいディスクイメージ（ディスクユーティリティで 50 MB ほど）にプロジェクトを置き、録音していっぱいにする。録音が止まって文言 B が出て、書けたところまでがトラックに残る。
2. 1 のように空きがほとんどない状態で最適化する。新しいファイルを書けなければ、これまでどおり「ファイルは変更していません」と出る。保存だけが失敗したときは文言 A が出て、元の録音は `Recordings` に残る。
3. 入力のない機器を選んで録音する。文言 C が出て、ファイルもクリップもできない。MIDI だけの録音は始められる。
4. `Recordings` フォルダを書き込み禁止にして録音する。文言 D が出る。
5. 録音中に ⌘Q →「保存」。録音が止まり、開き直すと録音がトラックにある。テイクモードとパンチインでも試す。
6. ふだんの録音、テイク、グループ、最適化、逆再生がこれまでどおり使える。

## 残っている課題（Windows 版と共通）

異常終了の記録と、復旧用の自動保存は、どちらの版にもない。仕様が未定なので、今回は対象にしない。
