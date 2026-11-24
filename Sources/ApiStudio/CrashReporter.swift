import Foundation
#if canImport(Darwin)
import Darwin
#endif

// The C handlers cannot capture context, so their state is global. Everything the
// signal handler touches is allocated up front, so it never calls malloc or Swift code
// that might allocate or take locks.
private var gPreviousExceptionHandler: (@convention(c) (NSException) -> Void)?
private var gReporter: CrashReporter?
private var gExceptionWritten: sig_atomic_t = 0
private var gHandlingSignal: sig_atomic_t = 0
private var gSignalPath: UnsafeMutablePointer<CChar>?
private let gSignalSlots = 32
private let gSignalNames: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> = {
    let names = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: gSignalSlots)
    names.initialize(repeating: nil, count: gSignalSlots)
    return names
}()
private let gPreviousActions: UnsafeMutablePointer<sigaction> = {
    let actions = UnsafeMutablePointer<sigaction>.allocate(capacity: gSignalSlots)
    actions.initialize(repeating: sigaction(), count: gSignalSlots)
    return actions
}()
private let gFaultFrame = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 1)
private let gFrameCapacity: Int32 = 128
private let gFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: Int(gFrameCapacity))
private var gAltStack: UnsafeMutableRawPointer?

private let fatalSignals: [(Int32, String)] = [
    (SIGABRT, "SIGABRT"), (SIGBUS, "SIGBUS"), (SIGFPE, "SIGFPE"), (SIGILL, "SIGILL"),
    (SIGSEGV, "SIGSEGV"), (SIGSYS, "SIGSYS"), (SIGTRAP, "SIGTRAP"),
]

private func same(_ a: (@convention(c) (NSException) -> Void)?, _ b: @convention(c) (NSException) -> Void) -> Bool {
    guard let a = a else { return false }
    return unsafeBitCast(a, to: UnsafeRawPointer.self) == unsafeBitCast(b, to: UnsafeRawPointer.self)
}

private typealias SignalAction = @convention(c) (Int32, UnsafeMutablePointer<__siginfo>?, UnsafeMutableRawPointer?) -> Void

private func isOurs(_ action: sigaction) -> Bool {
    guard action.sa_flags & SA_SIGINFO != 0, let handler = action.__sigaction_u.__sa_sigaction else { return false }
    let ours: SignalAction = apiStudioSignalHandler
    return unsafeBitCast(handler, to: UnsafeRawPointer.self) == unsafeBitCast(ours, to: UnsafeRawPointer.self)
}

private func apiStudioExceptionHandler(_ exception: NSException) {
    gReporter?.handle(exception)
    gPreviousExceptionHandler?(exception)
}

private func apiStudioSignalHandler(_ signal: Int32, _ info: UnsafeMutablePointer<__siginfo>?, _ context: UnsafeMutableRawPointer?) {
    if gExceptionWritten == 0 && gHandlingSignal == 0 {
        gHandlingSignal = 1
        writeSignalReport(signal, faultAddress: faultingPC(context))
    }
    // Chain: put back whatever was there before (another SDK, or the default) and re-raise.
    if signal > 0 && Int(signal) < gSignalSlots {
        sigaction(signal, gPreviousActions.advanced(by: Int(signal)), nil)
    }
    raise(signal)
}

/// The instruction that crashed. `backtrace()` in a handler starts at the handler and,
/// past `_sigtramp`, continues at the crashed function's caller, so this frame is
/// only in the saved thread state.
private func faultingPC(_ context: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let context = context else { return nil }
    let ucontext = context.assumingMemoryBound(to: ucontext_t.self)
    guard let machine = ucontext.pointee.uc_mcontext else { return nil }
    #if arch(arm64)
    return UnsafeMutableRawPointer(bitPattern: UInt(machine.pointee.__ss.__pc))
    #elseif arch(x86_64)
    return UnsafeMutableRawPointer(bitPattern: UInt(machine.pointee.__ss.__rip))
    #else
    return nil
    #endif
}

