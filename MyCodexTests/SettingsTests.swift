import XCTest
import AVFAudio
@testable import MyCodex

@MainActor
final class SettingsTests: XCTestCase {
    func testSectionUpdatesPreserveUneditedFreshValuesAndOmitUnchangedSections() throws {
        let snapshot = try HostSettingsSnapshot(Self.host())
        let update = try SettingsRepository.hostUpdate(current: snapshot, changes: ["defaults": ["modelId": .string("model-b")]])
        XCTAssertEqual(update.objectValue?.keys.sorted(), ["defaults"])
        XCTAssertEqual(update["defaults"]["modelId"], .string("model-b"))
        XCTAssertEqual(update["defaults"]["reasoningEffort"], .string("high"))
        XCTAssertEqual(update["defaults"]["approvalMode"], .string("future-mode"))
        let custom = try SettingsRepository.hostUpdate(current: snapshot, changes: ["customApproval": ["commandPrefixes": .array([.string("git status")])]])
        XCTAssertEqual(custom["customApproval"]["enabledPermissions"], .array([.string("future-permission")]))
        XCTAssertNil(custom["customApproval"].objectValue?["availablePermissions"])
        XCTAssertThrowsError(try SettingsRepository.hostUpdate(current: snapshot, changes: ["defaults": ["modelId": .string("missing")]]))
        XCTAssertThrowsError(try SettingsRepository.hostUpdate(current: snapshot, changes: ["unknown": ["x": .bool(true)]]))
    }

    func testHostSaveReadsFreshSectionAndReadsBackAfterAcceptedUpdate() async throws {
        let gateway = SettingsTestGateway(host: Self.host())
        let repository = SettingsRepository(gateway: gateway)
        let result = try await repository.saveHost(changes: ["defaults": ["modelId": .string("model-b")]])
        XCTAssertEqual(result.raw["defaults"]["modelId"], .string("model-b"))
        let commands = await gateway.commands
        XCTAssertEqual(commands.map(\.type), ["host.settings.get", "host.settings.update", "host.settings.get"])
        XCTAssertEqual(commands[1].payload["defaults"]["approvalMode"], .string("future-mode"))
        XCTAssertNil(commands[1].payload.objectValue?["customApproval"])
    }

