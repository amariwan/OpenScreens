import CoreGraphics
import Foundation
import OpenScreensCore
import RFBTestServer
import Testing
@testable import OpenScreensUI

/// Drives a real `RemoteSession` against the loopback test server: the same
/// handshake, decoding and input paths the apps use, with no stubs between.
@Suite(.serialized)
struct SessionEndToEndTests {

    /// A session to a freshly started server, torn down by the caller.
    private func makeSession(
        password: String? = nil,
        image: CGImage? = DemoDesktop.testCard(),
        storage: any SecretStorage = InMemorySecretStorage(),
        quickConnect: Bool = false,
        addressPassword: String? = nil,
        configure: (inout Computer) -> Void = { _ in }
    ) async throws -> (RemoteSession, RFBTestServer, AppModel) {
        let image = try #require(image)
        let server = RFBTestServer(image: image, configuration: .init(password: password))
        let port = try await server.start()

        // Named by a path in the temporary directory: a plain name would
        // become a file in ~/Library/Preferences for every run.
        let suite = FileManager.default.temporaryDirectory
            .appending(path: "OpenScreensTests-\(UUID().uuidString)").path
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = AppModel(
            library: LibraryStore(fileURL: nil, backupsDirectory: nil),
            settings: AppSettings(defaults: defaults),
            credentials: CredentialStore(storage: storage))
        var computer = Computer(
            name: "Test", host: "127.0.0.1", port: Int(port), kind: .other,
            settings: .defaults(for: .other))
        configure(&computer)
        let session: RemoteSession
        if quickConnect {
            session = model.sessions.open(ConnectionTarget(
                host: computer.host, port: computer.port, password: addressPassword, kind: computer.kind))
        } else {
            session = model.sessions.open(model.library.add(computer))
        }
        // Stand in for the canvas, which normally reports its size.
        session.viewport.viewSize = CGSize(width: 640, height: 400)
        return (session, server, model)
    }

    private func waitUntil(
        timeout: Duration = .seconds(10),
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    @Test func connectsAndReceivesThePicture() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()

        #expect(await waitUntil { session.phase == .connected })
        #expect(session.remoteSize == CGSize(width: 320, height: 200))
        #expect(session.engine.serverName == "OpenScreens Demo")
        #expect(session.activeQuality == .standard)

        #expect(await waitUntil { session.screenshot() != nil })
        let image = try #require(session.screenshot())
        #expect(image.width == 320)
        #expect(image.height == 200)

        // The four quadrants arrive the right way up with channels in order.
        let pixels = try #require(Pixels(image))
        #expect(pixels.isClose(to: (255, 0, 0), atX: 40, y: 30))        // top left: red
        #expect(pixels.isClose(to: (0, 255, 0), atX: 280, y: 30))       // top right: green
        #expect(pixels.isClose(to: (0, 0, 255), atX: 40, y: 170))       // bottom left: blue
        #expect(pixels.isClose(to: (255, 255, 255), atX: 280, y: 170))  // bottom right: white
    }

    /// The picture is drawn on a layer of the engine's own, which the canvas
    /// hosts, and only what changed on the remote screen is copied to it.
    /// Publishing a copy of the whole screen for every change is what made a
    /// Standard session slow, so the session must not go back to it.
    @Test func thePictureIsDrawnOnTheEnginesLayerAndFollowsTheScreen() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        let canvas = RemoteCanvasView(session: session)
        let presenter = session.engine.framebufferPresenter
        #expect(presenter.layer.superlayer != nil)
        #expect(canvas.layer != nil)
        #expect(!presenter.hasContents)

        session.start()
        #expect(await waitUntil { session.phase == .connected })
        #expect(await waitUntil { presenter.hasContents })
        #expect(presenter.layer.contents != nil)
        #expect(presenter.presentedPixelSize == CGSize(width: 320, height: 200))
        #expect(session.engine.currentImage == nil)