/// Async-signal-safe: open/write/close and backtrace_symbols_fd only. The file is
///
///     SIGSEGV
///     0  Shop  0x… crashedFunction + 24        (the faulting instruction, when known)
///     --
///     0  Shop  0x… writeSignalReport + 40      (backtrace from inside the handler)
///     …
///
/// with frames in the `Thread.callStackSymbols` format the backend parses.
func writeSignalReport(_ signal: Int32, faultAddress: UnsafeMutableRawPointer? = nil) {
    guard let path = gSignalPath else { return }
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    if fd < 0 { return }
    if signal > 0, Int(signal) < gSignalSlots, let name = gSignalNames[Int(signal)] {
        _ = write(fd, name, strlen(name))
    } else {
        _ = write(fd, "SIGNAL", 6)
    }
    _ = write(fd, "\n", 1)
    if let faultAddress = faultAddress {
        gFaultFrame.pointee = faultAddress
        backtrace_symbols_fd(gFaultFrame, 1, fd)
    }
    _ = write(fd, "--\n", 3)
    let count = backtrace(gFrames, gFrameCapacity)
    backtrace_symbols_fd(gFrames, count, fd)
    close(fd)
}

/// Writes fatal crashes to disk synchronously; `collectPending(in:)` turns them into
/// error events on the next launch. Never touches the network.
final class CrashReporter {
    static let exceptionFileName = "crash-exception.json"
    static let signalFileName = "crash-signal.txt"
    static let contextFileName = "crash-context.json"

    let directory: URL
    private let context: () -> CrashContext?
    private var installed = false

    init(directory: URL, context: @escaping () -> CrashContext?) {
        self.directory = directory
        self.context = context
    }

    func install() {
        guard !installed else { return }
        installed = true
        gReporter = self
        gExceptionWritten = 0
        gHandlingSignal = 0

        let previous = NSGetUncaughtExceptionHandler()
        // Installing twice must not make the handler call itself.
        if !same(previous, apiStudioExceptionHandler) { gPreviousExceptionHandler = previous }
        NSSetUncaughtExceptionHandler(apiStudioExceptionHandler)

        free(gSignalPath)
        gSignalPath = strdup(directory.appendingPathComponent(CrashReporter.signalFileName).path)
        installAltStack()
        for (signal, name) in fatalSignals {
            if gSignalNames[Int(signal)] == nil { gSignalNames[Int(signal)] = strdup(name) }
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = apiStudioSignalHandler
            action.sa_flags = SA_ONSTACK | SA_SIGINFO
            sigemptyset(&action.sa_mask)
            var old = sigaction()
            sigaction(signal, &action, &old)
            if !isOurs(old) {
                gPreviousActions[Int(signal)] = old
            }
        }
    }

    func uninstall() {
        guard installed else { return }
        installed = false
        if same(NSGetUncaughtExceptionHandler(), apiStudioExceptionHandler) {
            NSSetUncaughtExceptionHandler(gPreviousExceptionHandler)
        }
        for (signal, _) in fatalSignals {
            var current = sigaction()
            sigaction(signal, nil, &current)
            if isOurs(current) {
                sigaction(signal, gPreviousActions.advanced(by: Int(signal)), nil)
            }
        }
        if gReporter === self { gReporter = nil }
    }

    /// A stack overflow leaves no stack for the handler, so it runs on its own (main thread only).
    private func installAltStack() {
        guard gAltStack == nil else { return }
        let size = Int(max(SIGSTKSZ, 64 * 1024))
        guard let stack = malloc(size) else { return }
        var altStack = stack_t(ss_sp: stack, ss_size: size, ss_flags: 0)
        if sigaltstack(&altStack, nil) == 0 { gAltStack = stack } else { free(stack) }
    }

    /// Uncaught NSException: still a normal thread, so Foundation is safe, but write
    /// synchronously and never wait on a lock another thread might hold.
    func handle(_ exception: NSException) {
        gExceptionWritten = 1
        writeException(type: exception.name.rawValue, reason: exception.reason,
                       stack: exception.callStackSymbols, context: context())
    }

    func writeException(type: String, reason: String?, stack: [String], context: CrashContext?) {
        let context = context ?? CrashReporter.readContext(in: directory)
        let trace = stack.joined(separator: "\n")
        let event = ErrorEvent(
            exceptionType: String(type.prefix(200)),
            message: reason.map { String($0.prefix(ApiStudioClient.maxMessageChars)) },
            stackTrace: trace.isEmpty ? nil : String(trace.prefix(ApiStudioClient.maxStackChars)),
            fatal: true, handled: false, timestamp: ISO8601.now(),
            breadcrumbs: context?.breadcrumbs,
            sessionId: context?.sessionId, device: context?.device, app: context?.app, user: context?.user,
            sdk: context?.sdk
        )
        guard let data = try? JSONEncoder().encode(event) else { return }
        try? data.write(to: directory.appendingPathComponent(CrashReporter.exceptionFileName), options: .atomic)
    }

