import SwiftUI
import UIKit
import AVKit

/// « Réglages avancés »: every setting, mode, diagnostic and manual control of the former single screen.
@MainActor
struct AdvancedSettingsView: View {
    @ObservedObject var model: DockKitModel
    @Environment(\.dismiss) private var dismiss

    var body: some View { settings }

    private var settings: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Camera movement", selection: $model.basketballHalfLock) {
                        Text("Fixed on the active half").tag(true)
                        Text("Always follow the ball").tag(false)
                    }
                    LabeledContent("Analyses per second", value: String(format: "%.0f", model.basketballAnalysisRate))
                    Slider(value: $model.basketballAnalysisRate, in: 10...30, step: 5)
                    Picker("Lens", selection: $model.basketballUltraWide) {
                        Text("Main (×1)").tag(false)
                        Text("Ultra wide (×0.5)").tag(true)
                    }
                    Picker("Hoop marking", selection: $model.hoopMarking) {
                        ForEach(DockKitModel.HoopMarking.allCases) { Text($0.title).tag($0) }
                    }
                } header: { Text("Basketball") } footer: {
                    Text("Fixed: the camera holds the half where play is and moves only when the ball heads to midcourt. Fewer analyses per second save battery but react later to fast passes. Main lens: sharper image; ultra wide: more of the court in view. Hoop marking: the model finds each hoop during the court setup; automatic marks it at once, confirm waits for OK.")
                }
                Section("Camera") {
                    Picker("Detection model", selection: Binding(get: { model.camera.detectorProfile },
                        set: { model.setDetectorProfile($0) })) {
                        ForEach(BallDetectorProfile.allCases) { profile in Text(profile.title).tag(profile) }
                    }
                    LabeledContent("Maximum speed", value: String(format: "%.2f rad/s", model.speed))
                    Slider(value: $model.speed, in: 0.05...0.30, step: 0.01)
                    LabeledContent("Zoom", value: String(format: "×%.1f", model.camera.zoomFactor))
                    Button(model.camera.facing == .back ? "Switch to the front camera" : "Switch to the back camera") {
                        Task { await model.setCameraFacing(model.camera.facing == .back ? .front : .back) }
                    }.disabled(model.isRecordingMatch || model.isChangingCamera || model.camera.isZooming)
                }
                Section("Tracking") {
                    Text(model.detectionPerformance).font(.caption.monospacedDigit())
                    Text(model.detectionSummary).font(.caption)
                    if !model.recordingMessage.isEmpty { Text(model.recordingMessage).font(.caption) }
                    Text("Pinch the image to zoom. Tracking pauses while you adjust; tap Track to resume.").font(.caption)
                    Toggle("Hybrid: ball + players", isOn: $model.useHybrid)
                    Text(model.camera.detectorProfile.description).font(.caption)
                    Toggle("Local window around the ball", isOn: $model.useLocalSearchWindow)
                    Text("Experimental, not validated on iPhone. Analyses 960 × 960 native pixels around the tracked ball; the whole image one analysis in 5 and after 2 local analyses without a ball.").font(.caption)
                    Toggle("Gimbal stick pauses tracking", isOn: $model.stickPausesTracking)
                    Text("Experimental. A turn of the stand well beyond what the app asked for (the stick) pauses tracking and leaves the motors to the stick; tap Track to resume from there.").font(.caption)
                    Toggle("Ignore still objects", isOn: $model.ignoreStaticCandidates)
                    Text("Experimental, not validated on iPhone. Ignores a detection that stays more than 0.5 s at the same place in the scene (floodlight, marking, ball or bag at the edge), taking camera motion into account. A ball stopped for a set piece is ignored until it moves.").font(.caption)
                    Toggle("Short exposure", isOn: $model.useShortExposure)
                    Text("Experimental, not validated on iPhone. Limits auto exposure to 1/250 s to reduce ball blur; the image may be darker or noisier at night.").font(.caption)
                    Toggle("Score-weighted reliability", isOn: $model.hybridConfidenceWeighting)
                    Text("Experimental, not validated on iPhone, hybrid mode only. Multiplies the ball reliability by the detector's mean score on the track (0 up to 25 %, full at 60 %): an object detected continuously with an average score no longer takes over; a ball already tracked tolerates a short score dip.").font(.caption)
                    Toggle("Stay with the group", isOn: $model.hybridStayWithGroup)
                    Text("Experimental, not validated on iPhone, hybrid mode only. When players guide, reduces the lead if part of the group leaves the frame, and returns to the group if only a handful remain.").font(.caption)
                    Toggle("Automatic zoom", isOn: $model.useAutoZoom)
                    Text("Experimental, not validated on iPhone, hybrid mode with tracking on only. Slowly tightens (up to 2× the chosen zoom) when the ball has been tracked reliably for 0.8 s, holds the zoom on a brief loss and widens fast when the ball is lost; otherwise frames the visible players carefully. Pinching the image takes over: the new zoom becomes the wide framing.").font(.caption)
                    Text(model.useHybrid ? (model.hybridDecision?.reason ?? "Hybrid analysis pending…") : model.ballMessage).font(.caption)
                    if let blocker = model.followStartBlocker, !model.isFollowing { Text(blocker).font(.caption).foregroundStyle(.secondary) }
                    Toggle("Ball marker and trail", isOn: $model.showBallTrail)
                    if model.useHybrid {
                        LabeledContent("Acquire a track", value: "\(Int(model.hybridAcquire * 100)) % reliability")
                        Slider(value: $model.hybridAcquire, in: 0.50...0.95, step: 0.05)
                        LabeledContent("Drop a track", value: "\(Int(model.hybridRetain * 100)) % reliability")
                        Slider(value: $model.hybridRetain, in: 0.10...0.40, step: 0.05)
                        Text("Reliability measures the continuity and consistency of the track. YOLO proposals are accepted from 10 %. Players take over during losses.").font(.caption)
                    } else {
                    Toggle("Anticipate motion", isOn: $model.anticipateBall)
                    if model.anticipateBall {
                        LabeledContent("Avance", value: "\(Int(model.anticipationSeconds * 1000)) ms")
                        Slider(value: $model.anticipationSeconds, in: 0...0.06, step: 0.01)
                    }
                    LabeledContent("Minimum confidence", value: "\(Int(model.confidenceThreshold * 100)) %")
                    Slider(value: $model.confidenceThreshold, in: 0.15...0.75, step: 0.05)
                    }
                    LabeledContent("Center tolerance", value: String(format: "%.1f %%", model.deadZone * 100))
                    Slider(value: $model.deadZone, in: 0...0.05, step: 0.005)
                    if model.selectionLocation != nil { Button("Automatic ball choice") { model.clearBallSelection() } }
                    Text("Tap the ball in the image to choose it.").font(.caption)
                }
                Section("Angle limit") {
                    Toggle("Angle limit", isOn: $model.useAngleLimits)
                    Text("Experimental, not validated on the gimbal. Tracking never turns beyond the saved limits and slows down in the 5° before them; turning back toward the court stays free. Aim the gimbal with the manual control arrows, then save each limit. Limits are cleared every time the gimbal connects.").font(.caption)
                    if model.useAngleLimits {
                        Button("Set the left limit") { model.setAngleLimit(.left) }.disabled(model.standPosition == nil)
                        Button("Set the right limit") { model.setAngleLimit(.right) }.disabled(model.standPosition == nil)
                        Button("Set the low limit") { model.setAngleLimit(.low) }.disabled(model.standPosition == nil)
                        if model.leftYawLimit != nil || model.rightYawLimit != nil || model.lowPitchLimit != nil {
                            Button("Clear the limits", role: .destructive) { model.clearAngleLimits() }
                        }
                        Text(angleLimitsSummary).font(.caption.monospacedDigit())
                    }
                }
                Section("Moments to review") {
                    Toggle("Automatic moment marking", isOn: $model.autoHighlights)
                    Text("While recording, marks at most one moment every 8 s: a fast ball for 0.5 s, or a ball found again reliably after 3 s lost. The « Review » button marks a moment by hand. Markers are in events.jsonl and highlights.json, next to the video.").font(.caption)
                }
                Section("Visual diagnostics") {
                    Toggle("YOLO boxes and scores", isOn: $model.showDetectionBoxes)
                    Toggle("Player skeletons", isOn: $model.showSkeletons)
                    Toggle("Body orientations", isOn: $model.showBodyOrientations)
                    Toggle("Chosen target and players target", isOn: $model.showDecisionTarget)
                    Text(model.hybridPerformance).font(.caption)
                    if let decision = model.hybridDecision {
                        Text(decision.reason).font(.caption)
                        Text(String(format: "Continuity %.0f %% · ball weight %.0f %% · %d bodies aligned",
                            decision.reliability * 100, decision.ballWeight * 100, decision.orientationSupport)).font(.caption)
                        if let inView = decision.groupInView, let peak = decision.groupPeak {
                            Text("\(decision.mode) · \(inView) players visible · recent peak \(peak)").font(.caption)
                        }
                        Text(decision.motionCompensated ? "Image motion compensated" : "Image registration pending")
                            .font(.caption)
                    }
                    Text("Yellow: tracked ball (full ring), trail and kept orientations. White: uncertain ball, skeletons, ambiguous orientations (faint), chosen target (cross) and players target (diamond). Dotted: YOLO proposals. YOLO scores and track continuity are separate.").font(.caption)
                }
                Section("Connexion") {
                    Text(model.connectionMessage)
                    Button("Reconnect the gimbal") { model.reconnect() }.disabled(model.isRecordingMatch)
                    Text(model.camera.message).font(.caption)
                }
                Section {
                    DisclosureGroup("Manual control and axes") {
                        HStack {
                            direction("arrow.left", .left)
                            direction("arrow.up", .up)
                            direction("arrow.down", .down)
                            direction("arrow.right", .right)
                        }
                        LabeledContent("Pulse duration", value: String(format: "%.1f s", model.pulseSeconds))
                        Slider(value: $model.pulseSeconds, in: 0.1...1, step: 0.1)
                        Toggle("Invert left / right", isOn: $model.invertYaw)
                        Toggle("Invert up / down", isOn: $model.invertPitch)
                        Button("Manual control") { model.prepareManualControl() }
                        Button("Apple tracking") { model.enableSystemTracking() }
                    }
                    DisclosureGroup("Log and diagnostics") {
                        Text(model.telemetry).font(.caption.monospaced())
                        Text(model.detectionDiagnostic).font(.caption.monospaced()).textSelection(.enabled)
                        ShareLink(item: model.diagnosticText) { Label("Share the log", systemImage: "square.and.arrow.up") }
                        Button("Capture the analysed image") { Task { await model.captureDiagnosticFrame() } }
                            .disabled(model.isRecordingMatch || model.isCapturing || !model.camera.isRunning)
                        if let snapshot = model.diagnosticSnapshot {
                            ShareLink(items: [snapshot.imageURL, snapshot.reportURL]) { Text("Share the capture") }
                        }
                        ForEach(model.logs.suffix(12).reversed()) { entry in
                            Text(entry.message).font(.caption2).textSelection(.enabled)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(PL.ground)
            .navigationTitle("Advanced settings")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Close") { dismiss() } } }
        }
        .tint(PL.neon)
        .preferredColorScheme(.dark)
    }

    private var angleLimitsSummary: String {
        func degrees(_ value: Double?) -> String { value.map { String(format: "%.1f°", $0 * 180 / .pi) } ?? "—" }
        let current = model.standPosition.map { String(format: "Gimbal: pan %.1f° · tilt %.1f°", $0.yaw * 180 / .pi, $0.pitch * 180 / .pi) }
            ?? "Gimbal position unknown (waiting for telemetry)"
        var text = "Left \(degrees(model.leftYawLimit)) · right \(degrees(model.rightYawLimit)) · low \(degrees(model.lowPitchLimit))\n\(current)"
        if (model.leftYawLimit == nil) != (model.rightYawLimit == nil) { text += "\nSet both side limits to enable the pan limit." }
        return text
    }

    private func direction(_ symbol: String, _ value: DockKitModel.Direction) -> some View {
        Button { model.move(value) } label: { Image(systemName: symbol).frame(minWidth: 44, minHeight: 44) }
            .disabled(!model.canMove)
    }
}