        // The remote screen changes, and the layer shows the change.
        let shownBefore = presenter.presentedFrameCount
        server.setImage(try #require(DemoDesktop.image(width: 320, height: 200, style: .sunrise)))
        #expect(await waitUntil { presenter.presentedFrameCount > shownBefore })
        let followed = await waitUntil {
            guard let image = session.screenshot(), let pixels = Pixels(image) else { return false }
            return [(10, 10), (160, 100), (300, 190)].allSatisfy { x, y in
                let colour = server.color(atX: x, y: y)
                return pixels.isClose(
                    to: (Int(colour.red), Int(colour.green), Int(colour.blue)), atX: x, y: y)
            }
        }
        #expect(followed)
        #expect(session.engine.currentImage == nil)

        // A session that has ended leaves nothing on the layer.
        session.end()
        #expect(await waitUntil { !presenter.hasContents })
    }

    /// "Frames" in the statistics is how many pictures a second were put on
    /// the screen. It used to count the updates a server sent, which are not
    /// pictures: a Mac sends one change of its screen as a dozen of them,
    /// and a desktop doing fifty frames a second read as five hundred and
    /// fifty.
    @Test func framesInTheStatisticsArePicturesShownNotUpdatesReceived() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })
        let presenter = session.engine.framebufferPresenter
        #expect(await waitUntil { presenter.hasContents })

        // An update that arrives while the picture may not change is taken
        // in and not shown: an update, and no picture.
        session.engine.suspendsDisplayPresentation = true
        await session.sampleStatistics()
        let updatesBefore = try #require(await session.engine.currentStatistics())
            .transport.framebufferUpdateCount
        let shownBefore = presenter.presentedFrameCount
        server.setImage(try #require(DemoDesktop.image(width: 320, height: 200, style: .sunrise)))
        var arrived = false
        for _ in 0..<400 where !arrived {
            let updates = await session.engine.currentStatistics()?.transport.framebufferUpdateCount
            arrived = (updates ?? 0) > updatesBefore
            if !arrived {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        #expect(arrived, "the server's change never arrived")
        // A rate is counted over a fifth of a second or more.
        try await Task.sleep(for: .milliseconds(300))
        await session.sampleStatistics()
        #expect(presenter.presentedFrameCount == shownBefore)
        #expect(session.statistics?.framesPerSecond == 0)

        // Shown, it counts.
        session.engine.suspendsDisplayPresentation = false
        #expect(await waitUntil { presenter.presentedFrameCount > shownBefore })
        try await Task.sleep(for: .milliseconds(300))
        await session.sampleStatistics()
        let shownSince = presenter.presentedFrameCount - shownBefore
        let reading = try #require(session.statistics?.framesPerSecond)
        #expect(reading > 0)
        // No more than what was shown, over no less than the wait.
        #expect(reading <= Double(shownSince) / 0.3)
    }

    /// A session keeps a picture of the screen it showed for the computer's
    /// card. The model these tests use touches no disk, and that has to go
    /// for the picture too: these tests are run on machines whose owner uses
    /// the app, and every session of every run used to leave a file among
    /// their own previews.
    @Test func aSessionLeavesItsPreviewWithTheModelAndNotOnDisk() async throws {
        let (session, server, model) = try await makeSession()
        defer { server.stop() }
        session.start()
        #expect(await waitUntil { session.phase == .connected })
        #expect(await waitUntil { session.screenshot() != nil })
        let id = session.computer.id
        #expect(model.previews.image(for: id) == nil)

        model.sessions.close(session)

        let preview = try #require(model.previews.image(for: id))
        #expect(preview.width == 320)
        #expect(preview.height == 200)
        // Looked for by its path, since asking the app for its folder would
        // make one.
        let support = try #require(FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first)
        let onDisk = support.appending(path: "OpenScreens/Previews/\(id.uuidString).jpg")
        #expect(!FileManager.default.fileExists(atPath: onDisk.path))
    }

    @Test func pointerEventsArriveAtTheSamePixel() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        session.click(.left, at: CGPoint(x: 123, y: 45))
        session.click(.right, at: CGPoint(x: 300, y: 199))

        let arrived = await server.waitForEvents { events in
            events.contains(.pointer(x: 300, y: 199, buttons: 0x04))
        }
        #expect(arrived)
        let pointer = server.events.filter {
            if case .pointer = $0 { return true }
            return false
        }
        #expect(pointer.contains(.pointer(x: 123, y: 45, buttons: 0x01)))
        #expect(pointer.contains(.pointer(x: 123, y: 45, buttons: 0x00)))
        #expect(pointer.contains(.pointer(x: 300, y: 199, buttons: 0x04)))
    }

    /// A server that is not a Mac is sent a wheel click for every line and,
    /// as it always was, no more than eight for one event.
    @Test func aWheelReachesAServerThatIsNotAMacAsClicks() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        // Three lines down: three clicks.
        session.scrollWheel(
            lines: (0, -3), fixed: (0, -3 << 16), points: (0, -30),
            at: CGPoint(x: 50, y: 60))
        // A fast spin of twenty-five lines up: eight.
        session.scrollWheel(
            lines: (0, 25), fixed: (0, 25 << 16), points: (0, 250),
            at: CGPoint(x: 70, y: 80))
        // And something after them, to know when all of it has arrived.
        session.click(.left, at: CGPoint(x: 5, y: 5))

        #expect(await server.waitForEvents { events in
            events.contains(.pointer(x: 5, y: 5, buttons: 0x01))
        })
        let events = server.events
        #expect(events.filter { $0 == .pointer(x: 50, y: 60, buttons: 0x10) }.count == 3)
        #expect(events.filter { $0 == .pointer(x: 70, y: 80, buttons: 0x08) }.count == 8)
    }

    /// A button that is held stays down while the wheel turns. Each click of
    /// the wheel used to be followed by a pointer event with no button in
    /// it, which let go of whatever was being dragged.
    @Test func aHeldButtonStaysDownWhileTheWheelTurns() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        let place = CGPoint(x: 40, y: 30)
        session.pointer(buttons: .left, at: place)
        session.scrollWheel(
            lines: (0, -2), fixed: (0, -2 << 16), points: (0, -20), at: place)
        session.pointer(buttons: [], at: place)

        #expect(await server.waitForEvents { events in
            events.last == .pointer(x: 40, y: 30, buttons: 0x00)
                && events.contains(.pointer(x: 40, y: 30, buttons: 0x11))
        })
        let pointer = server.events.filter {
            if case .pointer = $0 { return true }
            return false
        }
        #expect(pointer.filter { $0 == .pointer(x: 40, y: 30, buttons: 0x11) }.count == 2)
        // Let go once, at the end, and never in between.
        #expect(pointer.filter { $0 == .pointer(x: 40, y: 30, buttons: 0x00) }.count == 1)
        #expect(!pointer.contains(.pointer(x: 40, y: 30, buttons: 0x10)))
    }

    /// A Mac is sent the wheel's own numbers, however fast it turned. The
    /// eight clicks an event used to be cut down to were eight points there.
    @Test func aMacIsSentTheWheelsOwnNumbers() throws {
        let fast = try #require(RemoteSession.wheelEvent(
            lines: (0, 25), fixed: (0, 25 << 16 | 0x8000), points: (0, 262),
            natural: true, replayedAsAWheel: true, at: (10, 20)))
        #expect(fast.deltaY == 25)
        #expect(fast.fixedDeltaY == Int32(25 << 16 | 0x8000))
        #expect(fast.pointDeltaY == 262)
        #expect(fast.deltaX == 0 && fast.fixedDeltaX == 0 && fast.pointDeltaX == 0)
        #expect(fast.x == 10 && fast.y == 20)
        #expect(!fast.flags.contains(.continuous))

        // A slow notch is one line and a single point, and stays so.
        let slow = try #require(RemoteSession.wheelEvent(
            lines: (0, -1), fixed: (0, -6554), points: (0, -1),
            natural: true, replayedAsAWheel: true, at: (0, 0)))
        #expect(slow.deltaY == -1 && slow.fixedDeltaY == -6554 && slow.pointDeltaY == -1)

        // A wheel that tilts, or a second one, goes sideways.
        let sideways = try #require(RemoteSession.wheelEvent(
            lines: (3, 0), fixed: (3 << 16, 0), points: (31, 0),
            natural: true, replayedAsAWheel: true, at: (0, 0)))
        #expect(sideways.deltaX == 3 && sideways.pointDeltaX == 31 && sideways.deltaY == 0)

        // With natural scrolling off every number changes its sign.
        let turned = try #require(RemoteSession.wheelEvent(
            lines: (3, 25), fixed: (3 << 16, 25 << 16), points: (31, 262),
            natural: false, replayedAsAWheel: true, at: (0, 0)))
        #expect(turned.deltaX == -3 && turned.deltaY == -25)
        #expect(turned.fixedDeltaX == Int32(-(3 << 16)) && turned.fixedDeltaY == Int32(-(25 << 16)))
        #expect(turned.pointDeltaX == -31 && turned.pointDeltaY == -262)
    }

    @Test func aServerThatIsNotAMacIsSentNoMoreThanEightClicksAndNoneSideways() throws {
        let up = try #require(RemoteSession.wheelEvent(
            lines: (0, 25), fixed: (0, 25 << 16), points: (0, 250),
            natural: true, replayedAsAWheel: false, at: (1, 2)))
        #expect(up.deltaY == 8 && up.deltaX == 0)
        let down = try #require(RemoteSession.wheelEvent(
            lines: (4, -40), fixed: (4 << 16, -40 << 16), points: (40, -400),
            natural: true, replayedAsAWheel: false, at: (1, 2)))
        #expect(down.deltaY == -8 && down.deltaX == 0 && down.pointDeltaX == 0)
        // Sideways alone is nothing to such a server, as it always was.
        #expect(RemoteSession.wheelEvent(
            lines: (3, 0), fixed: (3 << 16, 0), points: (31, 0),
            natural: true, replayedAsAWheel: false, at: (1, 2)) == nil)
    }

    @Test func aWheelThatDidNotTurnSendsNothing() {
        for replayed in [true, false] {
            #expect(RemoteSession.wheelEvent(
                lines: (0, 0), fixed: (0, 0), points: (0, 0),
                natural: true, replayedAsAWheel: replayed, at: (1, 2)) == nil)
        }
    }

    @Test func viewportMapsViewPointsToRemotePixels() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        // A 640×400 view showing a 320×200 screen: exactly 2 points per pixel.
        session.viewport.contentSize = session.remoteSize
        let remote = try #require(session.viewport.remotePoint(for: CGPoint(x: 320, y: 200)))
        #expect(remote == CGPoint(x: 160, y: 100))
        session.click(.left, at: remote)
        #expect(await server.waitForEvents { $0.contains(.pointer(x: 160, y: 100, buttons: 0x01)) })
    }

    @Test func typingAndShortcutsSendTheRightKeys() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        session.type("Hi!")
        session.tap(.special(.returnKey))
        // A shortcut names the remote computer's own modifiers: on a PC,
        // Control-Alt-Delete is exactly those keys.
        session.send(RemoteShortcut(
            name: "Task Manager", modifiers: [.control, .option], key: .special(.forwardDelete)))

        let finished = await server.waitForEvents { events in
            events.contains(.key(keysym: Keysym.controlLeft, isDown: false))
        }
        #expect(finished)
        #expect(keys(from: server) == [
            "+48", "-48", "+69", "-69", "+21", "-21",   // H i !
            "+ff0d", "-ff0d",                           // Return
            "+ffe3", "+ffe9", "+ffff", "-ffff", "-ffe9", "-ffe3",
        ])
    }

    @Test func aMacKeyboardDrivesAPC() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        // ⌘C is Control-C on a PC, unless the user turns the swap off.
        session.hardwareModifier(.leftCommand, down: true)
        session.hardwareKeyDown(KeyStroke(key: 8, text: "c", textWithoutOption: "c", shortcutText: "c"))
        session.hardwareKeyUp(key: 8)
        session.hardwareModifier(.leftCommand, down: false)

        // Option-Q types @ on a Turkish keyboard. Alt stays out of it.
        session.hardwareModifier(.leftOption, down: true)
        session.hardwareKeyDown(KeyStroke(key: 12, text: "@", textWithoutOption: "q", shortcutText: "q"))
        session.hardwareKeyUp(key: 12)
        session.hardwareModifier(.leftOption, down: false)

        // Option held for a click is Alt.
        session.hardwareModifier(.leftOption, down: true)
        session.click(.left, at: CGPoint(x: 10, y: 10))
        session.hardwareModifier(.leftOption, down: false)

        #expect(await server.waitForEvents { $0.contains(.key(keysym: Keysym.altLeft, isDown: false)) })
        #expect(keys(from: server) == [
            "+ffe3", "+63", "-63", "-ffe3",
            "+40", "-40",
            "+ffe9", "-ffe9",
        ])
        let altDown = try #require(server.events.firstIndex(of: .key(keysym: Keysym.altLeft, isDown: true)))
        let press = try #require(server.events.firstIndex(of: .pointer(x: 10, y: 10, buttons: 0x01)))
        #expect(altDown < press)
    }

    @Test func keysHeldWhenTheKeyboardIsLostAreReleased() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        session.hardwareModifier(.leftShift, down: true)
        session.hardwareKeyDown(KeyStroke(key: 0, text: "A", textWithoutOption: "A", shortcutText: "a"))
        session.releaseHardwareKeys()

        #expect(await server.waitForEvents { $0.contains(.key(keysym: Keysym.shiftLeft, isDown: false)) })
        #expect(keys(from: server) == ["+ffe1", "+41", "-41", "-ffe1"])
    }

    /// The key events a server received, as `+keysym` and `-keysym`.
    private func keys(from server: RFBTestServer) -> [String] {
        server.events.compactMap { event -> String? in
            guard case .key(let keysym, let isDown) = event else { return nil }
            return "\(isDown ? "+" : "-")\(String(keysym, radix: 16))"
        }
    }

    @Test func latchedModifiersWrapTheNextKeyOnly() async throws {
        let (session, server, model) = try await makeSession()
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        session.toggleLatched(.shift)
        session.tap(keysym: Keysym.character("a"))
        session.tap(keysym: Keysym.character("b"))

        #expect(await server.waitForEvents { $0.contains(.key(keysym: 0x62, isDown: false)) })
        // Shift with a letter is the capital letter.
        #expect(keys(from: server) == ["+ffe1", "+41", "-41", "-ffe1", "+62", "-62"])
        #expect(session.latchedModifiers.isEmpty)
    }

    @Test func observeOnlySendsNoInput() async throws {
        let (session, server, model) = try await makeSession { $0.settings.observeOnly = true }
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        session.click(.left, at: CGPoint(x: 10, y: 10))
        session.type("secret")
        session.send(RemoteShortcut(name: "Quit", modifiers: [.command], key: .character("q")))
        try await Task.sleep(for: .milliseconds(400))

        let input = server.events.filter {
            switch $0 {
            case .key, .pointer, .cutText: true
            default: false
            }
        }
        #expect(input.isEmpty)
    }

    @Test func passwordIsRequestedThenAccepted() async throws {
        let (session, server, model) = try await makeSession(password: "s3cret")
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()

        // Nothing saved: the first attempt is rejected and the session asks.
        #expect(await waitUntil {
            if case .awaitingCredentials = session.phase { return true }
            return false
        })

        session.submitCredentials(username: "", password: "wrong", remember: false)
        #expect(await server.waitForEvents { $0.filter { $0 == .authenticationFailed }.count >= 2 })
        #expect(await waitUntil {
            if case .awaitingCredentials(let prompt) = session.phase { return prompt.message != nil }
            return false
        })

        session.submitCredentials(username: "", password: "s3cret", remember: true)
        #expect(await waitUntil { session.phase == .connected })
        #expect(model.credentials.password(for: session.computer.id) == "s3cret")
        #expect(model.library.computer(session.computer.id)?.lastConnectedAt != nil)
    }

    @Test func anUnreadableSavedPasswordReportsTheKeychainFailure() async throws {
        let (session, server, model) = try await makeSession(storage: UnreadableCredentials()) {
            $0.kind = .mac
        }
        defer {
            model.sessions.close(session)
            server.stop()
        }

        session.start()

        guard case .awaitingCredentials(let prompt) = session.phase else {
            Issue.record("Expected a sign-in prompt")
            return
        }
        #expect(prompt.message?.localizedCaseInsensitiveContains("keychain") == true)
    }

    @Test func anUnreadableSSHPasswordAllowsManualSignIn() async throws {
        let (session, server, model) = try await makeSession(
            storage: UnreadableCredentials(failingKind: .ssh)) {
            $0.ssh.isEnabled = true
            $0.ssh.host = $0.host
            $0.ssh.port = $0.port
            $0.ssh.username = "tunnel-user"
            $0.ssh.authentication = .password
        }
        defer {
            model.sessions.close(session)
            server.stop()
        }

        session.start()

        guard case .awaitingCredentials(let prompt) = session.phase else {
            Issue.record("Expected an SSH sign-in prompt")
            return
        }
        #expect(prompt.purpose == .secureTunnel)
        #expect(prompt.username == "tunnel-user")
        #expect(prompt.message?.contains("saved SSH password could not be read") == true)

        // A manually entered password must bypass the failing Keychain read.
        session.submitCredentials(username: "", password: "pilot", remember: false)
        #expect(session.phase == .connecting)
    }

    @Test func aPasswordOnlyPromptPreservesTheSavedUsername() async throws {
        let (session, server, model) = try await makeSession(
            password: "pilot", storage: UnreadableCredentials()) {
            $0.username = "existing-user"
        }
        defer {
            model.sessions.close(session)
            server.stop()
        }
        let computerID = session.computer.id
        session.start()

        guard case .awaitingCredentials(let prompt) = session.phase else {
            Issue.record("Expected a sign-in prompt")
            return
        }
        #expect(!prompt.asksForUsername)
        #expect(prompt.username == "existing-user")

        // The overlay sends an empty username when it has no username field.
        session.submitCredentials(username: "", password: "pilot", remember: false)
        try #require(await waitUntil { model.library.computer(computerID)?.lastConnectedAt != nil })
        #expect(session.computer.username == "existing-user")
        #expect(model.library.computer(computerID)?.username == "existing-user")
    }

    @Test func anAddressPasswordForQuickConnectNeverEntersTheKeychain() async throws {
        let storage = InMemorySecretStorage()
        let (session, server, model) = try await makeSession(
            password: "pilot", storage: storage, quickConnect: true, addressPassword: "pilot")
        defer {
            model.sessions.close(session)
            server.stop()
        }

        #expect(storage.accounts().isEmpty)
        session.start()
        #expect(await waitUntil { session.phase == .connected })
        #expect(storage.accounts().isEmpty)
    }

    /// Saving a quick connection to the library keeps its password, as it
    /// did when the password went to the keychain as soon as it was opened.
    @Test func savingAQuickConnectionToTheLibraryKeepsItsPassword() async throws {
        let storage = InMemorySecretStorage()
        let (session, server, model) = try await makeSession(
            password: "pilot", storage: storage, quickConnect: true, addressPassword: "pilot")
        defer {
            model.sessions.close(session)
            server.stop()
        }
        session.start()
        #expect(await waitUntil { session.phase == .connected })
        #expect(storage.accounts().isEmpty)

        session.saveToLibrary()

        #expect(model.library.computer(session.computer.id) != nil)
        #expect(CredentialStore(storage: storage).password(for: session.computer.id) == "pilot")
    }

    @Test func quickConnectRetriesWithTheEnteredPasswordWithoutStoringIt() async throws {
        let storage = InMemorySecretStorage()
        let (session, server, model) = try await makeSession(
            password: "pilot", storage: storage, quickConnect: true)
        defer {
            model.sessions.close(session)
            server.stop()
        }

        session.start()
        try #require(await waitUntil {
            if case .awaitingCredentials = session.phase { return true }
            return false
        })
        session.submitCredentials(username: "", password: "pilot", remember: true)
        try #require(await waitUntil { session.phase == .connected })
        #expect(storage.accounts().isEmpty)

        server.endSessions(announced: true)
        try #require(await waitUntil {
            if case .failed = session.phase { return true }
            return false
        })
        session.retry()
        #expect(await waitUntil { session.phase == .connected })
        #expect(storage.accounts().isEmpty)
    }

    @Test func aRefusedConnectionReportsFailure() async throws {
        let (session, server, model) = try await makeSession()
        // Nothing is listening once the server has stopped.
        server.stop()
        try await Task.sleep(for: .milliseconds(200))
        defer { model.sessions.close(session) }
        session.start()

        // The engine dials a few times, for networks that only come up when
        // asked. A refusal ends each attempt at once, so that takes seconds
        // rather than a connect timeout per attempt.
        #expect(await waitUntil(timeout: .seconds(8)) {
            if case .failed = session.phase { return true }
            return false
        })
        guard case .failed(let message) = session.phase else { return }
        #expect(message.contains("refused"))
    }

    /// Someone at the other computer who ends the session has sent the
    /// viewer away. Coming straight back, as after a network fault, would
    /// undo what they just did.
    @Test func aSessionEndedAtTheOtherComputerStaysEnded() async throws {
        let (session, server, _) = try await makeSession()
        defer { server.stop() }
        #expect(session.settings.reconnectAutomatically)
        session.start()
        #expect(await waitUntil { session.phase == .connected })
        server.clearEvents()

        server.endSessions(announced: true)
        #expect(await waitUntil {
            if case .failed = session.phase { return true }
            return false
        })
        guard case .failed(let message) = session.phase else { return }
        #expect(message.contains("ended from the other computer"))

        // Long enough for a reconnect, had one been coming.
        try await Task.sleep(for: .seconds(3))
        #expect(!server.events.contains(.connected))
        #expect(session.phase == .failed(message))

        // Asking for it is another matter.
        session.retry()
        #expect(await waitUntil { session.phase == .connected })
    }

    /// The counterpart: a connection that just drops is a fault, and the
    /// session comes back by itself.
    @Test func aDroppedConnectionIsReopened() async throws {
        let (session, server, _) = try await makeSession()
        defer { server.stop() }
        session.start()
        #expect(await waitUntil { session.phase == .connected })
        server.clearEvents()

        server.endSessions(announced: false)
        #expect(await server.waitForEvents(timeout: .seconds(15)) { $0.contains(.connected) })
        #expect(await waitUntil { session.phase == .connected })
    }

    @Test func endingASessionDisconnects() async throws {
        let (session, server, model) = try await makeSession()
        defer { server.stop() }
        session.start()
        #expect(await waitUntil { session.phase == .connected })

        model.sessions.close(session)
        #expect(session.phase == .ended)
        #expect(await server.waitForEvents { $0.contains(.disconnected) })
        #expect(model.sessions.sessions.isEmpty)
    }
}

/// Read access to an image's pixels, for assertions.
private struct Pixels {
    private let data: [UInt8]
    private let width: Int

    init?(_ image: CGImage) {
        width = image.width
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        data = bytes
    }

    /// Whether the pixel at (x, y), counted from the top left, is within a
    /// small tolerance of `color`. Colour management may nudge values.
    func isClose(to color: (Int, Int, Int), atX x: Int, y: Int, tolerance: Int = 12) -> Bool {
        let offset = (y * width + x) * 4
        return abs(Int(data[offset]) - color.0) <= tolerance
            && abs(Int(data[offset + 1]) - color.1) <= tolerance
            && abs(Int(data[offset + 2]) - color.2) <= tolerance
    }
}

private struct UnreadableCredentials: SecretStorage {
    struct ReadFailure: LocalizedError {
        var errorDescription: String? { "The keychain could not be read." }
    }

    var failingKind: CredentialStore.Kind?

    func data(account: String) throws -> Data? {
        if let failingKind, !account.hasSuffix(".\(failingKind.rawValue)") { return nil }
        throw ReadFailure()
    }
    func set(_ data: Data?, account: String) throws {}
    func accounts() -> [String] { [] }
}
