import CoreGraphics
import Foundation
import Observation
import OpenScreensCore
import RFBProtocol
import RFBTransport
import rootshellVNC

/// One connection to a remote computer.
///
/// `RemoteSession` sits between the interface and the engine. It decides when
/// to ask for credentials, turns a computer's settings into an engine
/// configuration, and is the single place input passes through on its way to
/// the remote computer — which is what lets "observe only" be absolute.
@Observable
public final class RemoteSession: Identifiable {

    public enum Phase: Equatable {
        case idle
        case connecting
        case awaitingCredentials(CredentialPrompt)
        /// A server presented a key or a certificate the user has to vouch
        /// for: the SSH server of a tunnel, or the computer itself.
        case awaitingHostKey(HostKeyPrompt)
        case connected
        case reconnecting(attempt: Int)
        case failed(String)
        case ended
    }

    public struct CredentialPrompt: Equatable {
        public enum Purpose: Equatable, Sendable {
            /// Signing in to the computer's screen sharing.
            case screenSharing
            /// Signing in to the SSH server the connection is tunnelled through.
            case secureTunnel
        }

        public var purpose: Purpose = .screenSharing
        /// Why the user is being asked, when a previous attempt was rejected.
        public var message: String?
        public var username: String
        public var asksForUsername: Bool
    }

    /// What a server proves its identity with, put to the user before the
    /// connection goes on.
    public struct HostKeyPrompt: Equatable {
        public enum Subject: Equatable, Sendable {
            /// The key of the SSH server a connection is tunnelled through.
            case sshServer
            /// The certificate a computer protects its screen sharing with.
            case certificate
            /// The key a computer's screen sharing signs in with.
            case serverKey
        }

        public var subject: Subject = .sshServer
        public var host: String
        public var port: Int
        /// The key's algorithm, such as `ssh-ed25519`.
        public var keyType: String
        public var fingerprint: String
        /// The fingerprint on record, when the server presented a different
        /// key from the one trusted before. `nil` for a server not seen yet.
        public var expectedFingerprint: String?

        public var keyHasChanged: Bool { expectedFingerprint != nil }
    }

    public let id = UUID()
    public private(set) var computer: Computer
    /// Whether ``computer`` is in the library. Quick connections are not until
    /// the user chooses to keep them.
    public private(set) var isSaved: Bool
    /// Whether settings changed during the session are written back to the
    /// library. False for sessions opened with one-off overrides.
    @ObservationIgnored private let persistsSettings: Bool

    /// The engine session. Canvases read its layers and frames directly.
    public let engine: VNCSession
    public let clipboard: VNCClipboardSynchronizer

    /// Zoom and pan state, shared between the canvas and the toolbar.
    public var viewport = Viewport()

    #if os(iOS)
    /// Connects this session's SwiftUI chrome with its UIKit canvas.
    public let canvasBridge = CanvasBridge()
    #endif

    /// Modifier keys latched from the toolbar, applied to the next key.
    public var latchedModifiers: KeyModifiers = []
    /// Latched modifiers stay down until tapped again instead of releasing
    /// after one key.
    public var modifiersAreLocked = false

    public private(set) var statistics: SessionStatistics?
    public private(set) var connectedAt: Date?

    /// Incremented to ask the canvas to take keyboard focus back, for example
    /// after a sheet that was typing into a local field has closed.
    public private(set) var focusRequests = 0

    public func requestKeyboardFocus() {
        focusRequests += 1
    }

    /// The mode the user asked for, kept so a session that fell back to
    /// Standard can say so.
    public private(set) var requestedQuality: QualityMode

    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let credentials: CredentialStore
    @ObservationIgnored private let appSettings: AppSettings
    @ObservationIgnored private let sshKeys: SSHKeyStore
    @ObservationIgnored private let knownHosts: KnownHostsStore
    @ObservationIgnored private let trustedServers: KnownHostsStore
    @ObservationIgnored private let previews: PreviewStore
    /// Why an attempt ended, when it ended over the computer's certificate
    /// or key and not over a password.
    @ObservationIgnored private var identityFailure: String?
    /// Whether the user was asked about the computer's certificate or key
    /// during the attempt under way, and agreed to it.
    @ObservationIgnored private var identityWasJustTrusted = false
    /// What to sign in with again, when the attempt ended while the user
    /// was still being asked about the computer's certificate or key.
    @ObservationIgnored private var attemptEndedWhileAsking: (username: String?, password: String, remember: Bool)?

    private var credentialPrompt: CredentialPrompt?
    private var hostKeyPrompt: HostKeyPrompt?
    private var failureMessage: String?
    public private(set) var credentialSaveError: String?
    /// Set while a magic packet is on its way and the computer is given time
    /// to wake.
    public private(set) var isWaking = false
    private var hasEnded = false
    private var isStarting = false

    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var connectAttempt = 0
    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCredentials: (username: String?, password: String, remember: Bool)?
    @ObservationIgnored private var initialPassword: String?
    @ObservationIgnored private var successfulCredentials: (screenSharing: String?, ssh: String?)?
    /// What the user typed when asked to sign in to the SSH server.
    @ObservationIgnored private var enteredTunnelCredentials: (username: String, password: String, remember: Bool)?
    @ObservationIgnored private var hostKeyAnswer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var lastViewSize: CGSize = .zero
    /// Whether two displays are shown beside or above each other. Follows
    /// the shape of the view, and so what size was asked for each.
    private var displayAxis: DisplayArrangement.Axis = .sideBySide
    @ObservationIgnored private var lastDisplayScale: CGFloat = 2
    /// Checks, a while after a desktop size was asked for, that the Mac made
    /// a desktop of that size.
    @ObservationIgnored private var desktopSizeCheck: Task<Void, Never>?
    /// What the check under way, or the last one, was about.
    @ObservationIgnored private var checkedDesktopRequest: DesktopRequest?
    /// The size a VNC server's desktop had when this session first reached
    /// it, to put it back to when the user stops fitting it to the view.
    @ObservationIgnored private var desktopSizeAtConnect: CGSize?

    private struct DesktopRequest: Equatable {
        var room: CGSize
        var minimum: CGSize
    }
    /// Macs that answered a desktop sized for a small screen with one of
    /// their own choosing. For as long as the app runs they are asked for
    /// the size every Mac gives.
    @ObservationIgnored private static var refusesSmallDesktops: Set<Computer.ID> = []
    @ObservationIgnored private var didRunConnectActions = false
    @ObservationIgnored private var lastStatisticsSample: (pictures: [[UInt32: UInt64]], updates: UInt64, date: Date)?
    @ObservationIgnored private lazy var pointerHandler = TouchInputHandler(
        sendPointerEvent: { [weak self] mask, x, y in
            self?.engine.sendPointerEvent(buttonMask: mask, x: x, y: y)
        },
        sendScrollEvent: { [weak self] event in
            self?.engine.sendScrollEvent(event)
        },
        sendGestureEvent: { [weak self] event in
            self?.engine.sendGestureEvent(event)
        })

    public init(
        computer: Computer,
        isSaved: Bool,
        persistsSettings: Bool = true,
        library: LibraryStore,
        credentials: CredentialStore,
        settings: AppSettings,
        initialPassword: String? = nil,
        sshKeys: SSHKeyStore = SSHKeyStore(storage: InMemorySecretStorage()),
        knownHosts: KnownHostsStore = KnownHostsStore(fileURL: nil),
        trustedServers: KnownHostsStore = .screenSharingServers(fileURL: nil),
        previews: PreviewStore = PreviewStore(directory: nil)
    ) {
        self.computer = computer
        self.isSaved = isSaved
        self.persistsSettings = persistsSettings
        self.library = library
        self.credentials = credentials
        self.initialPassword = initialPassword
        self.appSettings = settings
        self.sshKeys = sshKeys
        self.knownHosts = knownHosts
        self.trustedServers = trustedServers
        self.previews = previews
        self.requestedQuality = computer.settings.quality
        let engine = VNCSession(configuration: Self.configuration(for: computer))
        self.engine = engine
        self.clipboard = VNCClipboardSynchronizer(session: engine)
        self.viewport.scaling = computer.settings.scaling
        observeEngine()
    }

