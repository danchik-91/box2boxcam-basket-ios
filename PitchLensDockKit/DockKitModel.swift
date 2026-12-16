import Combine
import AVFoundation
import DockKit
import Foundation
import UIKit

@MainActor
final class DockKitModel: ObservableObject {
    struct LogEntry: Identifiable {
        let id = UUID()
        let date = Date()
        let message: String
    }

    let camera = CameraController()
    @Published private(set) var accessoryName: String?
    @Published private(set) var hardware = "—"
    @Published private(set) var firmware = "—"
    @Published private(set) var connectionMessage = "Waiting for the gimbal"
    @Published private(set) var motorStatus: MotorController.Status = .unprepared
    @Published private(set) var telemetry = "No telemetry received"
    @Published private(set) var limitsDescription = "—"
    @Published private(set) var logs: [LogEntry] = []
    @Published var speed = 0.20 {
        didSet {
            let bounded = speed.isFinite ? min(0.30, max(0.05, speed)) : 0.20
            if speed != bounded { speed = bounded; return }
            UserDefaults.standard.set(speed, forKey: "pitchlens.motorSpeed")
            appendLog(String(format: "Maximum speed: %.2f rad/s", speed))
            logRecordingConfiguration()
        }
    }
    @Published var pulseSeconds = 0.4
    // Osmo axis calibration confirmed by the user with both cameras.
    @Published var invertYaw = true { didSet { Self.save(invertYaw, "invertYaw"); logRecordingConfiguration() } }
    @Published var invertPitch = true { didSet { Self.save(invertPitch, "invertPitch"); logRecordingConfiguration() } }
    @Published private(set) var isFollowing = false
    @Published private(set) var isChangingCamera = false
    @Published private(set) var detectorReady = false
    @Published private(set) var ballBox: CGRect?
    @Published private(set) var ballConfidence: Double?
    @Published private(set) var proposalBoxes: [CGRect] = []
    @Published private(set) var scoredProposals: [BallCandidateRecord] = []
    @Published private(set) var hybridDecision: HybridDecision?
    /// What currently steers the camera, published only when it changes (the recording HUD observes it).
    enum CameraDriver: Equatable { case none, ball, players }
    @Published private(set) var cameraDriver = CameraDriver.none
    /// Mode chosen on the home screen; logged with the recording configuration.
    @Published private(set) var session: SessionSetup?
    // Pitch calibration: centre spot and both goals marked on the preview (full pitch, camera on the touchline).
    enum CalibrationStep: Equatable {
        case idle, centerLine, leftGoal, leftCorner, rightGoal, rightCorner, review
        /// Behind a goal (« une moitié ») the marks are the camera's own goal, then the far one.
        func instruction(behindGoal: Bool, basketball: Bool = false, autoHoop: Bool = false) -> String {
            if basketball && autoHoop {
                // Hoops found by the model: three steps for the user (centre line, two corners).
                switch self {
                case .idle: return ""
                case .centerLine: return "1/3 — Line up the guide with the centre line"
                case .leftGoal: return "Finding the left hoop…"
                case .leftCorner: return "2/3 — Tap the left court corner nearest to you"
                case .rightGoal: return "Finding the right hoop…"
                case .rightCorner: return "3/3 — Tap the right court corner nearest to you"
                case .review: return "Do the court lines fit?"
                }
            }
            if basketball {
                switch self {
                case .idle: return ""
                case .centerLine: return "1/5 — Line up the guide with the centre line"
                case .leftGoal: return "2/5 — Tap the left hoop"
                case .leftCorner: return "3/5 — Tap the left court corner nearest to you"
                case .rightGoal: return "4/5 — Tap the right hoop"
                case .rightCorner: return "5/5 — Tap the right court corner nearest to you"
                case .review: return "Do the court lines fit?"
                }
            }
            return switch self {
            case .idle: ""
            case .leftGoal: behindGoal ? "1/2 — Tap the foot of your goal" : "1/2 — Tap the foot of the left goal"
            case .rightGoal: behindGoal ? "2/2 — Tap the foot of the far goal" : "2/2 — Tap the foot of the right goal"
            case .leftCorner, .rightCorner, .centerLine: ""
            case .review: "Does the pitch fit?"
            }
        }
        var marking: Bool { self == .leftGoal || self == .rightGoal || self == .leftCorner || self == .rightCorner }
    }
    @Published private(set) var calibrationStep = CalibrationStep.idle
    /// Accepted calibration, used to ignore people off the pitch and to stop the pan beyond the goals.
    @Published private(set) var pitchCalibration: PitchCalibration?
    @Published private(set) var pendingCalibration: PitchCalibration?
    @Published private(set) var calibrationMessage = ""
    /// Projected pitch markings, normalized image coordinates; empty when hidden.
    @Published private(set) var pitchLines: [[CGPoint]] = []
    let attitude = CameraAttitude()
    private var calibrationRays: [PitchVector3] = []
    /// Basketball: world azimuths of the near court corner at each end (left, right), from the setup taps.
    private var pendingCorners: (left: Double, right: Double)?
    private(set) var courtCorners: (left: Double, right: Double)?
    /// When the markings started to appear, for the drawing animation.
    private var pitchRevealStart: Double?
    private var calibrationWaitTask: Task<Void, Never>?
    /// Basketball calibration (Danil, 9 Dec 2026): the user lines up the centre line, the gimbal then
    /// turns 50° (45° until 16 Dec 2026, too short for Danil's gyms) to each side for the hoop and corner taps, and comes back to the centre.
    private var centerLineAzimuth: Double?
    private var turnTask: Task<Void, Never>?
    @Published private(set) var isTurningCamera = false
    static let calibrationTurn = 50 * Double.pi / 180
    private var pitchLinesTask: Task<Void, Never>?
    private var pitchFilterCounts = (kept: 0, removed: 0)
    /// The accepted pitch removed nearly every player for 10 s: it is still drawn but no longer filters.
    @Published private(set) var pitchFilterSuspended = false
    private var nearlyEmptyPitchWindows = 0
    /// Short message about the pitch shown on the filming screen (cleared when a calibration starts).
    @Published private(set) var pitchNotice: String?
    private var lastPitchFilterLog = -Double.infinity
    @Published private(set) var hybridPerformance = "Player analysis pending"
    @Published var useHybrid = true {
        didSet {
            guard useHybrid != oldValue else { return }
            Self.save(useHybrid, "useHybrid")
            stop(message: "Mode changed; restart tracking")
            hybridPolicy.reset(); hybridDecision = nil; hybridReference = nil
            camera.setHybridEnabled(useHybrid)
            recordingWriter?.append("trackingMode", at: ProcessInfo.processInfo.systemUptime,
                value: ["mode": useHybrid ? "hybrid" : "ball"])
            logRecordingConfiguration()
        }
    }
    @Published var showDetectionBoxes = true { didSet { Self.save(showDetectionBoxes, "showDetectionBoxes") } }
    @Published var showSkeletons = true { didSet { Self.save(showSkeletons, "showSkeletons") } }
    @Published var showBodyOrientations = true { didSet { Self.save(showBodyOrientations, "showBodyOrientations") } }
    @Published var showDecisionTarget = true { didSet { Self.save(showDecisionTarget, "showDecisionTarget") } }
    @Published var hybridAcquire = 0.70 { didSet { Self.save(hybridAcquire, "hybridAcquire") } }
    @Published var hybridRetain = 0.25 { didSet { Self.save(hybridRetain, "hybridRetain") } }
    // Experimental, not validated on device: off leaves the hybrid ball reliability unchanged.
    @Published var hybridConfidenceWeighting = false {
        didSet {
            guard hybridConfidenceWeighting != oldValue else { return }
            Self.save(hybridConfidenceWeighting, "hybridConfidenceWeighting")
            logRecordingConfiguration()
        }
    }
    // Experimental, not validated on device: off leaves the player-guided framing unchanged.
    @Published var hybridStayWithGroup = false {
        didSet {
            guard hybridStayWithGroup != oldValue else { return }
            Self.save(hybridStayWithGroup, "hybridStayWithGroup")
            logRecordingConfiguration()
        }
    }
    private var hybridPolicy = HybridCameraPolicy()
    private var hybridReference: UUID?
    private var lastHybridLog = -Double.infinity
    @Published private(set) var selectionLocation: BallTrailPoint?
    @Published private(set) var ballMessage = "Loading the ball detector…"
    @Published private(set) var followMessage = "Tracking stopped"
    @Published private(set) var followVelocity = MotorVelocity.zero
    @Published private(set) var detectionDiagnostic = "Waiting for the first analysis"
    @Published private(set) var detectionPerformance = "Measuring analyses…"
    @Published private(set) var ballTrail: [BallTrailPoint] = []
    @Published var showBallTrail = true { didSet { Self.save(showBallTrail, "showBallTrail") } }
    @Published private(set) var ballMotionDescription = "Apparent speed pending"
    @Published var deadZone = 0.005 { didSet { Self.save(deadZone, "deadZone"); logRecordingConfiguration() } }
    @Published var confidenceThreshold = 0.25 {
        didSet {
            Self.save(confidenceThreshold, "confidenceThreshold")
            logRecordingConfiguration()
            if useLocalSearchWindow { applyLocalSearchWindow() }
        }
    }
    // Experimental, not validated on device: off keeps whole-frame analysis unchanged.
    @Published var useLocalSearchWindow = false {
        didSet {
            guard useLocalSearchWindow != oldValue else { return }
            Self.save(useLocalSearchWindow, "useLocalSearchWindow")
            applyLocalSearchWindow(); logRecordingConfiguration()
        }
    }
    // Experimental, not validated on device: off passes every candidate unchanged.
    @Published var ignoreStaticCandidates = false {
        didSet {
            guard ignoreStaticCandidates != oldValue else { return }
            Self.save(ignoreStaticCandidates, "ignoreStaticCandidates")
            camera.setStaticCandidateFilter(enabled: ignoreStaticCandidates)
            logRecordingConfiguration()
        }
    }
    // Experimental, not validated on device: off leaves auto exposure at the device default.
    @Published var useShortExposure = false {
        didSet {
            guard useShortExposure != oldValue else { return }
            Self.save(useShortExposure, "useShortExposure")
            camera.setShortExposure(useShortExposure)
            logRecordingConfiguration()
        }
    }
    // Experimental, not validated on device: off never changes the tracking command.
    @Published var useAngleLimits = false {
        didSet {
            guard useAngleLimits != oldValue else { return }
            Self.save(useAngleLimits, "useAngleLimits")
            logRecordingConfiguration()
        }
    }
    /// Stand angles (radians) recorded by the user. Not persisted: cleared on every (re)connection,
    /// because DockKit does not document an absolute reference for angularPositions.
    @Published private(set) var leftYawLimit: Double?
    @Published private(set) var rightYawLimit: Double?
    @Published private(set) var lowPitchLimit: Double?
    @Published private(set) var standPosition: (pitch: Double, yaw: Double)?
    enum AngleLimitSide { case left, right, low }
    // Experimental, not validated on device: off leaves the zoom to the user only.
    @Published var useAutoZoom = false {
        didSet {
            guard useAutoZoom != oldValue else { return }
            Self.save(useAutoZoom, "useAutoZoom")
            if !useAutoZoom, let base = autoZoomBase { camera.rampAutoZoom(to: base, force: true) }
            autoZoomBase = nil
            logRecordingConfiguration()
        }
    }
    private var autoZoom = AutoZoomPolicy()
    /// The user's wide zoom; nil until the next automatic step re-reads it (after a pinch or camera change).
    private var autoZoomBase: CGFloat?
    // Off by default: the manual « À revoir » button does not depend on it.
    @Published var autoHighlights = false {
        didSet {
            guard autoHighlights != oldValue else { return }
            Self.save(autoHighlights, "autoHighlights")
            highlightDetector.reset()
            logRecordingConfiguration()
        }
    }
    private var highlightDetector = HighlightDetector()
    private var highlights: [HighlightMarker] = []
    @Published private(set) var highlightCount = 0
    @Published private(set) var diagnosticSnapshot: BallDiagnosticSnapshot?
    @Published private(set) var diagnosticImage: UIImage?
    @Published private(set) var isCapturing = false
    @Published private(set) var captureMessage = ""
    enum RecordingState { case idle, starting, recording, stopping }
    @Published private(set) var recordingState = RecordingState.idle
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var recordingMessage = ""
    @Published private(set) var recordings: [MatchRecording] = MatchRecording.stored()
    var isRecordingMatch: Bool { recordingState != .idle }
    var canRecord: Bool { isActive && camera.isRunning && !isChangingCamera && !camera.isSwitchingCamera && !isCapturing && !isRecordingMatch }
    private var recordingWriter: MatchLogWriter?
    private var recordingID: String?
    private var recordingDirectory: URL?
    private var recordingStartedAt = Date()
    private var recordingStartPTS: Double?
    private var recordingStartedHostTime: Double?
    private var recordingRotation = 90
    private var recordingFacing = "back"
    private var recordingSessionLabel: String?
    private var recordingHasAudio = false
    private var recordingInterrupted = false
    private var recordingTimer: Task<Void, Never>?
    private var recordingBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var lastAnalysisArrival: TimeInterval?
    @Published var anticipateBall = true {
        didSet { Self.save(anticipateBall, "anticipateBall"); refreshAnticipatedTarget(); logRecordingConfiguration() }
    }
    @Published var anticipationSeconds = 0.03 {
        didSet { Self.save(anticipationSeconds, "anticipationSeconds"); refreshAnticipatedTarget(); logRecordingConfiguration() }
    }
    @Published private(set) var anticipatedTarget: BallTrailPoint?
    private var observation = BallObservationState()
    @Published private(set) var detectionSummary = "Detector pending"
    private var latestTrackedBall: TrackedBall?
    private var freshnessTask: Task<Void, Never>?
    private var lastDetectionLog = -Double.infinity
    private var policy = BallFollowPolicy()
    private var basketballPolicy = BasketballHalfPolicy()
    /// Basketball: hold a fixed view of the active half (true) or follow the ball continuously (false).
    @Published var basketballHalfLock = UserDefaults.standard.object(forKey: "pitchlens.basketballHalfLock") as? Bool ?? true {
        didSet { Self.save(basketballHalfLock, "basketballHalfLock"); basketballPolicy.halfLock = basketballHalfLock }
    }
    /// Basketball: ball and player analyses per second (10–30); fewer saves battery.
    @Published var basketballAnalysisRate = UserDefaults.standard.object(forKey: "pitchlens.basketballAnalysisRate") as? Double ?? 30 {
        didSet {
            let bounded = basketballAnalysisRate.isFinite ? min(30, max(10, basketballAnalysisRate.rounded())) : 30
            if bounded != basketballAnalysisRate { basketballAnalysisRate = bounded; return }
            Self.save(basketballAnalysisRate, "basketballAnalysisRate")
            applyAnalysisRate()
        }
    }

