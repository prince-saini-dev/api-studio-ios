import XCTest
@testable import ApiStudio

private func previousTestHandler(_ exception: NSException) {}

final class CrashPersistenceTests: XCTestCase {
    private func context() -> CrashContext {
        CrashContext(sessionId: "crashed-session", device: DeviceInfo(os: "ios", osVersion: "17.4", model: "iPhone15,2", installId: "i1"),
                     app: AppInfo(name: "Shop", version: "2.4.0", build: "118"), user: UserInfo(id: "tester-7"),
                     sdk: SdkInfo(name: "api_studio.ios", version: ApiStudio.sdkVersion, platform: "ios"),
                     breadcrumbs: [Breadcrumb(category: "navigation", message: "Cart → Checkout")])
    }

    func testExceptionReportIsWrittenAndCollectedOnce() throws {
        let directory = temporaryDirectory()
        let reporter = CrashReporter(directory: directory) { nil }
        let stack = ["0   CoreFoundation   0x0000000180a3c4d8 __exceptionPreprocess + 164",
                     "1   Shop             0x0000000102a3c4d8 Shop.CartViewModel.checkout() -> () + 120"]
        reporter.writeException(type: "NSInvalidArgumentException", reason: "bad sku", stack: stack, context: context())

        let events = CrashReporter.collectPending(in: directory)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(event.exceptionType, "NSInvalidArgumentException")
        XCTAssertEqual(event.message, "bad sku")
        XCTAssertEqual(event.stackTrace, stack.joined(separator: "\n"))
        XCTAssertTrue(event.fatal)
        XCTAssertFalse(event.handled)
        XCTAssertEqual(event.sessionId, "crashed-session")
        XCTAssertEqual(event.app?.version, "2.4.0")
        XCTAssertEqual(event.user?.id, "tester-7")
        XCTAssertEqual(event.breadcrumbs?.first?.message, "Cart → Checkout")
        XCTAssertTrue(CrashReporter.collectPending(in: directory).isEmpty, "a crash is sent once")
    }

    func testExceptionWithoutLiveContextFallsBackToTheContextFile() throws {
        let directory = temporaryDirectory()
        CrashReporter.writeContext(context(), in: directory)
        CrashReporter(directory: directory) { nil }.writeException(type: "E", reason: nil, stack: [], context: nil)
        XCTAssertEqual(CrashReporter.collectPending(in: directory).first?.sessionId, "crashed-session")
    }

