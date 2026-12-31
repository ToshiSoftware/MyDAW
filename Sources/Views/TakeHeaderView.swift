import SwiftUI

/// The header of a take, below its track and indented like a track in a
/// folder: colour, number, R, S, copy (↑) and delete button in one line, so all of it shows
/// at the smallest row height. What a take has no control for is its track's.
struct TakeHeaderView: View {
    /// Track height zoom: observed so this view follows it.
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject var take: AudioTrack
    @ObservedObject var projectState: ProjectState
    @ObservedObject var trackSelection: TrackSelection
    /// Draws the header again when the transport starts or stops.
    let isTransportRunning: Bool
    let isRecording: Bool

    @State private var resizeStartHeight: CGFloat?

    init(take: AudioTrack, projectState: ProjectState, isTransportRunning: Bool, isRecording: Bool) {
        self.take = take
        self.projectState = projectState
        self.trackSelection = projectState.trackSelection
        self.isTransportRunning = isTransportRunning
        self.isRecording = isRecording
    }

    private var isSelected: Bool { trackSelection.currentTrackID == take.id }

    var body: some View {
        let canDelete = projectState.canDeleteTake(take)
        let canCopy = projectState.canCopyToTrack(from: take)
        let isRecordLocked = projectState.audioEngine.isRecordingLocked
        HStack(spacing: 0) {
            Rectangle()
                .fill(take.color.opacity(0.6))
                .frame(width: 6)

            HStack(spacing: 6) {
                if let folder = projectState.folder(withID: take.folderID) {
                    GroupMark(folder: folder)
                }

                Text(verbatim: "TAKE \(take.name)")
                    .fixedSize()
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundColor(isSelected ? .black : .white)
                    .padding(.horizontal, 4)
                    .background(isSelected ? Color.white : Color.clear)
                    .cornerRadius(3)
                    .padding(.horizontal, -4)

                Button(action: { projectState.toggleRecordArm(forTake: take) }) {
                    RecordArmLabel(isArmed: take.isRecordArmed, isRecording: isRecording && take.isRecordArmed)
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(isRecordLocked)
                .opacity(isRecordLocked && !take.isRecordArmed ? 0.5 : 1.0)
                .trackRowHelp("Record into This Take")

                Button(action: { projectState.toggleSolo(forTake: take) }) {
                    HeaderToggleLabel(title: "S", isOn: take.isSoloed, color: .yellow)
                }
                .buttonStyle(PlainButtonStyle())
                .trackRowHelp("Play This Take Instead of the Track")

                Button(action: { projectState.copySelectedRangeToTrack(from: take) }) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white.opacity(canCopy ? 0.9 : 0.25))
                        .frame(width: 20, height: 18)
                        .background(Color.white.opacity(canCopy ? 0.2 : 0.08))
                        .cornerRadius(3)
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(!canCopy)
                .trackRowHelp("Copy the Selected Range to the Track")

                Spacer()

                Button(action: { projectState.confirmDeleteTake(take) }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(canDelete ? 0.4 : 0.15))
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(!canDelete)
                .trackRowHelp("Delete Take")
            }
            .frame(height: 20)
            .padding(.horizontal, 8)
            .padding(.top, 3)
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        }
        .frame(
            width: ArrangerLayout.headerWidth - ArrangerLayout.folderIndent,
            height: TrackHeaderView.rowHeight(for: take, scale: projectState.trackHeightScale)
        )
        .clipped()
        // Tinted red while armed, as in `TrackHeaderView`.
        .background(take.isRecordArmed
            ? (isSelected ? Color(red: 0.30, green: 0.15, blue: 0.17) : Color(red: 0.24, green: 0.11, blue: 0.12))
            : (isSelected ? Color(red: 0.18, green: 0.20, blue: 0.24) : Color(red: 0.11, green: 0.12, blue: 0.14)))
        .overlay(
            Rectangle()
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture { projectState.selectedTrackId = take.id }
        .overlay(alignment: .bottom) {
            // As in `TrackHeaderView`.
            Rectangle()
                .fill(Color(white: 0.29))
                .frame(height: 4)
                .overlay(
                    VerticalResizeHandle(
                        onBegin: {
                            resizeStartHeight = TrackHeaderView.resizeStartHeight(for: take, scale: projectState.trackHeightScale)
                        },
                        onDrag: { translation in
                            let scale = max(projectState.trackHeightScale, 0.01)
                            take.trackHeight = max(
                                TrackHeaderView.minimumRowHeight / scale,
                                (resizeStartHeight ?? take.trackHeight) + translation / scale
                            )
                        },
                        onEnd: { resizeStartHeight = nil }
                    )
                )
                .trackRowHelp("Resize track height")
        }
    }
}

/// An audio track's take buttons, in its header's second row: TAKE turns take mode on
/// (for good); then a triangle shows or hides the takes and + adds one.
struct TakeModeControls: View {
    @ObservedObject var track: AudioTrack
    let projectState: ProjectState
    /// Under the + button: keeps the red of an armed track's header out of it.
    let buttonBase: Color

    var body: some View {
        HStack(spacing: 2) {
            if track.hasTakes {
                Button(action: { projectState.toggleTakesShown(of: track) }) {
                    Image(systemName: track.areTakesShown ? "arrowtriangle.down.fill" : "arrowtriangle.right.fill")
                        .font(.system(size: 9))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .trackRowHelp(track.areTakesShown ? "Hide Takes" : "Show Takes")
            }

            Button(action: { projectState.confirmTurnOnTakeMode(for: track) }) {
                Text("TAKE")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(track.hasTakes ? .black : .white.opacity(0.5))
                    .fixedSize()
                    .padding(.horizontal, 4)
                    .frame(height: 16)
                    .background(track.hasTakes ? Color.orange : Color.white.opacity(0.08))
                    .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            // Take mode cannot be turned off.
            .allowsHitTesting(!track.hasTakes)
            .trackRowHelp(track.hasTakes ? "Take Mode (On)" : "Turn On Take Mode")

            if track.hasTakes {
                Button(action: { projectState.addTake(to: track) }) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(0.8))
                        .frame(width: 16, height: 16)
                        .background(Color.white.opacity(0.12))
                        .background(buttonBase)
                        .cornerRadius(3)
                }
                .buttonStyle(PlainButtonStyle())
                .trackRowHelp("Add Take")
            }
        }
    }
}
