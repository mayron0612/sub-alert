//
//  Reddit_notificationsApp.swift
//  Reddit.notifications
//

import SwiftUI
import SwiftData
import UserNotifications
import Observation

// MARK: - App State (shared access for AppDelegate)
class AppState {
    static let shared = AppState()
    var modelContainer: ModelContainer?
}

// MARK: - Server Sync (talks to the NAS service)
@Observable
final class ServerSync {
    static let shared = ServerSync()

    var lastStatus = "Not synced yet"
    var reachable = false
    var isSyncing = false

    // Update-check state
    var latestVersion: String?
    var latestBuild: Int?
    var updateAvailable = false
    var updateCheckMessage = ""

    /// This build's marketing version, e.g. "1.0".
    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }
    /// This build's build number, e.g. "1".
    var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    private let apiKey = "YOUR_API_KEY_HERE"

    /// Base URL of the NAS service, from Settings. Nil if unset/invalid.
    private var baseURL: URL? {
        let raw = (UserDefaults.standard.string(forKey: "serverURL") ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    /// Dev builds use the APNs sandbox; App Store builds use production.
    private var environment: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    // Payloads matching the FastAPI models on the NAS.
    private struct ServerSubreddit: Codable {
        let name: String
        let keywords: [String]
        let exclude_keywords: [String]
        let active: Bool
        let refresh_interval: Int
    }
    private struct SubredditListBody: Codable {
        let device_token: String
        let subreddits: [ServerSubreddit]
    }
    private struct DeviceTokenBody: Codable {
        let device_token: String
        let apns_environment: String
        let name: String
        let model: String
        let os_version: String
    }
    private struct AppVersionInfo: Codable {
        let version: String
        let build: Int
    }

    /// Push the full subreddit list and the device token to the NAS.
    func syncAll(context: ModelContext) async {
        guard baseURL != nil else {
            lastStatus = "No server URL set"
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        let subs = (try? context.fetch(FetchDescriptor<Subreddit>())) ?? []
        await syncSubreddits(subs)

        if let token = UserDefaults.standard.string(forKey: "deviceToken"),
           token.count == 64 {
            await registerDeviceToken(token)
        }
    }

    func syncSubreddits(_ subreddits: [Subreddit]) async {
        guard let url = baseURL?.appendingPathComponent("subreddits") else { return }
        guard let token = UserDefaults.standard.string(forKey: "deviceToken"), token.count == 64 else { return }
        let body = SubredditListBody(
            device_token: token,
            subreddits: subreddits.map {
                ServerSubreddit(name: $0.name, keywords: $0.keywords,
                                exclude_keywords: $0.excludeKeywords,
                                active: $0.isActive, refresh_interval: $0.refreshInterval)
            }
        )
        let ok = await send(url, method: "PUT", body: body)
        reachable = ok
        lastStatus = ok
            ? "Synced \(subreddits.count) subreddit(s) at \(timestamp())"
            : "Sync failed at \(timestamp())"
    }

    func registerDeviceToken(_ token: String) async {
        guard let url = baseURL?.appendingPathComponent("device-token") else { return }
        #if os(iOS)
        let deviceName  = UIDevice.current.name
        let deviceModel = UIDevice.current.model
        let osVersion   = "iOS \(UIDevice.current.systemVersion)"
        #else
        let deviceName  = Host.current().localizedName ?? "Mac"
        let deviceModel = "Mac"
        let osVersion   = "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #endif
        let body = DeviceTokenBody(
            device_token: token,
            apns_environment: environment,
            name: deviceName,
            model: deviceModel,
            os_version: osVersion
        )
        _ = await send(url, method: "POST", body: body)
    }

    func sendTestNotification() async -> Bool {
        guard let base = baseURL else {
            lastStatus = "No server URL set"
            return false
        }
        var comps = URLComponents(url: base.appendingPathComponent("test-notification"),
                                  resolvingAgainstBaseURL: false)!
        if let token = UserDefaults.standard.string(forKey: "deviceToken"), !token.isEmpty {
            comps.queryItems = [URLQueryItem(name: "device_token", value: token)]
        }
        guard let url = comps.url else {
            lastStatus = "No server URL set"
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        req.timeoutInterval = 15
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let ok = code == 200
            lastStatus = ok ? "Test notification sent" : "Test failed (HTTP \(code))"
            return ok
        } catch {
            lastStatus = "Test failed — \(error.localizedDescription)"
            return false
        }
    }

    func checkHealth() async {
        guard let url = baseURL?.appendingPathComponent("health") else {
            reachable = false
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            reachable = (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            reachable = false
        }
    }

    /// Ask the NAS for the latest published build and compare to this one.
    func checkForUpdate() async {
        guard let url = baseURL?.appendingPathComponent("app-version") else {
            updateCheckMessage = "No server URL set"
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                updateCheckMessage = "Couldn't check for updates"
                return
            }
            let info = try JSONDecoder().decode(AppVersionInfo.self, from: data)
            latestVersion = info.version
            latestBuild = info.build
            updateAvailable = info.build > (Int(currentBuild) ?? 0)
            updateCheckMessage = updateAvailable ? "" : "You're on the latest version!"
        } catch {
            updateCheckMessage = "Couldn't check for updates"
        }
    }

    private func send<T: Encodable>(_ url: URL, method: String, body: T) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        req.timeoutInterval = 15
        do {
            req.httpBody = try JSONEncoder().encode(body)
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()

    private func timestamp() -> String {
        Self.timestampFormatter.string(from: Date())
    }
}

// MARK: - App Delegate (iOS only)
#if os(iOS)
class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if granted {
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
            if let error { print("Notification permission error: \(error)") }
        }
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let token = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
        UserDefaults.standard.set(token, forKey: "deviceToken")
        print("APNs Device Token: \(token)")
        // Register the token with the NAS as soon as we have it.
        Task { await ServerSync.shared.registerDeviceToken(token) }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        print("Failed to register for remote notifications: \(error)")
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
        savePostFromNotification(notification.request.content.userInfo, date: notification.date)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        savePostFromNotification(response.notification.request.content.userInfo,
                                 date: response.notification.date)
        if let urlString = response.notification.request.content.userInfo["url"] as? String,
           let url = URL(string: urlString) {
            DispatchQueue.main.async {
                UIApplication.shared.open(url)
            }
        }
        completionHandler()
    }

    private func savePostFromNotification(_ userInfo: [AnyHashable: Any], date: Date = Date()) {
        guard
            let postID    = userInfo["postID"]         as? String,
            let subreddit = userInfo["subreddit"]      as? String,
            let title     = userInfo["title"]          as? String,
            let author    = userInfo["author"]         as? String,
            let url       = userInfo["url"]            as? String,
            let keyword   = userInfo["matchedKeyword"] as? String,
            let container = AppState.shared.modelContainer
        else { return }

        let context = container.mainContext
        var descriptor = FetchDescriptor<MatchedPost>(
            predicate: #Predicate { $0.postID == postID }
        )
        descriptor.fetchLimit = 1
        if (try? context.fetch(descriptor))?.isEmpty == false { return }

        let post = MatchedPost(
            postID: postID, subreddit: subreddit, title: title,
            author: author, url: url, matchedKeyword: keyword, receivedAt: date
        )
        context.insert(post)
        try? context.save()
    }
}
#endif

// MARK: - App Entry Point
@main
struct Reddit_notificationsApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif

    init() {
        // Seed the default NAS server URL into UserDefaults so networking
        // works on first launch, before the user ever opens Settings.
        UserDefaults.standard.register(defaults: ["serverURL": "https://api.reddit-alert.com"])

        // Migrate devices still pointing at the old local NAS.
        if UserDefaults.standard.string(forKey: "serverURL") == "http://192.168.1.103:8787" {
            UserDefaults.standard.set("https://api.reddit-alert.com", forKey: "serverURL")
        }
    }

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([Subreddit.self, MatchedPost.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            AppState.shared.modelContainer = container
            return container
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .modelContainer(sharedModelContainer)
        #if os(macOS)
        .defaultSize(width: 480, height: 680)
        .windowResizability(.contentMinSize)
        #endif
    }
}
