import UIKit
import XCTest
@testable import MyCodex

@MainActor
final class ConversationViewportTests: XCTestCase {
    func testLegacyFailureIsAnnouncedOncePerSendEvenWithoutTurnIDs() async throws {
        let fixture = try await makeFixture(count: 2)
        defer { fixture.close() }
        var announcements: [String] = []
        fixture.controller.announceStatus = { announcements.append($0) }
        for attempt in 1...2 {
            fixture.state.edit(text: "第\(attempt)次")
            await fixture.state.send()
            await fixture.gateway.emit(RemoteEvent(eventType: "coding.message.failed",
                payload: .object(["sessionId": .string("viewport-session")])))
            await eventually { fixture.state.turnNotice?.kind == "legacy" }
            await fixture.state.refresh()
            XCTAssertEqual(announcements.count, attempt)
        }
        XCTAssertEqual(announcements, Array(repeating: "本轮已停止或失败，请在电脑端查看详情。", count: 2))
    }
    func testBackgroundPausesConversationRenderingUntilForeground() async throws {
        let harness = try await EnvironmentHarness.make(signedIn: false)
        defer { harness.cleanup() }
        let environment = harness.environment()
        let fixture = try await makeFixture(onScreen: true)
        defer { fixture.close() }
        fixture.window.rootViewController = nil
        fixture.controller.environment = environment
        fixture.window.rootViewController = UINavigationController(rootViewController: fixture.controller)
        let composer = try XCTUnwrap(find(fixture.controller.view, id: "conversation.input") as? UITextView)
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        fixture.state.edit(text: "稍后继续")
        environment.enterBackground()
        XCTAssertTrue(composer.text.isEmpty)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        // Simulate an in-flight change. UIKit can still lay out the old snapshot.
        await fixture.gateway.setCount(2)
        await fixture.state.refresh()
        XCTAssertEqual(fixture.state.displayedMessages.count, 2)
        XCTAssertEqual(collection.numberOfItems(inSection: 0), 40)
        if collection.numberOfItems(inSection: 0) == 40 {
            let index = IndexPath(item: 10, section: 0)
            collection.scrollToItem(at: index, at: .top, animated: false)
            collection.layoutIfNeeded()
            XCTAssertNotNil(collection.cellForItem(at: index))
        }
        environment.enterForeground()
        XCTAssertTrue(composer.text.isEmpty)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await eventually { composer.text == "稍后继续" && collection.numberOfItems(inSection: 0) == 2 }
    }
    func testBackgroundIgnoresQueuedFocusRefreshAndLateMessageActions() async throws {
        let fixture = try await makeFixture(count: 1, tail: String(repeating: "很长的回复\n", count: 60), onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 1 && !fixture.state.loading }
        try await settle(fixture)
        let index = IndexPath(item: 0, section: 0)
        let cell = try XCTUnwrap(collection.cellForItem(at: index))
        let before = await fixture.gateway.messageRequests
        XCTAssertTrue(fixture.state.expansion.isExpanded("m0"))
        focus(cell)
        XCTAssertEqual(fixture.state.protectedMessageIDs, ["m0"])
        focus(nil) // Queue a refresh, then background the app before it runs.
        focus(cell)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(fixture.state.protectedMessageIDs.isEmpty)
        focus(cell)
        XCTAssertTrue(fixture.state.protectedMessageIDs.isEmpty)
        focus(nil)
        fixture.controller.collectionView(collection, didSelectItemAt: index)
        try await settle(fixture)
        let after = await fixture.gateway.messageRequests
        XCTAssertEqual(after, before)
        XCTAssertTrue(fixture.state.expansion.isExpanded("m0"))
    }
    func testForegroundKeepsReadingPlaceWhenVoiceOverHeldBackANewReply() async throws {
        let fixture = try await makeFixture(onScreen: true)
        defer { fixture.close() }
        fixture.window.rootViewController = nil
        fixture.window.rootViewController = UINavigationController(rootViewController: fixture.controller)
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 && !fixture.state.loading }
        try await settle(fixture)
        let index = IndexPath(item: 38, section: 0)
        focus(try XCTUnwrap(collection.cellForItem(at: index)))
        await fixture.gateway.setCount(41)
        await fixture.gateway.setTail(String(repeating: "新回复\n", count: 60))
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 41 }
        try await settle(fixture)
        XCTAssertEqual(fixture.state.protectedMessageIDs, ["m38"])
        XCTAssertTrue(fixture.state.followsTail)
        let requests = await fixture.gateway.messageRequests
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(fixture.state.followsTail)
        XCTAssertNotNil(fixture.state.readingAnchor)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await eventually { (await fixture.gateway.messageRequests) > requests && !fixture.state.loading }
        try await settle(fixture)
        XCTAssertTrue(collection.indexPathsForVisibleItems.contains(index))
    }
    /// The app reconnects by itself after it returns, so only a loss seen in the foreground is announced.
    func testReturningToTheAppDoesNotAnnounceALostConnection() async throws {
        let connection = Connection()
        let fixture = try await makeFixture(isCurrent: { connection.up })
        defer { fixture.close() }
        var announcements: [String] = []
        fixture.controller.announceStatus = { announcements.append($0) }
        fixture.state.onChange?()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        connection.up = false
        fixture.state.onChange?()
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        fixture.state.onChange?()
        XCTAssertEqual(announcements, [])
        connection.up = true; fixture.state.onChange?()
        connection.up = false; fixture.state.onChange?()
        XCTAssertEqual(announcements.count, 1)
    }
    /// The text size is changed in Settings, and an iPad window is resized for its snapshots.
    func testResizingInTheBackgroundKeepsTheEndOrTheReadersPlace() async throws {
        let fixture = try await makeFixture(tail: (1...80).map { "第 \($0) 行合成消息" }.joined(separator: "\n"), onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        func reply() -> CGRect { collection.layoutAttributesForItem(at: IndexPath(item: 39, section: 0))?.frame ?? .zero }
        func share() -> CGFloat { (collection.contentOffset.y - reply().minY) / reply().height }
        func end() -> CGFloat { collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height }
        let changes: [(String, [() -> Void])] = [
            ("larger text", [{ fixture.window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge }]),
            ("smaller text", [{ fixture.window.traitOverrides.preferredContentSizeCategory = .large }]),
            ("wider", [{ fixture.window.frame.size.width = 700 }]),
            ("narrower", [{ fixture.window.frame.size.width = 375 }]),
            ("wider and back", [{ fixture.window.frame.size.width = 812 }, { fixture.window.frame.size.width = 375 }]),
        ]
        for reading in [false, true] {
            for (name, steps) in changes {
                if reading {
                    fixture.controller.scrollViewWillBeginDragging(collection)
                    for _ in 0..<2 { collection.contentOffset.y = reply().minY + reply().height * 0.4; try await settle(fixture) }
                    fixture.controller.scrollViewDidEndDecelerating(collection)
                }
                let before = share()
                NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
                for step in steps { step(); fixture.window.layoutIfNeeded(); try await settle(fixture) }
                NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
                try await settleResize(fixture)
                try await settleResize(fixture)
                XCTAssertEqual(fixture.state.followsTail, !reading, name)
                if reading { XCTAssertEqual(share(), before, accuracy: 0.01, name) }
                else { XCTAssertEqual(collection.contentOffset.y, end(), accuracy: 1, name) }
            }
        }
    }
    func testComposerScrollingPreservesTailFollowingAndReadingAnchor() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let composer = try XCTUnwrap(find(fixture.controller.view, id: "conversation.input") as? UITextView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 && !fixture.state.loading }
        try await settle(fixture)
        XCTAssertTrue(fixture.state.followsTail)
        fixture.state.readingAnchor = nil

        // UITextViewDelegate inherits UIScrollViewDelegate: editing can scroll the input
        // even when the message list is temporarily hidden behind the keyboard.
        composer.delegate?.scrollViewWillBeginDragging?(composer)
        composer.delegate?.scrollViewDidEndDecelerating?(composer)
        XCTAssertTrue(fixture.state.followsTail, "Scrolling input must not turn message following into historical reading")
        XCTAssertNil(fixture.state.readingAnchor, "Input deceleration must not capture a message-list reading anchor")

        collection.delegate?.scrollViewWillBeginDragging?(collection)
        XCTAssertFalse(fixture.state.followsTail, "A real message-list drag must still preserve historical reading")
        XCTAssertNotNil(fixture.state.readingAnchor)
    }

    func testOrdinaryRenderKeepsBottomFocusedMessageVisibleWithoutTemporaryScroll() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let source = try XCTUnwrap(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        // This container leaves enough of the bottom row's body visible (not just its title)
        // while retaining the partially clipped first row needed to exercise the old scroll.
        var target: (id: String, cell: UICollectionViewCell)?
        // Message styling changes row heights; try a few container heights until the geometry
        // (a clipped first row plus a visible bottom body) actually occurs.
        for height in [748, 700, 800, 660, 860, 620, 900] where target == nil {
            fixture.resize(height: CGFloat(height))
            await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 && !fixture.state.loading }
            collection.scrollToItem(at: IndexPath(item: 6, section: 0), at: .top, animated: false)
            try await settle(fixture)
            let initialOffset = collection.contentOffset.y
            for step in 1...40 {
                collection.contentOffset.y = initialOffset + CGFloat(step * 8)
                collection.layoutIfNeeded()
                let visible = collection.indexPathsForVisibleItems.sorted()
                guard let first = visible.first, let firstFrame = collection.layoutAttributesForItem(at: first)?.frame else { continue }
                let relativeY = firstFrame.minY - collection.contentOffset.y
                guard relativeY < -30 else { continue }
                for index in visible.reversed() {
                    // VoiceOver reads each message as one element: the cell itself.
                    guard let id = source.itemIdentifier(for: index), let cell = collection.cellForItem(at: index),
                          let frame = collection.layoutAttributesForItem(at: index)?.frame,
                          frame.intersects(collection.bounds),
                          frame.minY > collection.bounds.maxY + relativeY + 1 else { continue }
                    target = (id, cell); break
                }
                if target != nil { break }
            }
        }
        let focused = try XCTUnwrap(target, "The fixture must actually expose the temporary-scroll focus-loss geometry")
        fixture.controller.scrollViewWillBeginDragging(collection)
        NotificationCenter.default.post(name: UIAccessibility.elementFocusedNotification, object: nil,
                                        userInfo: [UIAccessibility.focusedElementUserInfoKey: focused.cell])
        XCTAssertEqual(fixture.state.protectedMessageIDs, [focused.id])
        let requests = await fixture.gateway.messageRequests
        let firstVisible = try XCTUnwrap(collection.indexPathsForVisibleItems.sorted().first)
        let firstFrame = try XCTUnwrap(collection.layoutAttributesForItem(at: firstVisible)).frame
        let focusedIndex = try XCTUnwrap(source.indexPath(for: focused.id))
        let focusedFrame = try XCTUnwrap(collection.layoutAttributesForItem(at: focusedIndex)).frame
        XCTAssertLessThan(firstFrame.minY - collection.contentOffset.y, -30)
        XCTAssertGreaterThan(focusedFrame.minY, collection.bounds.maxY + firstFrame.minY - collection.contentOffset.y + 1,
                             "The notified cell really would leave the viewport during a temporary top alignment")
        fixture.state.onChange?()
        try await settle(fixture)
        let finalIndex = try XCTUnwrap(source.indexPath(for: focused.id))
        XCTAssertTrue(fixture.state.protectedMessageIDs.contains(focused.id), "A normal render must not release the notified accessibility focus")
        XCTAssertTrue(collection.indexPathsForVisibleItems.contains(finalIndex))
        XCTAssertTrue(collection.cellForItem(at: finalIndex) === focused.cell)
        XCTAssertTrue(focused.cell.window === fixture.window)
        let after = await fixture.gateway.messageRequests
        XCTAssertEqual(after, requests, "This render does not request a remote snapshot")
        // This injects a public focus notification; it does not claim real VoiceOver gesture coverage.
    }

    func testOrdinaryCellReuseDoesNotRequestAdditionalMessageSnapshots() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 && !fixture.state.loading }
        try await settle(fixture)
        let requests = await fixture.gateway.messageRequests
        for item in [0, 30, 6] {
            fixture.controller.scrollViewWillBeginDragging(collection)
            collection.scrollToItem(at: IndexPath(item: item, section: 0), at: .top, animated: false)
            collection.layoutIfNeeded()
            await eventually { collection.indexPathsForVisibleItems.contains(IndexPath(item: item, section: 0)) }
            try await settle(fixture)
        }
        XCTAssertTrue(fixture.state.protectedMessageIDs.isEmpty)
        let after = await fixture.gateway.messageRequests
        XCTAssertEqual(after, requests, "Displaying and reusing unselected cells must not trigger replacement history requests")
    }

    /// Android never hides the messages for the keyboard: a very short window keeps the list
    /// and the reader's place, which is saved when leaving and still in view when it grows back.
    func testShortViewportKeepsTheListAndHistoricalAnchor() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        collection.scrollToItem(at: IndexPath(item: 6, section: 0), at: .top, animated: false)
        collection.layoutIfNeeded()
        fixture.controller.scrollViewWillBeginDragging(collection)
        let anchor = try XCTUnwrap(fixture.state.readingAnchor)
        let source = try XCTUnwrap(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        let anchorIndex = try XCTUnwrap(source.indexPath(for: anchor))
        let anchorFrame = try XCTUnwrap(collection.layoutAttributesForItem(at: anchorIndex)).frame
        let offset = collection.contentOffset.y
        let anchorScreenY = anchorFrame.minY - offset
        fixture.resize(height: 220)
        try await settle(fixture)
        XCTAssertFalse(collection.isHidden, "The messages stay on screen")
        XCTAssertGreaterThan(collection.bounds.height, 0)
        XCTAssertEqual(fixture.state.readingAnchor, anchor)
        // Both leaving the page and the app-background callback use this capture/persist path.
        fixture.controller.viewWillDisappear(false)
        XCTAssertEqual(fixture.state.readingAnchor, anchor)
        await eventually { (try? await fixture.drafts.load(fixture.state.key).readingAnchor) == anchor }
        fixture.resize(height: 812)
        for _ in 0..<10 {
            await Task.yield(); fixture.window.layoutIfNeeded()
            fixture.controller.view.layoutIfNeeded(); collection.layoutIfNeeded()
        }
        let restoredIndex = try XCTUnwrap(source.indexPath(for: anchor))
        let restoredFrame = try XCTUnwrap(collection.layoutAttributesForItem(at: restoredIndex)).frame
        let restoredScreenY = restoredFrame.minY - collection.contentOffset.y
        XCTAssertTrue(collection.indexPathsForVisibleItems.contains(restoredIndex), "The saved message must still be visible")
        // The list's top stays put while its height changes, so the message keeps its place.
        XCTAssertEqual(restoredScreenY, anchorScreenY, accuracy: 3,
                       "Anchor \(anchor): original frame \(anchorFrame), offset \(offset); restored frame \(restoredFrame), offset \(collection.contentOffset.y)")
    }

    func testNavigationLatestClearsMessageProtectionAndReachesTail() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        collection.scrollToItem(at: IndexPath(item: 6, section: 0), at: .top, animated: false)
        collection.layoutIfNeeded()
        fixture.controller.scrollViewWillBeginDragging(collection)
        let cell = try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 6, section: 0)))
        NotificationCenter.default.post(name: UIAccessibility.elementFocusedNotification, object: nil,
                                        userInfo: [UIAccessibility.focusedElementUserInfoKey: cell])
        XCTAssertFalse(fixture.state.protectedMessageIDs.isEmpty)
        let menu = try XCTUnwrap(fixture.controller.navigationItem.rightBarButtonItem?.menu)
        XCTAssertEqual(menu.title, "会话操作", "VoiceOver announces the menu purpose")
        XCTAssertNil(menu.children.first { $0.title == "阅读位置" }, "Android has no reading-position menu; ↓ and the list rows replace it")
        // Android "↓": shown away from the end, it clears the selection and reaches the last message.
        let latest = try XCTUnwrap(find(fixture.controller.view, id: "conversation.latest") as? UIButton)
        XCTAssertTrue(shown(latest))
        XCTAssertEqual(latest.accessibilityLabel, "转到底部")
        latest.sendActions(for: .primaryActionTriggered)
        await eventually { fixture.state.protectedMessageIDs.isEmpty && fixture.state.followsTail && !fixture.state.loading }
        await eventually { collection.indexPathsForVisibleItems.contains(IndexPath(item: 39, section: 0)) }
        XCTAssertTrue(fixture.state.protectedMessageIDs.isEmpty)
        await eventually { !shown(latest) }
    }

    /// Android lands on the latest message when a conversation opens.
    func testOpeningAConversationLandsOnTheLatestMessage() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        await eventually { collection.indexPathsForVisibleItems.contains(IndexPath(item: 39, section: 0)) }
        let end = collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height
        XCTAssertEqual(collection.contentOffset.y, end, accuracy: 2, "The list ends at the last message, not part way")
        let latest = try XCTUnwrap(find(fixture.controller.view, id: "conversation.latest") as? UIButton)
        XCTAssertFalse(shown(latest), "At the end there is no ↓")
    }

    /// The latest reply is shown in full, so it can be taller than the screen. Opening, following
    /// new text and "↓" all reach the real end, never the reply's first lines; a reader up in the
    /// history is not moved, and a reply that was the latest stays expanded after a newer one.
    func testATallLatestReplyIsExpandedAndFollowedAtItsRealEnd() async throws {
        func text(_ lines: Int) -> String { (1...lines).map { "第 \($0) 行合成回复" }.joined(separator: "\n") }
        let fixture = try await makeFixture(tail: text(80))
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let latest = try XCTUnwrap(find(fixture.controller.view, id: "conversation.latest") as? UIButton)
        func height(_ item: Int) -> CGFloat { collection.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.height ?? 0 }
        func atEnd() -> Bool {
            abs(collection.contentOffset.y - (collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height)) <= 2
        }
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        XCTAssertGreaterThan(height(39), collection.bounds.height, "Not folded to its first lines")
        XCTAssertTrue(atEnd(), "Opening lands at the end of the reply")

        let before = height(39)
        await fixture.gateway.setTail(text(120))
        await fixture.state.refresh()
        try await settle(fixture)
        await eventually { height(39) > before && atEnd() }

        // A newer reply arrives while the reader is at the end: followed, and the earlier one stays open.
        let grown = height(39)
        await fixture.gateway.setCount(41)
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 41 }
        try await settle(fixture)
        await eventually { atEnd() }
        collection.scrollToItem(at: IndexPath(item: 39, section: 0), at: .bottom, animated: false)
        try await settle(fixture)
        XCTAssertEqual(height(39), grown, accuracy: 1, "It does not fold up when it is no longer the latest")

        // Up in the history nothing moves.
        collection.scrollToItem(at: IndexPath(item: 6, section: 0), at: .top, animated: false)
        collection.layoutIfNeeded()
        fixture.controller.scrollViewWillBeginDragging(collection)
        fixture.controller.scrollViewDidEndDecelerating(collection)
        try await settle(fixture)
        let offset = collection.contentOffset.y
        await fixture.gateway.setCount(42)
        await fixture.gateway.setTail(text(150))
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 42 }
        try await settle(fixture)
        XCTAssertEqual(collection.contentOffset.y, offset, accuracy: 2)
        XCTAssertFalse(fixture.state.followsTail)

        latest.sendActions(for: .primaryActionTriggered)
        try await settle(fixture)
        await eventually { atEnd() && fixture.state.followsTail }
        XCTAssertGreaterThan(height(41), collection.bounds.height)
    }

    /// The latest reply is shown in full, so every update of it lays out all of its text.
    func testALongReplyIsShownAndUpdatedQuickly() async throws {
        // Many paragraphs that wrap: what a label can be slow at.
        let reply = { (count: Int) in (1...count).map { "第 \($0) 行：" + String(repeating: "较长的合成内容", count: 6) }.joined(separator: "\n") }
        let fixture = try await makeFixture(tail: reply(45), onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        var fastest = Duration.seconds(60)
        for count in 46...48 {
            await fixture.gateway.setTail(reply(count))
            let start = ContinuousClock.now
            await fixture.state.refresh()
            fixture.window.layoutIfNeeded(); CATransaction.flush()
            fastest = min(fastest, start.duration(to: .now))
        }
        XCTAssertTrue(collection.visibleCells.contains { $0.accessibilityLabel?.contains("第 48 行") == true })
        XCTAssertLessThan(fastest, .milliseconds(300), "A streamed reply is updated every two seconds")
    }

    /// A sent message with a reference: in one update the composer gets lower and the host's rows
    /// replace the phone's own last row. Until they are sized the list is shorter, and UIKit may
    /// move it to that end (seen in the app; done by hand here), which is not the reader leaving.
    func testReplacingTheLastRowKeepsFollowing() async throws {
        let fixture = try await makeFixture(count: 8, onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        func atEnd() -> Bool {
            abs(collection.contentOffset.y - (collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height)) <= 2
        }
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 8 }
        try await settle(fixture)
        // A short conversation, only just taller than the screen while the reference is shown.
        fixture.resize(height: fixture.window.frame.height + collection.contentSize.height + 25 - collection.bounds.height)
        try await settle(fixture)
        let height = collection.bounds.height
        fixture.state.edit(text: "", items: [DraftInputItem(type: "skill", name: "合成技能", path: "/synthetic/skills")])
        fixture.state.onChange?()
        try await settle(fixture)
        XCTAssertLessThan(collection.bounds.height, height, "The reference has its own row")
        XCTAssertTrue(atEnd()); XCTAssertTrue(fixture.state.followsTail)

        let render = fixture.state.onChange
        fixture.state.onChange = nil
        fixture.state.edit(text: "", items: [])
        await fixture.gateway.replaceLast(count: 10)
        await fixture.state.refresh()
        fixture.state.onChange = render
        render?()
        collection.contentOffset.y -= 20
        await eventually { collection.numberOfItems(inSection: 0) == 9 }
        try await settle(fixture)
        XCTAssertTrue(fixture.state.followsTail)
        XCTAssertTrue(atEnd(), "Offset \(collection.contentOffset.y), content \(collection.contentSize.height), height \(collection.bounds.height)")
    }

    /// Leaving in the middle of a long reply and coming back after a newer one arrived: the text
    /// that was being read is where it was. The reply is no longer the latest, so it would open
    /// folded; a folded log above it must stay folded, or it would push the reply down.
    func testReturningToAChatKeepsThePlaceInsideALongReply() async throws {
        let lines = { (count: Int) in (1...count).map { "第 \($0) 行合成消息" }.joined(separator: "\n") }
        enum Place: CaseIterable { case insideReply, insideLog, lastPointsOfLog }
        for wanted in Place.allCases {
            let fixture = try await makeFixture(tail: lines(120), log: lines(60))
            defer { fixture.close() }
            let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
            await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
            try await settle(fixture)
            func frame(_ item: Int, in list: UICollectionView) -> CGRect { list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame ?? .zero }
            fixture.controller.scrollViewWillBeginDragging(collection)
            collection.contentOffset.y = switch wanted {
            case .insideReply: frame(39, in: collection).minY + 700
            case .insideLog: frame(38, in: collection).midY
            case .lastPointsOfLog: frame(38, in: collection).maxY - 10
            }
            try await settle(fixture)
            fixture.controller.scrollViewDidEndDecelerating(collection)
            XCTAssertFalse(fixture.state.followsTail)
            let log = frame(38, in: collection).height, reply = frame(39, in: collection)
            let place = reply.minY - collection.contentOffset.y
            XCTAssertGreaterThan(reply.height, collection.bounds.height * 2)
            fixture.controller.viewWillDisappear(false)
            await eventually { (try? await fixture.drafts.load(fixture.state.key).readingAnchor) != nil }

            await fixture.gateway.setCount(41)
            await fixture.gateway.setTail(lines(90))
            let (controller, state) = try await reopen(fixture)
            defer { state.stopObserving() }
            let list = try XCTUnwrap(find(controller.view, id: "conversation.messages") as? UICollectionView)
            await eventually { list.numberOfSections > 0 && list.numberOfItems(inSection: 0) == 41 }
            try await settle(fixture)
            XCTAssertFalse(state.followsTail)
            XCTAssertEqual(frame(39, in: list).height, reply.height, accuracy: 1, "\(wanted): it is still shown in full")
            XCTAssertEqual(frame(39, in: list).minY - list.contentOffset.y, place, accuracy: 2, "\(wanted)")
            if wanted != .insideReply { XCTAssertEqual(frame(38, in: list).height, log, accuracy: 1, "The log above it stays folded") }
        }
    }

    /// A new message that is on screen anyway is not pointed out as one below.
    func testAShortChatNeedsNoNewMessageButton() async throws {
        let fixture = try await makeFixture(count: 2, onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let latest = try XCTUnwrap(find(fixture.controller.view, id: "conversation.latest") as? UIButton)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 2 }
        try await settle(fixture)
        NotificationCenter.default.post(name: UIAccessibility.elementFocusedNotification, object: nil,
                                        userInfo: [UIAccessibility.focusedElementUserInfoKey: try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 0, section: 0)))])
        XCTAssertEqual(fixture.state.protectedMessageIDs, ["m0"])
        await fixture.gateway.setCount(3)
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 3 }
        try await settle(fixture)
        XCTAssertTrue(collection.indexPathsForVisibleItems.contains(IndexPath(item: 2, section: 0)))
        XCTAssertFalse(shown(latest))
    }

    /// The place that was being read no longer exists because the reply got shorter: its end is
    /// shown, and as that is the end of the chat, what comes next is followed.
    func testReturningToAChatThatEndsEarlierFollowsAgain() async throws {
        let lines = { (count: Int) in (1...count).map { "第 \($0) 行合成消息" }.joined(separator: "\n") }
        let fixture = try await makeFixture(tail: lines(120))
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        fixture.controller.scrollViewWillBeginDragging(collection)
        collection.contentOffset.y -= 400
        try await settle(fixture)
        fixture.controller.scrollViewDidEndDecelerating(collection)
        fixture.controller.viewWillDisappear(false)
        await eventually { (try? await fixture.drafts.load(fixture.state.key).readingAnchor) != nil }

        await fixture.gateway.setTail(lines(50))
        let (controller, state) = try await reopen(fixture)
        defer { state.stopObserving() }
        let list = try XCTUnwrap(find(controller.view, id: "conversation.messages") as? UICollectionView)
        let latest = try XCTUnwrap(find(controller.view, id: "conversation.latest") as? UIButton)
        await eventually { list.numberOfSections > 0 && list.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        XCTAssertEqual(list.contentOffset.y, list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height, accuracy: 1)
        XCTAssertTrue(state.followsTail); XCTAssertFalse(shown(latest))
    }

    /// The saved draft can be unreadable at first (a locked phone). The latest reply is not taken
    /// for expanded by choice meanwhile, or that would replace what the reader had folded.
    func testAFoldedReplyStaysFoldedWhenTheDraftIsReadLate() async throws {
        let fixture = try await makeFixture(tail: (1...80).map { "第 \($0) 行合成消息" }.joined(separator: "\n"))
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        XCTAssertTrue(fixture.state.expansion.isExpanded("m39"))
        fixture.controller.collectionView(collection, didSelectItemAt: IndexPath(item: 39, section: 0))
        try await settle(fixture)
        fixture.controller.viewWillDisappear(false)
        await eventually { (try? await fixture.drafts.load(fixture.state.key).messageExpansion?.entries.last) == .init(id: "m39", expanded: false) }

        fixture.files.failReads = true
        let (controller, state) = try await reopen(fixture)
        defer { state.stopObserving() }
        let list = try XCTUnwrap(find(controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { list.numberOfSections > 0 && list.numberOfItems(inSection: 0) == 40 }
        XCTAssertFalse(state.draftLoaded)
        fixture.files.failReads = false
        state.stopObserving(); await state.start()
        await eventually { state.draftLoaded && !state.loading }
        try await settle(fixture)
        XCTAssertFalse(state.expansion.isExpanded("m39"))
    }

    /// What the reader folded or expanded comes back too, also when they left at the end or far
    /// from that message.
    func testReturningToAChatKeepsWhatWasExpanded() async throws {
        let lines = { (count: Int) in (1...count).map { "第 \($0) 行合成消息" }.joined(separator: "\n") }
        for atEnd in [true, false] {
            let fixture = try await makeFixture(tail: lines(80), log: lines(60))
            defer { fixture.close() }
            let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
            await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
            try await settle(fixture)
            func height(_ item: Int, in list: UICollectionView) -> CGFloat { list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.height ?? 0 }
            let open = height(39, in: collection), folded = height(38, in: collection)
            fixture.controller.collectionView(collection, didSelectItemAt: IndexPath(item: 39, section: 0))
            try await settle(fixture)
            fixture.controller.collectionView(collection, didSelectItemAt: IndexPath(item: 38, section: 0))
            try await settle(fixture)
            XCTAssertLessThan(height(39, in: collection), open / 2); XCTAssertGreaterThan(height(38, in: collection), folded * 2)
            fixture.controller.scrollViewWillBeginDragging(collection)
            collection.scrollToItem(at: IndexPath(item: atEnd ? 39 : 6, section: 0), at: atEnd ? .bottom : .top, animated: false)
            try await settle(fixture)
            fixture.controller.scrollViewDidEndDecelerating(collection)
            XCTAssertEqual(fixture.state.followsTail, atEnd)
            fixture.controller.viewWillDisappear(false)
            await eventually { (try? await fixture.drafts.load(fixture.state.key).messageExpansion?.isExpanded("m38")) == true }

            let (controller, state) = try await reopen(fixture)
            defer { state.stopObserving() }
            let list = try XCTUnwrap(find(controller.view, id: "conversation.messages") as? UICollectionView)
            await eventually { list.numberOfSections > 0 && list.numberOfItems(inSection: 0) == 40 }
            try await settle(fixture)
            XCTAssertEqual(state.followsTail, atEnd)
            // Rows have estimated heights until they were on screen.
            func show(_ item: Int) async throws {
                for _ in 0..<3 { list.scrollToItem(at: IndexPath(item: item, section: 0), at: .top, animated: false); try await settle(fixture) }
                XCTAssertTrue(list.indexPathsForVisibleItems.contains(IndexPath(item: item, section: 0)))
            }
            try await show(39)
            XCTAssertLessThan(height(39, in: list), open / 2, "The latest reply stays folded")
            try await show(38)
            XCTAssertGreaterThan(height(38, in: list), folded * 2, "The log stays expanded")
        }
    }

    /// At the top of the loaded page, a tall message arrives above the one being read, by
    /// "加载更早消息" or an ordinary refresh: the one being read stays where it is.
    func testATallMessageAbovePutsNothingOutOfPlace() async throws {
        for older in [true, false] {
            let fixture = try await makeFixture(pageStart: 20, tallBeforePage: String(repeating: "合成回复内容", count: 83))
            defer { fixture.close() }
            let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
            await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 21 }
            try await settle(fixture)
            fixture.controller.scrollViewWillBeginDragging(collection)
            for _ in 0..<2 { collection.contentOffset.y = -collection.adjustedContentInset.top; try await settle(fixture) }
            fixture.controller.scrollViewDidEndDecelerating(collection)
            func top(_ text: String) -> CGFloat? {
                collection.visibleCells.first { collection.bounds.intersects($0.frame) && $0.accessibilityLabel?.contains(text) == true }
                    .map { $0.frame.minY - collection.contentOffset.y }
            }
            let before = try XCTUnwrap(top("第20条消息"))
            if older {
                let load = try XCTUnwrap(find(collection, id: "conversation.loadOlder") as? UIButton)
                load.sendActions(for: .primaryActionTriggered)
            } else {
                await fixture.gateway.listEverything()
                await fixture.state.refresh()
            }
            await eventually { collection.numberOfItems(inSection: 0) == 40 }
            try await settle(fixture)
            XCTAssertEqual(try XCTUnwrap(top("第20条消息"), "Still on screen"), before, accuracy: 1, older ? "older" : "refresh")
        }
    }

    /// Stopping a few points above the end still counts as the end, so a new message is followed.
    func testStoppingJustAboveTheEndKeepsFollowing() async throws {
        let fixture = try await makeFixture(onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        fixture.controller.scrollViewWillBeginDragging(collection)
        collection.contentOffset.y -= 8
        try await settle(fixture)
        fixture.controller.scrollViewDidEndDecelerating(collection)
        collection.setNeedsLayout(); try await settle(fixture)
        XCTAssertTrue(fixture.state.followsTail)
        await fixture.gateway.setCount(41)
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 41 }
        try await settle(fixture)
        XCTAssertEqual(collection.contentOffset.y, collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height, accuracy: 1)
    }

    /// Another text size or width gives every row another height: at the end the list stays there,
    /// and up in the history the message being read stays on screen.
    func testResizedRowsKeepTheEndOrTheReadersPlace() async throws {
        let fixture = try await makeFixture(tail: (1...80).map { "第 \($0) 行合成消息" }.joined(separator: "\n"), onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        for category in [UIContentSizeCategory.accessibilityLarge, .large] {
            fixture.window.traitOverrides.preferredContentSizeCategory = category
            try await settleResize(fixture)
            XCTAssertEqual(collection.contentOffset.y, collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height, accuracy: 1, category.rawValue)
            XCTAssertTrue(fixture.state.followsTail, category.rawValue)
        }
        for width in [600.0, 375, 812, 320, 375] {
            fixture.window.frame.size.width = width
            try await settleResize(fixture)
            XCTAssertEqual(collection.contentOffset.y, collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height, accuracy: 1, "\(width)")
            XCTAssertTrue(fixture.state.followsTail, "\(width)")
        }

        fixture.controller.scrollViewWillBeginDragging(collection)
        for _ in 0..<2 { collection.scrollToItem(at: IndexPath(item: 20, section: 0), at: .top, animated: false); try await settle(fixture) }
        fixture.controller.scrollViewDidEndDecelerating(collection)
        func top() -> CGFloat { (collection.layoutAttributesForItem(at: IndexPath(item: 20, section: 0))?.frame.minY ?? 0) - collection.contentOffset.y }
        let before = top()
        for category in [UIContentSizeCategory.accessibilityLarge, .large] {
            fixture.window.traitOverrides.preferredContentSizeCategory = category
            try await settleResize(fixture)
            XCTAssertEqual(top(), before, accuracy: 1, category.rawValue)
            XCTAssertFalse(fixture.state.followsTail, category.rawValue)
        }
        for width in [812.0, 320, 375] {
            fixture.window.frame.size.width = width
            try await settleResize(fixture)
            XCTAssertEqual(top(), before, accuracy: 1, "\(width)")
            XCTAssertFalse(fixture.state.followsTail, "\(width)")
        }

        // Inside the long reply, the same part of it is read on.
        func reply() -> CGRect { collection.layoutAttributesForItem(at: IndexPath(item: 39, section: 0))?.frame ?? .zero }
        fixture.controller.scrollViewWillBeginDragging(collection)
        for _ in 0..<2 { collection.scrollToItem(at: IndexPath(item: 39, section: 0), at: .top, animated: false); try await settle(fixture) }
        collection.contentOffset.y = reply().minY + reply().height / 2
        try await settle(fixture)
        fixture.controller.scrollViewDidEndDecelerating(collection)
        for category in [UIContentSizeCategory.accessibilityLarge, .large] {
            fixture.window.traitOverrides.preferredContentSizeCategory = category
            try await settleResize(fixture)
            XCTAssertEqual((collection.contentOffset.y - reply().minY) / reply().height, 0.5, accuracy: 0.01, category.rawValue)
            XCTAssertFalse(fixture.state.followsTail, category.rawValue)
        }
        // A phone turned on its side and back.
        for size in [CGSize(width: 812, height: 375), CGSize(width: 375, height: 812)] {
            fixture.window.frame.size = size
            try await settleResize(fixture)
            XCTAssertEqual((collection.contentOffset.y - reply().minY) / reply().height, 0.5, accuracy: 0.01, "\(size)")
            XCTAssertFalse(fixture.state.followsTail, "\(size)")
        }
    }

    /// A phone turned or a window widened while the list still glides, or just before a refresh: until
    /// its rows have settled the shorter list seems to be at its end, but the reader is not.
    func testResizingWhileScrollingOrRefreshingKeepsTheReadersPlace() async throws {
        let long = (1...100).map { "第 \($0) 行合成内容" + String(repeating: "较长的内容", count: $0 % 9) }.joined(separator: "\n")
        let fixture = try await makeFixture(tail: long, onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        func reply() -> CGRect { collection.layoutAttributesForItem(at: IndexPath(item: 39, section: 0))?.frame ?? .zero }
        func share() -> CGFloat { (collection.contentOffset.y - reply().minY) / reply().height }
        for size in [CGSize(width: 812, height: 375), CGSize(width: 700, height: 812)] {
            for (part, gliding) in [(0.65, true), (0.7, true), (0.65, false), (0.7, false)] {
                fixture.window.frame.size = CGSize(width: 375, height: 812)
                try await settleResize(fixture)
                fixture.controller.scrollViewWillBeginDragging(collection)
                for _ in 0..<2 { collection.contentOffset.y = reply().minY + reply().height * part; try await settle(fixture) }
                fixture.controller.scrollViewDidEndDecelerating(collection)
                XCTAssertFalse(fixture.state.followsTail)
                let before = share(), glide = gliding ? Glide(collection) : nil
                try await settle(fixture)
                fixture.window.frame.size = size
                fixture.window.layoutIfNeeded()
                // UIKit reports the end of a glide the page stops.
                if let glide { glide.end(); fixture.controller.scrollViewDidEndDecelerating(collection) } else { await fixture.state.refresh() }
                try await settleResize(fixture)
                XCTAssertEqual(share(), before, accuracy: 0.01, "\(size) \(part) \(gliding)")
                XCTAssertFalse(fixture.state.followsTail, "\(size) \(part) \(gliding)")
            }
        }
    }

    /// A scroll that reached the end is followed from there, also when the phone is turned, or the
    /// rows get another size, before its bounce is over.
    func testResizingDuringTheBounceAtTheEndKeepsFollowing() async throws {
        let long = (1...100).map { "第 \($0) 行合成内容" + String(repeating: "较长的内容", count: $0 % 9) }.joined(separator: "\n")
        let fixture = try await makeFixture(tail: long, onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        func end() -> CGFloat { collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height }
        let changes: [(String, () -> Void)] = [
            ("turned", { fixture.window.frame.size = CGSize(width: 812, height: 375) }),
            ("turned back", { fixture.window.frame.size = CGSize(width: 375, height: 812) }),
            ("narrower", { fixture.window.frame.size.width = 320 }),
            ("wider", { fixture.window.frame.size.width = 700 }),
            ("larger text", { fixture.window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge }),
            ("smaller text", { fixture.window.traitOverrides.preferredContentSizeCategory = .large }),
        ]
        for (name, change) in changes {
            // Dragged off the end, then flung back to it.
            fixture.controller.scrollViewWillBeginDragging(collection)
            collection.contentOffset.y = end() - 400
            try await settle(fixture)
            let glide = Glide(collection)
            collection.contentOffset.y = end()
            try await settle(fixture)
            XCTAssertFalse(fixture.state.followsTail, name)
            change()
            fixture.window.layoutIfNeeded()
            glide.end(); fixture.controller.scrollViewDidEndDecelerating(collection)
            try await settleResize(fixture)
            XCTAssertEqual(collection.contentOffset.y, end(), accuracy: 1, name)
            XCTAssertTrue(fixture.state.followsTail, name)
        }
    }

    /// Another text size while a different page covers the chat: every row is measured again when it
    /// comes back, and until then the list seems to be at its end. The reader's place is kept.
    func testTextSizeChangedUnderAnotherPageKeepsTheReadersPlace() async throws {
        let fixture = try await makeFixture(tail: (1...90).map { "第 \($0) 行合成消息" }.joined(separator: "\n"), onScreen: true)
        defer { fixture.close() }
        // Rows of very different heights are what the estimates get wrong.
        for index in stride(from: 0, to: 39, by: 3) { await fixture.gateway.setText((1...(5 + index)).map { "第 \($0) 行" }.joined(separator: "\n"), at: index) }
        await fixture.state.refresh()
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        func reply() -> CGRect { collection.layoutAttributesForItem(at: IndexPath(item: 39, section: 0))?.frame ?? .zero }
        for category in [UIContentSizeCategory.accessibilityMedium, .large, .accessibilityLarge, .large] {
            fixture.controller.scrollViewWillBeginDragging(collection)
            for _ in 0..<2 { collection.contentOffset.y = reply().minY + reply().height * 0.3; try await settle(fixture) }
            fixture.controller.scrollViewDidEndDecelerating(collection)
            XCTAssertFalse(fixture.state.followsTail)
            let share = (collection.contentOffset.y - reply().minY) / reply().height
            fixture.window.rootViewController = UIViewController()
            try await Task.sleep(for: .milliseconds(50))
            fixture.window.traitOverrides.preferredContentSizeCategory = category
            try await Task.sleep(for: .milliseconds(50))
            fixture.window.rootViewController = fixture.controller
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual((collection.contentOffset.y - reply().minY) / reply().height, share, accuracy: 0.01, category.rawValue)
            XCTAssertFalse(fixture.state.followsTail, category.rawValue)
        }
    }

    /// A scroll that is not a drag, such as VoiceOver's, leaves the end although it starts slowly,
    /// also after the list was put at its end again.
    func testAnAnimatedScrollLeavesTheEnd() async throws {
        for (before, above, distance) in [("opened", 0.0, 300.0), ("opened", 0, 60), ("opened", 8, 60),
                                          ("refreshed", 0, 300), ("new message", 0, 300), ("↓", 0, 300)] {
            let fixture = try await makeFixture(onScreen: true)
            defer { fixture.close() }
            let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
            await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
            try await settle(fixture)
            switch before {
            case "refreshed": await fixture.state.refresh()
            case "new message":
                await fixture.gateway.setCount(41); await fixture.state.refresh()
                await eventually { collection.numberOfItems(inSection: 0) == 41 }
            case "↓": try XCTUnwrap(find(fixture.controller.view, id: "conversation.latest") as? UIButton).sendActions(for: .primaryActionTriggered)
            default: break
            }
            try await settle(fixture)
            if above > 0 {
                fixture.controller.scrollViewWillBeginDragging(collection)
                collection.contentOffset.y -= above
                try await settle(fixture)
                fixture.controller.scrollViewDidEndDecelerating(collection)
            }
            XCTAssertTrue(fixture.state.followsTail, before)
            let start = collection.contentOffset.y
            collection.setContentOffset(CGPoint(x: 0, y: start - distance), animated: true)
            try await Task.sleep(for: .milliseconds(500))
            // Rows above take their real heights on the way, which moves the target a little.
            XCTAssertLessThan(collection.contentOffset.y, start - distance / 2, "\(before), \(above), \(distance)")
            XCTAssertFalse(fixture.state.followsTail, "\(before), \(above), \(distance)")
        }
    }

    /// With VoiceOver on an earlier message, a long reply arriving or growing at the end takes
    /// neither the list nor the focus away; it is pointed out, and followed once the focus left.
    func testVoiceOverOnAnEarlierMessageIsNotMoved() async throws {
        let lines = { (count: Int) in (1...count).map { "第 \($0) 行合成消息" }.joined(separator: "\n") }
        let fixture = try await makeFixture(onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let latest = try XCTUnwrap(find(fixture.controller.view, id: "conversation.latest") as? UIButton)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        func gap() -> CGFloat { collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height - collection.contentOffset.y }
        focus(try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 37, section: 0))))
        XCTAssertEqual(fixture.state.protectedMessageIDs, ["m37"])
        let offset = collection.contentOffset.y

        await fixture.gateway.setCount(41)
        for text in [lines(40), lines(90)] {
            await fixture.gateway.setTail(text)
            await fixture.state.refresh()
            await eventually { collection.numberOfItems(inSection: 0) == 41 }
            try await settle(fixture); try await settle(fixture)
            XCTAssertEqual(collection.contentOffset.y, offset, accuracy: 1)
            XCTAssertEqual(fixture.state.protectedMessageIDs, ["m37"])
            XCTAssertTrue(shown(latest)); XCTAssertEqual(latest.configuration?.title, "↓ 有新消息")
        }

        focus(fixture.controller.view)
        await eventually { gap() < 1 }
        try await settle(fixture)
        XCTAssertEqual(gap(), 0, accuracy: 1)
        XCTAssertTrue(fixture.state.followsTail); XCTAssertFalse(shown(latest))

        // Turned on its side, the message VoiceOver is on stays on screen as well.
        for _ in 0..<2 { collection.scrollToItem(at: IndexPath(item: 30, section: 0), at: .top, animated: false); try await settle(fixture) }
        let below = try XCTUnwrap(collection.indexPathsForVisibleItems.max())
        let id = "m\(below.item)"
        focus(try XCTUnwrap(collection.cellForItem(at: below)))
        XCTAssertEqual(fixture.state.protectedMessageIDs, [id])
        for size in [CGSize(width: 812, height: 375), CGSize(width: 375, height: 812)] {
            fixture.window.frame.size = size
            try await settleResize(fixture)
            XCTAssertTrue(collection.indexPathsForVisibleItems.contains(below), "\(size)")
        }
    }

    /// What happens to the page while VoiceOver is on an earlier message is not the reader leaving
    /// the end: it is followed again once the focus left, or VoiceOver was turned off.
    func testFollowingResumesOnceVoiceOverLeft() async throws {
        let lines = { (count: Int) in (1...count).map { "第 \($0) 行合成消息" }.joined(separator: "\n") }
        // Only the system lays the page out, as in the app: doing it here hides moves of its own.
        let systemLayout = { try await Task.sleep(for: .milliseconds(150)) }
        for (event, off) in [("run", false), ("shorter", false), ("turned", false), ("run", true)] {
            let fixture = try await makeFixture(tail: lines(14), onScreen: true)
            defer { fixture.close() }
            let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
            let stop = try XCTUnwrap(find(fixture.controller.view, id: "conversation.stop"))
            await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
            try await settle(fixture)
            func gap() -> CGFloat { collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height - collection.contentOffset.y }
            focus(try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 38, section: 0))))
            switch event {
            case "run", "shorter":
                await fixture.gateway.setGenerating(true)
                await fixture.state.refresh()
                await eventually { !stop.isHidden }
                try await systemLayout()
                for count in event == "shorter" ? [60, 3] : [] {
                    await fixture.gateway.setTail(lines(count))
                    await fixture.state.refresh()
                    try await systemLayout()
                }
                await fixture.gateway.setGenerating(false)
                await fixture.state.refresh()
                await eventually { stop.isHidden }
                try await systemLayout()
            default:
                // A long reply came in below meanwhile.
                await fixture.gateway.setCount(41)
                await fixture.gateway.setTail(lines(40))
                await fixture.state.refresh()
                await eventually { collection.numberOfItems(inSection: 0) == 41 }
                for size in [CGSize(width: 812, height: 375), CGSize(width: 375, height: 812)] {
                    fixture.window.frame.size = size
                    try await settleResize(fixture)
                    XCTAssertEqual(fixture.state.protectedMessageIDs, ["m38"], "\(size)")
                    XCTAssertGreaterThan(gap(), 100, "\(size)")
                }
            }
            if off { NotificationCenter.default.post(name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil) } else { focus(fixture.controller.view) }
            await eventually { gap() < 1 && fixture.state.followsTail && fixture.state.protectedMessageIDs.isEmpty }
            await fixture.gateway.setCount(42)
            await fixture.state.refresh()
            await eventually { collection.numberOfItems(inSection: 0) == 42 }
            try await settle(fixture)
            XCTAssertEqual(gap(), 0, accuracy: 1, "\(event), \(off)")
            XCTAssertTrue(fixture.state.followsTail, "\(event), \(off)")
        }
    }

    /// An idle chat at its end: VoiceOver moves to a message on screen, which lays nothing out
    /// again, and the phone is turned or the text size changes. That message stays on screen.
    func testResizingKeepsTheMessageVoiceOverMovedTo() async throws {
        let fixture = try await makeFixture(onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        for step in ["turned", "text size"] {
            // The first whole message on screen, then the one after it.
            let rows = collection.indexPathsForVisibleItems.sorted()
            for index in [rows[1], rows[2]] {
                focus(try XCTUnwrap(collection.cellForItem(at: index)))
                for back in [false, true] {
                    if step == "turned" { fixture.window.frame.size = back ? CGSize(width: 375, height: 812) : CGSize(width: 812, height: 375) }
                    else { fixture.window.traitOverrides.preferredContentSizeCategory = back ? .large : .accessibilityLarge }
                    try await Task.sleep(for: .milliseconds(250))
                    let frame = try XCTUnwrap(collection.layoutAttributesForItem(at: index)).frame.offsetBy(dx: 0, dy: -collection.contentOffset.y)
                    XCTAssertGreaterThan(min(frame.maxY, collection.bounds.height) - max(frame.minY, 0), 20, "\(step) \(back) \(index.item)")
                    XCTAssertEqual(fixture.state.protectedMessageIDs, ["m\(index.item)"], "\(step) \(back)")
                }
            }
        }
    }

    /// The same when the size changes while the app is in the background.
    func testResizingInTheBackgroundKeepsTheMessageVoiceOverIsOn() async throws {
        let fixture = try await makeFixture(onScreen: true)
        defer { fixture.close() }
        fixture.controller.isVoiceOverRunning = { true }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        let index = collection.indexPathsForVisibleItems.sorted()[1]
        focus(try XCTUnwrap(collection.cellForItem(at: index)))
        let changes: [(String, [() -> Void])] = [
            ("larger text", [{ fixture.window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge }]),
            ("smaller text", [{ fixture.window.traitOverrides.preferredContentSizeCategory = .large }]),
            ("turned and back", [{ fixture.window.frame.size = CGSize(width: 812, height: 375) }, { fixture.window.frame.size = CGSize(width: 375, height: 812) }]),
        ]
        for (name, steps) in changes {
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            for step in steps { step(); fixture.window.layoutIfNeeded(); try await settle(fixture) }
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            try await Task.sleep(for: .milliseconds(300))
            let frame = try XCTUnwrap(collection.layoutAttributesForItem(at: index)).frame.offsetBy(dx: 0, dy: -collection.contentOffset.y)
            XCTAssertGreaterThan(min(frame.maxY, collection.bounds.height) - max(frame.minY, 0), 20, name)
            XCTAssertEqual(fixture.state.protectedMessageIDs, ["m\(index.item)"], name)
        }
    }

    /// The phone is locked with VoiceOver on a message near the end, and a long reply comes in before or
    /// after that. The message stays on screen although VoiceOver does not report the focus again, and the
    /// end is followed once the focus left. VoiceOver turned off meanwhile does not hold the list.
    func testAReplyWhileAwayDoesNotMoveTheMessageVoiceOverIsOn() async throws {
        for (running, before) in [(true, false), (true, true), (false, false)] {
            let fixture = try await makeFixture(onScreen: true)
            defer { fixture.close() }
            fixture.controller.isVoiceOverRunning = { running }
            fixture.window.rootViewController = nil
            fixture.window.rootViewController = UINavigationController(rootViewController: fixture.controller)
            let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
            await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 && !fixture.state.loading }
            try await settle(fixture)
            func gap() -> CGFloat { collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height - collection.contentOffset.y }
            let index = IndexPath(item: 38, section: 0)
            focus(try XCTUnwrap(collection.cellForItem(at: index)))
            let offset = collection.contentOffset.y
            func reply() async {
                await fixture.gateway.setCount(41)
                await fixture.gateway.setTail(String(repeating: "新回复\n", count: 60))
            }
            if before {
                await reply(); await fixture.state.refresh()
                await eventually { collection.numberOfItems(inSection: 0) == 41 }
                try await settle(fixture)
            }
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            XCTAssertTrue(fixture.state.protectedMessageIDs.isEmpty)
            if !before { await reply() }
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            await eventually { collection.numberOfItems(inSection: 0) == 41 && !fixture.state.loading }
            try await settle(fixture); try await settle(fixture)
            if running {
                XCTAssertEqual(collection.contentOffset.y, offset, accuracy: 1, "\(before)")
                XCTAssertEqual(fixture.state.protectedMessageIDs, ["m38"], "\(before)")
                focus(fixture.controller.view)
            }
            await eventually { gap() < 1 && fixture.state.followsTail && fixture.state.protectedMessageIDs.isEmpty }
        }
    }

    /// A reply that loses most of its lines with the marks stays the one on screen.
    func testSimplifyingMarkdownKeepsTheReaderAtTheSameReply() async throws {
        let fixture = try await makeFixture(onScreen: true)
        defer { fixture.close() }
        fixture.state.preferences.simplifyMarkdown = false
        await fixture.gateway.setText("开头\n" + String(repeating: "---\n", count: 80) + "结尾", at: 10)
        fixture.controller.beginAppearanceTransition(true, animated: false); fixture.controller.endAppearanceTransition()
        await fixture.state.refresh()
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let index = IndexPath(item: 10, section: 0)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 && !fixture.state.loading }
        fixture.controller.scrollViewWillBeginDragging(collection)
        for _ in 0..<2 { collection.scrollToItem(at: index, at: .top, animated: false); try await settle(fixture) }
        if !fixture.state.expansion.isExpanded("m10") { fixture.controller.collectionView(collection, didSelectItemAt: index) }
        try await settle(fixture)
        func frame() -> CGRect { collection.layoutAttributesForItem(at: index)?.frame ?? .zero }
        XCTAssertGreaterThan(frame().height, 1000)
        for _ in 0..<2 { collection.contentOffset.y = frame().maxY - 60; try await settle(fixture) }
        fixture.controller.scrollViewDidEndDecelerating(collection)
        fixture.state.preferences.simplifyMarkdown = true
        fixture.controller.beginAppearanceTransition(true, animated: false); fixture.controller.endAppearanceTransition()
        try await settle(fixture)
        XCTAssertLessThan(frame().height, 300)
        XCTAssertTrue(frame().minY - 1 <= collection.contentOffset.y && collection.contentOffset.y < frame().maxY, "\(frame()), \(collection.contentOffset.y)")
    }

    /// New replies push the oldest rows off the page while VoiceOver is on an earlier message:
    /// that moves the list, but the reader did not leave the end.
    func testFollowingResumesAfterThePageMovedOn() async throws {
        let fixture = try await makeFixture(pageStart: 20, onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        // 加载更早消息 is the first row.
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 21 }
        try await settle(fixture)
        func gap() -> CGFloat { collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height - collection.contentOffset.y }
        focus(try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 19, section: 0))))
        XCTAssertEqual(fixture.state.protectedMessageIDs, ["m38"])
        for count in 41...43 {
            await fixture.gateway.setCount(count); await fixture.gateway.setPageStart(count - 20)
            await fixture.state.refresh()
            try await Task.sleep(for: .milliseconds(150))
        }
        XCTAssertEqual(fixture.state.protectedMessageIDs, ["m38"])
        focus(fixture.controller.view)
        await eventually { gap() < 1 && fixture.state.followsTail }
    }

    /// Close to the end but reading history: a last message that becomes short leaves no empty
    /// space below it.
    func testAShorterLastMessageLeavesNoEmptySpace() async throws {
        let fixture = try await makeFixture(tail: (1...80).map { "第 \($0) 行合成消息" }.joined(separator: "\n"), onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        fixture.controller.scrollViewWillBeginDragging(collection)
        collection.contentOffset.y -= 200
        try await settle(fixture)
        fixture.controller.scrollViewDidEndDecelerating(collection)
        XCTAssertFalse(fixture.state.followsTail)
        await fixture.gateway.setTail("短")
        await fixture.state.refresh()
        try await settle(fixture); try await settle(fixture)
        XCTAssertLessThanOrEqual(collection.contentOffset.y, collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height + 1)
    }

    /// "↓" arrives at once: no scroll is left running that would carry on, or take the reader to
    /// the end with the next message, after a touch stopped it.
    func testLatestButtonLeavesNoScrollRunning() async throws {
        let fixture = try await makeFixture(tail: (1...150).map { "第 \($0) 行合成消息" }.joined(separator: "\n"), onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let latest = try XCTUnwrap(find(fixture.controller.view, id: "conversation.latest") as? UIButton)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        fixture.controller.scrollViewWillBeginDragging(collection)
        collection.scrollToItem(at: IndexPath(item: 6, section: 0), at: .top, animated: false)
        try await settle(fixture)
        fixture.controller.scrollViewDidEndDecelerating(collection)
        latest.sendActions(for: .primaryActionTriggered)
        collection.layoutIfNeeded()
        let end = collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height
        XCTAssertEqual(collection.contentOffset.y, end, accuracy: 1)

        // The reader moves up right away; the next message leaves them there.
        fixture.controller.scrollViewWillBeginDragging(collection)
        collection.contentOffset.y -= 300
        fixture.controller.scrollViewDidEndDragging(collection, willDecelerate: false)
        try await settle(fixture)
        let offset = collection.contentOffset.y
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(collection.contentOffset.y, offset, accuracy: 1)
        await fixture.gateway.setCount(41)
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 41 }
        try await settle(fixture)
        XCTAssertEqual(collection.contentOffset.y, offset, accuracy: 2)
        XCTAssertFalse(fixture.state.followsTail)
    }

    /// The keyboard, more lines in the draft and the stop row all make the list shorter: at the
    /// end it stays at the end and keeps following, up in the history nothing moves.
    func testAShorterListKeepsTheEndOrTheReadersPlace() async throws {
        let fixture = try await makeFixture(tail: (1...80).map { "第 \($0) 行合成消息" }.joined(separator: "\n"), onScreen: true)
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let composer = try XCTUnwrap(find(fixture.controller.view, id: "conversation.input") as? UITextView)
        let stop = try XCTUnwrap(find(fixture.controller.view, id: "conversation.stop"))
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        func gap() -> CGFloat { collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height - collection.contentOffset.y }
        func shorten(_ check: (String) -> Void) async throws {
            var height = collection.bounds.height
            composer.text = "一\n二\n三\n四"; fixture.controller.textViewDidChange(composer)
            try await settle(fixture)
            XCTAssertLessThan(collection.bounds.height, height); height = collection.bounds.height
            check("draft")
            await fixture.gateway.setGenerating(true)
            await fixture.state.refresh()
            await eventually { !stop.isHidden }
            try await settle(fixture)
            XCTAssertLessThan(collection.bounds.height, height); height = collection.bounds.height
            check("stop row")
            fixture.resize(height: 520)
            try await settle(fixture)
            XCTAssertLessThan(collection.bounds.height, height)
            check("keyboard")
        }
        func restore() async throws {
            composer.text = ""; fixture.controller.textViewDidChange(composer)
            await fixture.gateway.setGenerating(false)
            await fixture.state.refresh()
            await eventually { stop.isHidden }
            fixture.resize(height: 812)
            try await settle(fixture)
        }
        try await shorten { XCTAssertEqual(gap(), 0, accuracy: 1, $0); XCTAssertTrue(fixture.state.followsTail, $0) }
        await fixture.gateway.setCount(41)
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 41 }
        try await settle(fixture)
        XCTAssertEqual(gap(), 0, accuracy: 1, "It still follows")

        try await restore()
        fixture.controller.scrollViewWillBeginDragging(collection)
        collection.contentOffset.y -= 900
        try await settle(fixture)
        fixture.controller.scrollViewDidEndDecelerating(collection)
        try await settle(fixture)
        let offset = collection.contentOffset.y
        try await shorten { XCTAssertEqual(collection.contentOffset.y, offset, accuracy: 1, $0); XCTAssertFalse(fixture.state.followsTail, $0) }
        try await restore()
        XCTAssertEqual(collection.contentOffset.y, offset, accuracy: 1, "The rows below the list went away")
    }

    /// A low window with the largest text, a long draft and every row above the input: ＋ and
    /// 发送 stay on screen, and the draft scrolls inside the input.
    func testALowWindowKeepsTheComposerButtonsOnScreen() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let view = try XCTUnwrap(fixture.controller.view)
        let composer = try XCTUnwrap(find(view, id: "conversation.input") as? UITextView)
        let bar = try XCTUnwrap(find(view, id: "conversation.composer"))
        await fixture.gateway.setGenerating(true)
        await fixture.state.refresh()
        let store = InteractionStore(gateway: fixture.gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        defer { store.invalidate() }
        fixture.controller.interactionStore = store
        composer.text = (1...12).map { "第 \($0) 行" }.joined(separator: "\n"); fixture.controller.textViewDidChange(composer)
        // Portrait with the keyboard, landscape, and landscape with the keyboard.
        for (size, category) in [(CGSize(width: 375, height: 420), UIContentSizeCategory.accessibilityExtraExtraExtraLarge),
                                 (CGSize(width: 320, height: 300), .extraExtraExtraLarge),
                                 (CGSize(width: 812, height: 320), .accessibilityExtraExtraExtraLarge),
                                 (CGSize(width: 812, height: 170), .accessibilityExtraExtraExtraLarge),
                                 (CGSize(width: 812, height: 200), .large)] {
            fixture.controller.traitOverrides.preferredContentSizeCategory = category
            fixture.window.frame.size.width = size.width
            fixture.resize(height: size.height)
            for _ in 0..<3 { view.setNeedsLayout(); try await settle(fixture) }
            for id in ["conversation.insert", "conversation.send"] {
                let button = try XCTUnwrap(find(view, id: id))
                let frame = button.convert(button.bounds, to: view)
                XCTAssertTrue(bar.convert(bar.bounds, to: view).insetBy(dx: -1, dy: -1).contains(frame), "\(id) \(size): \(frame) in \(bar.convert(bar.bounds, to: view))")
                XCTAssertGreaterThanOrEqual(frame.height, 44 - 0.01)
            }
            // The rows above keep their own height and scroll away; squeezing them would cut their text.
            for id in ["conversation.pendingRequest", "conversation.stop"] {
                let row = try XCTUnwrap(find(view, id: id))
                XCTAssertFalse(row.isHidden)
                let needed = row.systemLayoutSizeFitting(CGSize(width: row.bounds.width, height: 0),
                    withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
                XCTAssertGreaterThanOrEqual(row.bounds.height, needed - 1, "\(id) \(size)")
            }
            XCTAssertTrue(composer.isScrollEnabled, "The draft scrolls inside the input at \(size)")
        }
    }

    /// Scrolling back to the end follows new messages again (Android derives it from the list);
    /// a new message below a reader up in the history shows "↓ 有新消息" instead of moving them.
    func testReaderPositionDecidesFollowingAndNewMessagesAreAnnounced() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        let latest = try XCTUnwrap(find(fixture.controller.view, id: "conversation.latest") as? UIButton)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        collection.scrollToItem(at: IndexPath(item: 6, section: 0), at: .top, animated: false)
        fixture.controller.scrollViewWillBeginDragging(collection)
        fixture.controller.scrollViewDidEndDecelerating(collection)
        XCTAssertFalse(fixture.state.followsTail)
        XCTAssertTrue(shown(latest))
        XCTAssertEqual(latest.configuration?.title, "↓")

        await fixture.gateway.setCount(41)
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 41 }
        try await settle(fixture)
        XCTAssertEqual(latest.configuration?.title, "↓ 有新消息")
        XCTAssertEqual(latest.accessibilityLabel, "有新消息，转到底部")
        XCTAssertFalse(collection.indexPathsForVisibleItems.contains(IndexPath(item: 40, section: 0)), "The reader stays where they are")

        // Back at the end by scrolling: following resumes and the notice clears.
        collection.scrollToItem(at: IndexPath(item: 40, section: 0), at: .bottom, animated: false)
        collection.layoutIfNeeded()
        collection.contentOffset.y = collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height
        fixture.controller.scrollViewDidEndDecelerating(collection)
        XCTAssertTrue(fixture.state.followsTail)
        XCTAssertFalse(shown(latest))
    }

    /// VoiceOver or code bringing an earlier message into view (no drag) stops following, so a
    /// new message does not pull the reader back to the end.
    func testMovingAwayWithoutADragStopsFollowing() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let collection = try XCTUnwrap(find(fixture.controller.view, id: "conversation.messages") as? UICollectionView)
        await eventually { collection.numberOfSections > 0 && collection.numberOfItems(inSection: 0) == 40 }
        try await settle(fixture)
        XCTAssertTrue(fixture.state.followsTail)
        collection.scrollToItem(at: IndexPath(item: 5, section: 0), at: .top, animated: false)
        collection.layoutIfNeeded()
        XCTAssertFalse(fixture.state.followsTail, "Leaving the end without a drag is reading history")
        await fixture.gateway.setCount(41)
        await fixture.state.refresh()
        await eventually { collection.numberOfItems(inSection: 0) == 41 }
        try await settle(fixture)
        XCTAssertFalse(collection.indexPathsForVisibleItems.contains(IndexPath(item: 40, section: 0)), "The reader stays where they are")
        XCTAssertTrue(collection.indexPathsForVisibleItems.contains(IndexPath(item: 5, section: 0)))

        // The status bar: the history is read again around the message shown now, not the one left.
        XCTAssertNotEqual(fixture.state.readingAnchor, "m0")
        collection.contentOffset.y = -collection.adjustedContentInset.top
        try await settle(fixture)
        fixture.controller.scrollViewDidScrollToTop(collection)
        XCTAssertEqual(fixture.state.readingAnchor, "m0")
    }

    func testVoiceOverEscapeEndsEditingThenLetsNavigationGoBack() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let chat = fixture.controller
        let composer = try XCTUnwrap(find(chat.view, id: "conversation.input") as? UITextView)
        XCTAssertFalse(chat.accessibilityPerformEscape(), "Without a keyboard, navigation handles the first gesture")
        XCTAssertTrue(composer.becomeFirstResponder())
        composer.text = "还没发完"
        chat.textViewDidChange(composer)

        XCTAssertTrue(chat.accessibilityPerformEscape())
        XCTAssertFalse(composer.isFirstResponder)
        XCTAssertEqual(composer.text, "还没发完")
        XCTAssertEqual(fixture.state.text, "还没发完")
        XCTAssertFalse(chat.accessibilityPerformEscape(), "The next gesture goes to the navigation controller")
    }

    /// Larger text moves ＋ and 发送 below the input without taking the input out of its row,
    /// so typing (and an IME composition) is not interrupted.
    func testComposerRearrangementKeepsTheKeyboard() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let composer = try XCTUnwrap(find(fixture.controller.view, id: "conversation.input") as? UITextView)
        let send = try XCTUnwrap(find(fixture.controller.view, id: "conversation.send"))
        XCTAssertTrue(composer.becomeFirstResponder())
        let row = composer.superview
        XCTAssertEqual(send.convert(send.bounds, to: fixture.controller.view).midY,
                       composer.convert(composer.bounds, to: fixture.controller.view).maxY - send.bounds.height / 2, accuracy: 30,
                       "Inline: 发送 sits beside the input")
        fixture.controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        fixture.controller.updateTraitsIfNeeded()
        fixture.controller.view.setNeedsLayout()
        try await settle(fixture)
        XCTAssertTrue(composer.isFirstResponder, "The input keeps the keyboard")
        XCTAssertTrue(composer.superview === row, "The input is never re-parented")
        XCTAssertGreaterThanOrEqual(send.convert(send.bounds, to: fixture.controller.view).minY,
                                    composer.convert(composer.bounds, to: fixture.controller.view).maxY, "发送 moved below the input")
        composer.resignFirstResponder()
    }

    /// `onScreen` puts the window in the app's scene, so the system lays it out between updates.
    private func makeFixture(count: Int = 40, tail: String? = nil, log: String? = nil, pageStart: Int = 0, tallBeforePage: String? = nil,
                             onScreen: Bool = false, isCurrent: @escaping @MainActor () -> Bool = { true }) async throws -> ViewportFixture {
        let gateway = ViewportGateway(count: count, tail: tail, log: log, pageStart: pageStart, tallBeforePage: tallBeforePage)
        let files = MemoryDraftFiles(), drafts = DraftStore(files: files)
        let suite = "com.mycodex.mobile.viewport-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let conversation = try Conversation(.object(["id": .string("viewport-session"), "workspaceId": .string("workspace"), "title": .string("阅读位置验证")]))
        let state = ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding), conversation: conversation, mode: .coding,
            binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString), drafts: drafts,
            preferences: LocalPreferences(defaults: defaults), isCurrent: isCurrent)
        await state.start()
        let controller = ConversationViewController(state: state)
        let scene = onScreen ? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first : nil
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 812)
        window.rootViewController = controller
        window.isHidden = false
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        return ViewportFixture(controller: controller, window: window, state: state, files: files, drafts: drafts, gateway: gateway, defaults: defaults, suite: suite)
    }
    /// The same chat opened again from the list: a new page and state over the saved drafts.
    private func reopen(_ fixture: ViewportFixture) async throws -> (ConversationViewController, ConversationState) {
        let state = ConversationState(repository: ConversationRepository(gateway: fixture.gateway, mode: .coding), conversation: fixture.state.conversation, mode: .coding,
            binding: fixture.state.key.bindingID, drafts: fixture.drafts, preferences: LocalPreferences(defaults: fixture.defaults), isCurrent: { true })
        let controller = ConversationViewController(state: state)
        fixture.window.rootViewController = controller
        controller.loadViewIfNeeded()
        controller.view.frame = fixture.window.bounds
        controller.view.layoutIfNeeded()
        await state.start()
        return (controller, state)
    }
    private func settle(_ fixture: ViewportFixture) async throws {
        for _ in 0..<3 {
            fixture.window.layoutIfNeeded(); fixture.controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    /// VoiceOver moves to this element.
    private func focus(_ element: UIView?) {
        NotificationCenter.default.post(name: UIAccessibility.elementFocusedNotification, object: nil,
                                        userInfo: element.map { [UIAccessibility.focusedElementUserInfoKey: $0] } ?? [:])
    }
    /// The page puts the list back once more shortly after its rows changed size.
    private func settleResize(_ fixture: ViewportFixture) async throws {
        try await settle(fixture); try await Task.sleep(for: .milliseconds(150)); try await settle(fixture)
    }
    private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
    /// The "↓" button is on screen: it and its row are both shown.
    private func shown(_ view: UIView) -> Bool { !view.isHidden && view.superview?.isHidden == false }
    private func find(_ view: UIView, id: String) -> UIView? { descendants(view).first { $0.accessibilityIdentifier == id } }
    private func eventually(_ predicate: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Conversation viewport did not reach expected state", file: file, line: line)
    }
}

/// Makes a list say that it is still gliding, which only a real fling does otherwise.
@MainActor
private struct Glide {
    private let list: UIScrollView, before: AnyClass?
    init(_ list: UIScrollView) {
        self.list = list; before = object_getClass(list)
        let name = "GlidingMessageList"
        if let type = objc_lookUpClass(name) { object_setClass(list, type); return }
        guard let type: AnyClass = objc_allocateClassPair(before, name, 0) else { return }
        let gliding: @convention(block) (AnyObject) -> Bool = { _ in true }
        class_addMethod(type, #selector(getter: UIScrollView.isDecelerating), imp_implementationWithBlock(gliding), "B@:")
        objc_registerClassPair(type)
        object_setClass(list, type)
    }
    func end() { if let before { object_setClass(list, before) } }
}

@MainActor
private final class Connection { var up = true }

@MainActor
private struct ViewportFixture {
    let controller: ConversationViewController
    let window: UIWindow
    let state: ConversationState
    let files: MemoryDraftFiles
    let drafts: DraftStore
    let gateway: ViewportGateway
    let defaults: UserDefaults
    let suite: String
    func resize(height: CGFloat) {
        window.frame.size.height = height
        controller.view.frame = window.bounds
        window.setNeedsLayout(); controller.view.setNeedsLayout()
        window.layoutIfNeeded(); controller.view.layoutIfNeeded()
    }
    func close() {
        state.stopObserving(); window.isHidden = true; window.rootViewController = nil
        defaults.removePersistentDomain(forName: suite)
    }
}
private actor ViewportGateway: RemoteGateway {
    private(set) var messageRequests = 0
    private var count: Int
    /// The text of the last message; messages that had it before keep it.
    private var tails: [Int: String] = [:]
    /// The message before the first latest one, when it is a tool's output.
    private let log: (index: Int, text: String)?
    private var generating = false
    /// Reads start at this message until "加载更早消息" asks for the ones before it.
    private var pageStart: Int
    init(count: Int, tail: String?, log: String? = nil, pageStart: Int = 0, tallBeforePage: String? = nil) {
        self.count = count; tails[count - 1] = tail; self.log = log.map { (count - 2, $0) }
        self.pageStart = pageStart; tails[pageStart - 1] = tallBeforePage
    }
    func listEverything() { pageStart = 0 }
    func setPageStart(_ value: Int) { pageStart = value }
    func setGenerating(_ value: Bool) { generating = value }
    func setCount(_ value: Int) { count = value }
    func setTail(_ value: String) { tails[count - 1] = value }
    func setText(_ value: String, at index: Int) { tails[index] = value }
    private var removed: Int?
    /// Takes the last message away and lists newer ones up to `count` instead.
    func replaceLast(count: Int) { removed = self.count - 1; self.count = count }
    private var stream: AsyncStream<RemoteEvent>.Continuation?
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { stream = $0 } }
    func emit(_ event: RemoteEvent) { stream?.yield(event) }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        if command.type == "coding.message.send" {
            return RemoteEvent(eventType: "coding.message.accepted", payload: .object(["accepted": .bool(true)]))
        }
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])]))
        }
        if command.type == "interaction.pending.list" {
            let approval: JSONValue = .object(["eventType": .string("approval.requested"), "payload": .object([
                "requestId": .string("r1"), "sessionId": .string("viewport-session"), "title": .string("审批请求")])])
            return RemoteEvent(eventType: "interaction.pending.list.result", payload: .object(["events": .array([approval])]))
        }
        guard command.type == "coding.messages.list" else { throw TransportError.remote("unsupported_command") }
        messageRequests += 1
        let older = command.payload["beforeCursor"].stringValue != nil, hasOlder = !older && pageStart > 0
        let messages: [JSONValue] = (older ? 0..<pageStart : pageStart..<count).filter { $0 != removed }.map { .object(["id": .string("m\($0)"), "role": .string(log?.index == $0 ? "tool" : "assistant"), "content": .string((log?.index == $0 ? log?.text : tails[$0]) ?? "第\($0)条消息：" + String(repeating: "历史阅读位置应保持。", count: 3))]) }
        return RemoteEvent(eventType: "coding.messages.list.result", payload: .object(["messages": .array(messages), "generating": .bool(generating), "hasOlder": .bool(hasOlder), "olderCursor": hasOlder ? .string("older") : .null,
            "hasNewer": .bool(older), "newerCursor": older ? .string("newer") : .null, "historyRevision": .string("v"), "tailConnected": .bool(!older)]))
    }
}