    isolated deinit {
        connectTask?.cancel()
        observationTask?.cancel()
        statisticsTask?.cancel()
        desktopSizeCheck?.cancel()
    }

    // MARK: - State

    public var settings: ConnectionSettings { computer.settings }

    public var phase: Phase {
        if let hostKeyPrompt { return .awaitingHostKey(hostKeyPrompt) }
        if let credentialPrompt { return .awaitingCredentials(credentialPrompt) }
        if hasEnded { return .ended }
        switch engine.connectionState {
        case .idle:
            if let failureMessage { return .failed(failureMessage) }
            return isStarting ? .connecting : .idle
        case .connecting:
            return .connecting
        case .connected:
            return .connected
        case .reconnecting(let attempt, _):
            return .reconnecting(attempt: attempt)
        case .disconnecting, .disconnected:
            if let failureMessage { return .failed(failureMessage) }
            if isStarting { return .connecting }
            if engine.endedByRemoteUser {
                // Shown as a failure so the way back in is a deliberate one.
                return .failed("The session was ended from the other computer.")
            }
            return .ended
        case .failed(let message):
            // The engine still shows how the last attempt ended while the
            // next one is getting under way.
            if isStarting { return .connecting }
            return .failed(failureMessage ?? message)
        }
    }

    public var isConnected: Bool { engine.connectionState.isConnected }

    #if os(iOS)
    /// Updates connection recovery and presentation for this session's scene.
    public func updateScenePhase(_ phase: VNCScenePhase) {
        engine.updateScenePhase(phase)
    }
    #endif

    /// What the connection is doing right now, for the connecting overlay.
    public var progressDescription: String? {
        engine.connectionPhaseDescription
    }

    /// The mode the connection is actually running in.
    public var activeQuality: QualityMode {
        if engine.isHighPerformanceMode { return .highPerformance }
        switch engine.configuration.videoQualityMode {
        case .adaptive:
            // Asked for High Performance but the stream is not up (yet).
            return isConnected ? .standard : .highPerformance
        case .standard: return .standard
        case .fullQuality: return .fullQuality
        }
    }

    /// Why the session is not running in the mode that was asked for.
    public var fallbackReason: String? {
        if computer.ssh.isEnabled, requestedQuality == .highPerformance {
            // Its picture travels over UDP, which a tunnel does not carry.
            return "High Performance is not available through an SSH tunnel."
        }
        return engine.highPerformanceFallbackReason
    }

    /// Size of the remote screen being shown, in remote pixels.
    public var remoteSize: CGSize {
        engine.presentedFramebufferSize
    }

    /// How the displays being shown are laid out in the picture. One display
    /// is the picture; two virtual ones sit beside each other or, in a tall
    /// view, one above the other.
    public var arrangement: DisplayArrangement {
        let regions = engine.isHighPerformanceMode ? engine.presentedVideoDisplayRegions : []
        guard regions.count >= 2 else { return DisplayArrangement(size: remoteSize) }
        return DisplayArrangement(remote: regions, axis: displayAxis)
    }

    /// Remote pixels to a point of the remote desktop.
    public var remotePixelsPerPoint: CGFloat {
        // A desktop made to fit the view is always 2×. Any other is judged
        // by its width: a Retina-class display has at least this many pixels.
        if engine.isHighPerformanceMode, engine.configuration.displaySizingMode == .matchClient {
            return 2
        }
        return (arrangement.remote.first?.width ?? remoteSize.width) >= 2400 ? 2 : 1
    }

    /// Top-left of the shown screen inside the server's whole desktop.
    public var remoteOrigin: CGPoint {
        engine.presentedFramebufferRegion?.origin ?? .zero
    }

    /// Whether this server explicitly negotiated Apple's native digitizer
    /// input message. False means `.touch` uses the existing gesture fallback.
    public var supportsNativeTouchInput: Bool {
        engine.supportsNativeTouchInput && !settings.observeOnly
    }

    /// Whether the active session negotiated a client-sized remote display.
    /// The engine's existing resize path also checks the selected display and
    /// server capabilities before sending a resolution request.
    public var supportsKeyboardDisplayResize: Bool {
        settings.resolution == .matchWindow
            && engine.configuration.displaySizingMode == .matchClient
            && isConnected
    }

    public var modifierConvention: ModifierConvention {
        if engine.serverUsesAppleModifierConvention {
            return .apple
        }
        return ModifierConvention(
            optionIsMeta: false,
            swapsCommandAndControl: settings.swapCommandAndControl && !computer.kind.isApple)
    }

    public var canSendInput: Bool {
        isConnected && !settings.observeOnly
    }

    /// Whether gestures should be acknowledged with haptic taps.
    public var hapticsEnabled: Bool { appSettings.hapticFeedback }

    // MARK: - Connecting

    /// Starts connecting, asking for credentials first when none are saved.
    public func start() {
        guard !hasEnded, engine.connectionState.canConnect, connectTask == nil else { return }
        failureMessage = nil
        let username = computer.username?.trimmingCharacters(in: .whitespaces) ?? ""
        let saved: String?
        if let initialPassword {
            saved = initialPassword
        } else {
            do {
                saved = try credentials.readPassword(for: computer.id)
            } catch {
                credentialPrompt = CredentialPrompt(
                    message: credentialReadMessage(for: error),
                    username: username,
                    asksForUsername: computer.kind.isApple)
                return
            }
        }
        initialPassword = nil

        // A Mac always signs in with an account, so there is no point dialing
        // without one. Other servers may accept a connection with no password.
        if computer.kind.isApple, username.isEmpty || saved == nil {
            credentialPrompt = CredentialPrompt(
                message: nil, username: username, asksForUsername: true)
            return
        }
        connect(username: username.isEmpty ? nil : username, password: saved ?? "", remember: false)
    }

    /// Continues after the user has answered a credential prompt.
    public func submitCredentials(username: String, password: String, remember: Bool) {
        let trimmed = username.trimmingCharacters(in: .whitespaces)
        guard let prompt = credentialPrompt else { return }
        credentialPrompt = nil
        switch prompt.purpose {
        case .screenSharing:
            connect(username: trimmed.isEmpty ? nil : trimmed, password: password, remember: remember)
        case .secureTunnel:
            enteredTunnelCredentials = (trimmed.isEmpty ? prompt.username : trimmed, password, remember)
            if let pending = pendingCredentials {
                connect(username: pending.username, password: pending.password, remember: pending.remember)
            } else {
                start()
            }
        }
    }

    public func cancelCredentials() {
        credentialPrompt = nil
        end()
    }