    func applyAnalysisRate() {
        let limited = session?.isBasketball == true && basketballAnalysisRate < 29.5
        camera.setMaximumAnalysisRate(limited ? basketballAnalysisRate : nil)
    }
    /// Basketball: use the ultra wide (×0.5) lens; off keeps the main lens (better image, 9 Dec 2026).
    @Published var basketballUltraWide = UserDefaults.standard.object(forKey: "pitchlens.basketballUltraWide") as? Bool ?? false {
        didSet {
            Self.save(basketballUltraWide, "basketballUltraWide")
            if session?.isBasketball == true { let wide = basketballUltraWide; Task { await camera.setUltraWide(wide) } }
        }
    }
    /// Basketball: best ball proposal on the court, straight from the detector (9 Dec 2026: going
    /// through the football mixer, the ball weight stayed at 0 % and the half never changed).
    private var basketballBall: (point: HybridVector, confidence: Double, time: Double)?
    private var basketballPlayers: (feet: [HybridVector], time: Double, movers: [HybridVector]?)?
    private var basketballStillBalls = WorldStaticBallFilter()
    private var basketballSelector = BasketballBallSelector()
    private var basketballStillPeople = StillPeopleFilter()
    private var madeBaskets = MadeBasketDetector()
    /// Basketball calibration (Danil, 12 Dec 2026): the model finds the hoop. Automatic marks it at
    /// once, confirm shows it for an OK (or a tap elsewhere), manual waits for the tap as before.
    enum HoopMarking: String, CaseIterable, Identifiable {
        case automatic, confirm, manual
        var id: String { rawValue }
        var title: String {
            switch self {
            case .automatic: "Automatic"
            case .confirm: "Automatic, confirm"
            case .manual: "Manual tap"
            }
        }
    }
    @Published var hoopMarking = HoopMarking(rawValue: UserDefaults.standard.string(forKey: "pitchlens.hoopMarking") ?? "") ?? .confirm {
        didSet { Self.save(hoopMarking.rawValue, "hoopMarking") }
    }
    /// Hoop found by the model, waiting for OK (world direction, so it stays put on the image).
    @Published private(set) var proposedHoop: PitchVector3?
    private var cornerSnapTask: Task<Void, Never>?
    private var hoopSearchTask: Task<Void, Never>?
    private var latestHoops: (hoops: [BallCandidate], time: Double)?
    static let basketballBallFloor = 0.15
    private var lastBasketballLog = -Double.infinity
    private var lastBasketballReason = ""
    private var latestTarget: BallTarget?
    private var followTask: Task<Void, Never>?
    private var lastDetectionTime: TimeInterval?
    private var detectorError: String?

    private var controller: MotorController?
    private var accessory: DockAccessory?
    private var observer: Task<Void, Never>?
    private var telemetryTask: Task<Void, Never>?
    private var cameraTask: Task<Void, Never>?
    private var epoch = UUID()
    private var isActive = false
    private var cameraObservation: AnyCancellable?

    // Osmo remote takeover: trigger (DockKit tracking toggled by the accessory), joystick, DockKit errors.
    private enum RemotePause: Equatable { case trigger, recovery }
    private var remotePause: RemotePause?
    private var remotePauseSince: TimeInterval = 0
    private var resumeRequestedAt: TimeInterval?
    private var reclaimTicks = 0
    private var releaseTicks = 0
    private var lastTriggerResumeAt = -Double.infinity
    private var lastDriftLog = -Double.infinity
    /// Experimental (Danil, 9 Dec 2026): a stand turn well beyond the app's commands is taken as the
    /// gimbal stick; tracking pauses and the motors are left alone until the user taps Track again.
    @Published var stickPausesTracking = UserDefaults.standard.object(forKey: "pitchlens.stickPausesTracking") as? Bool ?? true {
        didSet { Self.save(stickPausesTracking, "stickPausesTracking") }
    }
    private var stickPaused = false
    private let journal = JournalFile()
    private var triggerWatchEnabled = true
    /// Consecutive automatic retries after DockKit errors; reset once following runs again.
    private var recoveryAttempts = 0
    private var lastKeepAlive = -Double.infinity
    private var lastIdleRetry = -Double.infinity
    private var panLeash = PlayerPanLeash()
    private var lastLeashLog = -Double.infinity
    /// Following was on when a pinch started: it resumes when the zoom ends.
    private var resumeAfterZoom = false
    private var motionHistory: [(time: TimeInterval, pitch: Double, yaw: Double)] = []
    private var commandHistory: [(time: TimeInterval, speed: Double)] = []
    private var eventsTask: Task<Void, Never>?
    private var listenStartedAt: TimeInterval = 0

    var canMove: Bool {
        isActive && accessory != nil && controller != nil && camera.isRunning
            && !isChangingCamera && !camera.isSwitchingCamera && !camera.isZooming
            && motorStatus == .ready && !isFollowing
    }
    var canFollow: Bool { canMove && detectorReady }
    /// Overlay state only: the shown ball is the one steering the camera (hybrid) or a confirmed track.
    var ballDrivesCamera: Bool {
        useHybrid ? (hybridDecision.map { $0.selectedBall != nil && $0.ballWeight >= 0.5 } ?? false) : latestTrackedBall != nil
    }
    var followStartBlocker: String? {
        if !isActive { return "App inactive" }
        if accessory == nil || controller == nil { return "Connect the gimbal via DockKit" }
        if !camera.isRunning { return "Waiting for the camera" }
        if isChangingCamera || camera.isSwitchingCamera { return "Switching camera…" }
        if motorStatus == .preparing || motorStatus == .stopping { return "Preparing motor control…" }
        if motorStatus != .ready { return "Enable manual control" }
        if !detectorReady { return "Waiting for the detector" }
        return nil
    }

    init() {
        Self.restorePresetBackup()
        if UserDefaults.standard.object(forKey: "pitchlens.motorSpeed") != nil {
            let saved = UserDefaults.standard.double(forKey: "pitchlens.motorSpeed")
            speed = saved.isFinite ? min(0.30, max(0.05, saved)) : 0.20
        }
        // Property observers do not run here; camera-side settings are applied explicitly below.
        let defaults = UserDefaults.standard
        func flag(_ key: String) -> Bool? { defaults.object(forKey: "pitchlens." + key) as? Bool }
        func value(_ key: String, _ range: ClosedRange<Double>) -> Double? {
            (defaults.object(forKey: "pitchlens." + key) as? Double).flatMap { $0.isFinite ? min(range.upperBound, max(range.lowerBound, $0)) : nil }
        }
        if let raw = defaults.string(forKey: "pitchlens.detectorProfile"), let profile = BallDetectorProfile(rawValue: raw) {
            camera.setDetectorProfile(profile)
        }
        useHybrid = flag("useHybrid") ?? useHybrid
        useLocalSearchWindow = flag("useLocalSearchWindow") ?? useLocalSearchWindow
        ignoreStaticCandidates = flag("ignoreStaticCandidates") ?? ignoreStaticCandidates
        useShortExposure = flag("useShortExposure") ?? useShortExposure
        hybridConfidenceWeighting = flag("hybridConfidenceWeighting") ?? hybridConfidenceWeighting
        hybridStayWithGroup = flag("hybridStayWithGroup") ?? hybridStayWithGroup
        useAngleLimits = flag("useAngleLimits") ?? useAngleLimits
        useAutoZoom = flag("useAutoZoom") ?? useAutoZoom
        autoHighlights = flag("autoHighlights") ?? autoHighlights
        showBallTrail = flag("showBallTrail") ?? showBallTrail
        showDetectionBoxes = flag("showDetectionBoxes") ?? showDetectionBoxes
        showSkeletons = flag("showSkeletons") ?? showSkeletons
        showBodyOrientations = flag("showBodyOrientations") ?? showBodyOrientations
        showDecisionTarget = flag("showDecisionTarget") ?? showDecisionTarget
        anticipateBall = flag("anticipateBall") ?? anticipateBall
        invertYaw = flag("invertYaw") ?? invertYaw
        invertPitch = flag("invertPitch") ?? invertPitch
        confidenceThreshold = value("confidenceThreshold", 0.15...0.75) ?? confidenceThreshold
        deadZone = value("deadZone", 0...0.05) ?? deadZone
        anticipationSeconds = value("anticipationSeconds", 0...0.06) ?? anticipationSeconds
        hybridAcquire = value("hybridAcquire", 0.50...0.95) ?? hybridAcquire
        hybridRetain = value("hybridRetain", 0.10...0.40) ?? hybridRetain
        camera.setHybridEnabled(useHybrid)
        camera.setStaticCandidateFilter(enabled: ignoreStaticCandidates)
        camera.setShortExposure(useShortExposure)
        applyLocalSearchWindow()
        camera.onUnavailable = { [weak self] in
            guard let self, self.isActive else { return }
            self.appendLog("Camera unavailable; stop requested.")
            self.clearBallObservation()
            self.resetDetectionMetrics()
            self.detectorReady = false
            self.stop(message: "Camera interrupted; restart tracking")
            self.stopRecording(interrupted: true)
        }
        camera.onDetection = { [weak self] frame in self?.receive(frame) }
        camera.onGeometryChange = { [weak self] in
            guard let self else { return }
            self.clearBallObservation()
            self.resetDetectionMetrics()
            self.detectorReady = false
            self.ballMessage = "New analysis pending…"
            if self.isFollowing {
                self.stop(message: "Orientation or model changed; restart tracking")
            }
        }
        cameraObservation = camera.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        appendLog("iOS \(Self.osVersion); DockKit diagnostics ready.")
    }

    func activate() {
        guard !isActive else { return }
        isActive = true
        attitude.start()
        freshnessTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { return }
                self.expireStaleObservation()
                self.superviseRemote()
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
        motorStatus = .unprepared
        let token = UUID()
        epoch = token
        let previousController = controller
        cameraTask = Task { [weak self] in
            guard let self else { return }
            await self.camera.start()
        }
        observer = Task { [weak self] in
            // Let the old connection's final zero finish before adopting another.
            await previousController?.waitUntilIdle()
            guard let self, self.epoch == token, !Task.isCancelled else { return }
            self.controller = nil
            self.connectionMessage = "Waiting for the gimbal — DockKit NFC pairing"
            await self.listen(token: token)
        }
    }

    /// Subscribes to DockKit dock/undock events. Restarted by `superviseRemote` while no Osmo shows up.
    private func listen(token: UUID) async {
            listenStartedAt = ProcessInfo.processInfo.systemUptime
            self.appendLog("Listening for DockKit connections.")
            do {
                for await event in try DockAccessoryManager.shared.accessoryStateChanges {
                    guard self.epoch == token, !Task.isCancelled else { break }
                    self.appendLog("DockKit state: \(event.state)")
                    if event.state == .docked, let newAccessory = event.accessory {
                        if self.accessory == newAccessory { self.handleRedock(); continue }
                        await self.detach()
                        guard self.epoch == token, !Task.isCancelled else { break }
                        self.attach(newAccessory)
                    } else if event.state == .undocked,
                              event.accessory == nil || event.accessory == self.accessory {
                        await self.detach()
                        guard self.epoch == token else { break }
                        self.connectionMessage = "Gimbal disconnected"
                    }
                }
                if self.epoch == token, !Task.isCancelled {
                    await self.detach()
                    self.connectionMessage = "DockKit listening ended; reconnect"
                }
            } catch {
                guard self.epoch == token, !Task.isCancelled else { return }
                await self.detach()
                guard self.epoch == token else { return }
                self.connectionMessage = "DockKit connection failed"
                self.appendLog("FAILED DockKit listening: \(error)")
            }
    }

    func suspend() {
        guard isActive else { return }
        isActive = false
        attitude.stop()
        // The motion reference restarts with a new arbitrary heading: the pitch would be turned
        // somewhere else (18 Nov: every player « off the pitch » for 10 minutes after an NFC pairing).
        if pitchCalibration != nil || calibrationStep != .idle {
            clearCalibration()
            pitchNotice = "Pitch cleared: the app was closed. Redo it if needed."
        }
        stopRecording(interrupted: true)
        cancelFollowing(message: isFollowing ? "App interrupted; restart tracking" : followMessage)
        freshnessTask?.cancel()
        freshnessTask = nil
        clearBallObservation()
        resetDetectionMetrics()
        detectorReady = false
        epoch = UUID()
        motorStatus = .closed
        observer?.cancel()
        observer = nil
        telemetryTask?.cancel()
        telemetryTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        clearRemote()
        cameraTask?.cancel()
        camera.stop()
        controller?.close()
        accessory = nil
        accessoryName = nil
        connectionMessage = "Session suspended"
        appendLog("App inactive; commands cancelled and stop requested.")
    }

    func reconnect() {
        suspend()
        activate()
    }

    func prepareManualControl() { cancelFollowing(); controller?.prepareManualControl() }
    func stop(message: String = "Tracking stopped") {
        clearRemote()
        cancelFollowing(message: message)
        controller?.stop()
    }
    func enableSystemTracking() {
        guard isActive, camera.isRunning else { return }
        cancelFollowing()
        controller?.enableSystemTracking()
    }

    /// Suivre button: starts following, or first takes the motors back when the Osmo or a DockKit
    /// error left them (the follow starts by itself once control is back). Returns a blocker to show.
    func requestFollowing() -> String? {
        if canFollow { startFollowing(); return nil }
        let recoverable: [MotorController.Status] = [.failed, .systemTracking, .unprepared]
        if isActive, accessory != nil, let controller, camera.isRunning, !isFollowing,
           !isChangingCamera, !camera.isSwitchingCamera, !camera.isZooming, recoverable.contains(motorStatus) {
            appendLog("Track: taking motor control back (state \(motorStatus.rawValue)).")
            remotePause = nil
            controller.prepareManualControl()
            resumeRequestedAt = ProcessInfo.processInfo.systemUptime
            followMessage = "Taking motor control back…"
            return nil
        }
        return followStartBlocker ?? "retry"
    }

