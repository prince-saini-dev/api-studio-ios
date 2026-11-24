// Test helper, not part of the SDK: starts API Studio, then crashes the way argv[2] says.
// Used by CrashProbeTests to check the real handlers end to end on macOS.
import ApiStudio
import Foundation

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    print("usage: CrashProbe <storage-directory> exception|signal|fatal")
    exit(2)
}

var options = ApiStudioOptions()
options.storageDirectory = URL(fileURLWithPath: arguments[1], isDirectory: true)
options.baseURL = "http://127.0.0.1:9" // nothing listens there; uploads just fail
options.captureNetwork = false
options.app = AppInfo(name: "CrashProbe", version: "1.0", build: "7")
ApiStudio.start(apiKey: "test-key", options: options)
ApiStudio.setUser(UserInfo(id: "tester-7"))
ApiStudio.addBreadcrumb(category: "navigation", message: "Cart → Checkout")
Thread.sleep(forTimeInterval: 1.5) // let the crash context file be written

@inline(never) func crashWithSignal() {
    let pointer = UnsafeMutablePointer<Int>(bitPattern: 8)!
    pointer.pointee = 42
}

switch arguments[2] {
case "exception":
    NSArray().object(at: 3)
case "signal":
    crashWithSignal()
case "fatal":
    fatalError("checkout total was nil")
default:
    exit(3)
}
exit(0)