    private func connect(username: String?, password: String, remember: Bool) {
        connectTask?.cancel()
        failureMessage = nil
        identityFailure = nil
        identityWasJustTrusted = false
        attemptEndedWhileAsking = nil
        didRunConnectActions = false
        pendingCredentials = (username, password, remember)

        var configuration = sessionConfiguration()
        let tunnelFailure = TunnelFailure()
        if computer.ssh.isEnabled {
            switch tunnelIdentity(screenSharingUsername: username, screenSharingPassword: password) {
            case .ready(let user, let credential):
                configuration.transportProvider = tunnelProvider(
                    username: user, credential: credential, failure: tunnelFailure)
            case .needsSignIn(let user):
                credentialPrompt = CredentialPrompt(
                    purpose: .secureTunnel, message: nil,
                    username: user, asksForUsername: computer.ssh.username.isEmpty)
                return
            case .missingKey:
                failureMessage = "The SSH key chosen for this computer is not on this device. Choose another key, or a password, in the computer's settings."
                return
            case .unreadableKey(let reason):
                failureMessage = "The SSH key chosen for this computer could not be read from the keychain. \(reason)"
                return
            case .unreadablePassword(let user, let reason):
                credentialPrompt = CredentialPrompt(
                    purpose: .secureTunnel,
                    message: "The saved SSH password could not be read from Apple Keychain. \(reason)",
                    username: user,
                    asksForUsername: computer.ssh.username.isEmpty)
                return
            }
        }

        isStarting = true
        engine.configuration = configuration
        requestDisplaySize()
        let request = VNCCredentials(
            host: computer.host,
            port: UInt16(clamping: computer.port),
            password: password,
            username: username)

        connectAttempt += 1
        let attempt = connectAttempt
        connectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                // A prompt answered at once starts the next attempt before
                // this one has finished unwinding; leave its state alone.
                if self.connectAttempt == attempt {
                    self.isStarting = false
                    self.connectTask = nil
                }
            }
            do {
                if self.engine.connectionState == .disconnecting {
                    try await Task.sleep(for: .milliseconds(150))
                }
                try await self.engine.connect(credentials: request)
            } catch is CancellationError {
                return
            } catch VNCError.authenticationFailed(let reason) {
                if self.connectsAgainAfterTrusting(username: username, password: password, remember: remember) {
                    return
                }
                self.pendingCredentials = nil
                if let identityFailure = self.identityFailure {
                    // Asking for the password again would not help.
                    self.failureMessage = identityFailure
                } else if reason == VNCProtocolError.serverIdentityMissingReason {
                    self.failureMessage = "\(self.computer.host) protected its connections with a certificate or key before, and is not offering to now. Someone may be intercepting the connection, or its VNC server was set up again. If you know why, forget the computer under SSH Keys in Settings and connect again."
                } else if reason.hasPrefix("TLS handshake failed") {
                    self.failureMessage = "A protected connection to the computer could not be set up. \(reason)"
                } else {
                    let needsUsername = reason == VNCProtocolError.usernameRequiredReason
                    self.credentialPrompt = CredentialPrompt(
                        message: needsUsername ? nil : Self.authenticationMessage(reason),
                        username: username ?? "",
                        asksForUsername: self.computer.kind.isApple || username != nil || needsUsername)
                }
            } catch {
                if let tunnelError = tunnelFailure.take() {
                    self.tunnelFailed(tunnelError)
                } else if self.connectsAgainAfterTrusting(
                    username: username, password: password, remember: remember) {
                    return
                } else {
                    self.pendingCredentials = nil
                    // A certificate that was turned down ends the TLS
                    // handshake, which reports it in its own words.
                    self.failureMessage = self.identityFailure ?? Self.describe(error)
                }
            }
        }
    }

    // MARK: - Secure tunnel

    private enum TunnelIdentity {
        case ready(username: String, credential: SSHCredential)
        case needsSignIn(username: String)
        case missingKey
        /// The key may be there, but the keychain would not give it up.
        case unreadableKey(String)
        case unreadablePassword(username: String, reason: String)
    }

    /// Who to be on the SSH server.
    ///
    /// A tunnel to the computer itself is, on a Mac, a sign-in to the same
    /// account as screen sharing, so unless the user set SSH up differently
    /// the same name and password are tried before asking again.
    private func tunnelIdentity(
        screenSharingUsername: String?, screenSharingPassword: String
    ) -> TunnelIdentity {
        let ssh = computer.ssh
        let configured = ssh.username.trimmingCharacters(in: .whitespaces)
        let username = enteredTunnelCredentials?.username
            ?? (configured.isEmpty ? screenSharingUsername ?? "" : configured)

        switch ssh.authentication {
        case .key:
            guard let keyID = ssh.keyID else { return .missingKey }
            let key: SSHPrivateKey?
            do {
                key = try sshKeys.privateKey(for: keyID)
            } catch {
                return .unreadableKey(error.localizedDescription)
            }
            guard let key else { return .missingKey }
            return username.isEmpty ? .needsSignIn(username: "") : .ready(username: username, credential: .key(key))
        case .password:
            let tunnelsToItself = ssh.host.trimmingCharacters(in: .whitespaces).isEmpty
            let savedPassword: String?
            if enteredTunnelCredentials != nil {
                savedPassword = nil
            } else {
                do {
                    savedPassword = try credentials.readPassword(for: computer.id, kind: .ssh)
                } catch {
                    return .unreadablePassword(
                        username: username,
                        reason: error.localizedDescription)
                }
            }
            let password = enteredTunnelCredentials?.password
                ?? savedPassword
                ?? (tunnelsToItself && !screenSharingPassword.isEmpty ? screenSharingPassword : nil)
            guard let password, !username.isEmpty else {
                return .needsSignIn(username: username)
            }
            return .ready(username: username, credential: .password(password))
        }
    }

    private func tunnelProvider(
        username: String, credential: SSHCredential, failure: TunnelFailure
    ) -> VNCTransportProvider {
        let factory = SSHTunnelFactory(
            sshHost: computer.ssh.host.trimmingCharacters(in: .whitespaces),
            sshPort: computer.ssh.port,
            username: username,
            credential: credential,
            knownHosts: knownHosts,
            hostKeyPolicy: { [weak self] challenge in
                await self?.decide(challenge) ?? false
            })
        return { host, port in
            do {
                return try await factory.makeConnection(toHost: host, port: port)
            } catch {
                // The engine reports any transport failure the same way;
                // keep the SSH error so the session can respond to it.
                failure.record(error)
                throw error
            }
        }
    }

    // MARK: - The computer's own certificate or key

    /// The engine's configuration for this computer, with the questions the
    /// engine has for the user routed to this session.
    private func sessionConfiguration() -> VNCConfiguration {
        var configuration = Self.configuration(for: computer)
        configuration.certificateValidationHandler = { [weak self] request in
            guard let self, let certificate = request.certificateChainDER.first else { return .reject }
            return await self.decide(
                identity: ServerIdentity.certificate(der: certificate), subject: .certificate,
                host: request.host, port: Int(request.port))
        }
        configuration.serverKeyValidationHandler = { [weak self] request in
            guard let self else { return .reject }
            return await self.decide(
                identity: ServerIdentity.serverKey(signature: request.signature, sha256: request.sha256),
                subject: .serverKey, host: request.host, port: Int(request.port))
        }
        // A computer known by a certificate or key has to go on presenting
        // one. If what answers in its place offers a sign-in without, the
        // password stays here. Inside an SSH tunnel it is the SSH server's
        // key that says who is at the other end.
        configuration.requiresServerIdentity = !computer.ssh.isEnabled && isKnownByItsIdentity
        return configuration
    }

    /// Whether a certificate or key is on record for this computer.
    private var isKnownByItsIdentity: Bool {
        let nothing = SSHHostKey(type: "", fingerprint: "")
        if case .mismatch = trustedServers.check(host: computer.host, port: computer.port, key: nothing) {
            return true
        }
        return false
    }

    /// Decides about a certificate or a key that nobody has signed: one on
    /// record goes through, and anything else is the user's to judge.
    private func decide(
        identity: SSHHostKey, subject: HostKeyPrompt.Subject, host: String, port: Int
    ) async -> VNCCertificateValidationResult {
        let challenge = ServerIdentity.challenge(
            host: host, port: port, identity: identity, in: trustedServers)
        if case .storeUnreadable(let reason) = challenge.verdict {
            identityFailure = "\(reason) \(Self.trustedComputersAdvice)"
            return .reject
        }
        guard await decide(challenge, subject: subject) else {
            let presented = subject == .certificate ? "certificate" : "key"
            identityFailure = "The connection was stopped because the computer's \(presented) was not trusted."
            if attemptEndedWhileAsking != nil {
                // Nothing is left of the attempt to say so.
                attemptEndedWhileAsking = nil
                pendingCredentials = nil
                failureMessage = identityFailure
            }
            return .reject
        }
        if challenge.verdict != .trusted {
            identityWasJustTrusted = true
        }
        if !computer.ssh.isEnabled {
            // From now on, and so in this session too: a reconnection the
            // engine makes by itself is held to the same.
            engine.configuration.requiresServerIdentity = true
        }
        if let ended = attemptEndedWhileAsking {
            // The server had stopped waiting before the answer came. The
            // answer is on record, so this attempt has nothing to ask.
            connect(username: ended.username, password: ended.password, remember: ended.remember)
        }
        return .acceptAndStore
    }

    /// Keeps an attempt that failed over the time a fingerprint takes to
    /// check from being reported as a failure.
    ///
    /// A server only waits so long for a sign-in to go on (x11vnc gives a
    /// TLS handshake twenty seconds) and checking a fingerprint against
    /// the one on the other computer can take longer. If the user has
    /// agreed by now, the answer is on record and the attempt is made
    /// again, with nothing left to ask. If they are still looking, it is
    /// made again when they agree. Either way it is made once: an attempt
    /// that asked nothing and failed has failed for a reason of its own.
    private func connectsAgainAfterTrusting(username: String?, password: String, remember: Bool) -> Bool {
        guard !hasEnded else { return false }
        if let hostKeyPrompt, hostKeyPrompt.subject != .sshServer {
            attemptEndedWhileAsking = (username, password, remember)
            return true
        }
        guard identityWasJustTrusted else { return false }
        connect(username: username, password: password, remember: remember)
        return true
    }

    /// Asks the user about a host key that is not simply the one on record.
    private func decide(
        _ challenge: SSHHostKeyChallenge, subject: HostKeyPrompt.Subject = .sshServer
    ) async -> Bool {
        let expected: String?
        switch challenge.verdict {
        case .trusted:
            return true
        case .unknown:
            expected = nil
        case .mismatch(let onRecord, _):
            expected = onRecord
        case .storeUnreadable:
            // Without the record there is no telling a server met for the
            // first time from one whose key has changed, and the user would
            // be asked the wrong question. The attempt ends, saying why.
            return false
        }
        guard !hasEnded else { return false }
        let prompt = HostKeyPrompt(
            subject: subject,
            host: challenge.host, port: challenge.port,
            keyType: challenge.keyType, fingerprint: challenge.fingerprint,
            expectedFingerprint: expected)
        let accepted = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                hostKeyAnswer?.resume(returning: false)
                hostKeyAnswer = continuation
                hostKeyPrompt = prompt
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.answerHostKey(trust: false)
            }
        }
        guard accepted else { return false }
        do {
            // The key goes on record, in place of an old one if the user was
            // shown one, unless the record has changed since they were
            // asked. What they agreed to is then no longer the question.
            return try challenge.trust() == .trusted
        } catch {
            // It could not be saved. The answer stands for this connection,
            // and the user is asked again at the next.
            return true
        }
    }

    /// What can be done when the list of trusted servers cannot be read.
    /// Shown after the reason, here and in the file browser.
    static let trustedServersAdvice = "You can start a new list under SSH Keys in Settings."
    /// The same for the list of computers trusted by a certificate or key.
    static let trustedComputersAdvice = "You can start a new list of trusted computers under SSH Keys in Settings."

    /// Continues, or stops, after the user has looked at a host key.
    public func answerHostKey(trust: Bool) {
        hostKeyPrompt = nil
        hostKeyAnswer?.resume(returning: trust)
        hostKeyAnswer = nil
    }

    private func tunnelFailed(_ error: any Error) {
        guard let error = error as? SSHError else {
            pendingCredentials = nil
            failureMessage = error.localizedDescription
            return
        }
        switch error {
        case .authenticationFailed where computer.ssh.authentication == .password:
            let previous = enteredTunnelCredentials?.username
                ?? computer.ssh.username.trimmingCharacters(in: .whitespaces)
            enteredTunnelCredentials = nil
            credentialPrompt = CredentialPrompt(
                purpose: .secureTunnel,
                message: "The SSH server did not accept that user name and password.",
                username: previous.isEmpty ? pendingCredentials?.username ?? "" : previous,
                asksForUsername: true)
        case .hostKeyRejected:
            pendingCredentials = nil
            failureMessage = "The connection was stopped because the SSH server's key was not trusted."
        case .knownHostsUnreadable:
            pendingCredentials = nil
            failureMessage = "\(error.localizedDescription) \(Self.trustedServersAdvice)"
        default:
            pendingCredentials = nil
            failureMessage = error.localizedDescription
        }
    }

    // MARK: - Waking

    /// The address to wake the computer at, when one is saved and valid.
    private var wakeAddress: MACAddress? {
        computer.macAddress.flatMap { MACAddress($0) }
    }

    /// Waking needs a broadcast on the local network, which iOS only allows
    /// an app that Apple has granted the multicast entitlement.
    public var canWake: Bool {
        #if os(macOS)
        wakeAddress != nil
        #else
        false
        #endif
    }

    /// Sends the computer a Wake-on-LAN packet, gives it a moment to come
    /// up, and tries the connection again.
    public func wakeAndRetry() {
        guard let address = wakeAddress, !isWaking, !hasEnded else { return }
        isWaking = true
        Task { [weak self] in
            do {
                try await WakeOnLAN.wake(address)
                // A sleeping Mac answers within a few seconds of the packet.
                try await Task.sleep(for: .seconds(6))
            } catch {
                self?.failureMessage = "The wake signal could not be sent: \(error.localizedDescription)"
                self?.isWaking = false
                return
            }
            guard let self else { return }
            self.isWaking = false
            self.retry()
        }
    }

    /// Tries again after a failure, reusing the last credentials.
    public func retry() {
        guard !hasEnded else { return }
        failureMessage = nil
        if engine.connectionState.canConnect, connectTask == nil {
            if case .failed = engine.connectionState, pendingCredentials == nil {
                engine.retryConnection()
            } else {
                start()
            }
        }
    }

    /// Closes the connection. The session cannot be reused afterwards.
    public func end() {
        guard !hasEnded else { return }
        for id in Array(scopedFiles.keys) {
            releaseSentFiles(of: id)
        }
        var lock: (press: [KeyTransition], release: [KeyTransition])?
        if isConnected {
            savePreviewIfWanted()
            // Nothing may stay held on the other side.
            releaseHardwareKeys()
            if settings.lockOnDisconnect, canSendInput, computer.kind.isApple {
                lock = combination(keysym: Keysym.character("q"), modifiers: [.control, .command])
            }
        }
        hasEnded = true
        answerHostKey(trust: false)
        connectTask?.cancel()
        statisticsTask?.cancel()
        statisticsTask = nil
        clipboard.invalidate()

        guard let lock else {
            engine.disconnect()
            return
        }
        // Control-Command-Q locks a Mac. The keys are queued behind whatever
        // else is on its way out, so the connection is kept just long enough
        // for the Mac to see the shortcut pressed and let go.
        emit(lock.press)
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            self.emit(lock.release)
            try? await Task.sleep(for: .milliseconds(350))
            self.engine.disconnect()
        }
    }

    private func observeEngine() {
        observationTask = Task { [weak self] in
            guard let engine = self?.engine else { return }
            for await state in Observations({ engine.connectionState }) {
                guard let self else { return }
                self.engineStateChanged(state)
            }
        }
    }

    private func engineStateChanged(_ state: VNCConnectionState) {
        switch state {
        case .connected:
            guard !didRunConnectActions else { return }
            didRunConnectActions = true
            didConnect()
        case .failed, .disconnected:
            lastStatisticsSample = nil
            statistics = nil
        default:
            break
        }
    }

    private func didConnect() {
        connectedAt = .now
        var screenSharingPassword: String?
        var sshPassword: String?
        if desktopSizeAtConnect == nil, remoteSize.width > 0 {
            desktopSizeAtConnect = remoteSize
        }
        if let pending = pendingCredentials {
            pendingCredentials = nil
            if pending.username != computer.username {
                computer.username = pending.username
                if isSaved { library.update(computer.id) { $0.username = pending.username } }
            }
            if pending.remember, isSaved {
                do {
                    try credentials.setPassword(pending.password, for: computer.id)
                } catch {
                    screenSharingPassword = pending.password
                    credentialSaveError = credentialSaveMessage(for: error)
                }
            } else if !isSaved, !pending.password.isEmpty {
                screenSharingPassword = pending.password
            }
        }
        if let entered = enteredTunnelCredentials, entered.remember, isSaved {
            do {
                try credentials.setPassword(entered.password, for: computer.id, kind: .ssh)
            } catch {
                sshPassword = entered.password
                credentialSaveError = credentialSaveMessage(for: error)
            }
            if computer.ssh.username != entered.username, entered.username != computer.username {
                computer.ssh.username = entered.username
                library.update(computer.id) { $0.ssh.username = entered.username }
            }
        } else if let entered = enteredTunnelCredentials, !isSaved, !entered.password.isEmpty {
            sshPassword = entered.password
        }
        enteredTunnelCredentials = nil
        successfulCredentials = (screenSharingPassword, sshPassword)
        if isSaved {
            library.markConnected(computer.id)
        }
        clipboard.sharedClipboardEnabled = settings.sharedClipboard && !settings.observeOnly
        if settings.curtainOnConnect {
            Task { [weak self] in
                // Curtain support is announced a moment after the handshake.
                for _ in 0..<20 {
                    guard let self, self.isConnected else { return }
                    if self.engine.supportsCurtainMode {
                        self.engine.setCurtainMode(true, message: self.settings.curtainMessage)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }

    // MARK: - Settings that change a live connection

    /// Applies edited settings. Changes that alter the handshake reconnect
    /// the session; everything else takes effect immediately.
    public func apply(_ newSettings: ConnectionSettings) {
        let old = computer.settings
        guard newSettings != old else { return }
        computer.settings = newSettings
        if isSaved, persistsSettings {
            library.update(computer.id) { $0.settings = newSettings }
        }
        viewport.scaling = newSettings.scaling
        requestedQuality = newSettings.quality
        clipboard.sharedClipboardEnabled = newSettings.sharedClipboard && !newSettings.observeOnly
        if newSettings.observeOnly, !old.observeOnly, isConnected {
            // Nothing may stay held on the other side once input stops.
            releaseHardwareKeys()
        }
        engine.videoBandRenderer.setBrightnessGain(newSettings.brightnessBoost)
        engine.secondaryVideoBandRenderer.setBrightnessGain(newSettings.brightnessBoost)

        // A Mac makes its client-sized display as part of the handshake. A
        // VNC server is simply asked for another size.
        let resizesInPlace = !computer.kind.isApple
        let needsReconnect = newSettings.quality != old.quality
            || (newSettings.resolution != old.resolution && !resizesInPlace)
            || newSettings.displays != old.displays
            || newSettings.colorDepth != old.colorDepth
            || newSettings.cursor != old.cursor
            || newSettings.remoteAudio != old.remoteAudio
            || newSettings.syncVideoToAudio != old.syncVideoToAudio
            || newSettings.frameRate != old.frameRate
        if needsReconnect, isConnected {
            var configuration = sessionConfiguration()
            // The tunnel, if there is one, carries the new connection too.
            configuration.transportProvider = engine.configuration.transportProvider
            engine.reconnect(with: configuration)
            requestDisplaySize()
        } else {
            engine.configuration.promptForLoginPasswordAtLoginWindow =
                newSettings.offerPasswordAtLoginWindow
            if newSettings.moreSpace != old.moreSpace {
                // The same connection, with a desktop of another size.
                requestDisplaySize()
            }
            if resizesInPlace, newSettings.resolution != old.resolution {
                if newSettings.resolution == .matchWindow {
                    requestDisplaySize()
                } else if let size = desktopSizeAtConnect {
                    // Back to what the desktop was before it was fitted.
                    engine.requestStandardDesktopSize(size)
                }
            }
        }
    }

    public func update(_ edit: (inout ConnectionSettings) -> Void) {
        var copy = computer.settings
        edit(&copy)
        apply(copy)
    }

    /// Adds a quick connection to the library.
    public func saveToLibrary() {
        guard !isSaved else { return }
        if let existing = library.existingComputer(host: computer.host, port: computer.port) {
            var updated = existing
            if !computer.name.isEmpty {
                updated.name = computer.name
            }
            if let username = computer.username, !username.isEmpty {
                updated.username = username
            }
            updated.settings = computer.settings
            updated.ssh = computer.ssh
            library.update(updated)
            computer = updated
        } else {
            computer = library.add(computer)
        }
        isSaved = true
        library.markConnected(computer.id)
    }

    /// Whether a successful connection has credentials that can be saved
    /// after the user explicitly agrees.
    public var canRememberSuccessfulCredentials: Bool {
        guard let successfulCredentials else { return false }
        return successfulCredentials.screenSharing != nil || successfulCredentials.ssh != nil
    }

    /// Whether the newly connected computer is still absent from the library.
    public var canOfferSaveToLibrary: Bool {
        !isSaved && library.existingComputer(host: computer.host, port: computer.port) == nil
    }

    /// Saves credentials from this connection only after an explicit choice.
    public func rememberSuccessfulCredentials() {
        guard let successfulCredentials, isSaved else { return }
        do {
            if let password = successfulCredentials.screenSharing {
                try credentials.setPassword(password, for: computer.id)
            }
            if let password = successfulCredentials.ssh {
                try credentials.setPassword(password, for: computer.id, kind: .ssh)
            }
            self.successfulCredentials = nil
            credentialSaveError = nil
        } catch {
            credentialSaveError = credentialSaveMessage(for: error)
        }
    }

    private func credentialSaveMessage(for error: Error) -> String {
        String(
            localized: "Could not save all credentials to Apple Keychain. Some credentials may already be stored. \(error.localizedDescription)",
            bundle: .module)
    }

    private func credentialReadMessage(for error: Error) -> String {
        String(
            localized: "Could not read the saved password from Apple Keychain. Enter it again. \(error.localizedDescription)",
            bundle: .module)
    }

    public func dismissCredentialSaveError() {
        credentialSaveError = nil
    }

    /// Drops temporary credentials when the user declines to remember them.
    public func discardSuccessfulCredentials() {
        successfulCredentials = nil
        credentialSaveError = nil
    }

    /// Tells the remote computer how much room there is, so a desktop that
    /// follows the window can be resized to fit.
    public func viewDidResize(to size: CGSize, displayScale: CGFloat) {
        guard size.width > 1, size.height > 1 else { return }
        lastViewSize = size
        lastDisplayScale = displayScale
        requestDisplaySize()
    }

    /// The size every Mac makes a desktop of, however small the view.
    private static let roomyDesktopSize = ConnectionSettings(moreSpace: true).minimumDesktopSize

    /// The smallest desktop to ask a Mac for: what its settings say, unless
    /// it has turned a desktop of that size down before.
    private static func minimumDesktopSize(for computer: Computer) -> CGSize {
        refusesSmallDesktops.contains(computer.id) ? roomyDesktopSize : computer.settings.minimumDesktopSize
    }

    /// Asks for displays that fit the view, once its size is known.
    private func requestDisplaySize() {
        guard lastViewSize.width > 1, lastViewSize.height > 1 else { return }
        let axis = settings.displays.axis(in: lastViewSize)
        if displayAxis != axis {
            displayAxis = axis
        }
        let minimum = Self.minimumDesktopSize(for: computer)
        if engine.configuration.matchClientMinimumPointSize != minimum {
            engine.configuration.matchClientMinimumPointSize = minimum
        }
        let room = settings.displays.room(forOneDisplayIn: lastViewSize)
        engine.updateRemoteDisplaySize(viewSize: room, displayScale: lastDisplayScale)
        checkDesktopSize(for: room, minimum: minimum)
        requestStandardDesktopSize()
    }

    /// Asks a VNC server that is not a Mac for a desktop that fits the view.
    /// The engine sends the request only to a server that has said it lets
    /// a client resize its desktop, and never to a Mac.
    private func requestStandardDesktopSize() {
        guard !computer.kind.isApple, settings.resolution == .matchWindow,
              let size = StandardDesktop.size(
                fitting: lastViewSize, minimum: settings.minimumDesktopSize) else { return }
        engine.requestStandardDesktopSize(size)
    }

    /// Finds out whether the Mac made the desktop it was asked for.
    ///
    /// A Mac that will not make a display as small as it is asked for does
    /// not say so: it makes one of its own choosing, of another shape, which
    /// is then shown with bars beside it. macOS 27 makes them down to about
    /// 540 points a side, and what earlier versions do is not known. So a
    /// desktop smaller than the size every Mac gives is checked on, and a
    /// Mac that did not make it is asked for that size instead.
    private func checkDesktopSize(for room: CGSize, minimum: CGSize) {
        // The canvas reports its size at every layout, most of them of a
        // size already reported: a check under way for the same size is
        // left to finish.
        let asked = DesktopRequest(room: room, minimum: minimum)
        if desktopSizeCheck != nil, checkedDesktopRequest == asked { return }
        checkedDesktopRequest = asked
        desktopSizeCheck?.cancel()
        desktopSizeCheck = nil
        guard minimum != Self.roomyDesktopSize, settings.displays == .single,
              settings.resolution == .matchWindow,
              let expected = VNCSession.matchedDisplayPixelSize(viewSize: room, minimumPointSize: minimum),
              expected != VNCSession.matchedDisplayPixelSize(
                viewSize: room, minimumPointSize: Self.roomyDesktopSize)
        else { return }
        desktopSizeCheck = Task { [weak self] in
            // The Mac has answered once it has made its displays over and
            // the picture has stayed one size for a while. A connection
            // that never gets that far is not waited on for ever.
            var settledFor = 0
            var wasRefused = false
            for _ in 0..<240 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                guard self.isConnected, self.engine.isHighPerformanceMode,
                      self.engine.isRemoteDisplayResizeSettled else {
                    settledFor = 0
                    continue
                }
                let made = CGSize(
                    width: self.engine.framebufferWidth, height: self.engine.framebufferHeight)
                if made == expected { return }
                settledFor += 1
                if settledFor >= 12 {
                    wasRefused = true
                    break
                }
            }
            guard let self, !Task.isCancelled else { return }
            guard wasRefused else {
                // The connection never came to rest, and nothing was learned:
                // the next time this size is asked for, it is checked again.
                self.desktopSizeCheck = nil
                return
            }
            guard self.isConnected, self.engine.isHighPerformanceMode,
                  self.engine.configuration.displaySizingMode == .matchClient else { return }
            Self.refusesSmallDesktops.insert(self.computer.id)
            self.requestDisplaySize()
        }
    }

    // MARK: - Pointer

    /// A point of the picture as the server counts it: in the display it is
    /// in, then from the corner of the server's whole desktop.
    private func wirePoint(_ point: CGPoint) -> (x: UInt16, y: UInt16) {
        let remote = arrangement.remotePoint(for: point)
        let origin = remoteOrigin
        return (
            UInt16(clamping: Int((remote.x + origin.x).rounded(.down))),
            UInt16(clamping: Int((remote.y + origin.y).rounded(.down))))
    }

    /// Sends the pointer position and which buttons are down.
    /// - Parameter point: Position in the picture, in remote pixels.
    public func pointer(buttons: PointerButtons, at point: CGPoint) {
        guard canSendInput else { return }
        if !buttons.isEmpty, pointerButtonsDown.isEmpty {
            emit(keyboard.pointerButtonWillPress())
        }
        pointerButtonsDown = buttons
        let wire = wirePoint(point)
        engine.sendPointerEvent(buttonMask: buttons.rawValue, x: wire.x, y: wire.y)
    }

    /// Sends one native direct-contact phase using framebuffer coordinates.
    public func nativeTouch(id: Int64, phase: AppleHIDTouchPhase, at point: CGPoint) {
        if phase == .began || phase == .moved {
            guard canSendInput, supportsNativeTouchInput else { return }
        }
        let wire = wirePoint(point)
        engine.sendNativeTouch(id: id, phase: phase, x: wire.x, y: wire.y)
    }

    public func click(_ button: PointerButtons = .left, at point: CGPoint, count: Int = 1) {
        guard canSendInput else { return }
        pointer(buttons: [], at: point)
        for _ in 0..<max(1, count) {
            pointer(buttons: button, at: point)
            pointer(buttons: [], at: point)
        }
    }

    /// Sends one sample of a continuous scroll.
    /// - Parameters:
    ///   - delta: Scroll distance in points; positive values move content
    ///     right and down, as trackpads report it.
    public func scroll(
        by delta: CGSize,
        at point: CGPoint,
        phase: AppleScrollEvent.Phase = .none,
        momentum: AppleScrollEvent.MomentumPhase = .none
    ) {
        guard canSendInput else { return }
        let wire = wirePoint(point)
        let speed = settings.scrollSpeed
        let direction: CGFloat = settings.naturalScrolling ? 1 : -1
        let scaled = scrollRemainder.consume(
            deltaX: delta.width * speed * direction,
            deltaY: delta.height * speed * direction)
        if phase == .ended || phase == .cancelled || momentum == .ended {
            scrollRemainder = FractionAccumulator()
        }
        guard scaled.x != 0 || scaled.y != 0 || phase != .none || momentum != .none else { return }
        pointerHandler.handleScroll(
            x: wire.x,
            y: wire.y,
            pointDeltaX: scaled.x,
            pointDeltaY: scaled.y,
            scrollPhase: phase,
            momentumPhase: momentum)
    }

    /// Sends whole clicks of a mouse wheel.
    public func scrollWheel(steps: Int, at point: CGPoint) {
        guard canSendInput, steps != 0 else { return }
        let wire = wirePoint(point)
        pointerHandler.handleScroll(
            x: wire.x, y: wire.y,
            steps: settings.naturalScrolling ? steps : -steps)
    }

    /// Marks the start or end of a trackpad gesture, which lets a Mac lock
    /// the scroll to whatever is under the pointer.
    public func gesture(_ kind: AppleGestureEvent.Kind, at point: CGPoint) {
        guard canSendInput else { return }
        let wire = wirePoint(point)
        pointerHandler.handleGesture(kind: kind, x: wire.x, y: wire.y)
    }

    @ObservationIgnored private var scrollRemainder = FractionAccumulator()
    @ObservationIgnored private var pointerButtonsDown: PointerButtons = []

    // MARK: - Keyboard

    /// What a physical keyboard is doing, turned into key events for the
    /// remote computer.
    @ObservationIgnored private var keyboard = HardwareKeyboard(
        configuration: HardwareKeyboard.Configuration(remoteIsMac: false, convention: .standard))

    /// Whether the remote computer is a Mac running Apple's server, which
    /// types the character it is asked for whatever modifiers are held.
    private var remoteIsMac: Bool {
        engine.serverUsesAppleModifierConvention
    }

    /// How modifiers are named when a key is named for the remote system — a
    /// toolbar shortcut, the key bar — rather than pressed on a keyboard.
    /// Those say exactly which remote modifier they mean, so ⌘ and ⌃ are
    /// never swapped here.
    private var literalModifierConvention: ModifierConvention {
        remoteIsMac ? .apple : .standard
    }

    private func emit(_ transitions: [KeyTransition]) {
        for transition in transitions {
            if let keyCode = transition.keyCode {
                engine.sendKeyEvent(
                    downFlag: transition.isDown, key: transition.keysym, keyCode: keyCode)
            } else if transition.keysym != 0 {
                engine.sendKeyEvent(downFlag: transition.isDown, key: transition.keysym)
            }
        }
    }

    /// Brings the keyboard up to date with the connection and its settings.
    /// Returns false, having let go of everything, when input is not allowed.
    private func prepareKeyboard() -> Bool {
        guard canSendInput else {
            _ = keyboard.releaseAll()
            return false
        }
        let configuration = HardwareKeyboard.Configuration(
            remoteIsMac: remoteIsMac,
            takesKeyCodes: engine.serverTakesKeyCodes,
            mode: settings.keyboardInput,
            convention: modifierConvention)
        if keyboard.configuration != configuration {
            emit(keyboard.releaseAll())
            keyboard.configuration = configuration
        }
        return true
    }

    /// A modifier key on a physical keyboard went down or up.
    public func hardwareModifier(_ key: ModifierKey, down: Bool) {
        guard prepareKeyboard() else { return }
        emit(keyboard.modifierChanged(key, isDown: down))
    }

    /// A key on a physical keyboard went down, or is repeating.
    public func hardwareKeyDown(_ stroke: KeyStroke) {
        guard prepareKeyboard() else { return }
        emit(keyboard.keyDown(stroke))
    }

    /// The key that `hardwareKeyDown` reported was released.
    public func hardwareKeyUp(key: Int) {
        guard prepareKeyboard() else { return }
        emit(keyboard.keyUp(key: key))
    }

    /// Caps Lock on a physical keyboard turned on or off.
    public func hardwareCapsLock(isOn: Bool) {
        guard prepareKeyboard() else { return }
        emit(keyboard.capsLockChanged(isOn: isOn))
    }

    /// Lets go of the keys held on a physical keyboard, so nothing stays
    /// stuck when the keyboard stops being ours. Modifiers are kept when the
    /// keyboard is still in use and only the keys need releasing.
    public func releaseHardwareKeys(includingModifiers: Bool = true) {
        guard isConnected else {
            _ = keyboard.releaseAll()
            return
        }
        emit(includingModifiers ? keyboard.releaseAll() : keyboard.releaseKeys())
    }

    /// Presses and releases a key, wrapped in the given and latched modifiers.
    public func tap(_ key: RemoteKey, modifiers: KeyModifiers = []) {
        tap(keysym: key.keysym, modifiers: modifiers)
    }

    public func tap(keysym: UInt32, modifiers: KeyModifiers = []) {
        guard canSendInput, keysym != 0 else { return }
        let combination = combination(keysym: keysym, modifiers: modifiers.union(latchedModifiers))
        emit(combination.press)
        emit(combination.release)
        consumeLatchedModifiers()
    }

    /// Sends a shortcut, holding it briefly so the remote system registers
    /// the combination rather than a burst of unrelated keys.
    public func send(_ shortcut: RemoteShortcut) {
        guard canSendInput else { return }
        let keysym = shortcut.key.keysym
        guard keysym != 0 else { return }
        let combination = combination(keysym: keysym, modifiers: shortcut.modifiers)
        emit(combination.press)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(75))
            self?.emit(combination.release)
        }
    }

    private func combination(
        keysym: UInt32, modifiers: KeyModifiers
    ) -> (press: [KeyTransition], release: [KeyTransition]) {
        SyntheticKeys.combination(
            keysym: keysym,
            modifiers: modifiers,
            remoteIsMac: remoteIsMac,
            takesKeyCodes: engine.serverTakesKeyCodes,
            convention: literalModifierConvention)
    }

    /// Types text as a sequence of characters.
    public func type(_ text: String) {
        guard canSendInput else { return }
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        for keysym in Keysym.keysyms(for: text) {
            if latchedModifiers.isEmpty {
                emit([
                    KeyTransition(keysym: keysym, isDown: true),
                    KeyTransition(keysym: keysym, isDown: false),
                ])
            } else {
                tap(keysym: keysym)
            }
        }
    }

    public func toggleLatched(_ modifier: KeyModifiers) {
        if latchedModifiers.contains(modifier) {
            latchedModifiers.remove(modifier)
        } else {
            latchedModifiers.insert(modifier)
        }
        if latchedModifiers.isEmpty {
            modifiersAreLocked = false
        }
    }

    private func consumeLatchedModifiers() {
        guard !modifiersAreLocked, !latchedModifiers.isEmpty else { return }
        latchedModifiers = []
    }

    // MARK: - Remote actions

    public var canTypePassword: Bool { engine.canSendLoginPassword && canSendInput }

    /// Types the saved account password followed by Return.
    public func typePassword() {
        guard canTypePassword else { return }
        engine.sendLoginPassword()
    }

    public var supportsCurtain: Bool { engine.supportsCurtainMode }
    public var isCurtained: Bool { engine.isCurtained }

    public func setCurtain(_ enabled: Bool, message: String? = nil) {
        engine.setCurtainMode(enabled, message: message ?? settings.curtainMessage)
    }

    /// The remote screen as an image.
    public func screenshot() -> CGImage? {
        engine.snapshotImage()
    }

    private func savePreviewIfWanted() {
        guard isSaved, appSettings.savesSessionPreviews, let image = screenshot() else { return }
        previews.save(image, for: computer.id)
    }

    // MARK: - Statistics

    /// Starts or stops sampling connection statistics. Sampling only runs
    /// while something is showing the numbers.
    public func setStatisticsActive(_ active: Bool) {
        if !active {
            statisticsTask?.cancel()
            statisticsTask = nil
            statistics = nil
            lastStatisticsSample = nil
            return
        }
        guard statisticsTask == nil else { return }
        statisticsTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sampleStatistics()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func sampleStatistics() async {
        guard isConnected, let raw = await engine.currentStatistics() else {
            statistics = nil
            return
        }
        let now = Date.now
        // The decoder's own total counts tiles, of which a picture can have
        // four: it reads as 240 frames a second on a desktop doing 60.
        let pictures = engine.videoSourceFrames.snapshot()
        var framesPerSecond: Double?
        if let last = lastStatisticsSample {
            let interval = now.timeIntervalSince(last.date)
            if interval > 0.2 {
                let frames: UInt64
                if raw.transport.isHighPerformanceMode {
                    // With two displays, the rate is that of the busier one.
                    frames = VideoSourceFrameCounter.frames(from: last.pictures, to: pictures).max() ?? 0
                } else {
                    frames = raw.transport.framebufferUpdateCount &- last.updates
                }
                framesPerSecond = Double(frames) / interval
            }
        }
        lastStatisticsSample = (pictures, raw.transport.framebufferUpdateCount, now)
        statistics = SessionStatistics(
            quality: activeQuality,
            remoteSize: remoteSize,
            framesPerSecond: framesPerSecond,
            bitrateKbps: raw.transport.recentBitrateKbps,
            packetLossPercent: raw.transport.recentPacketLossPercent,
            queueDelayMilliseconds: raw.transport.queueDelayMilliseconds,
            bandwidthEstimateKbps: raw.transport.bandwidthEstimateKbps,
            uptime: raw.transport.connectionUptime,
            encryption: computer.ssh.isEnabled
                ? "SSH tunnel"
                : Self.describe(engine.negotiatedContentEncryption),
            usesHardwareDecoder: raw.usesHardwareVideoDecoder)
    }

    // MARK: - Files dragged to and from a Mac

    /// Uploads and downloads made by dragging, with their progress.
    public var fileTransfers: VNCFileTransferController { engine.fileTransfers }

    /// Whether files dropped on the picture can be sent: the Mac has to take
    /// them, and a session that only watches sends nothing at all.
    public var canDropFiles: Bool {
        canSendInput && engine.fileTransfers.canUpload
    }

    /// Whether files dragged on the Mac's screen can be brought back.
    public var canFetchFiles: Bool {
        canSendInput && engine.fileTransfers.canDownload
    }

    /// A drag of files has come over the picture. The Mac starts a drag of
    /// its own under the pointer, so what it would drop on lights up there.
    /// - Returns: Whether the Mac will take the drag.
    public func beginFileDrag(names: [String], at point: CGPoint) -> Bool {
        guard canDropFiles else { return false }
        // A button of ours still down would become part of the Mac's drag.
        pointerButtonsDown = []
        let wire = wirePoint(point)
        return engine.fileTransfers.beginUploadDrag(names: names, x: wire.x, y: wire.y)
    }

    public func moveFileDrag(to point: CGPoint) {
        let wire = wirePoint(point)
        engine.fileTransfers.moveUploadDrag(x: wire.x, y: wire.y)
    }

    /// The drag left the picture, or ended somewhere else.
    public func cancelFileDrag() {
        engine.fileTransfers.cancelUploadDrag()
    }

    /// The drag was dropped: the files go into whatever the Mac has under
    /// the pointer there, a folder or its desktop.
    public func dropFiles(_ urls: [URL], at point: CGPoint) {
        let wire = wirePoint(point)
        engine.fileTransfers.dropUpload(fileURLs: urls, x: wire.x, y: wire.y)
    }

    /// The same for a drop that carries its files as item providers, which
    /// is how iPhone and iPad hand them over.
    public func dropFiles(_ providers: [NSItemProvider], at point: CGPoint) {
        let wire = wirePoint(point)
        engine.fileTransfers.dropUpload(itemProviders: providers, x: wire.x, y: wire.y)
    }

    /// Copies files to the Mac without a drag, into its Downloads folder:
    /// the way to send something from an iPhone, where there is nowhere to
    /// drag it from. The Mac gives a file a new name rather than replace one
    /// that is already there.
    public func sendFiles(_ urls: [URL]) {
        guard canDropFiles, !urls.isEmpty else { return }
        // Files picked through the system's browser are only readable
        // between these two calls, and the copy outlasts this one.
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        let known = Set(engine.fileTransfers.transfers.map(\.id))
        engine.fileTransfers.upload(urls, toRemoteFolder: Self.remoteDownloadsFolder)
        if let id = engine.fileTransfers.transfers.last(where: { !known.contains($0.id) })?.id {
            scopedFiles[id] = scoped
        } else {
            scoped.forEach { $0.stopAccessingSecurityScopedResource() }
        }
    }

    /// Where ``sendFiles(_:)`` puts things. The Mac works out whose home.
    static let remoteDownloadsFolder = "~/Downloads"

    /// Gives back the access taken for a transfer's files, once it is over.
    public func releaseSentFiles(of id: UUID) {
        scopedFiles.removeValue(forKey: id)?.forEach { $0.stopAccessingSecurityScopedResource() }
    }

    /// Says where in the view the place to drag files for copying back is
    /// showing, or that it is not. The Mac is told which part of its own
    /// screen lies under it, so that letting go there fetches the files.
    public func setFileTarget(viewRect: CGRect?) {
        guard let viewRect,
              let topLeft = viewport.remotePoint(for: viewRect.origin, clamped: true),
              let bottomRight = viewport.remotePoint(
                for: CGPoint(x: viewRect.maxX, y: viewRect.maxY), clamped: true),
              let remote = arrangement.remoteRect(for: CGRect(
                x: topLeft.x, y: topLeft.y,
                width: bottomRight.x - topLeft.x, height: bottomRight.y - topLeft.y))
        else {
            engine.fileTransfers.dragOutTarget = nil
            return
        }
        engine.fileTransfers.dragOutTarget = remote.offsetBy(dx: remoteOrigin.x, dy: remoteOrigin.y)
    }

    /// Where the files of finished downloads were put, by transfer.
    public private(set) var fetchedFiles: [UUID: [URL]] = [:]
    /// Files being sent that the system lent access to, by transfer.
    @ObservationIgnored private var scopedFiles: [UUID: [URL]] = [:]

    /// Puts files copied back from a Mac where the user will look for them:
    /// the Downloads folder on a Mac. On iPhone and iPad they wait where
    /// they arrived until the user says where to.
    ///
    /// Done once for a transfer; asking again gives the same places.
    @discardableResult
    public func keepFetchedFiles(of transfer: VNCFileTransfer) -> [URL] {
        if let kept = fetchedFiles[transfer.id] { return kept }
        guard transfer.direction == .download, !transfer.localURLs.isEmpty else { return [] }
        var kept = transfer.localURLs
        #if os(macOS)
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            kept = transfer.localURLs.map { source in
                let destination = FileBrowser.unusedURL(for: source.lastPathComponent, in: downloads)
                do {
                    try FileManager.default.moveItem(at: source, to: destination)
                    return destination
                } catch {
                    return source
                }
            }
        }
        #endif
        fetchedFiles[transfer.id] = kept
        return kept
    }

    /// Forgets where a transfer's files went, once it is off the list.
    public func forgetFetchedFiles(of id: UUID) {
        fetchedFiles[id] = nil
    }

    // MARK: - Engine configuration

    static func configuration(for computer: Computer) -> VNCConfiguration {
        let settings = computer.settings
        let quality: VNCConfiguration.VideoQualityMode = switch settings.quality {
        case .highPerformance: .adaptive
        case .standard: .standard
        case .fullQuality: .fullQuality
        }
        let displayMode: VNCConfiguration.DisplayMode = switch settings.displays {
        case .single: .oneDisplay
        case .allCombined: .allDisplaysCombined
        case .twoVirtual: .twoVirtualDisplays
        }
        var configuration = VNCConfiguration(
            preferredPixelFormat: settings.colorDepth == .thousands ? .rgb555 : nil,
            videoQualityMode: quality,
            displaySizingMode: settings.resolution == .matchWindow ? .matchClient : .remoteDisplay,
            displayMode: displayMode,
            enableRemoteAudio: settings.remoteAudio,
            syncVideoToRemoteAudio: settings.syncVideoToAudio,
            promptForLoginPasswordAtLoginWindow: settings.offerPasswordAtLoginWindow,
            cursorRendering: settings.cursor == .local ? .client : .server,
            remoteSystem: .automatic,
            targetFrameRate: settings.frameRate,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: settings.reconnectAutomatically))
        // What the remote Mac lists the displays it creates as.
        configuration.virtualDisplayName = "OpenScreens Display"
        configuration.matchClientMinimumPointSize = minimumDesktopSize(for: computer)
        return configuration
    }

    private static func authenticationMessage(_ reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        // The engine's own wording for a plain rejection carries a result
        // code and nothing a person can act on.
        if trimmed.isEmpty || trimmed.hasPrefix("Authentication failed") {
            return "The user name or password was not accepted."
        }
        return trimmed
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? VNCError {
            switch error {
            case .connectionFailed(let detail):
                if detail.localizedCaseInsensitiveContains("refused") {
                    return "The computer refused the connection. Check that Screen Sharing or its VNC server is turned on, and that the port is right."
                }
                if detail.localizedCaseInsensitiveContains("timed out") {
                    return "The computer did not answer. Check that it is awake and reachable from this network."
                }
                return detail
            case .unsupportedFeature(let detail):
                return detail
            default:
                break
            }
        }
        let description = error.localizedDescription
        // What a TLS library says about a handshake is not for reading.
        if description.contains("handshakeFailed") || description.contains("SSL routines") {
            return "A protected connection to the computer could not be set up."
        }
        return description
    }

    private static func describe(_ encryption: VNCContentEncryption?) -> String? {
        switch encryption {
        case .tlsX509: "TLS"
        case .rsaAES(let keyBits): "AES-\(keyBits)"
        case .appleComCryption(_, let keyLength, let mediaSRTP):
            "AES" + (keyLength.map { "-\($0)" } ?? "") + (mediaSRTP ? " + SRTP" : "")
        // Signing in and typing are protected even then; the picture is not.
        case .some(.none): "Screen not encrypted"
        case nil: nil
        }
    }
}