    func startFollowing() {
        stickPaused = false
        guard canFollow else {
            followMessage = followStartBlocker ?? "Tracking already on"
            appendLog("Tracking not started: \(followMessage)")
            return
        }
        guard controller?.startFollowing() == true else {
            followMessage = "Start refused; enable manual control again"
            appendLog(followMessage)
            return
        }
        isFollowing = true
        logRecordingConfiguration()
        policy.reset()
        basketballPolicy.reset(); basketballBall = nil; basketballPlayers = nil; basketballStillBalls.reset(); basketballSelector.reset(); basketballStillPeople.reset(); madeBaskets.reset()
        panLeash.reset()
        appendLog(useHybrid ? "Hybrid tracking started: steady ball, players handover and orientations." : "Ball tracking started: aim at the center, limited acceleration, stop when lost.")
        followTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isFollowing, self.isActive, self.camera.isRunning else { return }
                self.followTick()
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    private func cancelFollowing(message: String = "Tracking stopped") {
        followTask?.cancel()
        followTask = nil
        isFollowing = false
        logRecordingConfiguration()
        policy.reset()
        basketballPolicy.reset(); basketballBall = nil; basketballPlayers = nil; basketballStillBalls.reset(); basketballSelector.reset(); basketballStillPeople.reset(); madeBaskets.reset()
        followVelocity = .zero
        followMessage = message
    }

    private func receive(_ frame: BallDetectionFrame) {
        lastDetectionTime = frame.capturedAt
        let now = ProcessInfo.processInfo.systemUptime
        lastAnalysisArrival = now
        let age = now - frame.capturedAt
        // Record outcome at the end of every path, including stale/error results.
        defer {
            if let writer = recordingWriter {
                let outcome: String
                if frame.error != nil { outcome = "detector_error" }
                else if !age.isFinite || age < 0 || age > policy.maximumAge { outcome = "stale_or_invalid_time" }
                else if useHybrid {
                    outcome = hybridDecision?.target == nil ? "hybrid_waiting" : ((hybridDecision?.ballWeight ?? 0) >= 0.5 ? "hybrid_ball" : "hybrid_players")
                }
                else if latestTrackedBall != nil { outcome = "accepted" }
                else if observation.status == .rejected { outcome = "spatial_rejection" }
                else if observation.status == .confirming { outcome = "confirming" }
                else if frame.candidates.contains(where: { $0.confidence >= frame.profile.floor }) { outcome = "below_follow_threshold_or_outside_selected_region" }
                else { outcome = "no_raw_proposal_above_display_floor" }
                let boxes = frame.candidates.filter {
                    [$0.x, $0.y, $0.width, $0.height, $0.confidence].allSatisfy(\.isFinite)
                }.map { RecordedBallBox(x: $0.x, y: $0.y, width: $0.width, height: $0.height, confidence: $0.confidence) }
                writer.append("analysis", at: frame.capturedAt, value: RecordingAnalysis(
                    frame: LiveFrameRecord(frame: frame, now: now, threshold: confidenceThreshold,
                        outcome: outcome, manuallySelected: selectionLocation != nil),
                    proposals: boxes, trackedX: useHybrid ? hybridDecision?.ballPoint?.x : latestTrackedBall?.x,
                    trackedY: useHybrid ? hybridDecision?.ballPoint?.y : latestTrackedBall?.y,
                    pitchCommand: followVelocity.pitch, yawCommand: followVelocity.yaw,
                    following: isFollowing, maximumSpeed: speed))
            }
        }
        let frequency = frame.analysesPerSecond.map { String(format: "%.1f analyses/s", $0) } ?? "Measuring analyses…"
        detectionPerformance = String(format: "%@ · analysis %.0f ms · delay %.0f ms", frequency, frame.latency * 1000, age * 1000)
        let shutter = frame.captureTelemetry.exposureSeconds.map { String(format: " · exposure %.0f ms", $0 * 1000) } ?? ""
        detectionDiagnostic = "Camera" + shutter + " · dropped frames \(frame.captureTelemetry.droppedFrames)"
        let score = frame.scoreDescription.map { "ball score available \($0)" } ?? "no ball score available"
        detectionDiagnostic += "\n" + String(format: "%@ · %@\nImage %.0f × %.0f · rotation %d° · %@\nAnalysis %.0f ms · age %.0f ms\n%d proposal(s) · %@ · threshold %.0f %%\nProposed objects: %@",
            frame.profile.title, frequency, frame.imageSize.width, frame.imageSize.height,
            frame.rotationAngle, frame.pixelFormatDescription, frame.latency * 1000, age * 1000, frame.candidateCount,
            score, confidenceThreshold * 100, frame.otherObjects.isEmpty ? "none" : frame.otherObjects)
        if useHybrid {
            if let people = frame.hybridPeople {
                detectionDiagnostic += String(format: "\nPlayers: %d · age %.0f ms · %@",
                    people.people.count, (now-people.timestamp)*1000, people.error ?? "analysis available")
            } else { detectionDiagnostic += "\nPlayers: analysis pending" }
        }
        if now - lastDetectionLog >= 2 {
            lastDetectionLog = now
            appendLog("Detection: \(detectionDiagnostic.replacingOccurrences(of: "\n", with: "; "))")
        }
        if let error = frame.error {
            detectorReady = false
            clearBallObservation()
            detectionPerformance = "Detector unavailable"
            ballMessage = "Detector unavailable: \(error)"
            if detectorError != error { appendLog("FAILED detector: \(error)"); detectorError = error }
            if isFollowing { stop(message: "Detector error; restart tracking once resolved") }
            return
        }
        detectorError = nil
        detectorReady = true
        guard age.isFinite, age >= 0, age <= policy.maximumAge else {
            clearBallObservation()
            ballMessage = String(format: "Image unusable for tracking · age %.0f ms", age * 1000)
            detectionSummary = String(format: "%@ · image too old: %.0f ms", frame.profile.title, age * 1000)
            if isFollowing { followTick() }
            return
        }
        if useHybrid {
            if hybridReference != frame.hybridReferenceID {
                hybridPolicy.reset(); hybridReference = frame.hybridReferenceID
            }
            hybridPolicy.acquireReliability = hybridAcquire
            hybridPolicy.retainReliability = hybridRetain
            hybridPolicy.confidenceWeighting = hybridConfidenceWeighting
            // The user's threshold slider is the hybrid ball floor (library default 0.10).
            hybridPolicy.minimumBallConfidence = confidenceThreshold
            hybridPolicy.stayWithGroup = hybridStayWithGroup
            hybridDecision = hybridPolicy.update(candidates: ballsOnPitch(frame.candidates, at: frame.capturedAt), people: peopleOnPitch(peopleInPlay(frame.hybridPeople)),
                cameraCenter: frame.hybridCameraCenter, motionValid: frame.hybridMotionValid,
                timestamp: frame.capturedAt, now: now,
                imageAspectRatio: frame.imageSize.width / max(1, frame.imageSize.height))
            if let people = frame.hybridPeople {
                hybridPerformance = people.error ?? String(format: "Players/poses %.0f ms · age %.0f ms",
                    people.analysisMilliseconds, (now - people.timestamp) * 1000)
            }
            let zoomed = useAutoZoom && session?.isBasketball != true ? updateAutoZoom(timestamp: frame.capturedAt) : nil
            if let hybridDecision, frame.capturedAt - lastHybridLog >= 0.2 {
                recordingWriter?.append("hybridDecision", at: frame.capturedAt, value: hybridDecision)
                if let zoomed { recordingWriter?.append("autoZoom", at: frame.capturedAt, value: zoomed) }
                lastHybridLog = frame.capturedAt
            }
        }
        if session?.isBasketball == true {
            if calibrationStep == .leftGoal || calibrationStep == .rightGoal { latestHoops = (frame.hoops, frame.capturedAt) }
            let floor = min(confidenceThreshold, Self.basketballBallFloor)
            var balls = ballsOnPitch(frame.candidates, at: frame.capturedAt).filter { $0.confidence >= floor && $0.x.isFinite && $0.y.isFinite }
            // Spare balls by the bench etc.: remembered by direction in the hall, also while out of view.
            if ignoreStaticCandidates, let pose = cameraPose(at: frame.capturedAt) {
                let window = (frame.searchWindow?.rect ?? CGRect(x: 0, y: 0, width: 1, height: 1)).insetBy(dx: 0.02, dy: 0.02)
                let keep = basketballStillBalls.filter(balls.map { pose.ray(HybridVector($0.x, $0.y)) }, now: frame.capturedAt) { direction in
                    guard let point = pose.project(direction) else { return false }
                    return window.contains(CGPoint(x: point.x, y: point.y))
                }
                balls = zip(balls, keep).filter { $0.1 }.map { $0.0 }
            }
            if let people = peopleOnPitch(peopleInPlay(frame.hybridPeople)), people.error == nil,
               basketballPlayers.map({ people.timestamp > $0.time }) ?? true {
                var feet = people.people.map { person in
                    let ankles = person.joints.count == 17 ? [person.joints[15], person.joints[16]].filter { $0.confidence >= 0.4 && $0.point.finite } : []
                    return ankles.isEmpty ? person.foot : ankles.map(\.point).reduce(.zero, +) / Double(ankles.count)
                }
                // Substitutes, coaches and the scorer's table sit still: they are not players.
                var movers: [HybridVector]?
                if let court = pitchCalibration, let pose = cameraPose(at: people.timestamp) {
                    let moving = basketballStillPeople.update(feet.map { PitchCalibration.ground(pose.ray($0)) },
                        time: people.timestamp, unitsPerMetre: court.halfLength / 12.425)
                    let confirmed = basketballStillPeople.confirmedMoving
                    if confirmed.count == feet.count { movers = zip(feet, confirmed).filter { $0.1 }.map { $0.0 } }
                    feet = zip(feet, moving).filter { $0.1 }.map { $0.0 }
                }
                basketballPlayers = (feet, people.timestamp, movers)
            }
            // Made baskets (log only, first try): ball above the rim, then in or under the hoop.
            if calibrationStep == .idle, let basket = madeBaskets.update(hoops: frame.hoops, balls: balls, time: frame.capturedAt) {
                let side = basketballPolicy.half.map { $0 == .left ? "left" : "right" } ?? "unknown"
                appendLog(String(format: "Basket made? (%@ hoop, ball %.0f %%)", side, basket.ballConfidence * 100))
                recordingWriter?.append("madeBasket", at: frame.capturedAt, value: basket)
            }
            if let pose = cameraPose(at: frame.capturedAt) {
                // The tracked ball keeps priority; a new one needs 3 detections, near the players.
                var players: [Double]?
                if let seen = basketballPlayers, frame.capturedAt - seen.time <= 0.6, let playersPose = cameraPose(at: seen.time) {
                    players = seen.feet.map { playersPose.ray($0).azimuth }
                }
                let chosen = basketballSelector.update(balls.map {
                    BasketballBallSelector.Candidate(direction: pose.ray(HybridVector($0.x, $0.y)), confidence: $0.confidence,
                                                     size: $0.width)
                }, players: players, time: frame.capturedAt)
                if let chosen {
                    let best = balls[chosen]
                    basketballBall = (HybridVector(best.x, best.y), best.confidence, frame.capturedAt)
                }
            } else if let best = balls.max(by: { $0.confidence < $1.confidence }) {
                basketballBall = (HybridVector(best.x, best.y), best.confidence, frame.capturedAt)
            }
        }
        observation.update(candidates: ballsOnPitch(frame.candidates, at: frame.capturedAt), timestamp: frame.capturedAt,
                           now: now, minimumConfidence: confidenceThreshold,
                           displayMinimumConfidence: frame.profile.floor)
        let tracked = observation.trackedBall
        proposalBoxes = frame.candidates.filter { $0.confidence >= frame.profile.floor }
            .sorted { $0.confidence > $1.confidence }.prefix(12).map {
                CGRect(x: $0.x - $0.width / 2, y: $0.y - $0.height / 2, width: $0.width, height: $0.height)
            }
        scoredProposals = frame.candidates.filter { $0.confidence >= frame.profile.floor }.map(BallCandidateRecord.init)
        publishRawDetection()
        ballTrail = observation.points
        latestTrackedBall = tracked
        if let tracked {
            let accepted = tracked.detection
            latestTarget = BallTarget(x: tracked.x, y: tracked.y, confidence: accepted.confidence,
                                      timestamp: tracked.timestamp)
            ballMotionDescription = String(format: "On screen, smoothed: H %+.0f %%/s · V %+.0f %%/s",
                                           tracked.velocityX * 100, tracked.velocityY * 100)
            ballMessage = String(format: "Ball tracked %.0f %% · analysis %.0f ms", accepted.confidence * 100, frame.latency * 1000)
        } else {
            latestTarget = nil
            ballMotionDescription = "Speed waiting for a confirmed position"
            switch observation.status {
            case .rejected: ballMessage = "Inconsistent jump ignored; ball position pending"
            case .confirming: ballMessage = "Confirming the ball over several frames…"
            default: ballMessage = frame.box == nil ? "No ball proposed by the model" : "No confirmed position above the threshold"
            }
        }
        let rawScore: String
        if let raw = observation.rawDetection { rawScore = String(format: "Raw %.0f %%", raw.confidence * 100) }
        else if observation.selectionLocation != nil { rawScore = "Chosen target missing" }
        else { rawScore = "Raw: no ball" }
        let trackingStatus: String
        if tracked != nil { trackingStatus = "tracking confirmed" }
        else if observation.status == .rejected { trackingStatus = "jump rejected" }
        else if observation.status == .confirming { trackingStatus = "confirming…" }
        else { trackingStatus = "tracking pending" }
        detectionSummary = "\(frame.profile.title) · \(rawScore) · \(trackingStatus)"
        refreshAnticipatedTarget(now: now)
        if useHybrid, let decision = hybridDecision {
            ballTrail = decision.trail.map { BallTrailPoint(x: $0.x, y: $0.y, timestamp: frame.capturedAt) }
            if let accepted = decision.selectedBall {
                ballBox = CGRect(x: accepted.x - accepted.width / 2, y: accepted.y - accepted.height / 2,
                                 width: accepted.width, height: accepted.height)
                ballConfidence = accepted.confidence
            }
            detectionSummary = String(format: "%@ · continuity %.0f %% · ball %.0f %%", decision.mode,
                decision.reliability * 100, decision.ballWeight * 100)
        }
        if autoHighlights, recordingState == .recording {
            // Camera-compensated in hybrid mode, so panning with the ball is not "speed".
            let ball: HybridVector? = useHybrid
                ? hybridDecision.flatMap { decision in
                    decision.measured && decision.ballWeight >= 0.85
                        ? decision.ballPoint.map { $0 + frame.hybridCameraCenter - HybridVector(0.5, 0.5) } : nil }
                : tracked.map { HybridVector($0.x, $0.y) }
            if let kind = highlightDetector.update(timestamp: frame.capturedAt, ball: ball) {
                addHighlight(kind, at: frame.capturedAt)
            }
        }
        let driver: CameraDriver = useHybrid
            ? (hybridDecision.map { $0.target == nil ? .none : ($0.ballWeight >= 0.5 ? .ball : .players) } ?? .none)
            : (latestTrackedBall != nil ? .ball : .none)
        if cameraDriver != driver { cameraDriver = driver }
        // Only a newly accepted measurement can supply a nonzero motor target.
        if isFollowing { followTick() }
    }

    /// One policy step per hybrid analysis while following; the device ramps smoothly.
    private func updateAutoZoom(timestamp: Double) -> RecordingAutoZoom? {
        guard isFollowing, let decision = hybridDecision, camera.isRunning,
              !camera.isZooming, !camera.isSwitchingCamera, !isChangingCamera else { return nil }
        if autoZoomBase == nil {
            let base = max(1, camera.zoomFactor)
            autoZoomBase = base
            autoZoom = AutoZoomPolicy(maximum: min(2, Double(camera.maximumZoom / base)))
        }
        guard let base = autoZoomBase else { return nil }
        let ball = decision.measured && decision.reliability >= 0.7 ? decision.ballPoint : nil
        let relative = autoZoom.step(timestamp: timestamp, ball: ball,
                                     feet: decision.people.map(\.foot), focus: decision.target)
        camera.rampAutoZoom(to: base * CGFloat(relative))
        return RecordingAutoZoom(factor: Double(base) * relative, base: Double(base),
                                 relative: relative, reason: autoZoom.reason)
    }

    func markHighlight() {
        addHighlight(.manual, at: ProcessInfo.processInfo.systemUptime)
    }

    /// Times use the host clock, like videoStartPTS: time - videoStartPTS is the video position.
    private func addHighlight(_ kind: HighlightMarker.Kind, at timestamp: Double) {
        guard recordingState == .recording, let start = recordingStartPTS ?? recordingStartedHostTime,
              timestamp.isFinite else { return }
        let marker = HighlightMarker(time: max(0, timestamp - start), kind: kind)
        highlights.append(marker)
        highlightCount = highlights.count
        recordingWriter?.append("highlight", at: timestamp, value: marker)
        writeHighlights()
        appendLog(String(format: "Review: %@ at %.1f s", marker.label, marker.time))
    }

    private func writeHighlights() {
        guard let directory = recordingDirectory else { return }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(highlights).write(to: directory.appendingPathComponent("highlights.json"), options: .atomic)
    }

    var hasAngleLimits: Bool { (leftYawLimit != nil && rightYawLimit != nil) || lowPitchLimit != nil }

    func setAngleLimit(_ side: AngleLimitSide) {
        guard let position = standPosition else { return }
        switch side {
        case .left: leftYawLimit = position.yaw
        case .right: rightYawLimit = position.yaw
        case .low: lowPitchLimit = position.pitch
        }
        appendLog(String(format: "Angle limit: %@ at %.1f°", side == .left ? "left" : side == .right ? "right" : "low",
                         (side == .low ? position.pitch : position.yaw) * 180 / .pi))
    }

    func clearAngleLimits(reason: String = "Angle limits cleared.") {
        let had = leftYawLimit != nil || rightYawLimit != nil || lowPitchLimit != nil
        leftYawLimit = nil; rightYawLimit = nil; lowPitchLimit = nil
        if had { appendLog(reason) }
    }

    /// Outward velocity only is reduced, from the last reported stand angles. The last report is
    /// used even when old: a still stand may not stream positions, and blocking would trap it.
    private func limitedVelocity(_ raw: MotorVelocity) -> MotorVelocity {
        // Automatic zoom magnifies the image error; scale the command back so the motor gain stays the same.
        var velocity = raw
        if useAutoZoom, let base = autoZoomBase, camera.zoomFactor > base {
            let scale = Double(base / camera.zoomFactor)
            velocity = MotorVelocity(pitch: raw.pitch * scale, yaw: raw.yaw * scale)
        }
        var yaw = velocity.yaw, pitch = velocity.pitch
        if useAngleLimits, hasAngleLimits, let position = standPosition {
            if let left = leftYawLimit, let right = rightYawLimit {
                yaw = AngleLimits.clampYaw(velocity: yaw, yaw: position.yaw, limits: (left, right))
            }
            if let low = lowPitchLimit {
                // The follow policy lowers the camera with a positive error times this sign.
                pitch = AngleLimits.clampPitch(velocity: pitch, pitch: position.pitch, lowLimit: low,
                                               downSign: invertPitch ? -1 : 1)
            }
        }
        yaw = calibratedYaw(yaw)
        yaw = leashedYaw(yaw)
        return MotorVelocity(pitch: pitch, yaw: yaw)
    }

    /// Hybrid following: a pan driven by the players alone stays near the last ball direction
    /// (see PlayerPanLeash). Needs the phone's motion sensors; free without them.
    private func leashedYaw(_ yaw: Double) -> Double {
        guard useHybrid, isFollowing, let axis = attitude.axis() else { return yaw }
        let now = ProcessInfo.processInfo.systemUptime
        let ballDriving = (hybridDecision?.ballWeight ?? 0) >= 0.85 && hybridDecision?.ballPoint != nil
        let yawSign = invertYaw ? -1.0 : 1.0
        let rate = -yawSign * yaw
        let limited = panLeash.limit(azimuthRate: rate, azimuth: axis.azimuth, ballDriving: ballDriving, now: now)
        if abs(limited) < abs(rate) - 1e-6, now - lastLeashLog >= 3, let range = panLeash.range(now: now) {
            lastLeashLog = now
            appendLog(String(format: "Players pan held at %.0f° from the last ball.", range * 180 / .pi))
        }
        return -yawSign * limited
    }

    private func publishRawDetection() {
        selectionLocation = observation.selectionLocation
        ballBox = observation.rawDetection.map {
            CGRect(x: $0.x - $0.width / 2, y: $0.y - $0.height / 2, width: $0.width, height: $0.height)
        }
        ballConfidence = observation.rawDetection?.confidence
    }

    private func controlTarget(now: TimeInterval) -> BallTarget? {
        guard let tracked = latestTrackedBall else { return nil }
        if anticipateBall {
            return tracked.target(now: now, lead: anticipationSeconds)
        }
        return latestTarget
    }

    private func refreshAnticipatedTarget(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard anticipateBall, let tracked = latestTrackedBall, tracked.hasVelocity,
              let target = tracked.target(now: now, lead: anticipationSeconds) else {
            anticipatedTarget = nil
            return
        }
        anticipatedTarget = BallTrailPoint(x: target.x, y: target.y, timestamp: tracked.timestamp)
    }

    private func clearBallObservation() {
        hybridPolicy.reset(); hybridDecision = nil; hybridReference = nil
        scoredProposals = []
        latestTarget = nil
        latestTrackedBall = nil
        anticipatedTarget = nil
        ballBox = nil
        ballConfidence = nil
        proposalBoxes = []
        selectionLocation = nil
        observation.reset()
        detectionSummary = "Detector pending"
        ballTrail = []
        ballMotionDescription = "Apparent speed pending"
        if cameraDriver != .none { cameraDriver = .none }
    }

    private func resetDetectionMetrics() {
        lastAnalysisArrival = nil
        lastDetectionTime = nil
        detectionPerformance = "Measuring analyses…"
        detectionDiagnostic = "Waiting for the first analysis"
    }

    // Expire the overlay even when motor following is stopped or capture stalls.
    private func expireStaleObservation() {
        let now = ProcessInfo.processInfo.systemUptime
        observation.expire(now: now)
        if !useHybrid { publishRawDetection() }
        if let time = lastDetectionTime, now - time > policy.maximumAge {
            clearBallObservation()
            ballMessage = "Detection interrupted; new image pending"
        }
        if !useHybrid && ballTrail != observation.points { ballTrail = observation.points }
        if let target = latestTarget, now - target.timestamp > policy.maximumAge {
            clearBallObservation()
            ballMessage = "Detection interrupted; new image pending"
        }
        refreshAnticipatedTarget(now: now)
        if let arrival = lastAnalysisArrival, now - arrival > 1 {
            detectionPerformance = "Analyses interrupted"
        }
    }

    func selectBall(_ point: CGPoint) {
        guard camera.isRunning, !isChangingCamera, !camera.isSwitchingCamera else { return }
        if useHybrid { hybridPolicy.selectBall(HybridVector(point.x, point.y)); hybridDecision = nil }
        observation.selectBall(x: point.x, y: point.y)
        latestTarget = nil; latestTrackedBall = nil; anticipatedTarget = nil
        ballTrail = []; policy.reset()
        publishRawDetection()
        detectionSummary = "Ball chosen · confirmation pending"
        if isFollowing { followTick() }
    }

    func clearBallSelection() {
        clearBallObservation()
        policy.reset()
        if isFollowing { followTick() }
    }

    func setDetectorProfile(_ profile: BallDetectorProfile) {
        camera.setDetectorProfile(profile)
        UserDefaults.standard.set(profile.rawValue, forKey: "pitchlens.detectorProfile")
        appendLog("Model: \(profile.title) · \(profile.description)")
        logRecordingConfiguration()
    }

    func setCameraFacing(_ facing: CameraFacing) async {
        guard !isRecordingMatch else { recordingMessage = "Stop the video to change camera."; return }
        guard facing != camera.facing, !isChangingCamera, !camera.isSwitchingCamera else { return }
        isChangingCamera = true
        defer { isChangingCamera = false }
        stop(message: "Camera changed; restart tracking")
        autoZoomBase = nil
        await controller?.waitUntilIdle()
        guard isActive else { return }
        await camera.setFacing(facing)
        appendLog("Camera: \(camera.facing.title)")
    }

    func startRecording() {
        guard canRecord else { return }
        recordingState = .starting
        recordingDuration = 0
        recordingMessage = "Preparing the recording…"
        recordingInterrupted = false
        recordingStartPTS = nil
        recordingHasAudio = false
        recordingStartedHostTime = nil
        recordingStartedAt = Date()
        recordingRotation = camera.rotationAngle
        recordingFacing = camera.facing.rawValue
        recordingSessionLabel = session?.summary
        highlights = []; highlightCount = 0; highlightDetector.reset()
        let id = UUID().uuidString
        recordingID = id
        Task { [weak self] in
            guard let self else { return }
            do {
                let directory = try MatchRecording.rootDirectory().appendingPathComponent(id, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                self.recordingDirectory = directory
                self.recordingWriter = try MatchLogWriter(url: directory.appendingPathComponent("events.jsonl"))
                self.recordingWriter?.append("configuration", at: ProcessInfo.processInfo.systemUptime,
                    value: self.recordingConfiguration)
                self.recordingWriter?.append("trackingMode", at: ProcessInfo.processInfo.systemUptime,
                    value: ["mode": self.useHybrid ? "hybrid" : "ball"])
                if let pitch = self.pitchCalibration {
                    self.recordingWriter?.append("pitchCalibration", at: ProcessInfo.processInfo.systemUptime, value: pitch)
                }
                let initial = MatchRecording(id: id, startedAt: self.recordingStartedAt, durationSeconds: 0,
                    directory: directory, hasAudio: false, interrupted: true,
                    error: "Recording interrupted before finishing; the file may be partial.",
            sessionLabel: self.recordingSessionLabel)
                try self.writeRecordingReport(initial, logs: MatchLogSummary(writtenEvents: 0, droppedEvents: 0, error: nil))
                let delegate = MovieRecordingDelegate(onStart: { [weak self] pts in
                    Task { @MainActor [weak self] in
                        guard let self, self.recordingID == id else { return }
                        // Same host clock as the analysis timestamps (see BallDetector.captureSession).
                        let pts = pts.map { self.camera.hostSeconds(captureSeconds: $0) }
                        self.recordingStartPTS = pts
                        if let pts { self.recordingWriter?.setVideoStartPTS(pts) }
                        self.recordingStartedHostTime = ProcessInfo.processInfo.systemUptime
                        self.writeRecoveryReport(id: id)
                        if self.recordingState == .stopping { self.camera.stopMovie(); return }
                        self.recordingState = .recording
                        self.recordingMessage = "Recording"
                        self.appendLog("Video started; initial timestamp \(pts.map { String(format: "%.6f", $0) } ?? "absent").")
                        self.recordingTimer = Task { [weak self] in
                            while !Task.isCancelled {
                                guard let self, self.recordingState == .recording,
                                      let began = self.recordingStartedHostTime else { return }
                                self.recordingDuration = ProcessInfo.processInfo.systemUptime - began
                                if Int(self.recordingDuration) % 10 == 0 { self.writeRecoveryReport(id: id) }
                                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                            }
                        }
                    }
                }, onFinish: { [weak self] error, successful in
                    Task { @MainActor [weak self] in await self?.finishRecording(id: id, error: error, successful: successful) }
                })
                let hasAudio = try await self.camera.startMovie(to: directory.appendingPathComponent("match.mov"), delegate: delegate)
                guard self.recordingID == id else { return }
                self.recordingHasAudio = hasAudio
                self.writeRecoveryReport(id: id)
                if self.recordingState == .stopping { self.camera.stopMovie() }
            } catch {
                await self.finishRecording(id: id, error: error.localizedDescription, successful: false)
            }
        }
    }

    func stopRecording(interrupted: Bool = false) {
        guard isRecordingMatch else { return }
        recordingInterrupted = recordingInterrupted || interrupted
        recordingState = .stopping
        recordingMessage = "Recording the video…"
        recordingTimer?.cancel()
        if recordingBackgroundTask == .invalid {
            recordingBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finishing the match") { [weak self] in
                Task { @MainActor [weak self] in self?.camera.stopMovie() }
            }
        }
        camera.stopMovie()
    }

    private var recordingConfiguration: RecordingConfiguration {
        RecordingConfiguration(profile: camera.detectorProfile.description, speedRadiansPerSecond: speed,
            confidenceThreshold: confidenceThreshold, centerTolerance: deadZone,
            anticipationSeconds: anticipateBall ? anticipationSeconds : 0, following: isFollowing,
            invertYaw: invertYaw, invertPitch: invertPitch,
            localSearchWindow: useLocalSearchWindow ? true : nil,
            ignoreStaticCandidates: ignoreStaticCandidates ? true : nil,
            shortExposure: useShortExposure ? true : nil,
            hybridConfidenceWeighting: hybridConfidenceWeighting ? true : nil,
            hybridBallFloor: useHybrid ? confidenceThreshold : nil,
            hybridStayWithGroup: hybridStayWithGroup ? true : nil,
            angleLimits: useAngleLimits ? true : nil,
            autoZoom: useAutoZoom ? true : nil,
            autoHighlights: autoHighlights ? true : nil,
            sessionMode: session?.mode.rawValue, matchFormat: session?.matchFormat,
            coverage: session?.coverage?.rawValue, cityStade: session?.cityStade)
    }

    // MARK: Session presets

    /// Settings a preset changed, with the values it set: on exit each one is restored only if
    /// the user did not change it meanwhile. Persisted so a killed app restores them at launch.
    private struct PresetBackup: Codable {
        var useHybrid: Bool, stayWithGroup: Bool
        var presetHybrid: Bool, presetStayWithGroup: Bool
    }
    private static let presetBackupKey = "pitchlens.presetBackup"

    func beginSession(_ setup: SessionSetup) {
        endSession(restoreLens: false)
        session = setup
        applyAnalysisRate()
        if setup.isBasketball { camera.setDetectorProfile(.basketball); appendLog("Basketball: HoopCam basketball ball detector.") }
        basketballPolicy.halfLock = basketballHalfLock
        let ultraWide = setup.isBasketball ? basketballUltraWide : setup.prefersUltraWide
        Task { await camera.setUltraWide(ultraWide) }
        if ultraWide { appendLog("Session: ultra wide lens (×0.5) requested.") }
        if let preset = setup.preset {
            let backup = PresetBackup(useHybrid: useHybrid, stayWithGroup: hybridStayWithGroup,
                presetHybrid: preset.useHybrid, presetStayWithGroup: preset.stayWithGroup)
            if let data = try? JSONEncoder().encode(backup) { UserDefaults.standard.set(data, forKey: Self.presetBackupKey) }
            useHybrid = preset.useHybrid
            hybridStayWithGroup = preset.stayWithGroup
        }
        appendLog("Session: \(setup.summary)\(setup.preset.map { " · hybrid \($0.useHybrid ? "yes" : "no"), stay with group \($0.stayWithGroup ? "yes" : "no")" } ?? " · settings unchanged")")
        logRecordingConfiguration()
    }

    func endSession(restoreLens: Bool = true) {
        clearCalibration()
        pitchNotice = nil
        if restoreLens { Task { await camera.setUltraWide(false) } }
        if let data = UserDefaults.standard.data(forKey: Self.presetBackupKey),
           let backup = try? JSONDecoder().decode(PresetBackup.self, from: data) {
            UserDefaults.standard.removeObject(forKey: Self.presetBackupKey)
            if useHybrid == backup.presetHybrid { useHybrid = backup.useHybrid }
            if hybridStayWithGroup == backup.presetStayWithGroup { hybridStayWithGroup = backup.stayWithGroup }
            appendLog("Session ended: advanced settings restored.")
        }
        if session?.isBasketball == true {
            let saved = UserDefaults.standard.string(forKey: "pitchlens.detectorProfile").flatMap(BallDetectorProfile.init(rawValue:))
            camera.setDetectorProfile(saved ?? .smallV006)
        }
        if session != nil { session = nil; logRecordingConfiguration() }
        applyAnalysisRate()
    }

    /// At launch (observers do not run in init): restore stored settings left by an interrupted session.
    private static func restorePresetBackup() {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: presetBackupKey),
              let backup = try? JSONDecoder().decode(PresetBackup.self, from: data) else { return }
        defaults.removeObject(forKey: presetBackupKey)
        if (defaults.object(forKey: "pitchlens.useHybrid") as? Bool ?? true) == backup.presetHybrid {
            defaults.set(backup.useHybrid, forKey: "pitchlens.useHybrid")
        }
        if (defaults.object(forKey: "pitchlens.hybridStayWithGroup") as? Bool ?? false) == backup.presetStayWithGroup {
            defaults.set(backup.stayWithGroup, forKey: "pitchlens.hybridStayWithGroup")
        }
    }

