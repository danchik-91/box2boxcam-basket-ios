import SwiftUI

/// Full-screen camera with the existing overlays and the filming HUD.
/// This view does not observe the model: the preview layer does (analysis rate, as before),
/// the HUD observes AppStatus, which changes at most once per second while filming.
@MainActor
struct RecordingScreen: View {
    let model: DockKitModel
    @ObservedObject var status: AppStatus
    /// Match and Solo: start following as soon as the camera and the stand allow it.
    /// Recording never starts by itself: the user presses « Filmer ».
    let kickoff: Bool
    let onExit: () -> Void
    @State private var showSettings = false
    @State private var notice: String?
    @State private var kickoffTask: Task<Void, Never>?
    /// Delayed start (Danil, 12 Dec 2026): camera parked on the centre line, tracking off, then
    /// tracking and recording start together when the countdown ends.
    @State private var showDelayPicker = false
    @State private var delaySeconds = 60.0
    @State private var countdownEnd: Date?
    @State private var countdownTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            ZStack {
                LivePreviewLayer(model: model, diagnosticTop: landscape ? 74 : 132, hideDiagnostics: calibrating)
                    // Basketball: swipe the image to turn the gimbal (the image follows the finger), while
                    // marking the court and whenever tracking is off (14 Dec 2026, Danil).
                    .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
                        guard basketball, calibrating || !status.following, geometry.size.width > 0, geometry.size.height > 0 else { return }
                        // The dominant direction only, so a sideways swipe does not tilt.
                        let dx = Double(value.translation.width / geometry.size.width)
                        let dy = Double(value.translation.height / geometry.size.height)
                        if abs(dx) >= abs(dy) { model.nudgeCamera(byImageFraction: dx) }
                        else { model.nudgeCamera(byImageFraction: 0, vertical: dy) }
                    })
                if basketball && status.calibrationStep == .centerLine {
                    // Guide to line up with the court's centre line.
                    Rectangle().fill(Color.white).frame(width: 3).shadow(color: .black.opacity(0.6), radius: 2)
                        .frame(maxHeight: .infinity).allowsHitTesting(false)
                }
                hud(landscape: landscape)
                    .padding(.horizontal, landscape ? 20 : 16)
                    .padding(.vertical, landscape ? 12 : 10)
                if showDelayPicker { delayPicker }
                if let countdownEnd { countdownOverlay(until: countdownEnd) }
            }
        }
        .statusBarHidden()
        .background(Color.black.ignoresSafeArea())
        .sheet(isPresented: $showSettings) { AdvancedSettingsView(model: model) }
        .onAppear {
            // Basketball needs the court before the camera can hold a half: mark the hoops first.
            if basketball && !status.calibrated { model.beginCalibrationWhenReady() }
            else if basketball { model.parkOnCentreLine("Court ready") }
            else if kickoff { startKickoff() }
        }
        .onDisappear { kickoffTask?.cancel(); countdownTask?.cancel() }
    }

    private var recording: Bool { status.recordingState != .idle }
    private var calibrating: Bool { status.calibrationStep != .idle }
    /// Every session can build the pitch, when the user asks: from the two goals (camera on a
    /// touchline) or, for « une moitié », from its own goal then the far one (camera behind a goal).
    private var pitchBuildable: Bool { status.session != nil }
    private var behindGoal: Bool { status.session?.coverage == .half }
    private var basketball: Bool { status.session?.isBasketball == true }

    // MARK: Layout

    @ViewBuilder
    private func hud(landscape: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if landscape {
                HStack(spacing: 12) {
                    if !recording { backButton }
                    recordCapsule
                    if !recording { delayButton }
                    summaryCapsule
                    Spacer(minLength: 0)
                    DriverIndicator(driver: status.driver, following: status.following)
                }
            } else {
                HStack(spacing: 10) {
                    if !recording { backButton }
                    recordCapsule
                    if !recording { delayButton }
                    Spacer(minLength: 0)
                    DriverIndicator(driver: status.driver, following: status.following)
                }
                summaryCapsule
            }
            if calibrating {
                // Basketball (Danil, 12 Dec 2026): the card hid the hoop. It is 1.5× smaller and sits in
                // the corner away from the side being marked.
                HStack(spacing: 0) {
                    if cardOnRight { Spacer(minLength: 0) }
                    calibrationCard
                    if !cardOnRight { Spacer(minLength: 0) }
                }
                .padding(.top, landscape ? 8 : 12)
            }
            if !calibrating, let text = notice ?? status.pitchNotice ?? (recording ? nil : status.recordingMessage.nilIfEmpty) {
                Text(text).font(PL.font(13, .light)).foregroundStyle(PL.paper)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(PL.ground.opacity(0.75), in: Capsule())
                    .padding(.top, landscape ? 40 : 56)
                    .allowsHitTesting(false)
            }
            Spacer(minLength: 0)
            HStack(alignment: .bottom, spacing: landscape ? 16 : 12) {
                settingsButton
                if calibrating {
                    calibrationControls
                } else {
                    followButton
                    if pitchBuildable { calibrateButton }
                    if status.calibrated { removePitchButton }
                }
                Spacer(minLength: 0)
                if recording { stopButton.padding(.bottom, 10) }
                if status.recordingState == .recording { highlightButton(size: landscape ? 116 : 104) }
            }
        }
    }

    // MARK: Controls

    private var backButton: some View {
        Button(action: onExit) {
            Image(systemName: "arrow.left").font(.system(size: 18, weight: .bold))
                .foregroundStyle(PL.paper).frame(width: 44, height: 44)
                .background(PL.ground, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back to home")
    }

    @ViewBuilder
    private var recordCapsule: some View {
        if recording {
            HStack(spacing: 10) {
                Circle().fill(PL.ground).frame(width: 28, height: 28)
                Text(Self.clock(status.elapsed)).plDisplay(22, tracking: -0.02).monospacedDigit()
            }
            .padding(.leading, 8).padding(.trailing, 18)
            .frame(height: 44)
            .foregroundStyle(PL.ground)
            .background(PL.orange, in: Capsule())
            .opacity(status.recordingState == .recording ? 1 : 0.6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.recordingState == .recording ? "Recording: \(Self.clock(status.elapsed))" : "Recording being prepared")
        } else {
            Button(action: startRecording) {
                HStack(spacing: 10) {
                    Circle().fill(PL.ground).frame(width: 28, height: 28)
                    Text("Film").plDisplay(22, tracking: -0.02)
                }
                .padding(.leading, 8).padding(.trailing, 18)
                .frame(height: 44)
                .foregroundStyle(PL.ground)
                .background(PL.orange, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Film: record the video with the logs")
        }
    }

    @ViewBuilder
    private var summaryCapsule: some View {
        if let session = status.session {
            Text(session.summary).plLabel(12, tracking: 0.1).lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(PL.paper)
                .padding(.horizontal, 16).frame(height: 44)
                .overlay(Capsule().strokeBorder(PL.paper, lineWidth: 2))
                .background(PL.ground.opacity(0.35), in: Capsule())
                .accessibilityLabel("Session: \(session.summary)")
        }
    }

    private var settingsButton: some View {
        Button { showSettings = true } label: {
            Image(systemName: "gearshape").font(.system(size: 18, weight: .medium))
                .foregroundStyle(PL.paper).frame(width: 44, height: 44)
                .background(PL.ground, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Advanced settings")
    }

    private var followButton: some View {
        Button(action: toggleFollowing) {
            HStack(spacing: 8) {
                Image(systemName: status.following ? "pause.fill" : "play.fill").font(.system(size: 13, weight: .bold))
                Text(status.following ? "Pause" : "Track").plDisplay(15, .extraBold, tracking: -0.01)
            }
            .padding(.horizontal, 16).frame(height: 44)
            .foregroundStyle(status.following ? PL.paper : PL.ground)
            .background(status.following ? PL.ground : PL.paper, in: Capsule())
            .overlay(Capsule().strokeBorder(PL.paper, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(status.following ? "Pause tracking" : "Resume tracking")
    }

    private var stopButton: some View {
        Button {
            kickoffTask?.cancel()
            model.stopRecording()
            model.stop()
        } label: {
            Rectangle().fill(PL.orange).frame(width: 22, height: 22)
                .frame(width: 64, height: 64)
                .background(PL.ground, in: Circle())
                .overlay(Circle().strokeBorder(PL.paper, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .disabled(status.recordingState == .stopping)
        .accessibilityLabel("Stop filming")
    }

    private func highlightButton(size: CGFloat) -> some View {
        Button { model.markHighlight() } label: {
            VStack(spacing: 4) {
                Text("Review").plDisplay(20)
                Text(Self.moments(status.highlights)).plLabel(12, tracking: 0.06)
                    .lineLimit(1).minimumScaleFactor(0.7).padding(.horizontal, 8)
            }
            .foregroundStyle(PL.ground)
            .frame(width: size, height: size)
            .background(PL.neon, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Mark this moment to review")
        .accessibilityValue(Self.moments(status.highlights).lowercased())
    }

    // MARK: Calibration

    /// Marking the left side: the card goes to the right corner, and the other way round.
    private var cardOnRight: Bool {
        basketball && (status.calibrationStep == .leftGoal || status.calibrationStep == .leftCorner)
    }

    private var calibrationCard: some View {
        let compact = basketball
        return VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            Text(status.calibrationStep.instruction(behindGoal: behindGoal, basketball: basketball, autoHoop: status.autoHoop))
                .plDisplay(compact ? 14 : 20, .extraBold, tracking: -0.01)
            if !status.calibrationMessage.isEmpty {
                Text(status.calibrationMessage).font(PL.font(compact ? 10 : 13, .light)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(PL.paper)
        .padding(.horizontal, compact ? 11 : 16).padding(.vertical, compact ? 8 : 12)
        .frame(maxWidth: compact ? 300 : 460, alignment: .leading)
        .background(PL.ground.opacity(0.85), in: RoundedRectangle(cornerRadius: compact ? 15 : 22))
        .overlay(RoundedRectangle(cornerRadius: compact ? 15 : 22).strokeBorder(PL.neon, lineWidth: compact ? 1.5 : 2))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var calibrationControls: some View {
        if status.calibrationStep == .review {
            pillButton("Confirm", filled: true) {
                model.acceptCalibration()
                // Basketball: tracking stays off and the camera waits on the centre line (swipes turn
                // it); Film starts tracking.
                if basketball { kickoffTask?.cancel(); model.parkOnCentreLine("Court marked") }
                else if kickoff { startKickoff() }
            }
            pillButton("Start again", filled: false) { model.beginCalibration() }
        } else if basketball && status.calibrationStep == .centerLine {
            pillButton("Next", filled: true) { model.confirmCenterLine() }
        } else if basketball && status.hoopProposed {
            pillButton("OK", filled: true) { model.acceptProposedHoop() }
        } else if status.connected && !basketball {
            HStack(spacing: 6) {
                arrow("arrow.left", .left, "Turn left")
                VStack(spacing: 6) {
                    arrow("arrow.up", .up, "Up")
                    arrow("arrow.down", .down, "Down")
                }
                arrow("arrow.right", .right, "Turn right")
            }
        }
        pillButton("Skip", filled: false) {
            model.cancelCalibration()
            if kickoff && !status.following { startKickoff() }
        }
    }

    private var calibrateButton: some View {
        pillButton(status.calibrated ? "Redo the court" : "Court", filled: false) {
            kickoffTask?.cancel()
            notice = nil
            model.beginCalibration()
        }
        .accessibilityHint(behindGoal ? "Tap the foot of your goal, then the far goal, to locate the pitch"
                                      : (basketball ? "Line up the centre line, then tap each hoop and the near corner on each side" : "Tap the foot of both goals to locate the pitch"))
    }

    private var removePitchButton: some View {
        Button {
            notice = nil
            model.removeCalibration()
        } label: {
            Image(systemName: "xmark").font(.system(size: 15, weight: .bold))
                .foregroundStyle(PL.paper).frame(width: 44, height: 44)
                .background(PL.ground, in: Circle())
                .overlay(Circle().strokeBorder(PL.paper, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear the court and track without it")
    }

    private func arrow(_ symbol: String, _ direction: DockKitModel.Direction, _ label: String) -> some View {
        Button { model.move(direction) } label: {
            Image(systemName: symbol).font(.system(size: 16, weight: .bold))
                .foregroundStyle(PL.paper).frame(width: 44, height: 44)
                .background(PL.ground, in: Circle())
                .overlay(Circle().strokeBorder(PL.paper, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func pillButton(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).plDisplay(15, .extraBold, tracking: -0.01)
                .padding(.horizontal, 16).frame(height: 44)
                .foregroundStyle(filled ? PL.ground : PL.paper)
                .background(filled ? PL.neon : PL.ground, in: Capsule())
                .overlay(Capsule().strokeBorder(filled ? PL.neon : PL.paper, lineWidth: 2))
        }
        .buttonStyle(.plain)
    }

    // MARK: Delayed start

    private var delayButton: some View {
        Button {
            notice = nil
            model.parkOnCentreLine()
            showDelayPicker = true
        } label: {
            Image(systemName: "timer").font(.system(size: 18, weight: .bold))
                .foregroundStyle(PL.ground).frame(width: 44, height: 44)
                .background(PL.orange, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(countdownEnd != nil || calibrating)
        .accessibilityLabel("Delayed start: record later")
    }

    private var delayPicker: some View {
        VStack(spacing: 14) {
            Text("Start recording in").plLabel(13, tracking: 0.08)
            Text(Self.delay(delaySeconds)).plDisplay(44).monospacedDigit()
            Slider(value: $delaySeconds, in: 10...300, step: 10) {
                Text("Delay")
            } minimumValueLabel: { Text("0:10").font(PL.font(12, .light)) }
              maximumValueLabel: { Text("5:00").font(PL.font(12, .light)) }
                .tint(PL.orange)
            HStack(spacing: 12) {
                pillButton("Cancel", filled: false) { showDelayPicker = false }
                pillButton("Start timer", filled: true) { startCountdown() }
            }
        }
        .foregroundStyle(PL.paper)
        .padding(20)
        .frame(maxWidth: 380)
        .background(PL.ground.opacity(0.92), in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(PL.orange, lineWidth: 2))
        .padding(24)
    }

    private func countdownOverlay(until end: Date) -> some View {
        VStack(spacing: 16) {
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                Text("Recording starts in \(Self.delay(max(0, end.timeIntervalSince(context.date).rounded(.up))))")
                    .plDisplay(40).monospacedDigit().multilineTextAlignment(.center)
                    .minimumScaleFactor(0.5)
            }
            pillButton("Cancel", filled: false) { cancelCountdown() }
        }
        .foregroundStyle(PL.paper)
        .padding(24)
        .background(PL.ground.opacity(0.8), in: RoundedRectangle(cornerRadius: 28))
        .padding(24)
    }

    private func startCountdown() {
        showDelayPicker = false
        let end = Date().addingTimeInterval(delaySeconds)
        countdownEnd = end
        model.appendJournal(String(format: "Delayed start: recording in %.0f s.", delaySeconds))
        countdownTask?.cancel()
        countdownTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow))) } catch { return }
            countdownEnd = nil
            startKickoff()
            startRecording()
        }
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownEnd = nil
        model.appendJournal("Delayed start cancelled.")
    }

    /// 0:10, 0:20 … 5:00 (10 s steps since 13 Dec 2026)
    static func delay(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Actions

    private func startRecording() {
        notice = nil
        guard model.canRecord else { notice = "Camera not ready yet; retry in a moment."; return }
        model.startRecording()
        // Basketball: filming starts tracking too.
        if basketball && !status.following && !calibrating { startKickoff() }
    }

    private func toggleFollowing() {
        if status.following { model.stop(); return }
        if let blocker = model.requestFollowing() { notice = "Tracking impossible: " + blocker }
        else { notice = nil }
    }

    /// The preview may rotate the analysis when it appears, which stops following; start once it settled.
    /// The pitch is never built automatically: the user touches « Terrain » when they want it.
    private func startKickoff() {
        kickoffTask?.cancel()
        notice = "Preparing kick-off…"
        kickoffTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            for _ in 0..<100 {
                if model.isFollowing { notice = nil; return }
                if model.canFollow {
                    model.startFollowing()
                    if model.isFollowing { notice = nil; return }
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            notice = "Tracking not started: " + (model.followStartBlocker ?? "tap Track")
        }
    }

    static func clock(_ value: TimeInterval) -> String {
        let seconds = max(0, Int(value))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    static func moments(_ count: Int) -> String {
        count <= 1 ? "\(count) MOMENT" : "\(count) MOMENTS"
    }
}

/// Read-only: what currently steers the camera (hybrid decision, or the confirmed ball in ball mode).
private struct DriverIndicator: View {
    let driver: DockKitModel.CameraDriver
    let following: Bool

    var body: some View {
        HStack(spacing: 0) {
            segment("Ball", active: driver == .ball)
            segment("Players", active: driver == .players)
        }
        .frame(height: 44)
        .overlay(Capsule().strokeBorder(PL.neon, lineWidth: 2))
        .clipShape(Capsule())
        .background(PL.ground.opacity(0.35), in: Capsule())
        .opacity(following ? 1 : 0.6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private func segment(_ title: String, active: Bool) -> some View {
        Text(title).plDisplay(14, .extraBold, tracking: -0.01)
            .padding(.horizontal, 16).frame(maxHeight: .infinity)
            .foregroundStyle(active ? PL.ground : PL.paper)
            .background(active ? PL.neon : Color.clear)
    }

    private var label: String {
        let source = switch driver {
        case .ball: "the ball"
        case .players: "the players"
        case .none: "nothing yet"
        }
        return "Camera guided by \(source)" + (following ? "" : ", tracking paused")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
