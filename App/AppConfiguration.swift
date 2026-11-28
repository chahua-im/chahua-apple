import ChahuaAPI
import Foundation

enum AppConfiguration {
    /// Public links belong to the application, not its API or asset-serving origin.
    static let applicationURL = URL(string: "https://chahua.app")!

    static let apiConfiguration: ChahuaConfiguration = {
        let arguments = ProcessInfo.processInfo.arguments
        let rawValue: String?
        if let index = arguments.firstIndex(of: "--api") {
            guard arguments.indices.contains(index + 1) else {
                preconditionFailure("--api requires an HTTP or HTTPS URL.")
            }
            rawValue = arguments[index + 1]
        } else {
            rawValue = Bundle.main.object(forInfoDictionaryKey: "APIBaseURL") as? String
        }

        guard
            let rawValue,
            let baseURL = URL(string: rawValue),
            let scheme = baseURL.scheme?.lowercased(),
            ["http", "https"].contains(scheme),
            baseURL.host != nil
        else {
            preconditionFailure("APIBaseURL or --api must specify a valid HTTP or HTTPS URL.")
        }

        return ChahuaConfiguration(baseURL: baseURL, appVersion: appVersionHeader)
    }()

    static let version: (number: String, build: String) = {
        guard
            let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String,
            !number.isEmpty,
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            !build.isEmpty
        else {
            preconditionFailure("App version or build number is missing.")
        }
        return (number, build)
    }()

    private static var appVersionHeader: String {
        #if os(iOS)
            let platform = "ios"
        #elseif os(macOS)
            let platform = "macos"
        #else
            #error("Unsupported Chahua platform")
        #endif

        return "\(platform)-\(version.number)-\(version.build)"
    }
}
