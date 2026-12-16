import AppKit
import Carbon
import SwiftUI

// MARK: - Models

struct BrainState: Equatable {
    var active: String = "agy"
    var reason: String = ""
    var switchedAt: String = ""
    var claudeRunning: Bool = false
    var agyRunning: Bool = false
    var telegramRunning: Bool = false
}

struct QuotaRow: Identifiable, Equatable {
    let id = UUID()
    let label: String
    let pct: Int?       // 0..100, nil if disabled/unknown
    let detail: String  // e.g. "98% · resets 13:11"
    let tint: Color
}

struct ActiveAgent: Identifiable, Equatable {
    let id: String
    let name: String
    let role: String
    let model: String
    let elapsed: String
}

struct LiveJarvisInfo: Equatable {
    var isWorking: Bool = false
    var endedWithFinalReply: Bool = false
    var model: String = "auto"
    var todayTokens: Int = 0
    var todayCacheTokens: Int = 0
    var lastTurnTime: String = ""
    var lastTurnKey: String = ""
}

struct IslandNotification: Equatable {
    let title: String
    let subtitle: String
    let isError: Bool
}

struct TaskRecord: Identifiable, Equatable {
    let id: String
    let timestamp: String
    let agent: String
    let model: String
    let fullModel: String
    let status: String
    let durationSec: Double
    let tokens: Int
    let taskTitle: String
    let errorReason: String?

    var formattedTokens: String {
        if tokens >= 1_000_000 {
            return String(format: "%.2fM tok", Double(tokens) / 1_000_000.0)
        } else if tokens >= 1_000 {
            return String(format: "%.1fk tok", Double(tokens) / 1_000.0)
        } else {
            return "\(tokens) tok"
        }
    }

    var exactTokens: String {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        return (nf.string(from: NSNumber(value: tokens)) ?? "\(tokens)") + " tok"
    }

    var formattedDuration: String {
        let s = Int(durationSec.rounded())
        if s >= 60 {
            return "\(s / 60)m \(s % 60)s"
        }
        return "\(s)s"
    }
}

// MARK: - Data Store

@MainActor
final class JarvisHUDModel: ObservableObject {
    @Published var isExpanded: Bool = true
    @Published var isPinned: Bool = false
    @Published var isSwitching: Bool = false
    @Published var isRefreshingQuota: Bool = false
    @Published var switchMessage: String = ""
    @Published var selectedTab: String = "agy" // "claude" or "agy" — browsing never switches!
    @Published var showRecentDropdown: Bool = false
    @Published var expandedTaskIDs: Set<String> = []

    @Published var brain = BrainState()
    @Published var liveJarvis = LiveJarvisInfo()
    @Published var quotas: [QuotaRow] = []
    @Published var activeAgents: [ActiveAgent] = []
    @Published var recentTasks: [TaskRecord] = []
    @Published var todayTokens: Int = 0
    @Published var jarvisTodayTokens: Int = 0
    @Published var todayDurationSec: Double = 0
    @Published var lastUpdated: String = ""

    var onExpandChange: ((Bool) -> Void)?
    var onResetPositionAndSize: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragMove: ((CGFloat, CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    var onIslandNotify: ((IslandNotification) -> Void)?
    var dragStartMouse: NSPoint? = nil

    private var seenTaskIDs = Set<String>()
    private var didSeedTasks: Bool = false
    private var wasJarvisWorking: Bool = false
    private var notifiedTurnKeys = Set<String>()
    private var notifiedTurnOrder: [String] = []

    private func recordNotifiedTurn(_ key: String) {
        guard !key.isEmpty, !notifiedTurnKeys.contains(key) else { return }
        notifiedTurnKeys.insert(key)
        notifiedTurnOrder.append(key)
        if notifiedTurnOrder.count > 200 {
            let oldest = notifiedTurnOrder.removeFirst()
            notifiedTurnKeys.remove(oldest)
        }
    }

    func toggleTaskDetail(_ id: String) {
        if expandedTaskIDs.contains(id) {
            expandedTaskIDs.remove(id)
        } else {
            expandedTaskIDs.insert(id)
        }
    }

    private var fastTimer: Timer?
    private var quotaTimer: Timer?
    private var activityToken: NSObjectProtocol?
    private var initializedTab: Bool = false
    private var lastMemoryWrite: Date = .distantPast
    private let home = NSHomeDirectory()

    func startPolling() {
        // Prevent macOS App Nap from throttling live HUD auto-updates
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "JarvisHUD live auto-refresh"
        )

        refreshFast()
        refreshQuota()

        let ft = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshFast()
            }
        }
        RunLoop.main.add(ft, forMode: .common)
        fastTimer = ft

