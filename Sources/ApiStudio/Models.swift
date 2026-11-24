import Foundation

// Wire types for the API Studio ingestion protocol (backend docs/sdk-protocol.md).
// Optional fields that are nil are left out of the JSON.

public struct SdkInfo: Codable, Equatable {
    public var name: String
    public var version: String
    public var platform: String
}

public struct DeviceInfo: Codable, Equatable {
    public var os: String?
    public var osVersion: String?
    public var model: String?
    public var installId: String?

    enum CodingKeys: String, CodingKey {
        case os, model
        case osVersion = "os_version"
        case installId = "install_id"
    }
}

/// The app release: the portal shows it as `version+build`.
public struct AppInfo: Codable, Equatable {
    public var name: String?
    public var version: String?
    public var build: String?

    public init(name: String? = nil, version: String? = nil, build: String? = nil) {
        self.name = name
        self.version = version
        self.build = build
    }

    /// Name, version and build from the main bundle's Info.plist.
    public static var fromMainBundle: AppInfo {
        let info = Bundle.main.infoDictionary ?? [:]
        return AppInfo(
            name: (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String),
            version: info["CFBundleShortVersionString"] as? String,
            build: info["CFBundleVersion"] as? String
        )
    }

    func merged(over base: AppInfo?) -> AppInfo {
        AppInfo(name: name ?? base?.name, version: version ?? base?.version, build: build ?? base?.build)
    }
}

/// The signed-in user or tester. The portal's tester filter uses these.
public struct UserInfo: Codable, Equatable {
    public var id: String?
    public var email: String?
    public var name: String?

    public init(id: String? = nil, email: String? = nil, name: String? = nil) {
        self.id = id
        self.email = email
        self.name = name
    }
}

public struct LogPayload: Codable, Equatable {
    public var headers: [String: String]?
    public var body: JSONValue?
    public var sizeBytes: Int?

    enum CodingKeys: String, CodingKey {
        case headers, body
        case sizeBytes = "size_bytes"
    }
}

/// One API log, as sent to `POST /api/v1/logs/batch`.
public struct ApiLog: Codable, Equatable {
    public var method: String
    public var url: String
    public var statusCode: Int
    public var durationMs: Int
    /// `success`, `error` or `cancelled`.
    public var status: String
    public var queryParams: [String: JSONValue]?
    public var request: LogPayload?
    public var response: LogPayload?
    public var error: String?
    public var isTruncated: Bool
    public var timestamp: String
    public var sessionId: String?
    public var device: DeviceInfo?
    public var app: AppInfo?
    public var user: UserInfo?
    public var sdk: SdkInfo?

    enum CodingKeys: String, CodingKey {
        case method, url, status, request, response, error, timestamp, device, app, user, sdk
        case statusCode = "status_code"
        case durationMs = "duration_ms"
        case queryParams = "query_params"
        case isTruncated = "is_truncated"
        case sessionId = "session_id"
    }
}

public struct Breadcrumb: Codable, Equatable {
    public var timestamp: String?
    /// `http`, `navigation`, `log`, `user`, or your own.
    public var category: String
    public var message: String?
    /// `debug`, `info`, `warning` or `error`.
    public var level: String?
    public var data: [String: JSONValue]?

    public init(category: String, message: String? = nil, level: String? = nil, data: [String: JSONValue]? = nil, timestamp: String? = nil) {
        self.category = category
        self.message = message
        self.level = level
        self.data = data
        self.timestamp = timestamp
    }
}

/// One crash or error, as sent to `POST /api/v1/errors/batch`.
public struct ErrorEvent: Codable, Equatable {
    public var exceptionType: String
    public var message: String?
    public var stackTrace: String?
    public var fatal: Bool
    public var handled: Bool
    public var timestamp: String
    public var fingerprint: [String]?
    public var breadcrumbs: [Breadcrumb]?
    public var tags: [String: String]?
    public var extra: [String: JSONValue]?
    public var sessionId: String?
    public var device: DeviceInfo?
    public var app: AppInfo?
    public var user: UserInfo?
    public var sdk: SdkInfo?

    enum CodingKeys: String, CodingKey {
        case message, fatal, handled, timestamp, fingerprint, breadcrumbs, tags, extra, device, app, user, sdk
        case exceptionType = "exception_type"
        case stackTrace = "stack_trace"
        case sessionId = "session_id"
    }
}

/// Extra details for `ApiStudio.captureError`.
public struct CaptureContext {
    public var message: String?
    public var tags: [String: String]
    public var extra: [String: JSONValue]
    /// Overrides automatic grouping in the portal.
    public var fingerprint: [String]
    public var fatal: Bool
    public var handled: Bool

    public init(message: String? = nil, tags: [String: String] = [:], extra: [String: JSONValue] = [:],
                fingerprint: [String] = [], fatal: Bool = false, handled: Bool = true) {
        self.message = message
        self.tags = tags
        self.extra = extra
        self.fingerprint = fingerprint
        self.fatal = fatal
        self.handled = handled
    }
}

/// The context a crash on the next launch is reported with: whatever was true when the app died.
struct CrashContext: Codable {
    var sessionId: String
    var device: DeviceInfo
    var app: AppInfo?
    var user: UserInfo?
    var sdk: SdkInfo
    var breadcrumbs: [Breadcrumb]
}
