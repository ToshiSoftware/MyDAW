import Foundation

@_silgen_name("MyDAWAtomicLoad64")
private func atomicLoad(_ pointer: UnsafePointer<Int64>) -> Int64

@_silgen_name("MyDAWAtomicStore64")
private func atomicStore(_ pointer: UnsafeMutablePointer<Int64>, _ value: Int64)

/// Hands the audio of the metered channel from the render thread to the
/// channel meter: one writer, one reader, no locks. Only one channel is
/// metered at a time, so all units share the two rings below; a unit writes
/// only while its `isMetered` is on. The rings live as long as the app.
final class ChannelMeterCapture: @unchecked Sendable {
    /// What comes into the channel, just before its fader.
    static let input = ChannelMeterCapture()
    /// What the channel sends on: after plug-ins, fader and pan.
    static let output = ChannelMeterCapture()

    static let capacity = 1 << 17
    private static let mask = capacity - 1

    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let written: UnsafeMutablePointer<Int64>

    init() {
        left = .allocate(capacity: Self.capacity)
        right = .allocate(capacity: Self.capacity)
        left.initialize(repeating: 0, count: Self.capacity)
        right.initialize(repeating: 0, count: Self.capacity)
        written = .allocate(capacity: 1)
        written.initialize(to: 0)
    }

    deinit {
        left.deallocate()
        right.deallocate()
        written.deallocate()
    }

    /// Render thread. `silent`: the channel is muted after this point.
    func write(left inLeft: UnsafePointer<Float>, right inRight: UnsafePointer<Float>, frames: Int, silent: Bool = false) {
        let position = written.pointee
        var index = Int(position) & Self.mask
        for frame in 0..<frames {
            left[index] = silent ? 0 : inLeft[frame]
            right[index] = silent ? 0 : inRight[frame]
            index = (index + 1) & Self.mask
        }
        atomicStore(written, position + Int64(frames))
    }

    var writtenFrames: Int64 { atomicLoad(written) }

    /// The frames written since `position`, which moves on to the newest. A
    /// reader that fell far behind (or an offline export running faster than
    /// it reads) continues from the newest half of the ring.
    func read(from position: inout Int64, left outLeft: inout [Float], right outRight: inout [Float]) {
        let end = writtenFrames
        if position > end { position = end }
        let count = Int(min(end - position, Int64(Self.capacity / 2)))
        var index = Int(end - Int64(count)) & Self.mask
        outLeft.removeAll(keepingCapacity: true)
        outRight.removeAll(keepingCapacity: true)
        for _ in 0..<count {
            outLeft.append(left[index])
            outRight.append(right[index])
            index = (index + 1) & Self.mask
        }
        position = end
    }
}