        let qt = Timer(timeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshQuota()
            }
        }
        RunLoop.main.add(qt, forMode: .common)
        quotaTimer = qt
    }

    func setExpanded(_ expanded: Bool) {
        guard isExpanded != expanded else { return }
        isExpanded = expanded
        onExpandChange?(expanded)
        if expanded {
            refreshFast()
            refreshQuota()
        }
    }

    func toggleExpanded() {
        setExpanded(!isExpanded)
    }

    func refreshAll() {
        refreshFast()
        refreshQuota()
    }

    func refreshFast() {
        let homeDir = self.home
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let brainState = Self.loadBrainState(home: homeDir)
            let psRunning = Self.loadActiveAgents()
            let (tasks, dayTok, dayDur, dailyHist, byAgent, headlessConvIDs) = Self.loadRecentTasks(home: homeDir)
            let brainSnap = Self.loadLiveBrainSnapshot(home: homeDir, headlessConvIDs: headlessConvIDs)
            let liveJ = brainSnap.jarvis

            // Merge process-based agents (agy-brain.sh / claude-brain.sh) with native in-process subagents
            var running = psRunning
            let psNames = Set(psRunning.map { $0.name.lowercased() })
            var seenNativeIDs = Set<String>()
            for sub in brainSnap.activeSubagents {
                if !psNames.contains(sub.name.lowercased()), seenNativeIDs.insert(sub.id).inserted {
                    running.append(sub)
                }
            }

            let headlessJarvisTok = byAgent["Jarvis"] ?? 0
            let totalJarvisTok = headlessJarvisTok + liveJ.todayTokens
            let nativeSubagentTotalTok = brainSnap.subagentTokensToday.values.reduce(0, +)
            let combinedTodayTok = dayTok + liveJ.todayTokens + nativeSubagentTotalTok

            var mergedByAgent = byAgent
            mergedByAgent["Jarvis"] = totalJarvisTok
            for (agentName, tok) in brainSnap.subagentTokensToday {
                mergedByAgent[agentName, default: 0] += tok
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.brain = brainState
                self.liveJarvis = liveJ
                if !self.initializedTab {
                    self.selectedTab = brainState.active
                    self.initializedTab = true
                }
                self.activeAgents = running
                self.recentTasks = tasks
                self.todayTokens = combinedTodayTok
                self.jarvisTodayTokens = totalJarvisTok
                self.todayDurationSec = dayDur
                let tf = DateFormatter()
                tf.dateFormat = "HH:mm:ss"
                self.lastUpdated = tf.string(from: Date())
                self.persistUsageMemory(dailyHistory: dailyHist, todayByAgent: mergedByAgent, force: false)

                // Notify via Dynamic Island if a new headless task, native subagent, or Jarvis turn finished
                if !self.didSeedTasks {
                    self.seenTaskIDs = Set(tasks.map(\.id))
                    self.recordNotifiedTurn(liveJ.lastTurnKey)
                    for sub in brainSnap.completedSubagents {
                        self.recordNotifiedTurn(sub.turnKey)
                    }
                    self.wasJarvisWorking = liveJ.isWorking
                    self.didSeedTasks = true
                } else {
                    var didNotifyOther = false
                    if let newest = tasks.first, !self.seenTaskIDs.contains(newest.id) {
                        for t in tasks { self.seenTaskIDs.insert(t.id) }
                        let failed = (newest.status != "SUCCESS")
                        let title = failed
                            ? "\(newest.agent) failed · \(newest.formattedDuration)"
                            : "\(newest.agent) finished · \(newest.formattedTokens) (\(newest.formattedDuration))"
                        let sub = failed
                            ? (newest.errorReason ?? newest.taskTitle)
                            : newest.taskTitle
                        didNotifyOther = true
                        self.onIslandNotify?(IslandNotification(title: title, subtitle: sub, isError: failed))
                    } else if let doneSub = brainSnap.completedSubagents.first(where: {
                        !$0.turnKey.isEmpty && !self.notifiedTurnKeys.contains($0.turnKey)
                    }) {
                        self.recordNotifiedTurn(doneSub.turnKey)
                        let tokStr = doneSub.tokens >= 1000
                            ? String(format: "%.1fk tok", Double(doneSub.tokens) / 1000.0)
                            : "\(doneSub.tokens) tok"
                        didNotifyOther = true
                        self.onIslandNotify?(
                            IslandNotification(
                                title: "\(doneSub.name) finished",
                                subtitle: "\(doneSub.model) · \(tokStr) · \(doneSub.role)",
                                isError: false
                            )
                        )
                    } else if self.wasJarvisWorking
                        && !liveJ.isWorking
                        && liveJ.endedWithFinalReply
                        && !liveJ.lastTurnKey.isEmpty
                        && !self.notifiedTurnKeys.contains(liveJ.lastTurnKey)
                    {
                        self.recordNotifiedTurn(liveJ.lastTurnKey)
                        let tokStr = totalJarvisTok >= 1000
                            ? String(format: "%.1fk tok today", Double(totalJarvisTok) / 1000.0)
                            : "\(totalJarvisTok) tok today"
                        self.onIslandNotify?(
                            IslandNotification(
                                title: "Jarvis finished",
                                subtitle: "\(liveJ.model) · \(tokStr)",
                                isError: false
                            )
                        )
                    }
                    if !didNotifyOther {
                        self.wasJarvisWorking = liveJ.isWorking
                    }
                }
            }
        }
    }

    func refreshQuota() {
        guard !isRefreshingQuota else { return }
        isRefreshingQuota = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let rows = Self.fetchAgyQuota()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingQuota = false
                if !rows.isEmpty {
                    self.quotas = rows
                    self.persistUsageMemory(dailyHistory: nil, todayByAgent: nil, force: true)
                }
            }
        }
    }

    private func persistUsageMemory(
        dailyHistory: [String: [String: Any]]?,
        todayByAgent: [String: Int]?,
        force: Bool
    ) {
        let now = Date()
        if !force && now.timeIntervalSince(lastMemoryWrite) < 5.0 {
            return
        }
        lastMemoryWrite = now

        let homeDir = self.home
        let activeBrain = self.brain.active
        let quotasData: [[String: Any]] = self.quotas.map { q in
            var d: [String: Any] = ["label": q.label, "detail": q.detail]
            if let pct = q.pct { d["pct_remaining"] = pct }
            return d
        }
        let activeData: [[String: Any]] = self.activeAgents.map { a in
            ["name": a.name, "role": a.role, "model": a.model, "elapsed": a.elapsed]
        }
        let recentData: [[String: Any]] = self.recentTasks.prefix(15).map { t in
            [
                "timestamp": t.timestamp,
                "agent": t.agent,
                "model": t.fullModel,
                "task": t.taskTitle,
                "status": t.status,
                "duration_sec": t.durationSec,
                "tokens": t.tokens,
            ]
        }
        let jarvisLiveData: [String: Any] = [
            "working": self.liveJarvis.isWorking,
            "model": self.liveJarvis.model,
            "today_tokens": self.jarvisTodayTokens,
            "cache_read_tokens": self.liveJarvis.todayCacheTokens,
        ]
        let dayTok = self.todayTokens
        let dayDur = self.todayDurationSec

        DispatchQueue.global(qos: .utility).async {
            let memDir = URL(fileURLWithPath: "\(homeDir)/.cache/jarvis-hud")
            let memFile = memDir.appendingPathComponent("usage-memory.json")
            try? FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)

            // Preserve existing daily_history / by_agent if this was a quota-only write
            var existingDaily: [String: Any] = [:]
            var existingByAgent: [String: Int] = [:]
            if let oldData = try? Data(contentsOf: memFile),
               let oldObj = try? JSONSerialization.jsonObject(with: oldData) as? [String: Any] {
                if let dh = oldObj["daily_history"] as? [String: Any] { existingDaily = dh }
                if let td = oldObj["today"] as? [String: Any],
                   let ba = td["by_agent"] as? [String: Int] { existingByAgent = ba }
            }

            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            let todayStr = df.string(from: now)

            let payload: [String: Any] = [
                "updated_at": ISO8601DateFormatter().string(from: now),
                "active_brain": activeBrain,
                "jarvis_live": jarvisLiveData,
                "quotas": quotasData,
                "active_agents": activeData,
                "today": [
                    "date": todayStr,
                    "tokens": dayTok,
                    "duration_sec": (dayDur * 10).rounded() / 10,
                    "by_agent": todayByAgent ?? existingByAgent,
                ],
                "daily_history": dailyHistory ?? existingDaily,
                "recent_tasks": recentData,
            ]

            if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                try? jsonData.write(to: memFile, options: .atomic)
            }
        }
    }

    func switchBrain(to target: String) {
        guard !isSwitching, target != brain.active else { return }
        isSwitching = true
        switchMessage = "Switching to \(target == "agy" ? "Antigravity" : "Claude")…"
        let script = "\(home)/.jarvis-launch/jarvis-brain.sh"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (rc, _) = Self.runShell("/bin/bash", args: [script, "switch", target, "--reason", "hud"])
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSwitching = false
                self.switchMessage = (rc == 0)
                    ? "Switched to \(target == "agy" ? "Antigravity" : "Claude") ✓"
                    : "Switch failed (rc=\(rc))"
                self.refreshFast()
                self.refreshQuota()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    self?.switchMessage = ""
                }
            }
        }
    }

    // MARK: - Data Loaders (nonisolated)

    private nonisolated static func loadBrainState(home: String) -> BrainState {
        var st = BrainState()
        let path = "\(home)/.jarvis-launch/brain-state.json"
        if let data = FileManager.default.contents(atPath: path),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            st.active = (obj["active"] as? String) ?? "claude"
            st.reason = (obj["reason"] as? String) ?? ""
            if let ts = obj["switched_at"] as? String {
                // Keep short date/time "MM-DD HH:MM"
                st.switchedAt = String(ts.prefix(16)).replacingOccurrences(of: "T", with: " ")
            }
        }

        let (_, psOut) = runShell("/bin/ps", args: ["-eo", "args="])
        st.claudeRunning = psOut.contains("plugin:telegram@claude-plugins-official")
        st.agyRunning = psOut.contains("jarvis-agy")
        st.telegramRunning = psOut.contains("jarvis-agy-telegram.py") || st.claudeRunning
        return st
    }

    private nonisolated static func loadActiveAgents() -> [ActiveAgent] {
        let (_, psOut) = runShell("/bin/ps", args: ["-eo", "pid=,etime=,args="])
        var agents: [ActiveAgent] = []
        var seenAgents = Set<String>()
        let knownNames = ["youssef", "ibrahim", "rami", "ali", "mazen", "hadi", "ultron", "karine", "job-hunter", "manal"]

        for rawLine in psOut.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.contains("JarvisHUD") || line.contains("ps -eo") { continue }

            if line.contains("agy-brain.sh") && line.contains(" run ")
                || line.contains("claude-brain.sh") && line.contains(" run ") {
                let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count == 3 else { continue }
                let pid = parts[0]
                let etime = parts[1]
                let cmd = parts[2]
                let tokens = cmd.split(separator: " ").map(String.init)
                var agentName = "agent"
                var modelName = "auto"
                if let runIdx = tokens.firstIndex(of: "run"), runIdx + 1 < tokens.count {
                    agentName = tokens[runIdx + 1]
                }
                if let mIdx = tokens.firstIndex(of: "--model"), mIdx + 1 < tokens.count {
                    modelName = tokens[mIdx + 1]
                } else if let eIdx = tokens.firstIndex(of: "--effort"), eIdx + 1 < tokens.count {
                    modelName = "effort:\(tokens[eIdx + 1])"
                }
                let key = agentName.lowercased()
                if !seenAgents.contains(key) {
                    seenAgents.insert(key)
                    agents.append(
                        ActiveAgent(
                            id: "proc-\(pid)",
                            name: agentName.capitalized,
                            role: cmd.contains("claude-brain.sh") ? "Claude subagent" : "AGY subagent",
                            model: shortenModel(modelName),
                            elapsed: etime
                        )
                    )
                }
            } else if line.contains("antigravity") && line.contains("--print") {
                let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count == 3 else { continue }
                let pid = parts[0]
                let etime = parts[1]
                let cmd = parts[2]
                var matchedName = "Subagent"
                let lowerCmd = cmd.lowercased()
                for name in knownNames where lowerCmd.contains(name) {
                    matchedName = name.capitalized
                    break
                }
                let key = matchedName.lowercased()
                if !seenAgents.contains(key) {
                    seenAgents.insert(key)
                    let tokens = cmd.split(separator: " ").map(String.init)
                    var modelName = "agy"
                    if let mIdx = tokens.firstIndex(of: "--model"), mIdx + 1 < tokens.count {
                        modelName = tokens[mIdx + 1]
                    }
                    agents.append(
                        ActiveAgent(
                            id: "agy-\(pid)",
                            name: matchedName,
                            role: "AGY worker",
                            model: shortenModel(modelName),
                            elapsed: etime
                        )
                    )
                }
            } else {
                for name in knownNames {
                    if line.contains("jarvis-\(name)") && !seenAgents.contains(name) {
                        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                        if parts.count >= 2 {
                            seenAgents.insert(name)
                            agents.append(
                                ActiveAgent(
                                    id: "aux-\(parts[0])",
                                    name: name.capitalized,
                                    role: "Background worker",
                                    model: "local",
                                    elapsed: parts[1]
                                )
                            )
                        }
                    }
                }
            }
        }
        return agents
    }

    private struct CompletedNativeSubagent {
        let name: String
        let role: String
        let model: String
        let tokens: Int
        let turnKey: String
        let modDate: Date
    }

    private struct LiveBrainSnapshot {
        var jarvis = LiveJarvisInfo()
        var activeSubagents: [ActiveAgent] = []
        var completedSubagents: [CompletedNativeSubagent] = []
        var subagentTokensToday: [String: Int] = [:]
    }

    private nonisolated static func unquoteArg(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2,
           let data = trimmed.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? String {
            return decoded
        }
        return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private nonisolated static func extractConversationID(from content: String) -> String? {
        guard let keyRange = content.range(of: "\"conversationId\"") else { return nil }
        let afterKey = content[keyRange.upperBound...]
        guard let colon = afterKey.firstIndex(of: ":") else { return nil }
        let afterColon = afterKey[afterKey.index(after: colon)...]
        guard let q1 = afterColon.firstIndex(of: "\"") else { return nil }
        let rest = afterColon[afterColon.index(after: q1)...]
        guard let q2 = rest.firstIndex(of: "\"") else { return nil }
        let id = String(rest[..<q2]).trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    private nonisolated static func formatElapsed(since start: Date?, now: Date) -> String {
        guard let start else { return "live" }
        let secs = max(0, Int(now.timeIntervalSince(start)))
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private nonisolated static func loadLiveBrainSnapshot(
        home: String,
        headlessConvIDs: Set<String> = []
    ) -> LiveBrainSnapshot {
        var snapshot = LiveBrainSnapshot()
        let brainRoot = URL(fileURLWithPath: "\(home)/.gemini/antigravity-cli/brain")
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: brainRoot, includingPropertiesForKeys: nil) else {
            return snapshot
        }

        let now = Date()
        let cutoff = now.addingTimeInterval(-36 * 3600)

        var candidates: [(sessionID: String, url: URL, mod: Date)] = []
        var allCandidates: [(sessionID: String, url: URL, mod: Date)] = []
        for dir in dirs {
            let tURL = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            if let attrs = try? fm.attributesOfItem(atPath: tURL.path),
               let mod = attrs[.modificationDate] as? Date {
                let entry = (dir.lastPathComponent, tURL, mod)
                allCandidates.append(entry)
                if mod >= cutoff {
                    candidates.append(entry)
                }
            }
        }
        if candidates.isEmpty {
            candidates = Array(allCandidates.sorted { $0.mod > $1.mod }.prefix(10))
        } else {
            candidates.sort { $0.mod > $1.mod }
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = TimeZone(identifier: "UTC")
        let todayUTC = df.string(from: now)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        struct ParsedTranscript {
            let sessionID: String
            let modDate: Date
            let firstCreatedDate: Date?
            let lastTurnStartDate: Date?
            let isNativeSubagent: Bool
            let isHeadlessManaged: Bool
            let isWorking: Bool
            let endedWithFinalReply: Bool
            let model: String
            let todayTokens: Int
            let todayCacheTokens: Int
            let lastCreated: String
            let lastTurnKey: String
        }

        var parsedList: [ParsedTranscript] = []
        var subagentMeta: [String: (name: String, role: String)] = [:]

        for item in candidates {
            guard let content = try? String(contentsOf: item.url, encoding: .utf8) else { continue }

            var firstLineSeen = false
            var firstType = ""
            var firstContent = ""
            var firstCreatedDate: Date? = nil
            var lastTurnStartDate: Date? = nil
            var totalTok = 0
            var totalCache = 0
            var lastModel = "auto"
            var lastSource = ""
            var lastType = ""
            var lastStatus = ""
            var lastHasToolCalls = false
            var lastCreated = ""
            var lastStepIndex = -1
            var pendingInvocations: [(name: String, role: String)] = []

            for rawLine in content.split(separator: "\n") {
                guard let data = String(rawLine).data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }

                let created = (obj["created_at"] as? String) ?? ""
                let source = (obj["source"] as? String) ?? ""
                let type = (obj["type"] as? String) ?? ""
                let status = (obj["status"] as? String) ?? ""

                if !firstLineSeen {
                    firstLineSeen = true
                    firstType = type
                    firstContent = String(((obj["content"] as? String) ?? "").prefix(400))
                    firstCreatedDate = iso.date(from: created)
                }

                if type == "SYSTEM_MESSAGE" || type == "USER_INPUT" {
                    if let d = iso.date(from: created) {
                        lastTurnStartDate = d
                    }
                }

                if type == "PLANNER_RESPONSE" {
                    // All tool results for the previous turn arrive before the next PLANNER_RESPONSE;
                    // clearing here prevents a failed invoke_subagent from shifting later subagent names.
                    pendingInvocations.removeAll()
                }

                if let m = obj["model"] as? String, !m.isEmpty {
                    lastModel = m
                }
                lastSource = source
                lastType = type
                lastStatus = status

                if let tc = obj["tool_calls"] as? [[String: Any]], !tc.isEmpty {
                    lastHasToolCalls = true
                    for call in tc {
                        if (call["name"] as? String) == "invoke_subagent",
                           let args = call["args"] as? [String: Any] {
                            let rawName = (args["TypeName"] as? String) ?? "subagent"
                            let rawRole = (args["Role"] as? String) ?? "Native subagent"
                            pendingInvocations.append((
                                name: unquoteArg(rawName).capitalized,
                                role: unquoteArg(rawRole)
                            ))
                        }
                    }
                } else if let tc = obj["tool_calls"] as? [Any], !tc.isEmpty {
                    lastHasToolCalls = true
                } else {
                    lastHasToolCalls = false
                }

                if type == "GENERIC",
                   let text = obj["content"] as? String,
                   text.contains("Created the following subagent:"),
                   !text.contains("Command exited with code "),
                   let convID = extractConversationID(from: text) {
                    if !pendingInvocations.isEmpty {
                        subagentMeta[convID] = pendingInvocations.removeFirst()
                    } else if subagentMeta[convID] == nil {
                        subagentMeta[convID] = (name: "Subagent", role: "Native subagent")
                    }
                }

                lastCreated = created
                if let idx = obj["step_index"] as? Int {
                    lastStepIndex = idx
                }

                if created.hasPrefix(todayUTC) {
                    let inp = (obj["input_tokens"] as? Int) ?? 0
                    let out = (obj["output_tokens"] as? Int) ?? 0
                    let cache = (obj["cache_read_tokens"] as? Int) ?? 0
                    totalTok += (inp + out)
                    totalCache += cache
                }
            }

            let ageSec = now.timeIntervalSince(item.mod)
            let isCanceled = (lastStatus == "CANCELED")
            let isTransientPlannerError = (lastType == "PLANNER_RESPONSE" && lastStatus == "ERROR")
            let pendingTurn = !isCanceled && (
                lastSource == "USER_EXPLICIT"
                || lastType == "USER_INPUT"
                || lastType == "TOOL_RESPONSE"
                || lastType == "GENERIC"
                || lastType == "SYSTEM_MESSAGE"
                || lastType == "ERROR_MESSAGE"
                || isTransientPlannerError
                || lastHasToolCalls
            )
            let isFinalReply = (lastType == "PLANNER_RESPONSE" && lastStatus == "DONE" && !lastHasToolCalls)

            let isNativeSub = (firstType == "SYSTEM_MESSAGE")
            let isHeadlessSub = firstContent.contains("You are running as Jarvis subagent **")
            let isHeadlessSched = firstContent.contains("Run the morning briefing now:")
                || firstContent.contains("Run the evening wrap-up now:")
                || firstContent.contains("Run the daily job hunt now:")
            let isLoggedHeadless = headlessConvIDs.contains(item.sessionID)

            parsedList.append(
                ParsedTranscript(
                    sessionID: item.sessionID,
                    modDate: item.mod,
                    firstCreatedDate: firstCreatedDate,
                    lastTurnStartDate: lastTurnStartDate,
                    isNativeSubagent: isNativeSub,
                    isHeadlessManaged: isHeadlessSub || isHeadlessSched || isLoggedHeadless,
                    isWorking: pendingTurn && ageSec < 300.0,
                    endedWithFinalReply: isFinalReply,
                    model: shortenModel(lastModel),
                    todayTokens: totalTok,
                    todayCacheTokens: totalCache,
                    lastCreated: lastCreated,
                    lastTurnKey: "\(item.sessionID):\(lastStepIndex):\(lastCreated)"
                )
            )
        }

        // Classify parsed transcripts into interactive Jarvis vs native subagents
        var primaryJarvis: ParsedTranscript? = nil
        var jarvisTodayTok = 0
        var jarvisTodayCache = 0

        for parsed in parsedList {
            if parsed.isHeadlessManaged {
                // Already tracked by ps (loadActiveAgents) and jarvis-agy.log (loadRecentTasks)
                continue
            }
            if parsed.isNativeSubagent || subagentMeta[parsed.sessionID] != nil {
                let meta = subagentMeta[parsed.sessionID] ?? (name: "Subagent", role: "Native subagent")
                if parsed.todayTokens > 0 {
                    snapshot.subagentTokensToday[meta.name, default: 0] += parsed.todayTokens
                }
                if parsed.isWorking {
                    snapshot.activeSubagents.append(
                        ActiveAgent(
                            id: "native-\(parsed.sessionID)",
                            name: meta.name,
                            role: meta.role,
                            model: parsed.model,
                            elapsed: formatElapsed(since: parsed.lastTurnStartDate ?? parsed.firstCreatedDate, now: now)
                        )
                    )
                } else if parsed.endedWithFinalReply {
                    snapshot.completedSubagents.append(
                        CompletedNativeSubagent(
                            name: meta.name,
                            role: meta.role,
                            model: parsed.model,
                            tokens: parsed.todayTokens,
                            turnKey: parsed.lastTurnKey,
                            modDate: parsed.modDate
                        )
                    )
                }
                continue
            }

            // Interactive Jarvis session
            jarvisTodayTok += parsed.todayTokens
            jarvisTodayCache += parsed.todayCacheTokens
            if primaryJarvis == nil {
                primaryJarvis = parsed
            }
        }

        snapshot.completedSubagents.sort { $0.modDate > $1.modDate }

        if let p = primaryJarvis {
            snapshot.jarvis = LiveJarvisInfo(
                isWorking: p.isWorking,
                endedWithFinalReply: p.endedWithFinalReply,
                model: p.model,
                todayTokens: jarvisTodayTok,
                todayCacheTokens: jarvisTodayCache,
                lastTurnTime: p.lastCreated,
                lastTurnKey: p.lastTurnKey
            )
        }
        return snapshot
    }

    private nonisolated static func loadRecentTasks(home: String) -> ([TaskRecord], Int, Double, [String: [String: Any]], [String: Int], Set<String>) {
        let logPath = "\(home)/Library/Logs/jarvis-agy.log"
        guard let content = try? String(contentsOfFile: logPath, encoding: .utf8) else {
            return ([], 0, 0, [:], [:], [])
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let todayPrefix = df.string(from: Date())

        var records: [TaskRecord] = []
        var todayTok = 0
        var todayDur = 0.0
        var todayByAgent: [String: Int] = [:]
        var dailyTokMap: [String: Int] = [:]
        var dailyDurMap: [String: Double] = [:]
        var dailyCountMap: [String: Int] = [:]
        var headlessConvIDs = Set<String>()

        let lines = content.split(separator: "\n")
        for (idx, raw) in lines.enumerated() {
            let line = String(raw)
            guard line.contains(" agent="), line.contains(" tokens=") else { continue }

            // Extract optional quoted err="..." and task="..." suffixes before whitespace splitting
            var taskTitle = "Background task (before title logging)"
            var errorReason: String? = nil
            var parseLine = line
            if let errRange = parseLine.range(of: " err=\"") {
                let afterErr = parseLine[errRange.upperBound...]
                if let endQuote = afterErr.firstIndex(of: "\"") {
                    let extracted = String(afterErr[..<endQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !extracted.isEmpty { errorReason = extracted }
                }
                parseLine = String(parseLine[..<errRange.lowerBound])
            }
            if let range = parseLine.range(of: " task=\"") {
                let after = parseLine[range.upperBound...]
                if let endQuote = after.lastIndex(of: "\"") {
                    let extracted = String(after[..<endQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !extracted.isEmpty { taskTitle = extracted }
                }
                parseLine = String(parseLine[..<range.lowerBound])
            }

            let parts = parseLine.split(separator: " ").map(String.init)
            guard parts.count >= 6 else { continue }
            let dateStr = parts[0]
            let timeStr = String(parts[1].prefix(5))

            var map: [String: String] = [:]
            for token in parts.dropFirst(2) {
                let kv = token.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 {
                    map[kv[0]] = kv[1]
                }
            }
            let agent = map["agent"] ?? "unknown"
            let fullModel = map["model"] ?? "?"
            let status = map["status"] ?? "?"
            let durStr = (map["dur"] ?? "0s").replacingOccurrences(of: "s", with: "")
            let dur = Double(durStr) ?? 0.0
            let tok = Int(map["tokens"] ?? "0") ?? 0
            if let conv = map["conv"], !conv.isEmpty {
                headlessConvIDs.insert(conv)
            }
            if status != "SUCCESS" && errorReason == nil {
                errorReason = "Failed (status: \(status)) — check ~/Library/Logs/jarvis-agy.log"
            }

            dailyTokMap[dateStr, default: 0] += tok
            dailyDurMap[dateStr, default: 0.0] += dur
            dailyCountMap[dateStr, default: 0] += 1

            if dateStr == todayPrefix {
                todayTok += tok
                todayDur += dur
                todayByAgent[agent.capitalized, default: 0] += tok
            }

            records.append(
                TaskRecord(
                    id: "\(idx)-\(dateStr)-\(timeStr)-\(agent)",
                    timestamp: dateStr == todayPrefix ? timeStr : "\(String(dateStr.suffix(5))) \(timeStr)",
                    agent: agent.capitalized,
                    model: shortenModel(fullModel),
                    fullModel: fullModel,
                    status: status,
                    durationSec: dur,
                    tokens: tok,
                    taskTitle: taskTitle,
                    errorReason: errorReason
                )
            )
        }

        var dailyHistory: [String: [String: Any]] = [:]
        for day in dailyTokMap.keys.sorted().suffix(30) {
            dailyHistory[day] = [
                "tokens": dailyTokMap[day] ?? 0,
                "duration_sec": ((dailyDurMap[day] ?? 0.0) * 10).rounded() / 10,
                "tasks": dailyCountMap[day] ?? 0,
            ]
        }

        return (Array(records.suffix(25).reversed()), todayTok, todayDur, dailyHistory, todayByAgent, headlessConvIDs)
    }

    private nonisolated static func shortenModel(_ m: String) -> String {
        m.replacingOccurrences(of: "gemini-4-", with: "g4-")
            .replacingOccurrences(of: "claude-", with: "cld-")
    }

    private nonisolated static func fetchAgyQuota() -> [QuotaRow] {
        let (_, out) = runShell("/opt/homebrew/bin/agy", args: ["usage"])
        guard !out.isEmpty else { return [] }

        var rows: [QuotaRow] = []
        for raw in out.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.contains("Gemini Models") && line.contains("Five Hour") {
                let pct = extractPct(line)
                rows.append(
                    QuotaRow(
                        label: "Gemini · 5-Hour",
                        pct: pct,
                        detail: pct != nil ? "\(pct!)% left" : "—",
                        tint: Color(red: 0.34, green: 0.78, blue: 1.0)
                    )
                )
            } else if line.contains("Gemini Models") && line.contains("Weekly") {
                let pct = extractPct(line)
                rows.append(
                    QuotaRow(
                        label: "Gemini · Weekly",
                        pct: pct,
                        detail: pct != nil ? "\(pct!)% left" : "—",
                        tint: Color(red: 0.36, green: 0.56, blue: 1.0)
                    )
                )
            } else if line.contains("Claude and GPT") && line.contains("Weekly") {
                let pct = extractPct(line)
                rows.append(
                    QuotaRow(
                        label: "Claude / GPT · Weekly",
                        pct: pct,
                        detail: pct != nil ? "\(pct!)% left" : "0% (limit)",
                        tint: Color(red: 0.68, green: 0.48, blue: 1.0)
                    )
                )
            }
        }
        return rows
    }

    private nonisolated static func extractPct(_ line: String) -> Int? {
        for part in line.split(whereSeparator: { $0.isWhitespace }) {
            if part.hasSuffix("%"), let val = Int(part.dropLast()) {
                return max(0, min(100, val))
            }
        }
        return nil
    }

    private nonisolated static func runShell(_ path: String, args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, "")
        }
    }
}

// MARK: - Views

struct JarvisHUDView: View {
    @ObservedObject var model: JarvisHUDModel
    let onQuit: () -> Void

    var body: some View {
        if model.isExpanded {
            expandedDrawer
        } else {
            collapsedTab
        }
    }

    // Sleek movable collapsed pill: click to expand, drag anywhere (up/down/left/right) to reposition!
    private var collapsedTab: some View {
        VStack(spacing: 6) {
            Circle()
                .fill(
                    !model.activeAgents.isEmpty
                        ? Color(red: 0.25, green: 0.85, blue: 0.48)
                        : (model.brain.active == "agy"
                            ? Color(red: 0.35, green: 0.68, blue: 1.0)
                            : Color(red: 0.68, green: 0.48, blue: 1.0))
                )
                .frame(width: 6, height: 6)
            Image(systemName: "sparkles")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
            Image(systemName: "chevron.left")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(.white.opacity(0.5))
        }
        .frame(width: 26, height: 84)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(red: 0.08, green: 0.10, blue: 0.14).opacity(0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.20), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if model.dragStartMouse == nil {
                        model.dragStartMouse = NSEvent.mouseLocation
                        model.onDragStart?()
                    }
                    if let start = model.dragStartMouse {
                        let cur = NSEvent.mouseLocation
                        let dx = cur.x - start.x
                        let dy = cur.y - start.y
                        if hypot(dx, dy) >= 3 {
                            model.onDragMove?(dx, dy)
                        }
                    }
                }
                .onEnded { _ in
                    if let start = model.dragStartMouse {
                        let cur = NSEvent.mouseLocation
                        let moved = hypot(cur.x - start.x, cur.y - start.y)
                        model.dragStartMouse = nil
                        model.onDragEnd?()
                        if moved < 4 {
                            model.setExpanded(true)
                        }
                    }
                }
        )
        .help("Click to open Jarvis HUD · Drag to move anywhere (Cmd+Shift+J)")
    }

    // Full frosted dark-glass side-edge HUD drawer
    private var expandedDrawer: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Top bar (drag handle — grab anywhere on header to move the HUD freely!)
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Color(red: 0.38, green: 0.72, blue: 1.0))
                    Text("Jarvis HUD")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)

                    // Total tokens used across everything today (Jarvis + all agents)
                    if model.todayTokens > 0 {
                        let totalStr: String = {
                            if model.todayTokens >= 1_000_000 {
                                return String(format: "%.2fM", Double(model.todayTokens) / 1_000_000.0)
                            } else if model.todayTokens >= 1_000 {
                                return String(format: "%.1fk", Double(model.todayTokens) / 1_000.0)
                            } else {
                                return "\(model.todayTokens)"
                            }
                        }()
                        Text("\(totalStr) today")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(Color(red: 0.38, green: 0.72, blue: 1.0))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color(red: 0.38, green: 0.72, blue: 1.0).opacity(0.14)))
                            .help("Total daily tokens used across Jarvis and all agents")
                    }

                    // Live Telegram / Brain status dot
                    Circle()
                        .fill(model.brain.telegramRunning ? Color(red: 0.25, green: 0.85, blue: 0.48) : Color.orange)
                        .frame(width: 7, height: 7)
                        .help(model.brain.telegramRunning ? "Jarvis + Telegram online" : "Telegram offline")

                    Spacer()
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { _ in
                            if model.dragStartMouse == nil {
                                model.dragStartMouse = NSEvent.mouseLocation
                                model.onDragStart?()
                            }
                            if let start = model.dragStartMouse {
                                let cur = NSEvent.mouseLocation
                                model.onDragMove?(cur.x - start.x, cur.y - start.y)
                            }
                        }
                        .onEnded { _ in
                            model.dragStartMouse = nil
                            model.onDragEnd?()
                        }
                )

                Button(action: { model.onResetPositionAndSize?() }) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.65))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .help("Reset size & snap back to right edge")

                Button(action: { model.refreshAll() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .help("Refresh quotas & agents")

                Button(action: { model.setExpanded(false) }) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.65))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Slide back to edge (Cmd+Shift+J)")
            }

            // 1. LLM Tabs (click to inspect — does NOT switch until you click Switch inside!)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    llmTabButton(
                        id: "claude",
                        title: "Claude",
                        isActiveBrain: model.brain.active == "claude",
                        isSelected: model.selectedTab == "claude",
                        accent: Color(red: 0.68, green: 0.48, blue: 1.0)
                    )
                    llmTabButton(
                        id: "agy",
                        title: "Antigravity",
                        isActiveBrain: model.brain.active == "agy",
                        isSelected: model.selectedTab == "agy",
                        accent: Color(red: 0.34, green: 0.68, blue: 1.0)
                    )
                }

                // Per-LLM Dashboard Card (status + explicit Switch button + LLM-specific quotas)
                let viewingAgy = (model.selectedTab == "agy")
                let accent = viewingAgy
                    ? Color(red: 0.34, green: 0.68, blue: 1.0)
                    : Color(red: 0.68, green: 0.48, blue: 1.0)
                let isCurrentBrain = (model.brain.active == model.selectedTab)
                let isRunning = viewingAgy ? model.brain.agyRunning : model.brain.claudeRunning
                let filteredQuotas = model.quotas.filter { q in
                    viewingAgy ? q.label.contains("Gemini") : q.label.contains("Claude")
                }

                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(isRunning ? Color(red: 0.25, green: 0.85, blue: 0.48) : Color.white.opacity(0.25))
                                    .frame(width: 7, height: 7)
                                Text(viewingAgy ? "Antigravity (Gemini)" : "Claude")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                            Text(isRunning ? "Session running" : "Session standby")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.white.opacity(0.45))
                        }

                        Spacer()

                        if isCurrentBrain {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(Color(red: 0.25, green: 0.85, blue: 0.48))
                                    .frame(width: 6, height: 6)
                                Text("Active")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(Color(red: 0.25, green: 0.85, blue: 0.48))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color(red: 0.25, green: 0.85, blue: 0.48).opacity(0.14)))
                        } else {
                            Button(action: { model.switchBrain(to: model.selectedTab) }) {
                                HStack(spacing: 5) {
                                    if model.isSwitching {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .scaleEffect(0.65)
                                    } else {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 10, weight: .semibold))
                                    }
                                    Text(model.isSwitching ? "Switching…" : "Switch to \(viewingAgy ? "AGY" : "Claude")")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(accent.opacity(0.85)))
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isSwitching)
                        }
                    }

                    if !model.switchMessage.isEmpty {
                        Text(model.switchMessage)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(accent)
                    }

                    Divider().background(Color.white.opacity(0.08))

                    HStack {
                        Text("QUOTA & USAGE")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.white.opacity(0.42))
                        Spacer()
                        if model.isRefreshingQuota {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.65)
                        }
                    }

                    if filteredQuotas.isEmpty {
                        Text(model.quotas.isEmpty ? "Fetching live quota…" : "No quota data for this LLM")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.45))
                    } else {
                        ForEach(filteredQuotas) { q in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(q.label)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(.white.opacity(0.88))
                                    Spacer()
                                    Text(q.detail)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundColor(q.tint)
                                }
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule()
                                            .fill(Color.white.opacity(0.08))
                                        Capsule()
                                            .fill(q.tint)
                                            .frame(width: geo.size.width * CGFloat(q.pct ?? 0) / 100.0)
                                    }
                                }
                                .frame(height: 5)
                            }
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent.opacity(0.28), lineWidth: 1))
            }

            // 3. Active Agents Right Now (including live Jarvis working state!)
            VStack(alignment: .leading, spacing: 6) {
                let liveCount = model.activeAgents.count + (model.liveJarvis.isWorking ? 1 : 0)
                HStack {
                    Text("AGENTS WORKING NOW")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white.opacity(0.45))
                    Spacer()
                    Text("\(liveCount) active")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(liveCount == 0 ? .white.opacity(0.35) : Color(red: 0.25, green: 0.85, blue: 0.48))
                }

                // Always show Jarvis live status row
                HStack(spacing: 8) {
                    Circle()
                        .fill(model.liveJarvis.isWorking ? Color(red: 0.25, green: 0.85, blue: 0.48) : Color.white.opacity(0.28))
                        .frame(width: 7, height: 7)
                    Text("Jarvis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                    Text(model.liveJarvis.isWorking ? "working" : "idle")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundColor(model.liveJarvis.isWorking ? Color(red: 0.25, green: 0.85, blue: 0.48) : .white.opacity(0.45))
                    Text(model.liveJarvis.model)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.white.opacity(0.48))
                        .lineLimit(1)
                    Spacer()
                    let jStr = model.jarvisTodayTokens >= 1000
                        ? String(format: "%.1fk tok", Double(model.jarvisTodayTokens) / 1000.0)
                        : "\(model.jarvisTodayTokens) tok"
                    Text(jStr)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(red: 0.34, green: 0.78, blue: 1.0))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(model.liveJarvis.isWorking ? Color(red: 0.25, green: 0.85, blue: 0.48).opacity(0.12) : Color.white.opacity(0.04))
                )

                ForEach(model.activeAgents) { a in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color(red: 0.25, green: 0.85, blue: 0.48))
                            .frame(width: 7, height: 7)
                        Text(a.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                        Text(a.model)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(.white.opacity(0.55))
                            .lineLimit(1)
                        Spacer()
                        Text(a.elapsed)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(Color(red: 0.34, green: 0.78, blue: 1.0))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.25, green: 0.85, blue: 0.48).opacity(0.10)))
                }
            }

            // 4. Recent Tasks Dropdown — each task shown individually with click-to-inspect details!
            VStack(alignment: .leading, spacing: 6) {
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        model.showRecentDropdown.toggle()
                    }
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: model.showRecentDropdown ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.white.opacity(0.55))
                        Text("RECENT TASKS (\(model.recentTasks.count))")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.65))
                        Spacer()
                        let dayK = String(format: "%.1fk", Double(model.todayTokens) / 1000.0)
                        Text("Today: \(dayK) tok")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(Color(red: 0.34, green: 0.78, blue: 1.0))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.09), lineWidth: 1))
                }
                .buttonStyle(.plain)

                if model.showRecentDropdown {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 6) {
                            if model.recentTasks.isEmpty {
                                Text("No logged agent tasks yet.")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.white.opacity(0.4))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 6)
                            } else {
                                ForEach(model.recentTasks) { t in
                                    let isOpen = model.expandedTaskIDs.contains(t.id)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Button(action: {
                                            withAnimation(.easeInOut(duration: 0.15)) {
                                                model.toggleTaskDetail(t.id)
                                            }
                                        }) {
                                            HStack(spacing: 7) {
                                                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                                                    .font(.system(size: 8.5, weight: .semibold))
                                                    .foregroundColor(.white.opacity(0.42))
                                                Image(systemName: t.status == "SUCCESS" ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                                    .font(.system(size: 10.5))
                                                    .foregroundColor(t.status == "SUCCESS" ? Color(red: 0.25, green: 0.85, blue: 0.48) : Color(red: 1.0, green: 0.40, blue: 0.38))
                                                VStack(alignment: .leading, spacing: 1) {
                                                    HStack(spacing: 5) {
                                                        Text(t.agent)
                                                            .font(.system(size: 12, weight: .semibold))
                                                            .foregroundColor(.white)
                                                        if t.status != "SUCCESS" {
                                                            Text("FAILED")
                                                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                                                .foregroundColor(Color(red: 1.0, green: 0.42, blue: 0.40))
                                                                .padding(.horizontal, 4)
                                                                .padding(.vertical, 1)
                                                                .background(Capsule().fill(Color(red: 1.0, green: 0.35, blue: 0.35).opacity(0.18)))
                                                        }
                                                        Text(t.timestamp)
                                                            .font(.system(size: 9.5, design: .monospaced))
                                                            .foregroundColor(.white.opacity(0.38))
                                                    }
                                                    Text(t.taskTitle)
                                                        .font(.system(size: 10))
                                                        .foregroundColor(.white.opacity(0.55))
                                                        .lineLimit(1)
                                                }
                                                Spacer()
                                                Text(t.formattedTokens)
                                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                    .foregroundColor(.white.opacity(0.88))
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 7)
                                            .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.04)))
                                        }
                                        .buttonStyle(.plain)

                                        if isOpen {
                                            VStack(alignment: .leading, spacing: 5) {
                                                Text("Task: \(t.taskTitle)")
                                                    .font(.system(size: 11, weight: .medium))
                                                    .foregroundColor(.white.opacity(0.90))
                                                    .fixedSize(horizontal: false, vertical: true)
                                                if let err = t.errorReason {
                                                    HStack(spacing: 5) {
                                                        Image(systemName: "xmark.octagon.fill")
                                                            .font(.system(size: 10))
                                                            .foregroundColor(Color(red: 1.0, green: 0.42, blue: 0.40))
                                                        Text(err)
                                                            .font(.system(size: 10, weight: .medium))
                                                            .foregroundColor(Color(red: 1.0, green: 0.55, blue: 0.52))
                                                            .fixedSize(horizontal: false, vertical: true)
                                                    }
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 4)
                                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(red: 1.0, green: 0.30, blue: 0.30).opacity(0.14)))
                                                }
                                                HStack(spacing: 8) {
                                                    Text("Model: \(t.fullModel)")
                                                        .font(.system(size: 9.5, design: .monospaced))
                                                        .foregroundColor(.white.opacity(0.55))
                                                    Spacer()
                                                    Text("\(t.exactTokens) · \(t.formattedDuration)")
                                                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                                        .foregroundColor(Color(red: 0.34, green: 0.78, blue: 1.0))
                                                }
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 7)
                                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.03)))
                                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.06), lineWidth: 1))
                                            .padding(.leading, 10)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    Spacer(minLength: 0)
                }
            }

            // Footer
            HStack {
                Text(model.lastUpdated.isEmpty ? "⌘⇧J toggle" : "⌘⇧J · \(model.lastUpdated)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.35))
                Spacer()
                Button("Quit HUD", action: onQuit)
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundColor(.white.opacity(0.38))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.06, green: 0.08, blue: 0.11).opacity(0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.15), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.55), radius: 22, x: -4, y: 4)
    }

    private func llmTabButton(
        id: String,
        title: String,
        isActiveBrain: Bool,
        isSelected: Bool,
        accent: Color
    ) -> some View {
        Button(action: { model.selectedTab = id }) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isActiveBrain ? Color(red: 0.25, green: 0.85, blue: 0.48) : Color.white.opacity(0.22))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundColor(isSelected ? .white : .white.opacity(0.55))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(isSelected ? accent.opacity(0.18) : Color.white.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(isSelected ? accent.opacity(0.70) : Color.white.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Dynamic Island Notification Pill (Apple NotchNook-style concave top shoulders)

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }
}