    func testUpdateFailureDoesNotReportSavedOrRepeatWrite() async throws {
        let gateway = SettingsTestGateway(host: Self.host(), failUpdate: true)
        let repository = SettingsRepository(gateway: gateway)
        do { _ = try await repository.saveHost(changes: ["defaults": ["reasoningEffort": .null]]); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? TransportError, .timeout) }
        let commands = await gateway.commands
        XCTAssertEqual(commands.map(\.type), ["host.settings.get", "host.settings.update"])
    }

    func testSessionPlanUpdateDoesNotOverwriteModels() async throws {
        let gateway = SettingsTestGateway(host: Self.host())
        let repository = SettingsRepository(gateway: gateway)
        _ = try await repository.saveSession(mode: .office, sessionID: "session-1", changes: ["isPlanModeEnabled": .bool(true)])
        let commands = await gateway.commands
        XCTAssertEqual(commands.map(\.type), ["office.session.settings.get", "office.session.settings.update", "office.session.settings.get"])
        XCTAssertEqual(commands[1].payload.objectValue?.keys.sorted(), ["isPlanModeEnabled", "sessionId"])
    }

    /// Android `describeUserCenterError`: the page belongs to a target, so a target that is not
    /// connected or does not answer cannot be read; only a missing target names 我的电脑.
    func testAccountErrorsMatchAndroidUsagePage() {
        XCTAssertEqual(AccountViewController.errorText(TransportError.disconnected), "无法读取额度，请检查远程连接后重试。")
        XCTAssertEqual(AccountViewController.errorText(TransportError.remote("no_device")), "请在“我的电脑”中选择电脑和执行目标。")
        XCTAssertEqual(AccountViewController.errorText(TransportError.remote("unsupported_command")), "Windows 端版本过低，请先更新 Windows 版 MyCodex。")
        XCTAssertEqual(AccountViewController.errorText(TransportError.timeout), "无法读取额度，请检查远程连接后重试。")
        XCTAssertEqual(AccountViewController.errorText(TransportError.remote("account_not_loaded")), "无法读取额度，请检查远程连接后重试。")
    }

    /// A target that is not connected: the status says the quota cannot be read, without a heading
    /// above it (Android has none).
    func testUsagePageForAnOfflineTargetSaysItCannotReadTheQuota() throws {
        let context = RemoteContext(binding: TestBindings.make(hostName: "合成目标"), gateway: DisconnectedGateway(), generation: 1)
        let controller = AccountViewController(context: context)
        controller.loadViewIfNeeded()
        let table = controller.tableView!
        XCTAssertEqual(table.numberOfSections, 2)
        XCTAssertNil(table.dataSource?.tableView?(table, titleForHeaderInSection: 0), "No heading above the status line")
        let status = try XCTUnwrap(table.dataSource?.tableView(table, cellForRowAt: IndexPath(row: 0, section: 0)))
        XCTAssertEqual((status.contentConfiguration as? UIListContentConfiguration)?.text, "无法读取额度，请检查远程连接后重试。")
        XCTAssertEqual(status.accessibilityIdentifier, "settings.status")
    }

    /// A finished refresh is announced, not kept on the page: only the account and "刷新" stay, and
    /// "刷新" acts here, so it has no arrow to another page.
    func testUsagePageShowsNoStatusOnceTheAccountIsRead() async throws {
        let gateway = AccountGateway()
        let controller = AccountViewController(context: RemoteContext(binding: TestBindings.make(), gateway: gateway, generation: 1))
        controller.isCurrent = { true }
        controller.loadViewIfNeeded()
        let table = controller.tableView!
        func rows() -> [UITableViewCell] {
            (0..<table.numberOfSections).flatMap { section in
                (0..<table.numberOfRows(inSection: section)).compactMap { table.dataSource?.tableView(table, cellForRowAt: IndexPath(row: $0, section: section)) }
            }
        }
        func texts() -> [String] { rows().compactMap { ($0.contentConfiguration as? UIListContentConfiguration)?.text } }
        XCTAssertEqual(texts(), ["正在刷新...", "刷新"], "The first read")
        await gateway.release()
        await waitUntil { texts().first?.hasPrefix("邮箱：") == true }
        XCTAssertFalse(texts().contains("刷新完成"))
        let refresh = try XCTUnwrap(rows().last)
        XCTAssertEqual(refresh.accessibilityIdentifier, "settings.refresh"); XCTAssertEqual(refresh.accessoryType, .none)
        XCTAssertTrue(refresh.accessibilityTraits.contains(.button))
    }

    func testSessionDefaultsResetSendsExplicitNullsAndPlanToggleOnlyPlan() async throws {
        let gateway = SettingsTestGateway(host: Self.host())
        let repository = SettingsRepository(gateway: gateway)
        _ = try await repository.saveSession(mode: .office, sessionID: "session-1", changes: ["modelId": .null, "reasoningEffort": .null, "approvalMode": .null])
        let commands = await gateway.commands
        XCTAssertEqual(commands[1].type, "office.session.settings.update")
        XCTAssertEqual(commands[1].payload["modelId"], .null); XCTAssertNotNil(commands[1].payload.objectValue?["modelId"])
        XCTAssertEqual(commands[1].payload["approvalMode"], .null); XCTAssertNotNil(commands[1].payload.objectValue?["approvalMode"])
        XCTAssertNil(commands[1].payload.objectValue?["isPlanModeEnabled"])
    }

    /// Android `UserCenterSnapshot.detailLines()`.
    func testUsageLinesMatchAndroidFormattingAndOrder() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-27T04:00:00Z"))   // 12:00 in Shanghai
        let data: JSONValue = .object([
            "available": .bool(true), "email": .string("user@example.invalid"), "planType": .string(" "),
            "buckets": .array([
                .object(["id": .string("codex:gpt_5_3_spark"), "primary": .object(["usedPercent": .double(12.5), "durationMinutes": .int(300),
                                                                                     "resetsAtUtc": .string("2026-10-27T06:30:00Z")])]),
                .object(["name": .string("Codex"), "primary": .object(["usedPercent": .int(25), "durationMinutes": .int(300), "resetsAtUtc": .string("2026-10-27T07:00:00Z")]),
                         "secondary": .object(["usedPercent": .double(40), "durationMinutes": .int(10_080), "resetsAtUtc": .string("2026-10-30T07:00:00.000Z")])]),
                .object(["name": .string("General"), "credits": .object(["hasCredits": .bool(true), "unlimited": .bool(false), "balance": .string("12.5")])]),
                .object(["name": .string("Other"), "credits": .object(["hasCredits": .bool(false), "unlimited": .bool(false)])])]),
            "resetCredits": .array([.object(["status": .string("AVAILABLE"), "expiresAtUtc": .string("2026-11-01T00:00:00Z")]),
                                    .object(["status": .string("used"), "expiresAtUtc": .string("2026-11-02T00:00:00Z")]),
                                    .object(["status": .string("available")])]),
            "resetCreditsAvailableCount": .int(1),
            "tokenUsage": .object(["lifetimeTokens": .int(123_456_789), "peakDailyTokens": .int(15_000), "currentStreakDays": .int(3),
                                   "dailyBuckets": .array((1...9).map { .object(["startDate": .string(String(format: "2026-10-%02d", $0)), "tokens": .int(Int64($0) * 1_000)]) }
                                                          + [.object(["startDate": .string(""), "tokens": .int(1)])])])])
        XCTAssertEqual(UserCenterText.detailLines(data, now: now, timeZone: zone), [
            "邮箱：user@example.invalid", "方案：(未知)",
            "5小时剩余75%，10月27日15点，3小时后重置",
            "每周剩余60%，10月30日15点，3天3小时后重置",
            "Spark：5小时剩余87.5%，10月27日14点30分，2小时30分钟后重置",
            "积分信息：12.5。", "积分信息：不可用。",
            "重置次数1：11月1日8点，4天20小时后过期",
            "累计 token：1.23亿", "单日峰值 token：1.5万", "连续使用：当前 3 天，最长 (未知) 天",
            "10月9日：9,000", "10月8日：8,000", "10月7日：7,000", "10月6日：6,000", "10月5日：5,000", "10月4日：4,000", "10月3日：3,000",
            "重置额度（剩余1次）"])
        let api: JSONValue = .object(["available": .bool(false), "email": .null])
        XCTAssertEqual(UserCenterText.detailLines(api), ["Windows 端尚未支持三方额度，请先更新 Windows 版 MyCodex。"], "An API host without provider usage is too old")
        let empty: JSONValue = .object(["available": .bool(true), "buckets": .array([])])
        XCTAssertEqual(UserCenterText.detailLines(empty).suffix(2), ["(暂无额度信息)", "重置额度（不可用）"])
    }

    func testUsageHelpersMatchAndroid() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-27T04:00:00Z"))
        XCTAssertEqual(UserCenterText.windowLabel(nil, primary: true), "本周期")
        XCTAssertEqual(UserCenterText.windowLabel(0, primary: false), "附加周期")
        XCTAssertEqual(UserCenterText.windowLabel(60, primary: true), "1小时")
        XCTAssertEqual(UserCenterText.windowLabel(1_440, primary: true), "每天")
        XCTAssertEqual(UserCenterText.windowLabel(2_880, primary: true), "2天")
        XCTAssertEqual(UserCenterText.windowLabel(120, primary: true), "2小时")
        XCTAssertEqual(UserCenterText.windowLabel(90, primary: true), "90分钟")
        XCTAssertEqual(UserCenterText.percent(100), "100")
        XCTAssertEqual(UserCenterText.percent(0), "0")
        XCTAssertEqual(UserCenterText.percent(33.333), "33.33")
        XCTAssertEqual(UserCenterText.percent(50.5), "50.5")
        // Android `formatResetTime`: a passed reset time "已到重置时间", a passed expiry "已过期".
        XCTAssertEqual(UserCenterText.resetTime("2026-10-27T03:00:00Z", event: .reset, now: now, timeZone: zone), "10月27日11点，已到重置时间")
        XCTAssertEqual(UserCenterText.resetTime("2026-10-27T03:30:00Z", event: .expiry, now: now, timeZone: zone), "10月27日11点30分，已过期")
        XCTAssertEqual(UserCenterText.resetTime("2026-10-27T04:00:00Z", event: .reset, now: now, timeZone: zone), "10月27日12点，已到重置时间", "Now counts as passed")
        XCTAssertEqual(UserCenterText.resetTime("2026-10-27T04:00:30Z", event: .reset, now: now, timeZone: zone), "10月27日12点，1分钟后重置", "Android rounds up")
        XCTAssertEqual(UserCenterText.resetTime("2026-10-28T06:00:00Z", event: .expiry, now: now, timeZone: zone), "10月28日14点，1天2小时后过期")
        XCTAssertEqual(UserCenterText.resetTime("not-a-date", event: .reset, now: now, timeZone: zone), "未知时间重置")
        XCTAssertEqual(UserCenterText.resetTime(nil, event: .expiry, now: now, timeZone: zone), "未知时间过期")
        let passed = UserCenterText.Window(usedPercent: 100, durationMinutes: 300, resetsAtUtc: "2026-10-27T03:00:00Z")
        XCTAssertEqual(UserCenterText.windowText(passed, primary: true, now: now, timeZone: zone), "5小时剩余0%，10月27日11点，已到重置时间")
        XCTAssertEqual(UserCenterText.tokenCount(9_999), "9,999")
        XCTAssertEqual(UserCenterText.tokenCount(10_000), "1万")
        XCTAssertEqual(UserCenterText.tokenCount(12_345), "1.23万")
        XCTAssertEqual(UserCenterText.tokenCount(12_355), "1.24万", "HALF_UP")
        XCTAssertEqual(UserCenterText.tokenCount(99_999_949), "9999.99万")
        XCTAssertEqual(UserCenterText.tokenCount(99_999_950), "1亿", "Rounding up to 10000万 reads as 1亿")
        XCTAssertEqual(UserCenterText.tokenCount(100_000_000), "1亿")
        XCTAssertEqual(UserCenterText.tokenCount(123_456_789), "1.23亿")
        XCTAssertEqual(UserCenterText.usageDate("2026-02-03"), "2月3日")
        XCTAssertEqual(UserCenterText.usageDate("2026-02-30"), "2026-02-30")
        XCTAssertEqual(UserCenterText.usageDate("昨天"), "昨天")
        let order = UserCenterText.sortedBuckets(UserCenterText.buckets(.array(["shared quota", "Fast lane", "gpt-5.3-spark", "All models", "zeta", "Alpha"].map {
            .object(["name": .string($0)])
        }))).map { $0.name ?? "" }
        XCTAssertEqual(order, ["All models", "gpt-5.3-spark", "Fast lane", "shared quota", "Alpha", "zeta"])
    }

    func testFeedbackMapsHostEventsAndDeduplicatesWithinBoundedGeneration() {
        var policy = LocalFeedbackEventPolicy()
        func event(_ id: String, type: String = "coding.message.completed", subAgent: Bool = false) -> RemoteEvent {
            RemoteEvent(eventType: type, payload: .object(["turnId": .string(id), "isSubAgent": .bool(subAgent)]))
        }
        XCTAssertEqual(policy.cue(for: event("one")), .turnCompleted)
        XCTAssertNil(policy.cue(for: event("one")))
        XCTAssertEqual(policy.cue(for: event("two", type: "office.message.completed", subAgent: true)), .subAgentCompleted)
        XCTAssertEqual(policy.cue(for: event("approval", type: "approval.requested")), .approvalRequested)
        XCTAssertEqual(policy.cue(for: event("tool", type: "tool.input.requested")), .approvalRequested)
        XCTAssertNil(policy.cue(for: event("plan", type: "plan.execution.requested")))
        XCTAssertNil(policy.cue(for: event("delta", type: "coding.message.delta")))
        XCTAssertNil(policy.cue(for: event(String(repeating: "x", count: 1025))))
        policy.clear()
        XCTAssertEqual(policy.cue(for: event("one")), .turnCompleted)
        for index in 0..<128 { _ = policy.cue(for: event("new-\(index)")) }
        XCTAssertEqual(policy.cue(for: event("one")), .turnCompleted)
    }

    func testEachFeedbackCueHasItsOwnPlayableBundledAndroidSound() async throws {
        XCTAssertEqual(Set(LocalFeedbackCue.allCases.map(\.resourceName)).count, 4)
        for cue in LocalFeedbackCue.allCases {
            let url = try XCTUnwrap(Bundle.main.url(forResource: cue.resourceName, withExtension: "wav") ?? Bundle.main.url(forResource: cue.resourceName, withExtension: "wav", subdirectory: "Resources"))
            let result = try await Task.detached { () -> (Int, TimeInterval, Int) in
                let data = try Data(contentsOf: url)
                let player = try AVAudioPlayer(data: data)
                return (data.count, player.duration, player.numberOfChannels)
            }.value
            XCTAssertLessThan(result.0, 262_144)
            XCTAssertGreaterThan(result.1, 0); XCTAssertLessThan(result.1, 2)
            XCTAssertEqual(result.2, 2)
        }
    }

    func testFeedbackPreferencesKeepLegacyChoiceAndApplyEachIndependentSwitch() throws {
        let suite = "synthetic.feedback." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "completionSound")
        var played: [LocalFeedbackCue] = []; var haptics = 0
        let preferences = LocalPreferences(defaults: defaults, playSound: { played.append($0) }, playHaptic: { haptics += 1 })
        XCTAssertFalse(preferences.soundEnabled(.turnCompleted))
        XCTAssertTrue(preferences.soundEnabled(.subAgentCompleted))
        XCTAssertTrue(preferences.soundEnabled(.approvalRequested))
        XCTAssertTrue(preferences.soundEnabled(.messageSent))
        for cue in LocalFeedbackCue.allCases { preferences.notify(cue) }
        XCTAssertEqual(played, [.subAgentCompleted, .approvalRequested, .messageSent])
        XCTAssertEqual(haptics, 0, "Cues are sounds only; only tracked tasks vibrate (Android foreground service)")
        for cue in LocalFeedbackCue.allCases { preferences.setSound(cue, enabled: false) }
        preferences.setSound(.messageSent, enabled: true)
        played.removeAll()
        for cue in LocalFeedbackCue.allCases { preferences.notify(cue) }
        XCTAssertEqual(played, [.messageSent])
        let reloaded = LocalPreferences(defaults: defaults, playSound: { _ in }, playHaptic: {})
        XCTAssertTrue(reloaded.soundEnabled(.messageSent)); XCTAssertFalse(reloaded.soundEnabled(.approvalRequested))
    }

    func testAudioEventBurstCoalescesToFourCuesAndOneDrain() throws {
        var queue = FeedbackPlaybackQueue()
        var scheduledDrains = 0
        for _ in 0..<10_000 {
            for cue in LocalFeedbackCue.allCases {
                if queue.enqueue(cue) { scheduledDrains += 1 }
            }
        }
        XCTAssertEqual(scheduledDrains, 1)
        XCTAssertEqual(queue.pendingCueCount, 4)
        guard case .play(let first, let token) = try XCTUnwrap(queue.next()) else { return XCTFail("Expected a cue") }
        for _ in 0..<10_000 { XCTAssertFalse(queue.enqueue(first)) }
        XCTAssertEqual(queue.pendingCueCount, 4, "The currently prepared cue is coalesced too")
        queue.finished(first, token: token)
        var played = [first]
        while let work = queue.next() {
            guard case .play(let cue, let token) = work else { return XCTFail("Unexpected control work") }
            played.append(cue); queue.finished(cue, token: token)
        }
        XCTAssertEqual(Set(played), Set(LocalFeedbackCue.allCases))
        XCTAssertFalse(queue.scheduled); XCTAssertEqual(queue.pendingCueCount, 0)
        XCTAssertTrue(queue.enqueue(.messageSent), "A drained worker can be scheduled again")
    }

    func testAudioCancellationBurstIsBoundedAndNewGenerationCanPlay() throws {
        var queue = FeedbackPlaybackQueue()
        XCTAssertTrue(queue.enqueue(.approvalRequested))
        guard case .play(let cue, let old) = try XCTUnwrap(queue.next()) else { return XCTFail("Expected cue") }
        for _ in 0..<10_000 {
            for value in LocalFeedbackCue.allCases { XCTAssertFalse(queue.cancel(value)) }
        }
        XCTAssertEqual(queue.pendingStopCount, 4)
        XCTAssertFalse(queue.isCurrent(old, cue: cue))
        for _ in 0..<10_000 { XCTAssertFalse(queue.clear()) }
        XCTAssertEqual(queue.pendingStopCount, 1)
        XCTAssertFalse(queue.enqueue(cue), "New generation work shares the existing drain")
        queue.finished(cue, token: old)
        XCTAssertEqual(queue.next(), .stopAll)
        guard case .play(let newCue, let fresh) = try XCTUnwrap(queue.next()) else { return XCTFail("Expected fresh cue") }
        XCTAssertEqual(newCue, cue); XCTAssertTrue(queue.isCurrent(fresh, cue: cue))
        XCTAssertNotEqual(fresh, old)
        queue.finished(cue, token: fresh)
        XCTAssertNil(queue.next()); XCTAssertFalse(queue.scheduled)
    }

    func testDiagnosticsRotateBoundedlyAndNeverAcceptErrorContent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let diagnostics = Diagnostics(directory: directory, fileLimit: 256, fileCount: 3)
        let syntheticSecret = "secret-user-path-and-authorization"
        for _ in 0..<30 {
            await diagnostics.record(stage: .connection, outcome: .failed, code: DiagnosticCode.classify(TransportError.remote(syntheticSecret)), milliseconds: 27)
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        XCTAssertLessThanOrEqual(files.count, 3)
        for file in files { XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 256) }
        let export = try await diagnostics.export()
        let text = try String(contentsOf: export, encoding: .utf8)
        XCTAssertFalse(text.contains(syntheticSecret))
        XCTAssertTrue(text.contains("\"code\":\"remote\""))
        await diagnostics.removeExport(export)
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path))
    }

    func testSettingsDisplayNamesMatchAndroid() {
        XCTAssertEqual(SettingsDisplay.approvalChoices.map { $0.0 }, ["只读", "自动", "自定义", "完全访问"])
        XCTAssertEqual(["low", "medium", "high", "xhigh", "minimal", "none", nil, " "].map(SettingsDisplay.reasoningEffort), ["低", "中", "高", "超高", "最小", "无", "默认", "默认"])
        XCTAssertEqual(["minimal", "xhigh", nil, "future"].map(SettingsDisplay.defaultReasoningEffort), ["最少", "超高", "不适用", "future"])
        XCTAssertEqual(SettingsDisplay.reasoningSummaries.map(SettingsDisplay.reasoningSummary), ["跟随默认", "自动", "简短", "详细", "无"])
        XCTAssertEqual(SettingsDisplay.verbosities.map(SettingsDisplay.level), ["跟随默认", "低", "中", "高"])
        XCTAssertEqual(SettingsDisplay.webSearchModes.map(SettingsDisplay.webSearch), ["跟随默认", "禁用", "缓存", "索引", "实时"])
        XCTAssertEqual(SettingsDisplay.viewImageValues.map(SettingsDisplay.boolean), ["跟随默认", "启用", "禁用"])
        XCTAssertEqual((SettingsDisplay.toolOutputLimits + [1000]).map(SettingsDisplay.toolOutputLimit), ["跟随默认", "8K", "16K", "32K", "1000 tokens"])
        XCTAssertEqual((SettingsDisplay.projectDocLimits + [10]).map(SettingsDisplay.projectDocLimit), ["跟随默认", "64 KB", "128 KB", "256 KB", "10 字节"])
    }

    func testTargetSettingsDraftSavesOnlyItsChangedSectionAndKeepsOtherEdits() throws {
        var raw = Self.host().objectValue!
        raw["customApproval"] = .object(["availablePermissions": .array([.object(["id": .string("read"), "displayName": .string("读取")]),
                                                                        .object(["id": .string("write"), "displayName": .string("写入")])]),
                                         "enabledPermissions": .array([.string("read")]), "commandPrefixes": .array([.string(" git diff "), .string("git diff"), .string("")])])
        raw["official"] = .object(["serviceTier": .null, "toolOutputTokenLimit": .int(8192), "modelVerbosity": .string("future")])
        let snapshot = try HostSettingsSnapshot(.object(raw))
        var draft = HostSettingsDraft(snapshot)
        XCTAssertEqual(draft.customApproval.commandPrefixes, ["git diff"], "Android normalizes prefixes")
        for section in HostSettingsSection.allCases { XCTAssertNil(draft.changes(section, from: snapshot)) }
        draft.selectModel("model-b", models: snapshot.models)
        XCTAssertEqual(draft.defaults.reasoningEffort, "high")
        draft.addPrefix("  npm test "); draft.addPrefix("git diff")
        draft.replacePrefix(at: 0, with: "git status")
        draft.setPermission("write", enabled: true, available: ["read", "write"])
        draft.setPermission("missing", enabled: true, available: ["read", "write"])
        XCTAssertEqual(draft.customApproval.commandPrefixes, ["git status", "npm test"])
        XCTAssertEqual(draft.customApproval.enabledPermissions, ["read", "write"])
        draft.official?.serviceTier = "priority"
        XCTAssertEqual(draft.changes(.defaults, from: snapshot), ["modelId": .string("model-b")])
        XCTAssertEqual(draft.changes(.customApproval, from: snapshot), ["enabledPermissions": .array([.string("read"), .string("write")]),
                                                                       "commandPrefixes": .array([.string("git status"), .string("npm test")])])
        XCTAssertEqual(draft.changes(.official, from: snapshot), ["serviceTier": .string("priority")], "Unknown values are kept, not resent")
        draft.deletePrefix(at: 0)
        XCTAssertEqual(draft.customApproval.commandPrefixes, ["npm test"])
        // Saving the defaults keeps the other pages' unsaved edits.
        var saved = raw; saved["defaults"] = .object(["modelId": .string("model-b"), "reasoningEffort": .string("high"), "approvalMode": .string("auto")])
        let after = try HostSettingsSnapshot(.object(saved))
        var next = draft.rebased(from: snapshot, onto: after); next.reset(.defaults, to: after)
        XCTAssertEqual(next.defaults.approvalMode, "auto")
        XCTAssertNil(next.changes(.defaults, from: after))
        XCTAssertNotNil(next.changes(.customApproval, from: after))
        XCTAssertNotNil(next.changes(.official, from: after))
    }

    /// Android `DiscardDraftOnLeave` and the top bar's "保存": a target settings page shows "保存"
    /// only for its own changes; going back drops them, while a page pushed on top (a choice list)
    /// does not, and the other pages keep their edits.
    func testLeavingTargetSettingsPageDiscardsOnlyItsUnsavedEdits() async throws {
        let gateway = SettingsTestGateway(host: Self.host())
        let context = RemoteContext(binding: TestBindings.make(hostName: "合成目标"), gateway: gateway, generation: 1)
        let root = HostSettingsViewController(context: context)
        // The target's name is in the page, not the title, so large text does not cut it off.
        XCTAssertEqual(root.title, "当前目标设置")
        let navigation = UINavigationController(rootViewController: root)
        // A window in the app's scene, so pages get their real appearance callbacks.
        let window = try sceneWindow()
        window.rootViewController = navigation; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        navigation.view.layoutIfNeeded()
        let model = root.model
        await waitUntil("The target's settings load") { model.snapshot != nil && !model.loading }

        let page = HostDefaultsSettingsViewController(model: model)
        await show(page, in: navigation)
        XCTAssertNil(page.navigationItem.rightBarButtonItem, "Nothing to save yet")
        model.edit { draft, _ in draft.defaults.approvalMode = "auto" }
        model.edit { draft, _ in draft.addPrefix("npm test") }
        XCTAssertTrue(page.navigationItem.rightBarButtonItem === page.saveButton)
        XCTAssertTrue(page.saveButton.isEnabled)

        // A page on top (as a choice list is) is not leaving.
        await show(UIViewController(), in: navigation)
        navigation.popViewController(animated: false)
        await waitUntil("Back on the page") { navigation.topViewController === page }
        XCTAssertNotNil(model.changes(.defaults))

        navigation.popViewController(animated: false)
        await waitUntil("Going back drops the page's edits") { navigation.viewControllers == [root] && model.changes(.defaults) == nil }
        XCTAssertEqual(model.draft?.defaults.approvalMode, "future-mode", "The target's value is back")
        XCTAssertEqual(model.changes(.customApproval), ["commandPrefixes": .array([.string("git diff"), .string("npm test")])],
                       "Another page's edit stays")
        let commands = await gateway.commands
        XCTAssertFalse(commands.contains { $0.type == "host.settings.update" }, "Nothing was saved")

        // Opened again, the page starts from the target's values without "保存".
        let again = HostDefaultsSettingsViewController(model: model)
        navigation.pushViewController(again, animated: false)
        navigation.view.layoutIfNeeded()
        XCTAssertNil(again.navigationItem.rightBarButtonItem)
    }

    /// "保存" stays, disabled, while the page saves (VoiceOver focus on it is not lost); a failed save
    /// keeps it with the error, and a successful one removes it and returns to the settings.
    func testTargetSettingsSaveButtonStaysWhileSavingAndAfterAFailure() async throws {
        let gateway = SettingsTestGateway(host: Self.host(), failUpdate: true)
        let (root, navigation, window) = try await openTargetSettings(gateway)
        defer { window.isHidden = true; window.rootViewController = nil }
        let model = root.model
        let page = HostDefaultsSettingsViewController(model: model)
        navigation.pushViewController(page, animated: false)
        navigation.view.layoutIfNeeded()
        model.edit { draft, _ in draft.defaults.approvalMode = "auto" }
        XCTAssertTrue(page.navigationItem.rightBarButtonItem === page.saveButton)

        await gateway.holdNextUpdate()
        page.saveTapped()
        XCTAssertTrue(model.saving)
        XCTAssertTrue(page.navigationItem.rightBarButtonItem === page.saveButton, "Still there while saving")
        XCTAssertFalse(page.saveButton.isEnabled)
        await waitUntil("The update is sent") { await gateway.updateHeld }
        await gateway.releaseUpdate()
        await waitUntil("The save fails") { !model.saving && model.errorText != nil }
        XCTAssertEqual(model.errorText, "保存失败：电脑没有及时响应，请稍后重试。")
        XCTAssertTrue(page.navigationItem.rightBarButtonItem === page.saveButton, "A failed save keeps 保存")
        XCTAssertTrue(page.saveButton.isEnabled)
        XCTAssertEqual(navigation.topViewController, page)

        await gateway.setFailUpdate(false)
        page.saveTapped()
        XCTAssertTrue(page.navigationItem.rightBarButtonItem === page.saveButton)
        await waitUntil("The save succeeds and the page returns to the settings") { !model.saving && navigation.viewControllers == [root] }
        XCTAssertNil(page.navigationItem.rightBarButtonItem, "Nothing left to save")
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.snapshot?.raw["defaults"]["approvalMode"].stringValue, "auto")
    }

    /// Going back while the page saves keeps the edit: the save's result decides it (Android
    /// `discardDraft` leaves a running save alone).
    func testLeavingTargetSettingsPageDuringSaveKeepsTheEditForTheSave() async throws {
        let gateway = SettingsTestGateway(host: Self.host())
        let (root, navigation, window) = try await openTargetSettings(gateway)
        defer { window.isHidden = true; window.rootViewController = nil }
        let model = root.model
        let page = HostDefaultsSettingsViewController(model: model)
        navigation.pushViewController(page, animated: false)
        navigation.view.layoutIfNeeded()
        model.edit { draft, _ in draft.defaults.approvalMode = "auto" }
        await gateway.holdNextUpdate()
        page.saveTapped()
        await waitUntil("The update is sent") { await gateway.updateHeld }
        navigation.popViewController(animated: false)
        await waitUntil("The page is gone") { navigation.viewControllers == [root] }
        XCTAssertTrue(model.saving)
        XCTAssertEqual(model.draft?.defaults.approvalMode, "auto", "Not discarded while saving")
        await gateway.releaseUpdate()
        await waitUntil("The save finishes") { !model.saving }
        XCTAssertEqual(model.snapshot?.raw["defaults"]["approvalMode"].stringValue, "auto")
        XCTAssertNil(model.changes(.defaults))
    }

    /// Going back two pages at once (from a choice list to the settings) also drops the page's
    /// unsaved edits, though the page was not shown last.
    func testGoingBackTwoPagesAtOnceDiscardsTheHiddenPagesEdits() async throws {
        let gateway = SettingsTestGateway(host: Self.host())
        let (root, navigation, window) = try await openTargetSettings(gateway)
        defer { window.isHidden = true; window.rootViewController = nil }
        let model = root.model
        let page = HostDefaultsSettingsViewController(model: model)
        await show(page, in: navigation)
        model.edit { draft, _ in draft.defaults.approvalMode = "auto" }
        await show(UIViewController(), in: navigation)
        XCTAssertNotNil(model.changes(.defaults))
        navigation.popToViewController(root, animated: false)
        await waitUntil("The hidden page's edit is dropped") { navigation.viewControllers == [root] && model.changes(.defaults) == nil }
        XCTAssertEqual(model.draft?.defaults.approvalMode, "future-mode")
    }

    /// Pushes and waits until the transition has finished: in a window on screen even an
    /// unanimated push completes on a later turn, and a push during it is ignored.
    private func show(_ controller: UIViewController, in navigation: UINavigationController) async {
        navigation.pushViewController(controller, animated: false)
        // The transition starts on a later turn: wait for the page to be in the window first.
        await waitUntil("The page is in the window") { controller.viewIfLoaded?.window != nil }
        await waitUntil("The transition has finished") { navigation.transitionCoordinator == nil && navigation.topViewController === controller }
        try? await Task.sleep(for: .milliseconds(20))
        navigation.view.layoutIfNeeded()
    }

    /// Without a scene a window is never on screen and pages miss viewDidDisappear/didMove.
    private func sceneWindow() throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        return window
    }

    private func openTargetSettings(_ gateway: SettingsTestGateway) async throws -> (HostSettingsViewController, UINavigationController, UIWindow) {
        let context = RemoteContext(binding: TestBindings.make(hostName: "合成目标"), gateway: gateway, generation: 1)
        let root = HostSettingsViewController(context: context)
        let navigation = UINavigationController(rootViewController: root)
        let window = try sceneWindow()
        window.rootViewController = navigation; window.isHidden = false
        navigation.view.layoutIfNeeded()
        let model = root.model
        await waitUntil("The target's settings load") { model.snapshot != nil && !model.loading }
        return (root, navigation, window)
    }

    func testSessionSettingsFollowingDefaultModelAlsoFollowsDefaultEffort() throws {
        let snapshot = try SessionSettingsSnapshot(.object(["sessionId": .string("s"), "isPlanModeEnabled": .bool(false), "modelId": .string("model-a"),
            "reasoningEffort": .string("high"), "approvalMode": .null, "availableModels": Self.host()["models"]]), sessionID: "s")
        var selection = SessionSettingsSelection(snapshot)
        XCTAssertEqual(selection, SessionSettingsSelection(modelId: "model-a", reasoningEffort: "high", approvalMode: nil))
        selection.followDefaultModel()
        XCTAssertNil(selection.modelId); XCTAssertNil(selection.reasoningEffort)
        XCTAssertEqual(selection.changes, ["modelId": .null, "reasoningEffort": .null, "approvalMode": .null])
        selection.select(try XCTUnwrap(snapshot.models.last))
        XCTAssertEqual(selection.reasoningEffort, "high", "The model's default effort")
    }

    static func host() -> JSONValue {
        .object(["scope": .object(["hostName": .string("Synthetic"), "runtimeDisplayName": .string("Test runtime")]),
            "defaults": .object(["modelId": .string("model-a"), "reasoningEffort": .string("high"), "approvalMode": .string("future-mode")]),
            "models": .array(["model-a", "model-b"].map { .object(["modelId": .string($0), "displayName": .string($0), "reasoningEfforts": .array([.string("high")]), "defaultReasoningEffort": .string("high")]) }),
            "customApproval": .object(["availablePermissions": .array([]), "enabledPermissions": .array([.string("future-permission")]), "commandPrefixes": .array([.string("git diff")])])])
    }
}

