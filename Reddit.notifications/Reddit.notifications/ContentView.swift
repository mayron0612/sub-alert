//
//  ContentView.swift
//  Reddit.notifications
//

import SwiftUI
import SwiftData
import UserNotifications

/// Compact label for a refresh interval in seconds.
func refreshLabel(_ seconds: Int) -> String {
    switch seconds {
    case 5:   return "5s"
    case 30:  return "30s"
    case 60:  return "1m"
    case 300: return "5m"
    default:  return "\(seconds)s"
    }
}

/// The refresh-rate picker, shared by the Add and Edit screens.
struct RefreshRatePicker: View {
    @Binding var interval: Int

    var body: some View {
        Picker("Refresh rate", selection: $interval) {
            Text("Every 5 seconds").tag(5)
            Text("Every 30 seconds").tag(30)
            Text("Every minute").tag(60)
            Text("Every 5 minutes").tag(300)
        }
    }
}

// MARK: - Root Tab View
struct ContentView: View {
    @AppStorage("darkMode") private var darkMode = false
    @AppStorage("historyRetentionDays") private var historyRetentionDays = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        TabView {
            WatchingView()
                .tabItem {
                    Label("Watching", systemImage: "bell.fill")
                }

            HistoryView()
                .tabItem {
                    Label("History", systemImage: "clock.fill")
                }

            SettingsView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
        }
        .preferredColorScheme(darkMode ? .dark : .light)
        .task {
            await processDeliveredNotifications()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task { await ServerSync.shared.syncAll(context: modelContext) }
                cleanHistory()
                Task { await processDeliveredNotifications() }
            }
        }
    }

    private func processDeliveredNotifications() async {
        #if os(iOS)
        let notifications = await UNUserNotificationCenter.current().deliveredNotifications()
        for notification in notifications {
            savePost(from: notification.request.content.userInfo, date: notification.date)
        }
        #endif
    }

    private func savePost(from userInfo: [AnyHashable: Any], date: Date = Date()) {
        guard
            let postID    = userInfo["postID"]         as? String,
            let subreddit = userInfo["subreddit"]      as? String,
            let title     = userInfo["title"]          as? String,
            let author    = userInfo["author"]         as? String,
            let url       = userInfo["url"]            as? String,
            let keyword   = userInfo["matchedKeyword"] as? String
        else { return }

        var descriptor = FetchDescriptor<MatchedPost>(
            predicate: #Predicate { $0.postID == postID }
        )
        descriptor.fetchLimit = 1
        if (try? modelContext.fetch(descriptor))?.isEmpty == false { return }

        let post = MatchedPost(
            postID: postID, subreddit: subreddit, title: title,
            author: author, url: url, matchedKeyword: keyword, receivedAt: date
        )
        modelContext.insert(post)
        try? modelContext.save()
    }

    private func cleanHistory() {
        guard historyRetentionDays > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(historyRetentionDays) * 86_400)
        try? modelContext.delete(model: MatchedPost.self, where: #Predicate { $0.receivedAt < cutoff })
    }
}

// MARK: - Watching Tab
struct WatchingView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Subreddit.createdAt, order: .reverse) private var subreddits: [Subreddit]
    @State private var showingAddSheet = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if subreddits.isEmpty {
                        ContentUnavailableView(
                            "No Subreddits",
                            systemImage: "bell.slash",
                            description: Text("Tap + to start watching a subreddit")
                        )
                    } else {
                        List {
                            ForEach(subreddits) { subreddit in
                                NavigationLink(destination: SubredditDetailView(subreddit: subreddit)) {
                                    SubredditRow(subreddit: subreddit)
                                }
                            }
                            .onDelete(perform: deleteSubreddits)
                        }
                    }
                }

                Button(action: { showingAddSheet = true }) {
                    Image(systemName: "plus")
                        .font(.title2.weight(.semibold))
                        .frame(width: 56, height: 56)
                        .background(Color.accentColor)
                        .foregroundStyle(.white)
                        .clipShape(Circle())
                        .shadow(radius: 4, y: 2)
                }
                .padding(.trailing, 20)
                .padding(.bottom, 20)
            }
            .navigationTitle("Watching")
            .sheet(isPresented: $showingAddSheet) {
                AddSubredditView()
            }
        }
    }

    private func deleteSubreddits(at offsets: IndexSet) {
        for index in offsets { modelContext.delete(subreddits[index]) }
        Task { await ServerSync.shared.syncAll(context: modelContext) }
    }
}