/// Custom Dynamic Island silhouette with concave top shoulders that flare seamlessly
/// into the MacBook Pro bezel and smooth continuous bottom corners.
struct NotchIslandShape: Shape {
    var topShoulder: CGFloat = 14
    var bottomRadius: CGFloat = 26

    func path(in rect: CGRect) -> Path {
        let s = topShoulder
        let r = bottomRadius
        var p = Path()

        // Start at far top-left bezel edge
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        // Concave flare inward from top-left bezel down into left wall
        p.addQuadCurve(
            to: CGPoint(x: rect.minX + s, y: rect.minY + s),
            control: CGPoint(x: rect.minX + s, y: rect.minY)
        )
        // Left wall down to bottom-left curve
        p.addLine(to: CGPoint(x: rect.minX + s, y: rect.maxY - r))
        // Smooth bottom-left corner
        p.addQuadCurve(
            to: CGPoint(x: rect.minX + s + r, y: rect.maxY),
            control: CGPoint(x: rect.minX + s, y: rect.maxY)
        )
        // Bottom edge across
        p.addLine(to: CGPoint(x: rect.maxX - s - r, y: rect.maxY))
        // Smooth bottom-right corner
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX - s, y: rect.maxY - r),
            control: CGPoint(x: rect.maxX - s, y: rect.maxY)
        )
        // Right wall up to top-right concave flare
        p.addLine(to: CGPoint(x: rect.maxX - s, y: rect.minY + s))
        // Concave flare outward into top-right bezel
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: rect.maxX - s, y: rect.minY)
        )
        p.closeSubpath()
        return p
    }
}

