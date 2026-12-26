import Foundation
import AppKit
import AVFoundation

@_silgen_name("MyDAWVST3Create")
private func myDAWVST3Create(_ bundlePath: UnsafePointer<CChar>, _ pluginUID: UnsafePointer<CChar>, _ sampleRate: Double, _ maxFrames: Int32) -> UnsafeMutableRawPointer?
@_silgen_name("MyDAWVST3ProcessStereo")
private func myDAWVST3ProcessStereo(_ instance: UnsafeMutableRawPointer?, _ inputLeft: UnsafePointer<Float>, _ inputRight: UnsafePointer<Float>, _ outputLeft: UnsafeMutablePointer<Float>, _ outputRight: UnsafeMutablePointer<Float>, _ frames: Int32) -> Int32
@_silgen_name("MyDAWVST3GetLatencySamples")
private func myDAWVST3GetLatencySamples(_ instance: UnsafeMutableRawPointer?) -> Int32
@_silgen_name("MyDAWVST3SetOffline")
private func myDAWVST3SetOffline(_ instance: UnsafeMutableRawPointer?, _ offline: Int32) -> Int32
@_silgen_name("MyDAWVST3GetState")
private func myDAWVST3GetState(_ instance: UnsafeMutableRawPointer?, _ data: UnsafeMutablePointer<UnsafeMutableRawPointer?>, _ size: UnsafeMutablePointer<Int32>) -> Int32
@_silgen_name("MyDAWVST3SetState")
private func myDAWVST3SetState(_ instance: UnsafeMutableRawPointer?, _ data: UnsafeRawPointer, _ size: Int32) -> Int32
@_silgen_name("MyDAWVST3FreeState")
private func myDAWVST3FreeState(_ data: UnsafeMutableRawPointer?)
@_silgen_name("MyDAWVST3AttachEditor")
private func myDAWVST3AttachEditor(_ instance: UnsafeMutableRawPointer?, _ parentView: UnsafeMutableRawPointer, _ width: UnsafeMutablePointer<Int32>, _ height: UnsafeMutablePointer<Int32>) -> Int32
@_silgen_name("MyDAWVST3GetEditorSize")
private func myDAWVST3GetEditorSize(_ instance: UnsafeMutableRawPointer?, _ width: UnsafeMutablePointer<Int32>, _ height: UnsafeMutablePointer<Int32>) -> Int32
@_silgen_name("MyDAWVST3SetResizeCallback")
private func myDAWVST3SetResizeCallback(_ instance: UnsafeMutableRawPointer?, _ callback: (@convention(c) (UnsafeMutableRawPointer?, Int32, Int32) -> Void)?, _ context: UnsafeMutableRawPointer?) -> Void
@_silgen_name("MyDAWVST3RemoveEditor")
private func myDAWVST3RemoveEditor(_ instance: UnsafeMutableRawPointer?)
@_silgen_name("MyDAWVST3Destroy")
private func myDAWVST3Destroy(_ instance: UnsafeMutableRawPointer?)
@_silgen_name("MyDAWVST3GetParameterCount")
private func myDAWVST3GetParameterCount(_ instance: UnsafeMutableRawPointer?) -> Int32
@_silgen_name("MyDAWVST3GetParameterInfo")
private func myDAWVST3GetParameterInfo(_ instance: UnsafeMutableRawPointer?, _ index: Int32, _ paramID: UnsafeMutablePointer<UInt32>, _ title: UnsafeMutablePointer<CChar>, _ titleSize: Int32, _ units: UnsafeMutablePointer<CChar>, _ unitsSize: Int32, _ stepCount: UnsafeMutablePointer<Int32>, _ defaultNormalized: UnsafeMutablePointer<Double>, _ flags: UnsafeMutablePointer<Int32>) -> Int32
@_silgen_name("MyDAWVST3GetParamNormalized")
private func myDAWVST3GetParamNormalized(_ instance: UnsafeMutableRawPointer?, _ paramID: UInt32) -> Double
@_silgen_name("MyDAWVST3SetParamNormalized")
private func myDAWVST3SetParamNormalized(_ instance: UnsafeMutableRawPointer?, _ paramID: UInt32, _ value: Double) -> Int32
@_silgen_name("MyDAWVST3ParamToString")
private func myDAWVST3ParamToString(_ instance: UnsafeMutableRawPointer?, _ paramID: UInt32, _ normalized: Double, _ text: UnsafeMutablePointer<CChar>, _ textSize: Int32) -> Int32