@MainActor
struct RecordingLibrary: View {
    let recordings: [MatchRecording]
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var saving = false
    /// Saved during this visit; older saves are read from each recording's marker file.
    @State private var savedNow: Set<String> = []
    var body: some View {
        NavigationStack {
            List {
                if !message.isEmpty { Text(message).font(.caption) }
                if recordings.isEmpty {
                    ContentUnavailableView("No video", systemImage: "film", description: Text("Tap Film to record a match."))
                }
                ForEach(recordings) { recording in
                    VStack(alignment: .leading, spacing: 8) {
                        NavigationLink {
                            RecordedMatchPlayer(url: recording.videoURL)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(recording.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                                if let label = recording.sessionLabel { Text(label).plLabel(11, tracking: 0.1) }
                                Text(String(format: "%d min %02d s · %@", Int(recording.durationSeconds) / 60, Int(recording.durationSeconds) % 60,
                                            recording.hasAudio ? "with sound" : "without sound")).font(.caption)
                            }
                        }
                        if recording.interrupted { Text("Recording interrupted; files kept.").font(.caption).foregroundStyle(.orange) }
                        // Borderless: in a List row, plain buttons all fire when the row is tapped,
                        // so opening a video used to add it to Photos again each time.
                        HStack {
                            ShareLink(items: recording.shareURLs) { Label("Video + logs", systemImage: "square.and.arrow.up") }
                                .buttonStyle(.borderless)
                            Spacer()
                            if savedNow.contains(recording.id) || recording.isSavedToPhotos {
                                Label("In Photos", systemImage: "checkmark").foregroundStyle(.secondary)
                            } else {
                                Button("Photos", systemImage: "photo") {
                                    saving = true
                                    Task {
                                        do {
                                            try await recording.saveToPhotos()
                                            savedNow.insert(recording.id)
                                            message = "Video added to Photos."
                                        } catch { message = error.localizedDescription }
                                        saving = false
                                    }
                                }
                                .buttonStyle(.borderless)
                                .disabled(saving)
                            }
                        }.font(.caption)
                    }.padding(.vertical, 6)
                }
            }
            .scrollContentBackground(.hidden)
            .background(PL.ground)
            .navigationTitle("Recorded matches")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Close") { dismiss() } } }
        }
        .tint(PL.neon)
        .preferredColorScheme(.dark)
    }
}