struct IslandToastView: View {
    let note: IslandNotification
    let notchHeight: CGFloat
    let notchWidth: CGFloat
    let totalWidth: CGFloat
    let onTap: () -> Void

    var body: some View {
        let accent = note.isError
            ? Color(red: 1.0, green: 0.42, blue: 0.45)
            : Color(red: 0.22, green: 0.88, blue: 0.56)
        let shoulder: CGFloat = 14
        let innerWidth = totalWidth - (shoulder * 2)
        let earWidth = max(76, (innerWidth - notchWidth) / 2.0)

        VStack(spacing: 0) {
            // Left & right ears flanking the exact physical MacBook camera notch
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Color(red: 0.45, green: 0.78, blue: 1.0))
                    Text("Jarvis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.90))
                }
                .frame(width: earWidth, height: notchHeight)

                Color.clear
                    .frame(width: notchWidth, height: notchHeight)

                HStack(spacing: 5) {
                    Circle()
                        .fill(accent)
                        .frame(width: 6, height: 6)
                        .shadow(color: accent.opacity(0.8), radius: 4)
                    Text(note.isError ? "Failed" : "Done")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundColor(accent)
                }
                .frame(width: earWidth, height: notchHeight)
            }
            .frame(height: notchHeight)

            // Subtle hair-thin separator below the notch line
            Rectangle()
                .fill(Color.white.opacity(0.06))
                .frame(height: 0.5)
                .padding(.horizontal, 26)