public final class VST3NativeInstance: @unchecked Sendable {
    private var handle: UnsafeMutableRawPointer?
    private let maxFrames: Int
    /// Changes only in `setOffline`, while the engine is stopped.
    public private(set) var latencySamples: Int

    /// プラグインが IPlugFrame::resizeView() を呼んできたときに通知するコールバック。
    /// メインスレッドで呼ばれる。
    public var onResizeRequest: ((NSSize) -> Void)?

    public init?(descriptor: TrackPluginDescriptor, sampleRate: Double, maxFrames: Int) {
        guard descriptor.kind == .vst3, let bundlePath = descriptor.bundleURL,
              let pluginUID = descriptor.pluginUID, maxFrames > 0 else { return nil }
        let createdHandle = bundlePath.withCString { path in
            pluginUID.withCString { uid in myDAWVST3Create(path, uid, sampleRate, Int32(maxFrames)) }
        }
        guard let createdHandle else { return nil }
        handle = createdHandle
        self.maxFrames = maxFrames
        latencySamples = Int(myDAWVST3GetLatencySamples(createdHandle))
    }

    /// Real-time safe; called from the audio render thread. Outputs must not
    /// alias inputs. Splits into blocks of at most `maxFrames`.
    public func processStereo(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frames: Int
    ) -> Bool {
        guard let handle else { return false }
        var offset = 0
        while offset < frames {
            let blockFrames = min(maxFrames, frames - offset)
            guard myDAWVST3ProcessStereo(
                handle,
                inputLeft + offset,
                inputRight + offset,
                outputLeft + offset,
                outputRight + offset,
                Int32(blockFrames)
            ) == 0 else { return false }
            offset += blockFrames
        }
        return true
    }

    /// Tells the plug-in whether it renders offline (it may wait for its data
    /// and use a higher quality then). Only while the engine is stopped: the
    /// plug-in is switched off and on, which also clears its tails.
    public func setOffline(_ offline: Bool) {
        guard let handle else { return }
        if myDAWVST3SetOffline(handle, offline ? 1 : 0) != 0 {
            print("[VST3] switching to \(offline ? "offline" : "real-time") processing failed")
        }
        latencySamples = Int(myDAWVST3GetLatencySamples(handle))
    }

    public func captureState() -> Data? {
        var statePointer: UnsafeMutableRawPointer?
        var stateSize: Int32 = 0
        guard myDAWVST3GetState(handle, &statePointer, &stateSize) == 0,
              let statePointer, stateSize > 0 else { return nil }
        defer { myDAWVST3FreeState(statePointer) }
        return Data(bytes: statePointer, count: Int(stateSize))
    }