private actor SettingsTestGateway: RemoteGateway {
    var host: JSONValue
    var commands: [RemoteCommand] = []
    var failUpdate: Bool
    var plan = false
    /// While set, an update waits until `releaseUpdate()` (a save still running).
    private var holdUpdates = false
    private var heldUpdate: CheckedContinuation<Void, Never>?
    var updateHeld: Bool { heldUpdate != nil }
    init(host: JSONValue, failUpdate: Bool = false) { self.host = host; self.failUpdate = failUpdate }
    func setFailUpdate(_ value: Bool) { failUpdate = value }
    func holdNextUpdate() { holdUpdates = true }
    func releaseUpdate() { holdUpdates = false; heldUpdate?.resume(); heldUpdate = nil }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        commands.append(command)
        switch command.type {
        case "host.settings.get": return RemoteEvent(eventType: "host.settings.result", payload: host)
        case "host.settings.update":
            if holdUpdates { await withCheckedContinuation { heldUpdate = $0 } }
            if failUpdate { throw TransportError.timeout }
            var object = host.objectValue!
            for (key, value) in command.payload.objectValue! { object[key] = value }
            host = .object(object)
            return RemoteEvent(eventType: "host.settings.update.result", payload: .object(["updated": .bool(true), "settings": host]))
        case "office.session.settings.get":
            return RemoteEvent(eventType: "office.session.settings.result", payload: .object(["sessionId": .string("session-1"), "isPlanModeEnabled": .bool(plan), "availableModels": host["models"], "modelId": .null, "reasoningEffort": .null, "approvalMode": .null]))
        case "office.session.settings.update":
            plan = command.payload["isPlanModeEnabled"].boolValue ?? plan
            return RemoteEvent(eventType: "office.session.settings.update.result", payload: .object(["updated": .bool(true), "sessionId": .string("session-1")]))
        default: throw TransportError.remote("unsupported_command")
        }
    }
}

/// Answers the account read once released.
private actor AccountGateway: RemoteGateway {
    private var released = false
    func release() { released = true }
    nonisolated func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        while !released { try await Task.sleep(for: .milliseconds(5)) }
        return RemoteEvent(eventType: "host.account.result", payload: .object(["available": .bool(true), "email": .string("user@example.invalid"), "buckets": .array([])]))
    }
}