// MARK: - Subreddit Row
struct SubredditRow: View {
    @Bindable var subreddit: Subreddit
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("r/\(subreddit.name)")
                    .font(.headline)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                    Text(refreshLabel(subreddit.refreshInterval))
                    Text("·")
                    Text(subreddit.keywords.isEmpty
                         ? "All posts"
                         : subreddit.keywords.joined(separator: ", "))
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: $subreddit.isActive)
                .labelsHidden()
                .onChange(of: subreddit.isActive) {
                    Task { await ServerSync.shared.syncAll(context: modelContext) }
                }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Add Subreddit Sheet
struct AddSubredditView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var keywordInput = ""
    @State private var keywords: [String] = []
    @State private var excludeInput = ""
    @State private var excludeKeywords: [String] = []
    @State private var refreshInterval = 60

    var body: some View {
        NavigationStack {
            Form {
                Section("Subreddit") {
                    HStack {
                        Text("r/")
                            .foregroundStyle(.secondary)
                        TextField("MachineLearning", text: $name)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                }

                Section {
                    RefreshRatePicker(interval: $refreshInterval)
                } header: {
                    Text("Refresh Rate")
                } footer: {
                    Text("How often the NAS checks this subreddit. 5s and 30s poll aggressively — fine for one or two subreddits, but watching many at once may hit Reddit's rate limit.")
                }

                Section {
                    HStack {
                        TextField("Add keyword", text: $keywordInput)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .onSubmit { addKeyword() }
                        Button(action: addKeyword) {
                            Image(systemName: "plus.circle.fill")
                        }
                        .disabled(keywordInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    ForEach(keywords, id: \.self) { keyword in
                        HStack {
                            Text(keyword)
                            Spacer()
                            Button {
                                keywords.removeAll { $0 == keyword }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text("Keywords")
                } footer: {
                    Text("Leave empty to get notified on every post. Use * as a wildcard — e.g. \"iPhone * Max\".")
                }

                Section {
                    HStack {
                        TextField("Add exclude keyword", text: $excludeInput)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .onSubmit { addExclude() }
                        Button(action: addExclude) {
                            Image(systemName: "plus.circle.fill")
                        }
                        .disabled(excludeInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    ForEach(excludeKeywords, id: \.self) { keyword in
                        HStack {
                            Text(keyword)
                            Spacer()
                            Button {
                                excludeKeywords.removeAll { $0 == keyword }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text("Exclude Keywords")
                } footer: {
                    Text("Skip notifications when a post title contains any of these words.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Subreddit")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func addKeyword() {
        let kw = keywordInput.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty, !keywords.contains(kw) else { return }
        keywords.append(kw)
        keywordInput = ""
    }

    private func addExclude() {
        let kw = excludeInput.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty, !excludeKeywords.contains(kw) else { return }
        excludeKeywords.append(kw)
        excludeInput = ""
    }

    private func save() {
        var cleaned = name.trimmingCharacters(in: .whitespaces)
        if cleaned.hasPrefix("r/") { cleaned = String(cleaned.dropFirst(2)) }
        guard !cleaned.isEmpty else { return }
        modelContext.insert(Subreddit(name: cleaned, keywords: keywords,
                                      excludeKeywords: excludeKeywords,
                                      refreshInterval: refreshInterval))
        Task { await ServerSync.shared.syncAll(context: modelContext) }
        dismiss()
    }
}

// MARK: - Subreddit Detail (Edit Keywords)
struct SubredditDetailView: View {
    @Bindable var subreddit: Subreddit
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var keywordInput = ""
    @State private var excludeInput = ""
    @State private var showingRename = false
    @State private var renameText = ""

    var body: some View {
        Form {
            Section("Status") {
                LabeledContent("Watching") {
                    Text(subreddit.isActive ? "Active" : "Paused")
                        .foregroundStyle(subreddit.isActive ? .green : .secondary)
                }
            }

            Section {
                HStack {
                    TextField("Add keyword", text: $keywordInput)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit { addKeyword() }
                    Button(action: addKeyword) {
                        Image(systemName: "plus.circle.fill")
                    }
                    .disabled(keywordInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ForEach(subreddit.keywords, id: \.self) { keyword in
                    HStack {
                        Text(keyword)
                        Spacer()
                        Button {
                            subreddit.keywords.removeAll { $0 == keyword }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                Text("Keywords")
            } footer: {
                Text("Leave empty to get notified on every post. Use * as a wildcard — e.g. \"iPhone * Max\".")
            }

            Section {
                HStack {
                    TextField("Add exclude keyword", text: $excludeInput)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit { addExclude() }
                    Button(action: addExclude) {
                        Image(systemName: "plus.circle.fill")
                    }
                    .disabled(excludeInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ForEach(subreddit.excludeKeywords, id: \.self) { keyword in
                    HStack {
                        Text(keyword)
                        Spacer()
                        Button {
                            subreddit.excludeKeywords.removeAll { $0 == keyword }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                Text("Exclude Keywords")
            } footer: {
                Text("Skip notifications when a post title contains any of these words.")
            }

            Section {
                RefreshRatePicker(interval: $subreddit.refreshInterval)
            } header: {
                Text("Refresh Rate")
            } footer: {
                Text("5s and 30s poll Reddit aggressively and may hit rate limits if you watch several subreddits.")
            }

            Section {
                Button(role: .destructive, action: delete) {
                    Label("Remove", systemImage: "trash")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("r/\(subreddit.name)")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    renameText = subreddit.name
                    showingRename = true
                } label: {
                    HStack(spacing: 4) {
                        Text("r/\(subreddit.name)")
                            .font(.headline)
                        Image(systemName: "pencil")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.primary)
            }
        }
        .alert("Rename Subreddit", isPresented: $showingRename) {
            TextField("Subreddit name", text: $renameText)
                .autocorrectionDisabled()
            Button("Save") {
                var cleaned = renameText.trimmingCharacters(in: .whitespaces)
                if cleaned.hasPrefix("r/") { cleaned = String(cleaned.dropFirst(2)) }
                guard !cleaned.isEmpty else { return }
                subreddit.name = cleaned
                Task { await ServerSync.shared.syncAll(context: modelContext) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: subreddit.keywords) {
            Task { await ServerSync.shared.syncAll(context: modelContext) }
        }
        .onChange(of: subreddit.excludeKeywords) {
            Task { await ServerSync.shared.syncAll(context: modelContext) }
        }
        .onChange(of: subreddit.refreshInterval) {
            Task { await ServerSync.shared.syncAll(context: modelContext) }
        }
    }

    private func addKeyword() {
        let kw = keywordInput.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty, !subreddit.keywords.contains(kw) else { return }
        subreddit.keywords.append(kw)
        keywordInput = ""
    }

    private func addExclude() {
        let kw = excludeInput.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty, !subreddit.excludeKeywords.contains(kw) else { return }
        subreddit.excludeKeywords.append(kw)
        excludeInput = ""
    }

    private func delete() {
        modelContext.delete(subreddit)
        Task { await ServerSync.shared.syncAll(context: modelContext) }
        dismiss()
    }
}

// MARK: - History Tab
struct HistoryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \MatchedPost.receivedAt, order: .reverse) private var posts: [MatchedPost]

    var body: some View {
        NavigationStack {
            Group {
                if posts.isEmpty {
                    ContentUnavailableView(
                        "No History",
                        systemImage: "clock",
                        description: Text("Matched posts will appear here")
                    )
                } else {
                    List {
                        ForEach(posts) { post in
                            PostRow(post: post)
                        }
                        .onDelete(perform: deletePosts)
                    }
                }
            }
            .navigationTitle("History")
        }
    }

    private func deletePosts(at offsets: IndexSet) {
        for index in offsets { modelContext.delete(posts[index]) }
    }
}

// MARK: - Post Row
struct PostRow: View {
    @Bindable var post: MatchedPost

    var body: some View {
        Button(action: openPost) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("r/\(post.subreddit)")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.orange)
                    Spacer()
                    TimelineView(.everyMinute) { _ in
                        Text(minutesAgo(post.receivedAt))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(post.title)
                    .font(.subheadline)
                    .foregroundStyle(post.isRead ? .secondary : .primary)
                    .multilineTextAlignment(.leading)
                HStack {
                    Text("u/\(post.author)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Label(post.matchedKeyword, systemImage: "tag")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading) {
            Button {
                post.isRead.toggle()
            } label: {
                Label(post.isRead ? "Unread" : "Read",
                      systemImage: post.isRead ? "envelope.badge" : "envelope.open")
            }
            .tint(.blue)
        }
    }

    private func minutesAgo(_ date: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(date) / 60)
        if minutes < 1  { return "< 1 min ago" }
        if minutes == 1 { return "1 min ago" }
        if minutes < 60 { return "\(minutes) mins ago" }
        let hours = minutes / 60
        if hours < 24   { return hours == 1 ? "1 hr ago" : "\(hours) hrs ago" }
        let days = hours / 24
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    private func openPost() {
        guard let url = URL(string: post.url) else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
        post.isRead = true
    }
}

// MARK: - Settings Tab
struct SettingsView: View {
    @AppStorage("darkMode") private var darkMode = false
    @AppStorage("historyRetentionDays") private var historyRetentionDays = 0
    @Environment(\.modelContext) private var modelContext

    @State private var sync = ServerSync.shared
    @State private var testing = false
    @State private var checkingUpdate = false
    @State private var hasCheckedManually = false
    @State private var showClearedToast = false
    @State private var toastMessage = ""

    private var environmentLabel: String {
        #if DEBUG
        return "Sandbox (dev build)"
        #else
        return "Production"
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                // --- Server ------------------------------------------
                Section("Server") {
                    HStack {
                        Circle()
                            .fill(sync.reachable ? .green : .red)
                            .frame(width: 9, height: 9)
                        Text(sync.reachable ? "Reachable" : "Not reachable")
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)

                    Button {
                        testing = true
                        Task {
                            _ = await sync.sendTestNotification()
                            testing = false
                        }
                    } label: {
                        HStack {
                            Label("Send Test Notification", systemImage: "bell.badge")
                            if testing {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(testing)
                }

// --- Appearance ---------------------------------------
                Section("Appearance") {
                    Toggle(isOn: $darkMode) {
                        Label("Dark Mode", systemImage: darkMode ? "moon.fill" : "sun.max.fill")
                    }
                }

                // --- History -----------------------------------------
                Section("History") {
                    Picker("Auto-clear", selection: $historyRetentionDays) {
                        Text("Never").tag(0)
                        Text("After 1 day").tag(1)
                        Text("After 7 days").tag(7)
                        Text("After 30 days").tag(30)
                    }
                    .pickerStyle(.menu)
                    Button(role: .destructive) {
                        let existing = (try? modelContext.fetch(FetchDescriptor<MatchedPost>())) ?? []
                        if existing.isEmpty {
                            toastMessage = "Nothing to clear."
                        } else {
                            try? modelContext.delete(model: MatchedPost.self)
                            #if os(iOS)
                            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
                            #endif
                            toastMessage = "History cleared!"
                        }
                        showClearedToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            showClearedToast = false
                        }
                    } label: {
                        Text("Clear Now")
                    }
                }

                // --- About --------------------------------------------
                Section {
                    LabeledContent("Polling", value: "Per-subreddit")
                    LabeledContent("APNs environment", value: environmentLabel)
                    LabeledContent("Version", value: "\(sync.currentVersion) (\(sync.currentBuild))")
                    Button {
                        if sync.updateAvailable {
                            openTestFlight()
                        } else {
                            checkingUpdate = true
                            Task {
                                await sync.checkForUpdate()
                                checkingUpdate = false
                                hasCheckedManually = true
                            }
                        }
                    } label: {
                        HStack {
                            Label(sync.updateAvailable ? "Update Available" : "Check for Updates",
                                  systemImage: sync.updateAvailable
                                      ? "arrow.down.circle.fill"
                                      : "arrow.triangle.2.circlepath")
                            if checkingUpdate {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(checkingUpdate)
                } header: {
                    Text("About")
                } footer: {
                    if sync.updateAvailable, let v = sync.latestVersion, let b = sync.latestBuild {
                        Text("Update available: \(v) (\(b))")
                    } else if hasCheckedManually && !sync.updateCheckMessage.isEmpty {
                        Text(sync.updateCheckMessage)
                    }
                }

                // --- Support ------------------------------------------
                Section {
                    Button(action: reportBug) {
                        Label("Report a Bug", systemImage: "ladybug")
                    }
                    Button(action: suggestFeature) {
                        Label("Suggest a Feature", systemImage: "lightbulb")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            .overlay(alignment: .bottom) {
                if showClearedToast {
                    Text(toastMessage)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.75), in: Capsule())
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                        .padding(.bottom, 12)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: showClearedToast)
            .onAppear {
                Task {
                    await sync.checkHealth()
                    await sync.checkForUpdate()
                }
            }
        }
    }

    private func openTestFlight() {
        #if os(iOS)
        if let url = URL(string: "itms-beta://") {
            UIApplication.shared.open(url)
        }
        #endif
    }

    private func suggestFeature() {
        let subject = "Reddit Alert Feature Request — v\(sync.currentVersion) (\(sync.currentBuild))"
        let body = """
            Describe the feature:


            Why would it be useful:


            ---
            App: v\(sync.currentVersion) (\(sync.currentBuild))
            """
        let encodedSubject = subject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let encodedBody = body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard let url = URL(string: "mailto:mayron0612@icloud.com?subject=\(encodedSubject)&body=\(encodedBody)") else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }

    private func reportBug() {
        let subject = "Reddit Alert Bug Report — v\(sync.currentVersion) (\(sync.currentBuild))"
        let body = """
            Describe the bug:


            Steps to reproduce:


            Expected behavior:


            ---
            App: v\(sync.currentVersion) (\(sync.currentBuild))
            Environment: \(environmentLabel)
            """
        let encodedSubject = subject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let encodedBody = body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard let url = URL(string: "mailto:mayron0612@icloud.com?subject=\(encodedSubject)&body=\(encodedBody)") else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }
}

// MARK: - Previews
#Preview {
    ContentView()
        .modelContainer(for: [Subreddit.self, MatchedPost.self], inMemory: true)
}
