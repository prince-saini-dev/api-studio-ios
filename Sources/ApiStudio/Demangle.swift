import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Turns mangled Swift symbols in stack frames (`$s4Shop12CartViewModelC8checkoutyyF`)
/// into readable ones (`Shop.CartViewModel.checkout() -> ()`), using the Swift runtime's
/// own demangler. Never called from a signal handler: crash files are demangled on the
/// next launch. Frames it cannot demangle are left as they are.
enum Demangler {
    private typealias SwiftDemangle = @convention(c) (
        UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32
    ) -> UnsafeMutablePointer<CChar>?

    private static let demangle: SwiftDemangle? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil } // RTLD_DEFAULT
        return unsafeBitCast(symbol, to: SwiftDemangle.self)
    }()

    /// `N  Image  0x…  symbol + offset`
    private static let frame = try? NSRegularExpression(pattern: #"^(\d+\s+\S+\s+0x[0-9a-fA-F]+\s+)(\S+)( \+ \d+)$"#)

    static func symbol(_ mangled: String) -> String? {
        guard let demangle = demangle, mangled.hasPrefix("$s") || mangled.hasPrefix("_$s") || mangled.hasPrefix("$S") else { return nil }
        let name = mangled.hasPrefix("_") ? String(mangled.dropFirst()) : mangled
        return name.withCString { pointer -> String? in
            guard let result = demangle(pointer, strlen(pointer), nil, nil, 0) else { return nil }
            defer { free(result) }
            return String(cString: result)
        }
    }

    static func frameLine(_ line: String) -> String {
        guard let regex = frame,
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let prefix = Range(match.range(at: 1), in: line),
              let symbolRange = Range(match.range(at: 2), in: line),
              let suffix = Range(match.range(at: 3), in: line),
              let readable = symbol(String(line[symbolRange])) else { return line }
        return String(line[prefix]) + readable + String(line[suffix])
    }

    static func frames(_ lines: [String]) -> [String] {
        lines.map(frameLine)
    }
}