@MainActor
private struct RecordedMatchPlayer: View {
    @State private var player: AVPlayer
    init(url: URL) { _player = State(initialValue: AVPlayer(url: url)) }
    var body: some View {
        VideoPlayer(player: player).onAppear { player.play() }.onDisappear { player.pause() }
            .navigationTitle("Match video").navigationBarTitleDisplayMode(.inline)
    }
}

// Observes the model at analysis rate: only the preview and its small diagnostic line live here.
// The video extends under safe areas; the text uses SwiftUI's safe area.
@MainActor
struct LivePreviewLayer: View {
    @ObservedObject var model: DockKitModel
    /// Distance from the top safe edge, below the HUD's top rows.
    var diagnosticTop: CGFloat
    /// Hidden while the court is being marked (Danil, 16 Dec 2026: it covered the image).
    var hideDiagnostics = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            CameraPreview(session: model.camera.session, ballBox: model.ballBox,
                ballConfidence: model.ballConfidence, proposalBoxes: model.proposalBoxes,
                selectionLocation: model.selectionLocation, onSelectBall: model.handlePreviewTap,
                trail: model.ballTrail, anticipatedTarget: model.anticipatedTarget,
                showTrail: model.showBallTrail, imageSize: model.camera.imageSize,
                following: model.isFollowing, onRotation: model.camera.setPreviewRotation,
                onInterfaceOrientation: { _ in }, ballConfirmed: model.ballDrivesCamera, hybrid: model.useHybrid ? model.hybridDecision : nil,
                scoredProposals: model.scoredProposals, showDetections: model.showDetectionBoxes,
                showSkeletons: model.showSkeletons, showOrientations: model.showBodyOrientations,
                showDecision: model.showDecisionTarget, zoomFactor: model.camera.zoomFactor,
                onZoom: model.zoomCamera, pitchLines: model.pitchLines)
                .ignoresSafeArea()
            if !hideDiagnostics {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: "×%.1f", model.camera.zoomFactor * (model.camera.isUltraWide ? 0.5 : 1))).plLabel(11, tracking: 0.1)
                    if model.showDecisionTarget {
                        Text(visualDiagnostic).font(.caption2.monospacedDigit()).lineLimit(2)
                    }
                }
                .foregroundStyle(PL.paper)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(PL.ground.opacity(0.55))
                .padding(.top, diagnosticTop).padding(.horizontal, 20)
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private var visualDiagnostic: String {
        if model.camera.isZooming { return "Manual zoom · motor tracking paused" }
        guard model.detectorReady else { return model.ballMessage }
        if model.detectionPerformance == "Analyses interrupted" { return model.detectionPerformance }
        guard model.useHybrid, let decision = model.hybridDecision else { return model.detectionSummary }
        let ball = decision.selectedBall.map { String(format:" · score %.0f %%",$0.confidence*100) } ?? ""
        return String(format:"%@%@ · continuity %.0f %% · ball weight %.0f %%",
            decision.mode,ball,decision.reliability*100,decision.ballWeight*100)
    }
}