    func testSignalReportUsesTheSignalSafeWriter() throws {
        let directory = temporaryDirectory()
        CrashReporter.writeContext(context(), in: directory)
        let reporter = CrashReporter(directory: directory) { nil }
        reporter.install()
        defer { reporter.uninstall() }

        writeSignalReport(SIGSEGV) // the same code the handler runs, without dying
        let raw = try String(contentsOf: directory.appendingPathComponent(CrashReporter.signalFileName), encoding: .utf8)
        XCTAssertTrue(raw.hasPrefix("SIGSEGV\n"))

        let event = try XCTUnwrap(CrashReporter.collectPending(in: directory).first)
        XCTAssertEqual(event.exceptionType, "SIGSEGV")
        XCTAssertTrue(event.fatal)
        XCTAssertFalse(event.handled)
        XCTAssertEqual(event.sessionId, "crashed-session")
        XCTAssertEqual(event.user?.id, "tester-7")
        // Frames come in the `N  Image  0x… symbol + offset` form the backend parses.
        let first = try XCTUnwrap(event.stackTrace?.split(separator: "\n").first)
        XCTAssertNotNil(first.range(of: #"^\d+\s+\S+\s+0x[0-9a-fA-F]+\s+.+ \+ \d+$"#, options: .regularExpression), String(first))
    }

    func testSignalTraceDropsHandlerFramesAboveSigtramp() {
        let text = """
        SIGTRAP
        0   Shop                 0x0000000100000000 writeSignalReport + 40
        1   Shop                 0x0000000100000010 apiStudioSignalHandler + 20
        2   libsystem_platform.dylib 0x0000000180000000 _sigtramp + 56
        3   Shop                 0x0000000100000100 $s4Shop13CartViewModelC8checkoutyyF + 120
        """
        let event = CrashReporter.signalEvent(from: text, at: Date(timeIntervalSince1970: 0), context: nil)
        XCTAssertEqual(event.stackTrace, "0   Shop                 0x0000000100000100 Shop.CartViewModel.checkout() -> () + 120")

        let withFault = """
        SIGSEGV
        0   Shop                 0x0000000100000090 $s4Shop5CrashC4boomyyF + 24
        --
        0   Shop                 0x0000000100000000 writeSignalReport + 40
        1   libsystem_platform.dylib 0x0000000180000000 _sigtramp + 56
        2   Shop                 0x0000000100000090 $s4Shop5CrashC4boomyyF + 24
        12  Shop                 0x0000000100000100 $s4Shop13CartViewModelC8checkoutyyF + 120
        """
        XCTAssertEqual(CrashReporter.signalEvent(from: withFault, at: Date(), context: nil).stackTrace, """
        0   Shop                 0x0000000100000090 Shop.Crash.boom() -> () + 24
        1   Shop                 0x0000000100000100 Shop.CartViewModel.checkout() -> () + 120
        """)
        XCTAssertEqual(event.timestamp, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(event.sdk?.name, "api_studio.ios")
        XCTAssertTrue(event.message?.contains("fatalError") ?? false)
    }

    func testHandlersChainToThePreviousOnesAndUninstallRestoresThem() {
        let saved = NSGetUncaughtExceptionHandler()
        defer { NSSetUncaughtExceptionHandler(saved) }
        NSSetUncaughtExceptionHandler(previousTestHandler)

        let reporter = CrashReporter(directory: temporaryDirectory()) { nil }
        reporter.install()
        let installed = NSGetUncaughtExceptionHandler()
        XCTAssertNotNil(installed)
        XCTAssertNotEqual(pointer(installed), pointer(previousTestHandler))

        var action = sigaction()
        sigaction(SIGSEGV, nil, &action)
        XCTAssertNotNil(action.__sigaction_u.__sa_sigaction)
        XCTAssertTrue(action.sa_flags & SA_ONSTACK != 0)
        XCTAssertTrue(action.sa_flags & SA_SIGINFO != 0)

        reporter.uninstall()
        XCTAssertEqual(pointer(NSGetUncaughtExceptionHandler()), pointer(previousTestHandler))
    }

    func testClientQueuesTheLastLaunchCrashOnStart() throws {
        let directory = temporaryDirectory()
        CrashReporter(directory: directory) { nil }.writeException(type: "NSRangeException", reason: "index 3", stack: [], context: context())
        let transport = FakeTransport()
        transport.fallback = 500 // keep it queued so it can be inspected
        let client = makeClient(transport: transport, directory: directory) { $0.captureNetwork = false }
        client.start()
        defer { client.stop() }
        let events = client.workQueue.sync { client.errorQueue.peek(10) }
        XCTAssertEqual(events.map { $0.exceptionType }, ["NSRangeException"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(CrashReporter.exceptionFileName).path))
    }

    func testDemanglesSwiftFramesAndLeavesOthersAlone() {
        XCTAssertEqual(Demangler.frameLine("3   Shop   0x0000000102a3c4d8 $s4Shop13CartViewModelC8checkoutyyF + 120"),
                       "3   Shop   0x0000000102a3c4d8 Shop.CartViewModel.checkout() -> () + 120")
        let objc = "4   UIKitCore   0x00000001a2b3c4d5 -[UIApplication sendAction:to:from:forEvent:] + 96"
        XCTAssertEqual(Demangler.frameLine(objc), objc)
        XCTAssertEqual(Demangler.frameLine("not a frame"), "not a frame")
    }

    private func pointer(_ handler: (@convention(c) (NSException) -> Void)?) -> UnsafeRawPointer? {
        handler.map { unsafeBitCast($0, to: UnsafeRawPointer.self) }
    }
}

#if os(macOS)
/// Real crashes in a child process (the `CrashProbe` executable), then the next "launch"
/// reads what the handlers wrote.
final class CrashProbeTests: XCTestCase {
    private func probeURL() throws -> URL {
        let products = Bundle(for: CrashProbeTests.self).bundleURL.deletingLastPathComponent()
        let url = products.appendingPathComponent("CrashProbe")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: url.path), "CrashProbe not built at \(url.path)")
        return url
    }

    private func crash(_ mode: String) throws -> (ErrorEvent, Int32) {
        let directory = temporaryDirectory()
        let process = Process()
        process.executableURL = try probeURL()
        process.arguments = [directory.path, mode]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal, "the crash still kills the process (handlers chain)")
        let events = CrashReporter.collectPending(in: directory)
        XCTAssertEqual(events.count, 1, "one report per crash, never two")
        return (try XCTUnwrap(events.first), process.terminationStatus)
    }

    private func assertContext(_ event: ErrorEvent, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(event.fatal, file: file, line: line)
        XCTAssertFalse(event.handled, file: file, line: line)
        XCTAssertEqual(event.app?.version, "1.0", file: file, line: line)
        XCTAssertEqual(event.app?.build, "7", file: file, line: line)
        XCTAssertEqual(event.user?.id, "tester-7", file: file, line: line)
        XCTAssertEqual(event.breadcrumbs?.last?.message, "Cart → Checkout", file: file, line: line)
        XCTAssertEqual(event.sdk?.name, "api_studio.ios", file: file, line: line)
        XCTAssertNotNil(event.sessionId, file: file, line: line)
    }

    func testUncaughtNSException() throws {
        let (event, signal) = try crash("exception")
        XCTAssertEqual(event.exceptionType, "NSRangeException")
        XCTAssertTrue(event.message?.contains("index 3") ?? false, event.message ?? "")
        XCTAssertTrue(event.stackTrace?.contains("CoreFoundation") ?? false)
        XCTAssertEqual(signal, SIGABRT)
        assertContext(event)
    }

    func testBadMemoryAccessSignal() throws {
        let (event, signal) = try crash("signal")
        XCTAssertTrue(["SIGSEGV", "SIGBUS"].contains(event.exceptionType), event.exceptionType)
        let top = event.stackTrace?.split(separator: "\n").first.map(String.init) ?? ""
        XCTAssertTrue(top.contains("crashWithSignal"), "the faulting function is the top frame: \(top)")
        XCTAssertFalse(event.stackTrace?.contains("apiStudioSignalHandler") ?? true, "handler frames are dropped")
        XCTAssertTrue([SIGSEGV, SIGBUS].contains(signal))
        assertContext(event)
    }

    func testSwiftFatalError() throws {
        let (event, _) = try crash("fatal")
        XCTAssertTrue(["SIGTRAP", "SIGILL"].contains(event.exceptionType), event.exceptionType)
        let frames = event.stackTrace?.split(separator: "\n").map(String.init) ?? []
        XCTAssertTrue(frames.first?.contains("_assertionFailure") ?? false, frames.first ?? "")
        XCTAssertFalse(frames.dropFirst().first?.contains("_assertionFailure") ?? true, "the faulting frame appears once")
        assertContext(event)
    }
}
#endif