    /// UI events worth keeping in the shared log (font fallback, navigation).
    func note(_ message: String) { appendLog(message) }

    private func applyLocalSearchWindow() {
        camera.setLocalSearchWindow(enabled: useLocalSearchWindow, followThreshold: confidenceThreshold)
    }

    private func logRecordingConfiguration() {
        recordingWriter?.append("configuration", at: ProcessInfo.processInfo.systemUptime, value: recordingConfiguration)
    }

    private func writeRecoveryReport(id: String) {
        guard recordingID == id, let directory = recordingDirectory else { return }
        let recoverable = MatchRecording(id: id, startedAt: recordingStartedAt, durationSeconds: recordingDuration,
            directory: directory, hasAudio: recordingHasAudio, interrupted: true,
            error: "Recording interrupted before finishing; the file may be partial.",
            sessionLabel: recordingSessionLabel)
        try? writeRecordingReport(recoverable, logs: MatchLogSummary(writtenEvents: 0, droppedEvents: 0, error: nil))
    }

    private func writeRecordingReport(_ recording: MatchRecording, logs: MatchLogSummary) throws {
        let report = MatchRecordingReport(recording: recording,
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
            camera: recordingFacing, videoRotation: recordingRotation, videoStartPTS: recordingStartPTS,
            logs: logs, notes: [
                "Video and audio are written independently of the Vision inference queue.",
                "Since build 45, analysis timestamps and videoStartPTS use the host clock (seconds since boot), converted from the capture clock; subtract videoStartPTS to align boxes with the video. With audio the video follows the microphone clock, so the alignment can drift by about 0.1 s over 30 min.",
                "Logs contain received analyses, not a detection for every encoded video frame. Boxes use normalized centers and the per-frame upright rotation.",
                "hybridDecision events include continuity, ball weight, selected target, player skeletons and orientation hypotheses. They are limited to 5 events per second and keep their capture timestamps.",
                "Recording orientation is fixed at start; preview orientation may change. Compressed video pixels may differ from original analyzed camera pixels.",
                "Disk writes are streamed with a bounded queue; dropped log events are counted. No recording is uploaded automatically."
            ])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: recording.reportURL, options: .atomic)
    }

    private func finishRecording(id: String, error: String?, successful: Bool) async {
        guard recordingID == id else { return }
        // Claim this completion before awaiting to prevent duplicate callbacks.
        recordingID = nil
        recordingState = .stopping
        recordingTimer?.cancel(); recordingTimer = nil
        appendLog(error.map { "Video ended: \($0)" } ?? "Video stopped.")
        writeHighlights()
        let summary = await recordingWriter?.finish() ?? MatchLogSummary(writtenEvents: 0, droppedEvents: 0, error: nil)
        recordingWriter = nil
        if let directory = recordingDirectory {
            let asset = AVURLAsset(url: directory.appendingPathComponent("match.mov"))
            let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds)
            let audioTracks = try? await asset.loadTracks(withMediaType: .audio)
            let measured = duration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? recordingDuration
            let recording = MatchRecording(id: id, startedAt: recordingStartedAt, durationSeconds: measured,
                directory: directory, hasAudio: audioTracks.map { !$0.isEmpty } ?? recordingHasAudio,
                interrupted: recordingInterrupted || !successful || error != nil, error: error ?? summary.error,
                sessionLabel: recordingSessionLabel)
            do {
                try writeRecordingReport(recording, logs: summary)
                recordings = MatchRecording.stored()
                recordingMessage = successful ? "Video and logs saved\(recording.hasAudio ? " with sound" : " without sound")."
                    : "Recording interrupted: \(error ?? "consulte les logs"). Files kept."
                if let error = summary.error { recordingMessage += " Logs incomplete: \(error)" }
            } catch { recordingMessage = "Video kept; final log incomplete: \(error.localizedDescription)" }
        }
        recordingDirectory = nil
        recordingState = .idle
        if recordingBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(recordingBackgroundTask)
            recordingBackgroundTask = .invalid
        }
    }

    func captureDiagnosticFrame() async {
        guard !isCapturing, !isRecordingMatch else { return }
        stop()
        isCapturing = true
        captureMessage = "Capturing the analysed image…"
        defer { isCapturing = false }
        do {
            let snapshot = try await camera.captureDiagnosticFrame()
            diagnosticSnapshot = snapshot
            diagnosticImage = UIImage(contentsOfFile: snapshot.imageURL.path)
            captureMessage = "Capture saved; image and results taken at the same instant."
            appendLog("Diagnostic capture: \(snapshot.frame.profile.title), angle \(snapshot.frame.rotationAngle)°, score \(snapshot.frame.confidence), fichier \(snapshot.imageURL.lastPathComponent).")
        } catch {
            captureMessage = error.localizedDescription
            appendLog("FAILED diagnostic capture: \(error)")
        }
    }

    private func followTick() {
        let now = ProcessInfo.processInfo.systemUptime
        if session?.isBasketball == true { basketballTick(now: now); return }
        policy.deadZone = deadZone
        policy.maximumSpeed = speed
        policy.minimumConfidence = useHybrid ? 0 : confidenceThreshold
        policy.invertYaw = invertYaw
        policy.invertPitch = invertPitch
        let hybridTarget = useHybrid ? hybridDecision?.motorTarget(now: now) : nil
        let fresh = useHybrid ? hybridTarget != nil : (latestTarget.map { now - $0.timestamp <= policy.maximumAge && $0.confidence >= confidenceThreshold } ?? false)
        if !fresh && !useHybrid {
            latestTarget = nil
            latestTrackedBall = nil
            anticipatedTarget = nil
            if let time = lastDetectionTime, now - time > policy.maximumAge { ballMessage = "Detection interrupted; zero speed" }
        }
        let target = useHybrid ? hybridTarget : (fresh ? controlTarget(now: now) : nil)
        let velocity = limitedVelocity(policy.velocity(for: target, now: now))
        followVelocity = velocity
        commandHistory.append((now, hypot(velocity.pitch, velocity.yaw)))
        commandHistory.removeAll { now - $0.time > 3 }
        recordingWriter?.append("motorCommand", at: now,
            value: RecordingMotorCommand(pitch: velocity.pitch, yaw: velocity.yaw, maximumSpeed: speed))
        let tolerance = min(0.10, max(0, deadZone))
        let centered = target.map {
            abs($0.x - 0.5) <= tolerance && abs($0.y - 0.5) <= tolerance
        } ?? false
        if useHybrid {
            followMessage = fresh ? (hybridDecision?.mode ?? "Hybrid tracking") : "No recent cue; movement stopped"
        } else if !fresh {
            followMessage = "Ball lost; movement stopped"
        } else {
            followMessage = centered ? "Ball centered" : (anticipateBall ? "Recentering with anticipation" : "Smooth ball recentering")
        }
        if controller?.updateFollowingVelocity(velocity) != true {
            cancelFollowing(message: "Command refused; enable manual control again")
            appendLog(followMessage)
        }
    }

    /// Tilt hold (16 Dec 2026 test: the app commanded no tilt, yet the camera dipped from −6° to
    /// −14° toward the right half and after fast turns — a stand not quite level, plus the gimbal
    /// sagging). Keeps the camera at the tilt framed on the centre line, by the phone's attitude.
    /// A tilt that runs away from the target (wrong pitch sign) turns the hold off for the session.
    private var tiltHoldDisabled = false
    private var tiltRunaway: (error: Double, since: Double)?
    private func tiltHoldRate(axis: PitchVector3, panning: Bool) -> Double {
        guard !tiltHoldDisabled else { return 0 }
        let elevation = asin(max(-1, min(1, axis.z / max(1e-9, axis.length))))
        guard elevation.isFinite else { return 0 }
        // Court marked before this feature: the tilt at the first tracked moment becomes the framing.
        if UserDefaults.standard.object(forKey: "courtFramingElevation") == nil, abs(elevation) < 0.6 {
            framingElevation = elevation
            appendLog(String(format: "Tilt hold: framing taken from the current tilt (%.0f°).", elevation * 180 / .pi))
        }
        let error = framingElevation - elevation
        let deadZone = 1.5 * Double.pi / 180
        guard abs(error) > deadZone else { tiltRunaway = nil; return 0 }
        let now = ProcessInfo.processInfo.systemUptime
        // A fast pan dips the gimbal by itself: judge the hold only while the pan is calm.
        if panning { tiltRunaway = nil }
        else if let r = tiltRunaway {
            if abs(error) > r.error + 4 * Double.pi / 180 {
                tiltHoldDisabled = true
                appendLog("Tilt hold moved the wrong way; turned off until the app restarts.")
                return 0
            }
            if now - r.since > 3 { tiltRunaway = (abs(error), now) }
        } else { tiltRunaway = (abs(error), now) }
        let pitchSign = invertPitch ? -1.0 : 1.0
        // Up is a negative pitch command (see move(.up)); gentle, so it never looks like a move.
        let tilt = max(-0.15, min(0.15, 1.5 * error))
        return -pitchSign * tilt
    }

    /// Basketball: fixed view of the active half, pan toward midcourt only, jump on a fast pass
    /// (BasketballHalfPolicy). Tilt held at the centre-line framing (tiltHoldRate). Needs the court (both hoops marked).
    private func basketballTick(now: TimeInterval) {
        let yawSign = invertYaw ? -1.0 : 1.0
        var velocity = MotorVelocity.zero
        if let court = pitchCalibration, court.goalsInOrder, let axis = attitude.axis(), let pose = cameraPose() {
            let fieldOfView = 2 * atan(pose.width / 2 / pose.focal)
            var ball: (azimuth: Double, time: Double)?
            if let seen = basketballBall, now - seen.time <= 0.3, let framePose = cameraPose(at: seen.time) {
                ball = (court.relativeAzimuth(framePose.ray(seen.point).azimuth), seen.time)
            }
            var players: [Double]?
            var movers: [Double]?
            if let seen = basketballPlayers, now - seen.time <= 0.6, let framePose = cameraPose(at: seen.time) {
                players = seen.feet.map { court.relativeAzimuth(framePose.ray($0).azimuth) }
                movers = seen.movers?.map { court.relativeAzimuth(framePose.ray($0).azimuth) }
            }
            let leftHoop = court.relativeAzimuth(court.leftAzimuth), rightHoop = court.relativeAzimuth(court.rightAzimuth)
            basketballPolicy.leftCorner = courtCorners.map { court.relativeAzimuth($0.left) }
            basketballPolicy.rightCorner = courtCorners.map { court.relativeAzimuth($0.right) }
            let cameraAzimuth = court.relativeAzimuth(axis.azimuth)
            let output = basketballPolicy.update(camera: cameraAzimuth, fieldOfView: fieldOfView,
                leftHoop: leftHoop, rightHoop: rightHoop, ball: ball, players: players, movers: movers, now: now)
            // No pan beyond the outermost hoop or corner (plus 4°). Turning left raises the azimuth;
            // a left command is −yawSign (see calibratedYaw).
            let margin = 4 * Double.pi / 180
            let upper = max(leftHoop, basketballPolicy.leftCorner ?? leftHoop) + margin
            let lower = min(rightHoop, basketballPolicy.rightCorner ?? rightHoop) - margin
            let rate = AngleLimits.clamp(velocity: output.rate, position: cameraAzimuth, lower: lower, upper: upper)
            let cap = MotorController.maximumRate
            velocity = MotorVelocity(pitch: tiltHoldRate(axis: axis, panning: abs(rate) > 0.2), yaw: max(-cap, min(cap, -yawSign * rate)))
            followMessage = (output.half == .left ? "Left half · " : "Right half · ") + output.reason
            if output.reason != lastBasketballReason || now - lastBasketballLog >= 5 {
                lastBasketballReason = output.reason; lastBasketballLog = now
                appendLog(String(format: "Basketball: %@ · %@ · target %.0f° · camera %.0f° · ball %@ · players %d · still balls %d", output.half.rawValue, output.reason,
                                 output.target * 180 / .pi, court.relativeAzimuth(axis.azimuth) * 180 / .pi,
                                 ball.map { String(format: "%.0f°", $0.azimuth * 180 / .pi) } ?? "none", players?.count ?? 0,
                                 basketballStillBalls.stillSpotCount))
                recordingWriter?.append("basketball", at: now, value: output)
            }
        } else {
            basketballPolicy.reset()
            followMessage = pitchCalibration == nil ? "Mark both hoops to start" : "Phone orientation unknown; camera holds"
        }
        followVelocity = velocity
        commandHistory.append((now, hypot(velocity.pitch, velocity.yaw)))
        commandHistory.removeAll { now - $0.time > 3 }
        recordingWriter?.append("motorCommand", at: now,
            value: RecordingMotorCommand(pitch: velocity.pitch, yaw: velocity.yaw, maximumSpeed: MotorController.maximumRate))
        if controller?.updateFollowingVelocity(velocity) != true {
            cancelFollowing(message: "Command refused; take manual control again")
            appendLog(followMessage)
        }
    }

    func zoomCamera(_ factor: CGFloat, state: UIGestureRecognizer.State) {
        guard camera.isRunning, !isChangingCamera else { return }
        if state == .began {
            // 18 Nov 2026: a pinch at 14:03 stopped following for 2 min 20 s. It now resumes after the gesture.
            resumeAfterZoom = isFollowing || resumeRequestedAt != nil
            stop(message: resumeAfterZoom ? "Manual zoom; tracking resumes after the gesture" : "Manual zoom")
            clearBallObservation(); detectorReady = false
            camera.beginZoom()
        }
        guard camera.isZooming else { return }
        camera.setZoom(factor)
        if state == .ended || state == .cancelled || state == .failed {
            camera.endZoom { [weak self] actual in
                guard let self else { return }
                self.clearBallObservation(); self.detectorReady = false
                // The pinch overrides automatic zoom; its result is the new wide base.
                self.autoZoomBase = nil
                self.appendLog(String(format: "Manual zoom ×%.2f; new analysis pending.",actual))
                if self.resumeAfterZoom {
                    self.resumeAfterZoom = false
                    self.resumeRequestedAt = ProcessInfo.processInfo.systemUptime
                }
            }
        }
    }

    enum Direction { case left, right, up, down }

    func move(_ direction: Direction) {
        guard canMove else { return }
        let yawSign = invertYaw ? -1.0 : 1.0
        let pitchSign = invertPitch ? -1.0 : 1.0
        let velocity: MotorVelocity
        switch direction {
        case .left: velocity = MotorVelocity(yaw: -speed * yawSign)
        case .right: velocity = MotorVelocity(yaw: speed * yawSign)
        case .up: velocity = MotorVelocity(pitch: -speed * pitchSign)
        case .down: velocity = MotorVelocity(pitch: speed * pitchSign)
        }
        controller?.pulse(velocity, duration: .milliseconds(Int64(pulseSeconds * 1_000)))
    }

    var diagnosticText: String {
        let header = "PitchLens DockKit\niOS: \(Self.osVersion)\nAccessory: \(accessoryName ?? "absent")\nHardware: \(hardware)\nFirmware: \(firmware)\nLimits: \(limitsDescription)\nTelemetry: \(telemetry)\nDetection: \(ballMessage)\nTracking: \(followMessage)\nCenter tolerance: \(deadZone), threshold: \(confidenceThreshold), speed: \(speed)\n"
        return header + logs.map { "\($0.date.formatted(date: .omitted, time: .standard)) \($0.message)" }.joined(separator: "\n")
    }

    private func attach(_ accessory: DockAccessory) {
        self.accessory = accessory
        accessoryName = accessory.identifier.name
        hardware = accessory.hardwareModel ?? "Not reported"
        firmware = accessory.firmwareVersion ?? "Not reported"
        connectionMessage = "Gimbal connected"
        standPosition = nil
        clearAngleLimits(reason: "New connection: angle limits cleared, set them again.")
        appendLog(String(format: "Connected after listening %.1f s: ", ProcessInfo.processInfo.systemUptime - listenStartedAt)
                  + "\(accessory.identifier.name), model \(hardware), firmware \(firmware).")
        triggerWatchEnabled = true
        do {
            let limits = try accessory.limits
            limitsDescription = "pitch: \(String(describing: limits.pitch)); yaw: \(String(describing: limits.yaw))"
            appendLog("Reported limits: \(limitsDescription)")
        } catch {
            limitsDescription = "Not available"
            appendLog("Could not read the limits: \(error)")
        }
        let newController = MotorController(transport: DockKitTransport(accessory: accessory))
        let connectionEpoch = epoch
        newController.onStatus = { [weak self] status in
            guard let self, self.epoch == connectionEpoch else { return }
            self.motorStatus = status
            if status == .failed {
                if self.isFollowing || self.remotePause != nil || self.resumeRequestedAt != nil {
                    self.resumeRequestedAt = nil
                    self.remotePause = .recovery
                    self.remotePauseSince = ProcessInfo.processInfo.systemUptime
                }
                self.cancelFollowing(message: "DockKit error; see the log")
            } else if status == .closed {
                self.cancelFollowing(message: self.isFollowing ? "Commands suspended; restart tracking" : self.followMessage)
            }
        }
        newController.onLog = { [weak self] message in self?.appendLog(message) }
        controller = newController
        newController.prepareManualControl()
        observeMotion(accessory, token: connectionEpoch)
        levelCameraOnConnect()
    }

    /// Tilt kept from the last court marking (radians, positive up); level (0) before any marking.
    private var framingElevation: Double {
        get { UserDefaults.standard.object(forKey: "courtFramingElevation") as? Double ?? 0 }
        set { UserDefaults.standard.set(newValue, forKey: "courtFramingElevation") }
    }

    /// 16 Dec 2026 (Danil): at every start the phone pointed up or down. Once the gimbal is
    /// connected and idle, tilt the camera to the framing of the last court marking (level if none),
    /// using the phone's attitude; the pan stays where it is.
    private func levelCameraOnConnect() {
        Task { [weak self] in
            // Attitude and motors need a moment after connecting.
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            guard let self, !self.isFollowing, self.calibrationStep == .idle, !self.isTurningCamera,
                  let axis = self.attitude.axis() else { return }
            let elevation = self.framingElevation
            self.appendLog(String(format: "Gimbal connected: camera tilted to %.0f° (level %@).", elevation * 180 / .pi,
                                  self.pitchCalibration == nil ? "before marking" : "of the last court marking"))
            self.turnCamera(to: axis.azimuth, elevation: elevation, then: nil)
        }
    }

    private func detach() async {
        clearRemote()
        cancelFollowing(message: isFollowing ? "Gimbal disconnected; restart tracking" : followMessage)
        clearBallObservation()
        telemetryTask?.cancel()
        telemetryTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        let previous = controller
        previous?.close()
        accessory = nil
        accessoryName = nil
        motorStatus = .unprepared
        telemetry = "No telemetry received"
        standPosition = nil
        clearAngleLimits(reason: "Gimbal disconnected: angle limits cleared.")
        await previous?.waitUntilIdle()
        // A foreground transition may have already replaced this controller.
        if controller === previous { controller = nil }
    }

    private func observeMotion(_ accessory: DockAccessory, token: UUID) {
        telemetry = "Waiting for telemetry"
        telemetryTask = Task { [weak self] in
            do {
                var lastLog = Date.distantPast
                for await state in try accessory.motionStates {
                    guard let self, self.epoch == token, self.accessory == accessory,
                          !Task.isCancelled else { break }
                    let position = state.angularPositions
                    let velocity = state.angularVelocities
                    if position.x.isFinite, position.y.isFinite {
                        self.standPosition = (position.x, position.y)
                        let now = ProcessInfo.processInfo.systemUptime
                        self.motionHistory.append((now, position.x, position.y))
                        self.motionHistory.removeAll { now - $0.time > 3 }
                    }
                    self.telemetry = String(format: "Angles: pitch %.1f° / yaw %.1f°\nSpeeds: pitch %.3f / yaw %.3f rad/s",
                                            position.x * 180 / .pi, position.y * 180 / .pi, velocity.x, velocity.y)
                    if let error = state.error { self.appendLog("Telemetry error: \(error)") }
                    if Date().timeIntervalSince(lastLog) >= 1 {
                        self.appendLog("Telemetry: \(self.telemetry.replacingOccurrences(of: "\n", with: "; "))")
                        lastLog = Date()
                    }
                }
            } catch {
                guard let self, self.epoch == token, self.accessory == accessory,
                      !Task.isCancelled else { return }
                self.telemetry = "Telemetry unavailable on this accessory"
                self.appendLog("FAILED telemetry: \(error)")
            }
        }
    }

    private func observeEvents(_ accessory: DockAccessory, token: UUID) {
        eventsTask = Task { [weak self] in
            do {
                for await event in try accessory.accessoryEvents {
                    guard let self, self.epoch == token, self.accessory == accessory, !Task.isCancelled else { break }
                    self.appendLog("Gimbal event: \(event)")
                }
            } catch {
                guard let self, self.epoch == token, !Task.isCancelled else { return }
                self.appendLog("Gimbal events unavailable: \(error)")
            }
        }
    }

    private func clearRemote() {
        remotePause = nil
        resumeRequestedAt = nil
        recoveryAttempts = 0
    }

    /// The Osmo announced itself again while attached: commands usually fail until it does it once
    /// more, so a pending retry runs now and a failed motor is taken back.
    private func handleRedock() {
        appendLog("Gimbal announced again by DockKit; taking control back.")
        guard let controller else { return }
        if remotePause == .recovery { remotePauseSince = -Double.infinity }
        else if motorStatus == .failed || motorStatus == .unprepared, resumeRequestedAt == nil {
            lastIdleRetry = ProcessInfo.processInfo.systemUptime
            controller.prepareManualControl()
        }
    }

    /// Net angle travelled by the stand over the last `window` seconds (radians), nil without fresh telemetry.
    private func measuredTravel(now: TimeInterval, window: TimeInterval) -> Double? {
        guard let last = motionHistory.last, now - last.time < 0.4,
              let first = motionHistory.first(where: { $0.time >= now - window }),
              last.time - first.time >= window * 0.6 else { return nil }
        // Telemetry angles jump by 360° (pitch −355° for +5°): compare wrapped differences.
        return hypot(PlayerPanLeash.wrapped(last.pitch - first.pitch), PlayerPanLeash.wrapped(last.yaw - first.yaw))
    }

    /// Runs every 100 ms. The Osmo can take over: its trigger toggles DockKit tracking (seen as
    /// system tracking switched back on), its joystick moves the stand beyond what the app commanded,
    /// and a DockKit error stops the commands. Following pauses, then resumes on its own.
    private func superviseRemote() {
        let now = ProcessInfo.processInfo.systemUptime
        guard isActive else { return }
        guard let controller, accessory != nil else {
            clearRemote()
            return
        }
        // Trigger watch (polling DockKit's system tracking state) and the Osmo event stream are off:
        // with them on (builds 40–41) the Osmo undocked by itself about 6 s after each connection.
        // Joystick: journal only for now (a pause on this signal stopped following for nothing).
        if isFollowing, now - lastDriftLog >= 2, let travel = measuredTravel(now: now, window: 0.6) {
            let commanded = commandHistory.filter { $0.time >= now - 0.6 }.reduce(0) { $0 + $1.speed * 0.1 }
            if travel - commanded > 8 * .pi / 180 {
                lastDriftLog = now
                appendLog(String(format: "Motor gap: %.1f° travelled for %.1f° commanded in 0.6 s.",
                                 travel * 180 / .pi, commanded * 180 / .pi))
                if stickPausesTracking {
                    stop(message: "Gimbal stick: tracking paused. Aim, then tap Track to resume.")
                    stickPaused = true
                    appendLog("Gimbal stick detected: tracking paused, motors released until Track.")
                }
            }
        }
        // After an error the Osmo often re-announces itself (« Docked ») and refuses commands
        // (notSupportedByDevice) for 1 to 25 s, then accepts them again (18 Nov 2026): retry
        // without limit, every 1 to 3 s, until following runs again or the user pauses.
        if remotePause == .recovery, now - remotePauseSince >= min(3, Double(max(1, recoveryAttempts))) {
            remotePause = nil
            recoveryAttempts += 1
            appendLog(recoveryAttempts == 1 ? "DockKit error while tracking: taking control and tracking back."
                                            : "Gimbal not ready yet: retry \(recoveryAttempts).")
            followMessage = "Gimbal reconnecting; tracking resumes by itself"
            controller.prepareManualControl()
            resumeRequestedAt = now
        }
        // Not following: take control back quietly, so the arrows and the next « Suivre » work.
        if motorStatus == .failed, remotePause == nil, resumeRequestedAt == nil, now - lastIdleRetry >= 3 {
            lastIdleRetry = now
            controller.prepareManualControl()
        }
        if motorStatus == .ready, !isFollowing, !stickPaused, now - lastKeepAlive >= 1, controller.keepAlive() {
            lastKeepAlive = now
        }
        if let requested = resumeRequestedAt {
            if isFollowing {
                resumeRequestedAt = nil
                recoveryAttempts = 0
            } else if canFollow {
                resumeRequestedAt = nil
                recoveryAttempts = 0
                startFollowing()
            } else if now - requested > 5 {
                resumeRequestedAt = nil
                followMessage = "Cannot resume: \(followStartBlocker ?? "motor state"); tap Track"
                appendLog(followMessage)
            }
        }
    }

    private static func save(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: "pitchlens." + key)
    }

    private func appendLog(_ message: String) {
        #if DEBUG
        print("[PitchLens] \(message)")
        #endif
        recordingWriter?.append("event", at: ProcessInfo.processInfo.systemUptime, value: message)
        journal.write(message)
        logs.append(LogEntry(message: message))
        if logs.count > 250 { logs.removeFirst(logs.count - 250) }
    }

    private static var osVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
}