    static func writeContext(_ context: CrashContext, in directory: URL) {
        guard let data = try? JSONEncoder().encode(context) else { return }
        try? data.write(to: directory.appendingPathComponent(contextFileName), options: .atomic)
    }

    static func readContext(in directory: URL) -> CrashContext? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(contextFileName)) else { return nil }
        return try? JSONDecoder().decode(CrashContext.self, from: data)
    }

    /// Crashes the last launch wrote, as events to send. Deletes the files.
    static func collectPending(in directory: URL) -> [ErrorEvent] {
        let fileManager = FileManager.default
        var events: [ErrorEvent] = []
        let exceptionURL = directory.appendingPathComponent(exceptionFileName)
        let signalURL = directory.appendingPathComponent(signalFileName)
        if let data = try? Data(contentsOf: exceptionURL), var event = try? JSONDecoder().decode(ErrorEvent.self, from: data) {
            // The handler writes raw frames; demangling waits for a normal launch.
            event.stackTrace = event.stackTrace.map {
                Demangler.frames($0.components(separatedBy: "\n")).joined(separator: "\n")
            }
            events.append(event)
        }
        if events.isEmpty, let text = try? String(contentsOf: signalURL, encoding: .utf8), !text.isEmpty {
            let attributes = try? fileManager.attributesOfItem(atPath: signalURL.path)
            let crashedAt = (attributes?[.modificationDate] as? Date) ?? Date()
            events.append(signalEvent(from: text, at: crashedAt, context: readContext(in: directory)))
        }
        try? fileManager.removeItem(at: exceptionURL)
        try? fileManager.removeItem(at: signalURL)
        return events
    }

    static func signalEvent(from text: String, at date: Date, context: CrashContext?) -> ErrorEvent {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let name = lines.isEmpty ? "SIGNAL" : lines.removeFirst()
        var frames: [String] = []
        if let separator = lines.firstIndex(of: "--") {
            frames = Array(lines[..<separator]) // the faulting instruction
            lines.removeFirst(separator + 1)
        }
        // The top of the handler's backtrace is the SDK's handler and the kernel trampoline.
        if let trampoline = lines.firstIndex(where: { $0.contains("_sigtramp") }) {
            lines.removeFirst(trampoline + 1)
        }
        // Depending on the frame, the handler's backtrace may start with the faulting one again.
        if let fault = frames.last.flatMap(address), let next = lines.first.flatMap(address), fault == next {
            lines.removeFirst()
        }
        frames += lines
        let trace = renumber(Demangler.frames(frames)).joined(separator: "\n")
        return ErrorEvent(
            exceptionType: name,
            message: "Fatal signal \(name)\(signalHint(name))",
            stackTrace: trace.isEmpty ? nil : String(trace.prefix(ApiStudioClient.maxStackChars)),
            fatal: true, handled: false, timestamp: ISO8601.string(from: date),
            breadcrumbs: context?.breadcrumbs,
            sessionId: context?.sessionId, device: context?.device, app: context?.app, user: context?.user,
            sdk: context?.sdk ?? SdkInfo(name: "api_studio.ios", version: ApiStudio.sdkVersion, platform: "ios")
        )
    }

    private static func address(_ frame: String) -> Substring? {
        frame.split(separator: " ", omittingEmptySubsequences: true).first { $0.hasPrefix("0x") }
    }

    /// `0  Shop  0x…` style frame numbers, top first, after frames were removed.
    private static func renumber(_ frames: [String]) -> [String] {
        frames.enumerated().map { index, frame in
            let digits = frame.prefix { $0.isNumber }
            guard !digits.isEmpty else { return frame }
            let number = String(index)
            return number.padding(toLength: max(digits.count, number.count), withPad: " ", startingAt: 0) + frame.dropFirst(digits.count)
        }
    }

    private static func signalHint(_ name: String) -> String {
        switch name {
        case "SIGTRAP": return " (a Swift runtime error such as fatalError, a force unwrap of nil, or an out-of-range index)"
        case "SIGSEGV", "SIGBUS": return " (bad memory access)"
        case "SIGABRT": return " (abort)"
        default: return ""
        }
    }
}