            // Notification body cleanly below the notch
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [accent.opacity(0.32), accent.opacity(0.05)],
                                center: .center,
                                startRadius: 2,
                                endRadius: 20
                            )
                        )
                        .frame(width: 36, height: 36)
                    Image(systemName: note.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(note.title)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text(note.subtitle)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundColor(.white.opacity(0.65))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    Text("Open")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9, weight: .bold))
                }
                .foregroundColor(.white.opacity(0.92))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.11))
                )
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
                )
            }
            .padding(.horizontal, 26)
            .padding(.top, 10)
            .padding(.bottom, 15)
        }
        .frame(width: totalWidth, height: notchHeight + 66)
        .background(
            NotchIslandShape(topShoulder: shoulder, bottomRadius: 26)
                .fill(Color.black)
        )
        .overlay(
            NotchIslandShape(topShoulder: shoulder, bottomRadius: 26)
                .stroke(
                    LinearGradient(
                        colors: [Color.clear, Color.white.opacity(0.08), accent.opacity(0.35)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.9
                )
        )
        .shadow(color: Color.black.opacity(0.75), radius: 24, x: 0, y: 12)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

// MARK: - Window & App Delegate

final class EdgeDrawerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class HUDAppDelegate: NSObject, NSApplicationDelegate {
    private var panel: EdgeDrawerPanel?
    private var islandPanel: NSPanel?
    private var islandDismissWork: DispatchWorkItem?
    private var testSignalSource: DispatchSourceSignal?
    private var model: JarvisHUDModel?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?
    private var savedExpandedFrame: NSRect?
    private var savedCollapsedOrigin: NSPoint?
    private var dragStartPanelOrigin: NSPoint?

    private let terminalBundles: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = JarvisHUDModel()
        self.model = model

        let panel = EdgeDrawerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 344, height: 520),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 290, height: 340)
        panel.maxSize = NSSize(width: 640, height: 920)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = JarvisHUDView(model: model) {
            NSApp.terminate(nil)
        }
        panel.contentView = NSHostingView(rootView: view)
        self.panel = panel

        model.onExpandChange = { [weak self] expanded in
            self?.positionPanel(expanded: expanded, animated: true)
        }
        model.onResetPositionAndSize = { [weak self] in
            self?.resetToDefaultFrame(animated: true)
        }
        model.onDragStart = { [weak self] in
            self?.dragStartPanelOrigin = self?.panel?.frame.origin
        }
        model.onDragMove = { [weak self] dx, dy in
            guard let self, let panel = self.panel, let start = self.dragStartPanelOrigin else { return }
            panel.setFrameOrigin(NSPoint(x: start.x + dx, y: start.y + dy))
        }
        model.onDragEnd = { [weak self] in
            guard let self, let panel = self.panel, let model = self.model else { return }
            self.dragStartPanelOrigin = nil
            if model.isExpanded {
                self.savedExpandedFrame = panel.frame
            } else {
                self.savedCollapsedOrigin = panel.frame.origin
            }
        }
        model.onIslandNotify = { [weak self] note in
            self?.showDynamicIslandToast(note, forceShow: false)
        }

        resetToDefaultFrame(animated: false)
        panel.orderFrontRegardless()
        model.startPolling()
        registerHotKey()

        // Allow instant preview via `pkill -USR1 -f JarvisHUD`
        signal(SIGUSR1, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        src.setEventHandler { [weak self] in
            self?.showDynamicIslandToast(
                IslandNotification(
                    title: "Jarvis finished · 1.42M today",
                    subtitle: "Dynamic Island notification is live (click to open Terminal)",
                    isError: false
                ),
                forceShow: true
            )
        }
        src.resume()
        self.testSignalSource = src
    }

    private func isTerminalVisibleOnCurrentSpace() -> Bool {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              let bundle = frontApp.bundleIdentifier,
              terminalBundles.contains(bundle)
        else {
            return false
        }
        let frontPID = frontApp.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        for win in list {
            let pid = (win[kCGWindowOwnerPID as String] as? Int32) ?? 0
            let layer = (win[kCGWindowLayer as String] as? Int) ?? -1
            if pid == frontPID && layer == 0 {
                return true
            }
        }
        return false
    }

    private func notchScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func showDynamicIslandToast(_ note: IslandNotification, forceShow: Bool) {
        if !forceShow && isTerminalVisibleOnCurrentSpace() {
            return
        }
        guard let screen = notchScreen() else { return }

        islandDismissWork?.cancel()
        islandPanel?.orderOut(nil)

        let fullFrame = screen.frame
        let safeTop = screen.safeAreaInsets.top
        let notchHeight: CGFloat = safeTop > 0 ? safeTop : 36.0
        let leftArea = screen.auxiliaryTopLeftArea?.width ?? 0
        let rightArea = screen.auxiliaryTopRightArea?.width ?? 0
        let notchWidth: CGFloat = (leftArea > 0 && rightArea > 0)
            ? max(160.0, fullFrame.width - leftArea - rightArea)
            : 200.0
        let toastW: CGFloat = max(420.0, notchWidth + 200.0)
        let toastH: CGFloat = notchHeight + 66.0
        let x = fullFrame.midX - (toastW / 2.0)
        let startY = fullFrame.maxY - notchHeight
        let endY = fullFrame.maxY - toastH

        let toastPanel = IslandPanel(
            contentRect: NSRect(x: x, y: startY, width: toastW, height: toastH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        toastPanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        toastPanel.isOpaque = false
        toastPanel.backgroundColor = .clear
        toastPanel.hasShadow = false
        toastPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        toastPanel.contentView = NSHostingView(
            rootView: IslandToastView(
                note: note,
                notchHeight: notchHeight,
                notchWidth: notchWidth,
                totalWidth: toastW
            ) { [weak self] in
                self?.dismissDynamicIslandToast()
                if let termApp = NSWorkspace.shared.runningApplications.first(where: {
                    self?.terminalBundles.contains($0.bundleIdentifier ?? "") == true
                }) {
                    termApp.activate(options: [])
                }
            }
        )
        toastPanel.alphaValue = 0.0
        toastPanel.orderFrontRegardless()
        self.islandPanel = toastPanel

        // Subtle native macOS chime (Glass for done, Basso for error)
        NSSound(named: NSSound.Name(note.isError ? "Basso" : "Glass"))?.play()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            toastPanel.animator().setFrame(NSRect(x: x, y: endY, width: toastW, height: toastH), display: true)
            toastPanel.animator().alphaValue = 1.0
        }

        let work = DispatchWorkItem { [weak self] in
            self?.dismissDynamicIslandToast()
        }
        islandDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.5, execute: work)
    }

    private func dismissDynamicIslandToast() {
        islandDismissWork?.cancel()
        islandDismissWork = nil
        guard let toastPanel = islandPanel, let screen = notchScreen() else { return }
        let safeTop = screen.safeAreaInsets.top
        let notchHeight: CGFloat = safeTop > 0 ? safeTop : 36.0
        let hideY = screen.frame.maxY - notchHeight
        let frame = toastPanel.frame
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            toastPanel.animator().setFrame(NSRect(x: frame.origin.x, y: hideY, width: frame.width, height: frame.height), display: true)
            toastPanel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                toastPanel.orderOut(nil)
                if self?.islandPanel === toastPanel {
                    self?.islandPanel = nil
                }
            }
        })
    }

    private func defaultExpandedFrame() -> NSRect {
        guard let screen = NSScreen.main else {
            return NSRect(x: 0, y: 0, width: 344, height: 520)
        }
        let vf = screen.visibleFrame
        let w: CGFloat = 344
        let h: CGFloat = 520
        return NSRect(x: vf.maxX - w, y: vf.midY - (h / 2.0), width: w, height: h)
    }

    private func resetToDefaultFrame(animated: Bool) {
        guard let panel else { return }
        savedExpandedFrame = nil
        savedCollapsedOrigin = nil
        let target = defaultExpandedFrame()
        panel.minSize = NSSize(width: 290, height: 340)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true)
        }
    }

    private func positionPanel(expanded: Bool, animated: Bool) {
        guard let panel, let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let target: NSRect
        if expanded {
            savedCollapsedOrigin = panel.frame.origin
            panel.minSize = NSSize(width: 290, height: 340)
            target = savedExpandedFrame ?? defaultExpandedFrame()
        } else {
            savedExpandedFrame = panel.frame
            panel.minSize = NSSize(width: 26, height: 84)
            let w: CGFloat = 26
            let h: CGFloat = 84
            let origin = savedCollapsedOrigin ?? NSPoint(x: vf.maxX - w, y: vf.midY - (h / 2.0))
            target = NSRect(origin: origin, size: NSSize(width: w, height: h))
        }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true)
        }
    }

    private func registerHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let delegate = Unmanaged<HUDAppDelegate>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    delegate.model?.toggleExpanded()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &hotKeyHandlerRef
        )

        // Cmd+Shift+J (kVK_ANSI_J = 38)
        let hotKeyID = EventHotKeyID(signature: OSType(0x4A485544), id: 1) // 'JHUD'
        RegisterEventHotKey(
            UInt32(kVK_ANSI_J),
            UInt32(cmdKey | shiftKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = HUDAppDelegate()
    app.delegate = delegate
    app.run()
}