// MARK: Pitch calibration

extension DockKitModel {
    /// Back camera with motion sensors: the only setup where the image direction is known.
    var canCalibrate: Bool { attitude.isAvailable && camera.facing == .back && camera.fieldOfView > 0 }

    /// Match on one half: the camera stands behind a goal, so the marks are its goal then the far one.
    var calibratesBehindGoal: Bool { session?.coverage == .half }

    func cameraPose(at time: Double? = nil) -> CameraPose? {
        let size = camera.imageSize
        guard let axis = attitude.axis(at: time),
              let focal = CameraPose.focal(longSideFieldOfViewDegrees: camera.fieldOfView, zoom: Double(camera.zoomFactor),
                                           width: size.width, height: size.height) else { return nil }
        return CameraPose(axis: axis, focal: focal, width: size.width, height: size.height)
    }

    func beginCalibration() {
        guard canCalibrate else {
            calibrationMessage = "Calibration unavailable: back camera and motion sensors needed."
            return
        }
        if isFollowing { stop(message: "Calibration in progress") }
        calibrationRays = []
        pendingCalibration = nil
        pitchRevealStart = nil
        pitchNotice = nil
        centerLineAzimuth = nil
        if session?.isBasketball == true {
            calibrationStep = .centerLine
            calibrationMessage = "Turn the camera (swipe the image) until the white guide lies on the court's centre line, then tap Next. Don't move the stand afterwards."
            startPitchLines()
            appendLog("Court calibration started: centre line first.")
            return
        }
        calibrationStep = .leftGoal
        calibrationMessage = calibratesBehindGoal
            ? "The goal in front of you: in the middle, between the posts, where it touches the ground. Don't move from your spot."
            : "In the middle, between the posts, where the goal touches the ground. Don't move from your spot."
        startPitchLines()
        appendLog(calibratesBehindGoal ? "Pitch calibration started (behind a goal)." : "Pitch calibration started.")
    }

