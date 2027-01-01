import Foundation

/// Where the running transport clock is in the song. The clock (output-rate
/// frames) never stops or jumps while playing; with a range being repeated,
/// the song position goes back to the range's start each time it reaches its
/// end. The tracks, the instruments, the volume lines, the click and the
/// playhead each work their position out of the clock with this, so all of
/// them turn back at the same frame and no gap is heard.
struct TransportLoop: Equatable, Sendable {
    /// What the clock is ahead of the song position before the next return.
    var offset: Int64 = 0
    var start: Int64 = 0
    /// `.max` when nothing is repeated.
    var end: Int64 = .max

    static let none = TransportLoop()

    /// A shorter range is not repeated.
    static let minimumSeconds = 0.05

    var isRepeating: Bool { end != .max }
    var length: Int64 { end - start }

    /// The song position (frames) at a clock frame.
    func position(_ clock: Int64) -> Int64 {
        let frame = clock - offset
        return frame < end ? frame : start + (frame - end) % (end - start)
    }

    /// Frames left before the song position turns back.
    func framesLeft(from position: Int64) -> Int64 { isRepeating ? end - position : .max }

    /// The song position at a clock time, both in seconds.
    func position(seconds: Double, rate: Double) -> Double {
        guard self != .none else { return seconds }
        let clock = Int64(saturating: (seconds * rate).rounded(.down))
        return Double(position(clock)) / rate + (seconds - Double(clock) / rate)
    }
}