/// Mouse buttons, in RFB's bit layout.
public struct PointerButtons: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let left = PointerButtons(rawValue: 0x01)
    public static let middle = PointerButtons(rawValue: 0x02)
    public static let right = PointerButtons(rawValue: 0x04)
}

/// A snapshot of how a connection is performing.
public struct SessionStatistics: Equatable, Sendable {
    public var quality: QualityMode
    public var remoteSize: CGSize
    public var framesPerSecond: Double?
    public var bitrateKbps: Double?
    public var packetLossPercent: Double?
    public var queueDelayMilliseconds: Double?
    public var bandwidthEstimateKbps: Double?
    public var uptime: TimeInterval?
    public var encryption: String?
    /// Whether this device decodes the video in hardware; nil when there is
    /// no video stream or that is not known.
    public var usesHardwareDecoder: Bool?
}

/// Carries fractional scroll distance from one sample to the next so slow
/// scrolling is not rounded away.
struct FractionAccumulator {
    private var remainderX: CGFloat = 0
    private var remainderY: CGFloat = 0

    mutating func consume(deltaX: CGFloat, deltaY: CGFloat) -> (x: Int32, y: Int32) {
        guard deltaX.isFinite, deltaY.isFinite else { return (0, 0) }
        remainderX += deltaX
        remainderY += deltaY
        let x = remainderX.rounded(.towardZero)
        let y = remainderY.rounded(.towardZero)
        remainderX -= x
        remainderY -= y
        return (Int32(clamping: Int(x)), Int32(clamping: Int(y)))
    }
}


/// Carries the error behind a failed tunnel out of the engine's transport
/// provider, which runs off the main actor.
private nonisolated final class TunnelFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?

    func record(_ error: any Error) {
        lock.withLock { self.error = error }
    }

    func take() -> (any Error)? {
        lock.withLock {
            defer { error = nil }
            return error
        }
    }
}