    /// From the home screen: the camera may still be starting, so wait for it (5 s at most).
    func beginCalibrationWhenReady() {
        calibrationWaitTask?.cancel()
        calibrationWaitTask = Task { [weak self] in
            for _ in 0..<50 {
                guard let self, !Task.isCancelled else { return }
                if self.canCalibrate { self.beginCalibration(); return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            self?.beginCalibration()  // reports why it is unavailable
        }
    }

    /// Taps go to the calibration while it runs, otherwise to the ball selection.
    func handlePreviewTap(_ point: CGPoint) {
        switch calibrationStep {
        case .leftGoal, .rightGoal, .leftCorner, .rightCorner: markCalibrationPoint(point)
        case .review, .centerLine: break
        case .idle: selectBall(point)
        }
    }

    private func markCalibrationPoint(_ point: CGPoint) {
        guard let pose = cameraPose() else {
            calibrationMessage = "Phone orientation unknown; retry in a moment."
            return
        }
        let step = calibrationStep
        guard session?.isBasketball == true, step == .leftCorner || step == .rightCorner else {
            markCalibrationRay(pose.ray(HybridVector(Double(point.x), Double(point.y))))
            return
        }
        // Court corner: snap to the painted corner near the tap, whatever its colour; keep the tap
        // when no clear corner is there (14 Dec 2026, Danil).
        cornerSnapTask?.cancel()
        cornerSnapTask = Task { [weak self] in
            guard let self else { return }
            var target = point
            if let patch = await self.camera.imagePatch(around: point, radius: 48), !Task.isCancelled {
                let tapX = Double(point.x) * patch.imageWidth - patch.left
                let tapY = Double(point.y) * patch.imageHeight - patch.top
                let snapped = await Task.detached(priority: .userInitiated) {
                    CourtCornerSnapper().snap(rgb: patch.rgb, width: patch.size, height: patch.size, tapX: tapX, tapY: tapY)
                }.value
                if let snapped {
                    target = CGPoint(x: (patch.left + snapped.x) / patch.imageWidth, y: (patch.top + snapped.y) / patch.imageHeight)
                    self.appendLog(String(format: "Court calibration: corner snapped to the painted lines (moved %.0f px, lines at %.0f°).",
                                          ((snapped.x - tapX) * (snapped.x - tapX) + (snapped.y - tapY) * (snapped.y - tapY)).squareRoot(),
                                          snapped.angleDegrees))
                } else {
                    self.appendLog("Court calibration: no painted corner near the tap; tap kept.")
                }
            }
            guard !Task.isCancelled, self.calibrationStep == step else { return }
            self.markCalibrationRay(pose.ray(HybridVector(Double(target.x), Double(target.y))))
        }
    }

    /// Delayed start: tracking off, camera turned to the court's centre line (or left where it is
    /// without a court) and held there by the stopped motors.
    /// Also after the court is marked: tracking off until Film, swipes turn the camera.
    func parkOnCentreLine(_ reason: String = "Delayed start") {
        if isFollowing { stop(message: reason + ": camera on the centre line") }
        if let court = pitchCalibration {
            turnCamera(to: court.centerAzimuth, elevation: framingElevation, then: nil)
            appendLog(reason + ": camera turned to the centre line, tracking off.")
        }
    }

    /// Journal line from the screens.
    func appendJournal(_ message: String) { appendLog(message) }

    /// OK on the hoop the model found.
    func acceptProposedHoop() {
        guard let ray = proposedHoop, calibrationStep == .leftGoal || calibrationStep == .rightGoal else { return }
        appendLog("Court calibration: hoop found by the model, confirmed.")
        markCalibrationRay(ray)
    }

    /// After each turn of the camera on a hoop step: look for the hoop for 3 s (same spot in 3 analyses).
    private func startHoopSearch() {
        hoopSearchTask?.cancel()
        proposedHoop = nil
        guard session?.isBasketball == true, hoopMarking != .manual,
              calibrationStep == .leftGoal || calibrationStep == .rightGoal else { return }
        let step = calibrationStep
        let start = ProcessInfo.processInfo.systemUptime
        latestHoops = nil
        calibrationMessage = "Looking for the hoop… (or tap the hoop rim yourself)"
        hoopSearchTask = Task { [weak self] in
            var streak: [PitchVector3] = []
            var seenUntil = start
            while !Task.isCancelled, ProcessInfo.processInfo.systemUptime - start < 3 {
                guard let self, self.calibrationStep == step else { return }
                if let seen = self.latestHoops, seen.time > seenUntil {
                    seenUntil = seen.time
                    if let best = seen.hoops.filter({ $0.confidence >= 0.4 }).max(by: { $0.confidence < $1.confidence }),
                       let pose = self.cameraPose(at: seen.time),
                       let ray = pose.ray(HybridVector(best.x, best.y - best.height / 4)).normalized {
                        // The rim is the upper part of the box (the net hangs below); only its direction matters.
                        if let first = streak.first, acos(max(-1, min(1, first.dot(ray)))) > 2 * Double.pi / 180 { streak = [] }
                        streak.append(ray)
                        if streak.count >= 3 {
                            self.hoopFound(ray, confidence: best.confidence)
                            return
                        }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard let self, !Task.isCancelled, self.calibrationStep == step else { return }
            self.calibrationMessage = "Hoop not found automatically: tap the hoop rim (swipe the image if it is out of view)."
            self.appendLog("Court calibration: no hoop found by the model; manual tap.")
        }
    }

    private func hoopFound(_ ray: PitchVector3, confidence: Double) {
        if hoopMarking == .automatic {
            appendLog(String(format: "Court calibration: hoop found by the model (%.0f %%), marked.", confidence * 100))
            markCalibrationRay(ray)
        } else {
            proposedHoop = ray
            calibrationMessage = "Hoop found (circle). Tap OK, or tap the rim yourself if the circle is wrong."
            appendLog(String(format: "Court calibration: hoop found by the model (%.0f %%), awaiting OK.", confidence * 100))
        }
    }

    private func markCalibrationRay(_ ray: PitchVector3) {
        hoopSearchTask?.cancel()
        proposedHoop = nil
        let hoopTap = session?.isBasketball == true && (calibrationStep == .leftGoal || calibrationStep == .rightGoal)
        guard hoopTap || PitchCalibration.ground(ray) != nil else {
            calibrationMessage = "This point is above the horizon: tap the ground."
            return
        }
        calibrationRays.append(ray)
        if session?.isBasketball == true {
            switch calibrationRays.count {
            case 1: calibrationStep = .leftCorner
                calibrationMessage = "Left hoop marked. Now the corner of the left baseline on your side of the court (swipe the image if it is out of view)."
            case 2: calibrationStep = .rightGoal
                if let center = centerLineAzimuth {
                    calibrationMessage = "Left corner marked. Turning right…"
                    turnCamera(to: center - Self.calibrationTurn, then: "Tap the right hoop (swipe the image if it is out of view).")
                } else { calibrationMessage = "Left corner marked. Turn toward the right hoop without moving." }
            case 3: calibrationStep = .rightCorner
                calibrationMessage = "Right hoop marked. Now the corner of the right baseline on your side of the court (swipe the image if it is out of view)."
            default:
                finishMarks()
                if let center = centerLineAzimuth, calibrationStep == .review {
                    turnCamera(to: center, then: "Check that the drawn lines match the court, then confirm.")
                }
            }
            return
        }
        if calibrationRays.count == 1 {
            calibrationStep = .rightGoal
            calibrationMessage = calibratesBehindGoal
                ? "Your goal marked. Aim at the far goal, middle, at its foot, without moving (zoom if needed)."
                : "Left goal marked. Turn toward the other goal without moving."
        } else { finishMarks() }
    }

    private func finishMarks() {
        let halfMode = calibratesBehindGoal
        let basketball = session?.isBasketball == true
        let hoops = basketball && calibrationRays.count == 4 ? [calibrationRays[0], calibrationRays[2]] : calibrationRays
        // Basketball: the court comes from the two near corners, clear marks on the floor; hoop taps give directions only.
        var court: PitchCalibration?
        if basketball, calibrationRays.count == 4 {
            let r = calibrationRays
            court = [PitchCalibration(leftHoop: r[0], rightHoop: r[2], leftCorner: r[1], rightCorner: r[3]),
                     PitchCalibration(leftHoop: r[2], rightHoop: r[0], leftCorner: r[3], rightCorner: r[1])]
                .compactMap { $0 }.first { $0.goalsInOrder }
            if let court {
                let left = court.nearCorner(-1), right = court.nearCorner(1)
                pendingCorners = (atan2(left.y, left.x), atan2(right.y, right.x))
                pendingCalibration = court
                pitchRevealStart = ProcessInfo.processInfo.systemUptime
                calibrationStep = .review
                calibrationMessage = "Check that the drawn lines match the court, then confirm."
                appendLog(String(format: "Calibration proposed (court from the near corners): length %.1f, width %.1f (in camera heights), camera %.1f m high.",
                                 2 * court.halfLength * 14 / 12.425, 2 * court.halfWidth, 12.425 / max(1e-6, court.halfLength)))
                refreshPitchLines()
                return
            }
            appendLog("Court calibration refused: corners above the horizon or hoops out of order.")
            calibrationRays = []
            calibrationStep = .leftGoal
            calibrationMessage = "No court fits these points. Tap the left hoop again, then the corner where the lines meet on the floor."
            if let center = centerLineAzimuth { turnCamera(to: center + Self.calibrationTurn, then: nil) }
            return
        }
        guard hoops.count == 2,
              let pitch = PitchCalibration.fromGoals(hoops[0], hoops[1], preferBehindGoal: halfMode) else {
            calibrationRays = []
            calibrationStep = .leftGoal
            calibrationMessage = basketball ? "No court fits these points; start again with the left hoop." : halfMode
                ? "No pitch fits these two points; start again with your goal."
                : "No pitch fits these two points; start again with the left goal."
            appendLog("Pitch calibration refused: inconsistent points.")
            return
        }
        if basketball {
            // fromGoals may swap the hoops to put them in order; the corners follow their hoop.
            let swapped = PitchCalibration.ground(calibrationRays[0]).map { pitch.pitchCoordinates($0).along > 0 } ?? false
            pendingCorners = swapped ? (calibrationRays[3].azimuth, calibrationRays[1].azimuth)
                                     : (calibrationRays[1].azimuth, calibrationRays[3].azimuth)
        }
        // The model follows the goals' directions, not the menu: behind a goal or on a touchline.
        let behindGoal = pitch.behindGoal
        pendingCalibration = pitch
        pitchRevealStart = ProcessInfo.processInfo.systemUptime
        calibrationStep = .review
        calibrationMessage = behindGoal
            ? "Width estimated from the length: check the side lines, then confirm."
            : (halfMode ? "Camera on the side: width measured from your spot. Check the lines, then confirm."
                        : "Turn the phone to see the whole pitch, then confirm.")
        let (length, width) = behindGoal ? (2 * pitch.halfWidth, 2 * pitch.halfLength) : (2 * pitch.halfLength, 2 * pitch.halfWidth)
        appendLog(String(format: "Calibration proposed (%@): length %.1f, width %.1f (in camera heights), goals in order %@.",
                         behindGoal ? "behind a goal" : "from a touchline", length, width, pitch.goalsInOrder ? "yes" : "no"))
        refreshPitchLines()
    }

    func acceptCalibration() {
        guard let pitch = pendingCalibration else { return }
        pitchCalibration = pitch
        courtCorners = session?.isBasketball == true ? pendingCorners : nil
        pendingCorners = nil
        pendingCalibration = nil
        calibrationStep = .idle
        calibrationMessage = ""
        pitchFilterCounts = (0, 0)
        pitchFilterSuspended = false
        nearlyEmptyPitchWindows = 0
        pitchNotice = nil
        recordingWriter?.append("pitchCalibration", at: ProcessInfo.processInfo.systemUptime, value: pitch)
        appendLog(session?.isBasketball == true ? "Calibration accepted: people off the court ignored, no pan beyond the hoops." : "Calibration accepted: players off the pitch ignored, no pan beyond the goals.")
        refreshPitchLines()
    }

    /// Leaves the marking; a calibration accepted before stays in use.
    /// Basketball: the guide lies on the centre line; turn left for the left hoop and corner.
    func confirmCenterLine() {
        guard calibrationStep == .centerLine else { return }
        guard let axis = attitude.axis() else {
            calibrationMessage = "Phone orientation unknown; retry in a moment."
            return
        }
        centerLineAzimuth = axis.azimuth
        // The tilt the centre line was framed with: restored on the centre line and when the gimbal
        // connects next time.
        let elevation = asin(max(-1, min(1, axis.z / max(1e-9, axis.length))))
        if elevation.isFinite, abs(elevation) < 0.6 { framingElevation = elevation }
        calibrationStep = .leftGoal
        calibrationMessage = "Centre line marked. Turning left…"
        appendLog(String(format: "Court calibration: centre line at azimuth %.1f°.", axis.azimuth * 180 / .pi))
        turnCamera(to: axis.azimuth + Self.calibrationTurn, then: "Tap the left hoop (swipe the image if it is out of view).")
    }

    /// Swipe on the preview while calibrating: the image follows the finger, so a swipe of the whole
    /// image width turns by one field of view (positive fraction: finger moved right, camera turns left).
    /// Swipe during calibration: the image follows the finger, sideways (pan) and up or down (tilt).
    /// `vertical` is positive for a swipe down, which tilts the camera up.
    func nudgeCamera(byImageFraction fraction: Double, vertical: Double = 0) {
        guard calibrationStep != .idle || !isFollowing, fraction.isFinite, vertical.isFinite,
              abs(fraction) >= 0.02 || abs(vertical) >= 0.02, let axis = attitude.axis(), let pose = cameraPose() else { return }
        let fieldOfView = 2 * atan(pose.width / 2 / pose.focal)
        let verticalFieldOfView = 2 * atan(pose.height / 2 / pose.focal)
        let pan = abs(fraction) >= 0.02 ? max(-1, min(1, fraction)) * fieldOfView : 0
        var elevation: Double?
        if abs(vertical) >= 0.02 {
            let now = asin(max(-1, min(1, axis.z / max(1e-9, axis.length))))
            elevation = max(-0.6, min(0.6, now + max(-1, min(1, vertical)) * verticalFieldOfView))
        }
        turnCamera(to: axis.azimuth + pan, elevation: elevation, then: nil)
    }

    /// Closed-loop turn to a world azimuth with the gimbal, 6 s at most; the camera stops on it.
    func turnCamera(to azimuth: Double, elevation: Double? = nil, then message: String?) {
        turnTask?.cancel()
        hoopSearchTask?.cancel()
        proposedHoop = nil
        guard let controller, azimuth.isFinite else {
            if let message { calibrationMessage = message }
            startHoopSearch()
            return
        }
        if isFollowing { stop(message: "Calibration in progress") }
        isTurningCamera = true
        turnTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isTurningCamera = false }
            // Motors may still be stopping: wait for them (1 s at most).
            for _ in 0..<20 {
                if self.canMove { break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard self.canMove, controller.startFollowing() else {
                self.calibrationMessage = (message ?? "") + " (gimbal unavailable: turn the phone by hand)"
                if !Task.isCancelled { self.startHoopSearch() }
                return
            }
            let yawSign = self.invertYaw ? -1.0 : 1.0
            let pitchSign = self.invertPitch ? -1.0 : 1.0
            let start = ProcessInfo.processInfo.systemUptime
            var settled = 0
            var firstTiltError: Double?
            while !Task.isCancelled, ProcessInfo.processInfo.systemUptime - start < 6 {
                guard let axis = self.attitude.axis() else { break }
                let error = PlayerPanLeash.wrapped(azimuth - axis.azimuth)
                var tiltError = 0.0
                if let elevation {
                    tiltError = elevation - asin(max(-1, min(1, axis.z / max(1e-9, axis.length))))
                }
                // Safety: a tilt that runs away (wrong pitch sign on this gimbal) stops the turn.
                if firstTiltError == nil { firstTiltError = abs(tiltError) }
                if abs(tiltError) > (firstTiltError ?? 0) + 5 * Double.pi / 180 {
                    self.appendLog("Calibration tilt moved the wrong way; stopped.")
                    break
                }
                if abs(error) < 1 * Double.pi / 180, abs(tiltError) < 1 * Double.pi / 180 { settled += 1; if settled >= 3 { break } } else { settled = 0 }
                let rate = max(-0.8, min(0.8, 2.5 * error))
                // Up is a negative pitch command (see move(.up)).
                let tilt = max(-0.5, min(0.5, 2.5 * tiltError))
                guard controller.updateFollowingVelocity(MotorVelocity(pitch: -pitchSign * tilt, yaw: -yawSign * rate)) else { break }
                do { try await Task.sleep(for: .milliseconds(66)) } catch { break }
            }
            _ = controller.updateFollowingVelocity(.zero)
            controller.stop()
            if let message, !Task.isCancelled { self.calibrationMessage = message }
            if !Task.isCancelled { self.startHoopSearch() }
        }
    }

    func cancelCalibration() {
        turnTask?.cancel()
        hoopSearchTask?.cancel()
        proposedHoop = nil
        centerLineAzimuth = nil
        calibrationWaitTask?.cancel()
        calibrationRays = []
        pendingCalibration = nil
        pendingCorners = nil
        calibrationStep = .idle
        calibrationMessage = ""
        if pitchCalibration == nil { stopPitchLines() } else { refreshPitchLines() }
    }

    /// The user removes the pitch: following goes on without it.
    func removeCalibration() {
        clearCalibration()
        pitchNotice = nil
    }

    func clearCalibration() {
        let had = pitchCalibration != nil || calibrationStep != .idle
        cancelCalibration()
        pitchCalibration = nil
        courtCorners = nil
        pitchFilterSuspended = false
        nearlyEmptyPitchWindows = 0
        stopPitchLines()
        if had { appendLog("Pitch calibration cleared.") }
    }

    private func startPitchLines() {
        pitchLinesTask?.cancel()
        pitchLinesTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshPitchLines()
                do { try await Task.sleep(for: .milliseconds(66)) } catch { return }
            }
        }
    }

    private func stopPitchLines() {
        pitchLinesTask?.cancel(); pitchLinesTask = nil
        pitchLines = []
    }

    /// Lines of the calibration under review, or of the accepted one, drawn from the current attitude.
    /// Each ground segment is subdivided so the parts behind the camera can be dropped.
    private func refreshPitchLines() {
        guard let pose = cameraPose() else {
            if !pitchLines.isEmpty { pitchLines = [] }
            return
        }
        var lines: [[CGPoint]] = []
        // A cross on each goal already marked, so the first tap stays visible while turning.
        for ray in calibrationStep.marking ? calibrationRays : [] {
            guard let ground = PitchCalibration.ground(ray),
                  let p = pose.project(PitchCalibration.direction(to: ground)) else { continue }
            let r = 0.018
            lines.append([CGPoint(x: p.x - r, y: p.y - r), CGPoint(x: p.x + r, y: p.y + r)])
            lines.append([CGPoint(x: p.x - r, y: p.y + r), CGPoint(x: p.x + r, y: p.y - r)])
        }
        // Hoop found by the model: a circle around it until OK.
        if let hoop = proposedHoop, let p = pose.project(hoop) {
            let r = 0.035
            lines.append((0...24).map { k in
                let a = Double(k) / 24 * 2 * Double.pi
                return CGPoint(x: p.x + r * cos(a), y: p.y + r * sin(a) * pose.width / pose.height)
            })
        }
        guard let pitch = pendingCalibration ?? pitchCalibration else { pitchLines = lines; return }
        if pitchLinesTask == nil { startPitchLines() }
        // The markings draw themselves over 1.5 s after the second tap.
        let reveal = pitchRevealStart.map { min(1, (ProcessInfo.processInfo.systemUptime - $0) / 1.5) } ?? 1
        for full in (session?.isBasketball == true ? pitch.courtMarkings() : pitch.markings()) {
            let polyline = reveal >= 1 ? full : Array(full.prefix(max(2, Int(ceil(Double(full.count) * reveal)))))
            var current: [CGPoint] = []
            for (a, b) in zip(polyline, polyline.dropFirst()) {
                for k in 0..<16 {
                    let t = Double(k) / 16
                    let ground = a * (1 - t) + b * t
                    if let p = pose.project(PitchCalibration.direction(to: ground)), abs(p.x - 0.5) < 3, abs(p.y - 0.5) < 3 {
                        current.append(CGPoint(x: p.x, y: p.y))
                    } else if current.count > 1 { lines.append(current); current = [] } else { current = [] }
                }
            }
            if let last = polyline.last, let p = pose.project(PitchCalibration.direction(to: last)) {
                current.append(CGPoint(x: p.x, y: p.y))
            }
            if current.count > 1 { lines.append(current) }
        }
        pitchLines = lines
    }

    /// Tall bodies cut by the bottom of the image stand next to the camera (substitutes, spectators):
    /// on 18 Nov 2026 they pulled the players target away from the play, with or without a pitch.
    func peopleInPlay(_ snapshot: HybridPeopleSnapshot?) -> HybridPeopleSnapshot? {
        guard var snapshot else { return nil }
        snapshot.people.removeAll(where: \.isCutOffNearCamera)
        return snapshot
    }

    /// People whose feet fall outside the calibrated pitch (spectators, substitutes, the next pitch)
    /// are removed before the hybrid policy. Ankles are used when the pose found them.
    func peopleOnPitch(_ snapshot: HybridPeopleSnapshot?) -> HybridPeopleSnapshot? {
        guard let pitch = pitchCalibration, !pitchFilterSuspended, var snapshot,
              let pose = cameraPose(at: snapshot.timestamp) else { return snapshot }
        let before = snapshot.people.count
        let basketball = session?.isBasketball == true
        snapshot.people = snapshot.people.filter { person in
            let ankles = person.joints.count == 17 ? [person.joints[15], person.joints[16]].filter { $0.confidence >= 0.4 && $0.point.finite } : []
            let foot = ankles.isEmpty ? person.foot : ankles.map(\.point).reduce(.zero, +) / Double(ankles.count)
            // Basketball: hoops are 1.575 m inside the baseline, so the length margin covers the baseline
            // (14 m) plus about 0.9 m; about 0.75 m beyond each sideline. Bench players are left out.
            return basketball ? pitch.containsFoot(pose.ray(foot), lengthMargin: 0.2, widthMargin: 0.1) : pitch.containsFoot(pose.ray(foot))
        }
        pitchFilterCounts.kept += snapshot.people.count
        pitchFilterCounts.removed += before - snapshot.people.count
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPitchFilterLog >= 5 {
            lastPitchFilterLog = now
            if pitchFilterCounts.kept + pitchFilterCounts.removed > 0 {
                appendLog("Pitch: \(pitchFilterCounts.removed) person detection(s) off the pitch ignored, \(pitchFilterCounts.kept) kept (5 s).")
                recordingWriter?.append("pitchFilter", at: snapshot.timestamp,
                    value: ["kept": pitchFilterCounts.kept, "removed": pitchFilterCounts.removed])
            }
            // Safety net: two windows in a row keeping under 10 % of many detections mean a wrong pitch
            // (badly placed, or turned after a restart), not an empty one. Following needs the players.
            let total = pitchFilterCounts.kept + pitchFilterCounts.removed
            nearlyEmptyPitchWindows = total >= 60 && pitchFilterCounts.kept * 10 < total ? nearlyEmptyPitchWindows + 1 : 0
            if nearlyEmptyPitchWindows >= 2 {
                pitchFilterSuspended = true
                pitchNotice = session?.isBasketball == true ? "Court lines ignored: they removed nearly every player. Redo or clear them." : "Pitch ignored: it removed nearly every player. Redo or clear it."
                appendLog("Pitch ignored: under 10 % of people kept for 10 s; filter suspended.")
            }
            pitchFilterCounts = (0, 0)
        }
        return snapshot
    }

    /// Ball candidates whose contact point is behind the camera's own touchline (spare balls by the
    /// bench, a warm-up at the side) are dropped. Elsewhere an airborne ball may project off the pitch,
    /// so nothing else is filtered.
    func ballsOnPitch(_ candidates: [BallCandidate], at time: Double) -> [BallCandidate] {
        guard let pitch = pitchCalibration, !pitchFilterSuspended, !candidates.isEmpty,
              let pose = cameraPose(at: time) else { return candidates }
        return candidates.filter { !pitch.isBehindNearTouchline(pose.ray(HybridVector($0.x, $0.y + $0.height / 2))) }
    }

    /// No pan beyond either goal (plus 4°). Turning left raises the azimuth; a left command is −yawSign.
    func calibratedYaw(_ yaw: Double) -> Double {
        guard let pitch = pitchCalibration, !pitchFilterSuspended, pitch.goalsInOrder, let axis = attitude.axis() else { return yaw }
        let margin = 4 * Double.pi / 180
        let yawSign = invertYaw ? -1.0 : 1.0
        let azimuthRate = -yawSign * yaw
        let limited = AngleLimits.clamp(velocity: azimuthRate, position: pitch.relativeAzimuth(axis.azimuth),
                                        lower: pitch.relativeAzimuth(pitch.rightAzimuth) - margin,
                                        upper: pitch.relativeAzimuth(pitch.leftAzimuth) + margin)
        return -yawSign * limited
    }
}

/// The session journal on disk (Documents/Logs, ten most recent launches), also when not filming.
@MainActor
final class JournalFile {
    private var handle: FileHandle?
    private let clock: DateFormatter

    init() {
        clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss.SSS"
        let manager = FileManager.default
        guard let documents = try? manager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        else { return }
        let directory = documents.appendingPathComponent("Logs", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = ((try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for file in old.dropFirst(9) { try? manager.removeItem(at: file) }
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US_POSIX")
        name.dateFormat = "yyyyMMdd-HHmmss"
        let url = directory.appendingPathComponent("journal-\(name.string(from: Date())).txt")
        manager.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    func write(_ message: String) {
        try? handle?.write(contentsOf: Data((clock.string(from: Date()) + " " + message + "\n").utf8))
    }
}