    @discardableResult
    public func restoreState(_ data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            return myDAWVST3SetState(handle, baseAddress, Int32(data.count)) == 0
        }
    }

    /// プラグインのカスタムエディタを parentView にアタッチし、
    /// 確定したビューサイズを返す。
    ///
    /// 処理順序:
    ///   1. attached() を呼ぶ（プラグインによってはここでサイズが確定）
    ///   2. attached() 後に getSize() を再取得
    ///   3. プラグインが attached() 中に resizeView() を呼んでいた場合は
    ///      plugFrame に記録された値を優先（C++ 側で処理済み）
    ///   4. 以降プラグインが resizeView() を呼んできたら onResizeRequest で通知
    public func attachEditor(to parentView: NSView) -> NSSize? {
        guard let handle else { return nil }
        var width: Int32 = 0
        var height: Int32 = 0
        let result = myDAWVST3AttachEditor(handle, Unmanaged.passUnretained(parentView).toOpaque(), &width, &height)
        guard result == 0 else {
            print("VST3 editor attach failed with code \(result)")
            return nil
        }

        // resizeView コールバックを登録する。
        // プラグインが後から IPlugFrame::resizeView() を呼んできたときに
        // Swift 側でウィンドウをリサイズできるようにする。
        let unmanaged = Unmanaged.passRetained(self)
        myDAWVST3SetResizeCallback(handle, { context, w, h in
            guard let context else { return }
            let instance = Unmanaged<VST3NativeInstance>.fromOpaque(context).takeUnretainedValue()
            let size = NSSize(width: Int(w), height: Int(h))
            DispatchQueue.main.async {
                instance.onResizeRequest?(size)
            }
        }, unmanaged.toOpaque())
        // コールバック登録後に unmanaged を release（コールバック内は takeUnretainedValue なので所有権は別管理）
        unmanaged.release()

        return NSSize(width: Int(width), height: Int(height))
    }

    /// attached() 後にプラグインが確定したサイズを再取得する。
    /// resizeView() 経由でサイズが変わっている場合も正しい値を返す。
    public func currentEditorSize() -> NSSize? {
        guard let handle else { return nil }
        var width: Int32 = 0
        var height: Int32 = 0
        guard myDAWVST3GetEditorSize(handle, &width, &height) == 0 else { return nil }
        return NSSize(width: Int(width), height: Int(height))
    }

    public func removeEditor() {
        myDAWVST3RemoveEditor(handle)
    }

    // MARK: Parameters (external control; main thread)

    public struct ParameterInfo {
        public let id: UInt32
        public let title: String
        public let units: String
        /// 0: continuous; n: n + 1 discrete values.
        public let stepCount: Int
        public let defaultNormalized: Double
        public let flags: Int32

        /// kIsReadOnly, kIsHidden (ParameterInfo::ParameterFlags).
        public var isReadOnly: Bool { flags & (1 << 1) != 0 }
        public var isHidden: Bool { flags & (1 << 4) != 0 }
        public var isBypass: Bool { flags & (1 << 16) != 0 }
    }

    public func parameters() -> [ParameterInfo] {
        guard let handle else { return [] }
        let count = Int(myDAWVST3GetParameterCount(handle))
        var result: [ParameterInfo] = []
        var title = [CChar](repeating: 0, count: 512)
        var units = [CChar](repeating: 0, count: 128)
        for index in 0..<count {
            var id: UInt32 = 0
            var steps: Int32 = 0
            var defaultValue = 0.0
            var flags: Int32 = 0
            guard myDAWVST3GetParameterInfo(handle, Int32(index), &id, &title, Int32(title.count), &units, Int32(units.count),
                                            &steps, &defaultValue, &flags) == 0 else { continue }
            result.append(ParameterInfo(id: id, title: String(cString: title), units: String(cString: units),
                                        stepCount: Int(steps), defaultNormalized: defaultValue, flags: flags))
        }
        return result
    }

    public func normalizedValue(of id: UInt32) -> Double {
        myDAWVST3GetParamNormalized(handle, id)
    }

    @discardableResult
    public func setNormalizedValue(_ value: Double, of id: UInt32) -> Bool {
        myDAWVST3SetParamNormalized(handle, id, value) == 0
    }

    public func displayText(of id: UInt32, normalized: Double) -> String? {
        var text = [CChar](repeating: 0, count: 256)
        guard myDAWVST3ParamToString(handle, id, normalized, &text, Int32(text.count)) == 0 else { return nil }
        return String(cString: text)
    }

    deinit {
        myDAWVST3RemoveEditor(handle)
        myDAWVST3Destroy(handle)
    }
}
