import CryptoKit
import Foundation
import XCTest
@testable import MyCodex

@MainActor
final class PersistenceTests: XCTestCase {
    // MARK: Device identity

    func testTemporaryHardwareErrorsDoNotClaimIdentityLoss() {
        XCTAssertEqual(DeviceIdentity.operationError(NSError(domain: NSOSStatusErrorDomain, code: -25308)), .temporarilyUnavailable)
        XCTAssertEqual(DeviceIdentity.operationError(NSError(domain: "synthetic.hardware", code: 1)), .keyOperationFailed)
    }

    func testIdentityRestoresIndependentKeysAndSignsRawFormat() async throws {
        let storage = MemorySecrets()
        let first = DeviceIdentity(store: storage)
        let keys = try await first.loadOrCreate(allowCreation: true)
        XCTAssertNotEqual(keys.signingKey, keys.agreementKey)
        let restored = DeviceIdentity(store: storage)
        let loaded = try await restored.loadOrCreate(allowCreation: false)
        XCTAssertEqual(keys, loaded)
        let text = Data("synthetic challenge".utf8)
        let signature = try await restored.sign(text)
        XCTAssertEqual(signature.count, 64)
        XCTAssertTrue(p256Verify(publicKey: keys.signingKey, signature: signature, message: text))
        let peer = P256.KeyAgreement.PrivateKey()
        let fromIdentity = try await restored.sharedSecret(with: peer.publicKey.x963Representation)
        let fromPeer = try peer.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: keys.agreementKey))
        XCTAssertEqual(fromIdentity.withUnsafeBytes { Data($0) }, fromPeer.withUnsafeBytes { Data($0) })
    }

    func testRealKeychainIdentityRoundTripUsesIsolatedService() async throws {
        let store = KeychainSecretStore(service: "mycodex.tests." + UUID().uuidString)
        defer { try? store.remove(account: DeviceIdentity.account) }
        let identity = DeviceIdentity(store: store)
        let original = try await identity.loadOrCreate(allowCreation: true)
        let reloaded = try await DeviceIdentity(store: store).loadOrCreate(allowCreation: false)
        XCTAssertEqual(original, reloaded)
        let text = Data("isolated keychain integration".utf8)
        let signature = try await identity.sign(text)
        XCTAssertTrue(p256Verify(publicKey: original.signingKey, signature: signature, message: text))
    }

    func testLockedIdentityIsNotRotatedAndRecoversAfterUnlock() async throws {
        let storage = MemorySecrets()
        let identity = DeviceIdentity(store: storage)
        let before = try await identity.loadOrCreate(allowCreation: true)
        let persisted = storage.contents
        storage.locked = true
        do { _ = try await identity.loadOrCreate(allowCreation: true); XCTFail("Locked storage must fail") }
        catch { XCTAssertEqual(error as? PersistenceError, .temporarilyUnavailable) }
        do { _ = try await identity.sign(Data([1])); XCTFail("Cached keys must not bypass lock") }
        catch { XCTAssertEqual(error as? PersistenceError, .temporarilyUnavailable) }
        XCTAssertEqual(storage.contents, persisted)
        storage.locked = false
        let after = try await identity.publicKeys()
        XCTAssertEqual(before, after)
    }

    func testMissingIdentityWithSavedTargetDoesNotCreateReplacement() async throws {
        let storage = MemorySecrets()
        let registry = DeviceRegistry(store: storage)
        let binding = TestBindings.make()
        try await registry.saveVerified(binding)
        let identity = DeviceIdentity(store: storage)
        do { _ = try await identity.loadOrCreate(allowCreation: true); XCTFail("A lost identity must not silently rotate") }
        catch { XCTAssertEqual(error as? PersistenceError, .missingIdentity) }
        XCTAssertNil(storage.contents[DeviceIdentity.account])
        let snapshot = try await registry.snapshot()
        XCTAssertEqual(snapshot.bindings, [binding])
    }

    func testRetiredV1BindingsDoNotBlockIdentityCreation() async throws {
        let storage = MemorySecrets()
        try storage.write(Self.legacyRegistry([TestBindings.make().id]), account: DeviceRegistry.legacyAccount)
        let keys = try await DeviceIdentity(store: storage).loadOrCreate(allowCreation: true)
        XCTAssertEqual(keys.keyVersion, 1)
        XCTAssertNotNil(storage.contents[DeviceIdentity.account])
    }

    func testCorruptIdentityIsPreserved() async throws {
        let storage = MemorySecrets()
        let corrupt = Data("unreadable synthetic record".utf8)
        try storage.insert(corrupt, account: DeviceIdentity.account)
        do { _ = try await DeviceIdentity(store: storage).loadOrCreate(allowCreation: true); XCTFail() }
        catch { XCTAssertEqual(error as? PersistenceError, .corruptRecord) }
        XCTAssertEqual(storage.contents[DeviceIdentity.account], corrupt)
    }

    // MARK: Target registry (schema 2)

    func testRegistryPersistsSchemaTwoUnderV2AccountOnly() async throws {
        let storage = MemorySecrets()
        let registry = DeviceRegistry(store: storage)
        let empty = try await registry.snapshot()
        XCTAssertEqual(empty, DeviceRegistrySnapshot(schemaVersion: 2, bindings: [], selectedID: nil))
        let binding = TestBindings.make(hostName: "合成电脑 · Windows")
        try await registry.saveVerified(binding)
        XCTAssertNil(storage.contents[DeviceRegistry.legacyAccount])
        let raw = try JSONDecoder().decode(JSONValue.self, from: XCTUnwrap(storage.contents["trusted-bindings-v2"]))
        XCTAssertEqual(raw["schemaVersion"].intValue, 2)
        XCTAssertEqual(raw["bindings"].arrayValue?.first?["computerId"].stringValue, binding.computerId)
        let restored = try await DeviceRegistry(store: storage).snapshot()
        XCTAssertEqual(restored.bindings, [binding])
        XCTAssertEqual(restored.selectedBinding, binding)
        XCTAssertEqual(binding.displayName, "合成电脑 · Windows")
        XCTAssertEqual(TestBindings.make(host: "11111111-2222-3333-4444-555555555555", hostName: "").displayName, "11111111-2222-3333-4444-555555555555")
    }

    func testRegistryRejectsInvalidBindingsAndUnreadableRecordsWithoutOverwriting() async throws {
        let hostKeys = TestHostKeys()
        let sameHostKey = TrustedBinding(id: TestBindings.make().id, computerId: TestIDs.make(), hostName: "x",
                                         hostSigningPublicKey: hostKeys.signingPublicKey, hostAgreementPublicKey: hostKeys.signingPublicKey,
                                         deviceSigningPublicKey: TestHostKeys().signingPublicKey, deviceAgreementPublicKey: TestHostKeys().agreementPublicKey,
                                         hostKeyVersion: 1, deviceKeyVersion: 1, bindingVersion: 1)
        let badComputer = TestBindings.make(computer: "not-a-uuid")
        let zeroVersion = TestBindings.make(bindingVersion: 0)
        let invalidKey = TrustedBinding(id: TestBindings.make().id, computerId: TestIDs.make(), hostName: "x", hostSigningPublicKey: Data(repeating: 4, count: 65),
                                        hostAgreementPublicKey: hostKeys.agreementPublicKey, deviceSigningPublicKey: TestHostKeys().signingPublicKey,
                                        deviceAgreementPublicKey: TestHostKeys().agreementPublicKey, hostKeyVersion: 1, deviceKeyVersion: 1, bindingVersion: 1)
        let registry = DeviceRegistry(store: MemorySecrets())
        for binding in [sameHostKey, badComputer, zeroVersion, invalidKey] {
            do { try await registry.saveVerified(binding); XCTFail("Invalid target must not be saved") }
            catch { XCTAssertEqual(error as? PersistenceError, .invalidBinding) }
        }

        let valid = TestBindings.make()
        func record(_ schema: Int, _ bindings: [TrustedBinding], selected: BindingID?) throws -> Data {
            try JSONEncoder().encode(DeviceRegistrySnapshot(schemaVersion: schema, bindings: bindings, selectedID: selected))
        }
        let cases: [(Data, PersistenceError)] = [
            (try record(1, [valid], selected: nil), .unsupportedSchema),
            (try record(3, [valid], selected: nil), .unsupportedSchema),
            (try record(2, [valid, valid], selected: nil), .corruptRecord),
            (try record(2, [valid], selected: TestBindings.make().id), .corruptRecord),
            (try record(2, [badComputer], selected: nil), .invalidBinding),
            (Data("not json".utf8), .corruptRecord)]
        for (data, expected) in cases {
            let storage = MemorySecrets()
            try storage.write(data, account: DeviceRegistry.account)
            let registry = DeviceRegistry(store: storage)
            do { _ = try await registry.snapshot(); XCTFail("\(expected)") }
            catch { XCTAssertEqual(error as? PersistenceError, expected) }
            do { try await registry.saveVerified(valid); XCTFail("An unreadable record must not be replaced") }
            catch {}
            XCTAssertEqual(storage.contents[DeviceRegistry.account], data)
        }
    }

    func testSelectRequiresSavedTargetAndWriteFailureKeepsPreviousSelection() async throws {
        let storage = MemorySecrets()
        let registry = DeviceRegistry(store: storage)
        let first = TestBindings.make(), second = TestBindings.make()
        try await registry.saveVerified(first)
        try await registry.saveVerified(second)
        var state = try await registry.snapshot()
        XCTAssertEqual(state.selectedID, second.id, "Saving a verified target selects it")
        try await registry.select(first.id)
        do { try await registry.select(TestBindings.make().id); XCTFail() }
        catch { XCTAssertEqual(error as? PersistenceError, .bindingNotFound) }
        storage.failWrites = true
        do { try await registry.saveVerified(TestBindings.make()); XCTFail() } catch {}
        do { try await registry.select(nil); XCTFail() } catch {}
        storage.failWrites = false
        state = try await registry.snapshot()
        XCTAssertEqual(state.selectedID, first.id)
        XCTAssertEqual(state.bindings, [first, second])
        try await registry.select(nil)
        state = try await registry.snapshot()
        XCTAssertNil(state.selectedID)
        XCTAssertEqual(state.bindings.count, 2, "Clearing the selection keeps saved targets")
    }

    func testRetainKeepsOnlyTargetsOfSignedInAccountAndDevice() async throws {
        let storage = MemorySecrets()
        _ = try await DeviceIdentity(store: storage).loadOrCreate(allowCreation: true)
        let identityData = storage.contents[DeviceIdentity.account]
        let registry = DeviceRegistry(store: storage)
        let account = TestIDs.make(), device = TestIDs.make()
        let own = TestBindings.make(tenant: account, device: device)
        let otherAccount = TestBindings.make(device: device)
        let otherDevice = TestBindings.make(tenant: account)
        for binding in [own, otherAccount, otherDevice] { try await registry.saveVerified(binding) }
        try await registry.select(otherAccount.id)

        // Dropping targets is persisted; a failed write is reported, never silently ignored.
        storage.failWrites = true
        do { _ = try await registry.retain(account: account, device: device); XCTFail("Dropping targets must be written") }
        catch { XCTAssertEqual(error as? PersistenceError, .temporarilyUnavailable) }
        storage.failWrites = false

        let kept = try await registry.retain(account: account, device: device)
        XCTAssertEqual(kept.bindings, [own])
        XCTAssertNil(kept.selectedID, "A selection owned by another account is cleared")
        let restored = try await registry.snapshot()
        XCTAssertEqual(restored, kept)
        storage.failWrites = true
        let unchanged = try await registry.retain(account: account, device: device) // Nothing to drop: no write.
        XCTAssertEqual(unchanged, kept)
        storage.failWrites = false
        let signedOut = try await registry.retain(account: nil, device: nil)
        XCTAssertTrue(signedOut.bindings.isEmpty)
        XCTAssertEqual(storage.contents[DeviceIdentity.account], identityData, "Dropping targets never touches the device identity")
    }

    func testRetainKeepsSelectionOfRetainedTarget() async throws {
        let registry = DeviceRegistry(store: MemorySecrets())
        let account = TestIDs.make(), device = TestIDs.make()
        let own = TestBindings.make(tenant: account, device: device)
        try await registry.saveVerified(TestBindings.make())
        try await registry.saveVerified(own)
        let kept = try await registry.retain(account: account, device: device)
        XCTAssertEqual(kept.selectedBinding, own)
    }

    func testLegacyV1BindingScopesAreReportedThenRemoved() async throws {
        let storage = MemorySecrets()
        let registry = DeviceRegistry(store: storage)
        let none = try await registry.legacyBindingIDs()
        XCTAssertTrue(none.isEmpty)
        let ids = [TestBindings.make().id, TestBindings.make().id]
        try storage.write(Self.legacyRegistry(ids), account: DeviceRegistry.legacyAccount)
        let reported = try await registry.legacyBindingIDs()
        XCTAssertEqual(reported, ids)
        try await registry.removeLegacy()
        XCTAssertNil(storage.contents[DeviceRegistry.legacyAccount])
        let after = try await registry.legacyBindingIDs()
        XCTAssertTrue(after.isEmpty)

        try storage.write(Data("unreadable v1".utf8), account: DeviceRegistry.legacyAccount)
        let unreadable = try await registry.legacyBindingIDs()
        XCTAssertTrue(unreadable.isEmpty, "An unreadable v1 record has no scopes to clean, but can still be removed")
        try await registry.removeLegacy()
        XCTAssertNil(storage.contents[DeviceRegistry.legacyAccount])
    }

    // MARK: Drafts

    func testSubmissionsIssueV2OperationIDs() async throws {
        let store = DraftStore(files: MemoryDraftFiles())
        let key = makeDraftKey()
        _ = try await store.edit(key, text: "合成任务", inputItems: [])
        let submission = try await store.beginSubmission(key)
        XCTAssertTrue(OperationID.isValid(submission.operationId), submission.operationId)
        XCTAssertTrue(submission.operationId.hasPrefix("v2."))
        XCTAssertNotNil(UUID(uuidString: submission.requestId))
        XCTAssertEqual(submission.requestId, submission.requestId.lowercased())
    }

    func testLegacyUUIDOperationSubmissionStillLoadsAndIsResolvedExplicitly() async throws {
        let files = MemoryDraftFiles()
        let key = makeDraftKey()
        let legacyOperation = UUID().uuidString.lowercased()
        let legacy = DraftRecord(schemaVersion: 1, revision: 1, text: "旧版提交", inputItems: [],
                                 submission: DraftSubmission(requestId: UUID().uuidString.lowercased(), operationId: legacyOperation, revision: 1,
                                                             text: "旧版提交", inputItems: [], status: .submitting),
                                 readingAnchor: nil)
        try files.write(JSONEncoder().encode(legacy), for: key)
        let store = DraftStore(files: files)
        let loaded = try await store.load(key)
        XCTAssertEqual(loaded.submission?.operationId, legacyOperation)
        XCTAssertEqual(loaded.submission?.status, .uncertain, "A restart never replays a submission that may have run")
        let next = try await store.beginSubmission(key)
        XCTAssertTrue(OperationID.isValid(next.operationId), "A legacy operation ID cannot be retried and is replaced")
        XCTAssertNotEqual(next.operationId, legacyOperation)

        var invalid = legacy
        invalid.submission = DraftSubmission(requestId: UUID().uuidString, operationId: "v3.1700000000.0123456789abcdef0123456789abcdef",
                                             revision: 1, text: "x", inputItems: [], status: .uncertain)
        let other = makeDraftKey()
        try files.write(JSONEncoder().encode(invalid), for: other)
        do { _ = try await store.load(other); XCTFail("Unknown operation ID formats are rejected") }
        catch { XCTAssertEqual(error as? PersistenceError, .corruptRecord) }
    }

    func testNewerDraftIsPreservedWhenSubmittedRevisionIsAccepted() async throws {
        let files = MemoryDraftFiles()
        let store = DraftStore(files: files)
        let key = makeDraftKey()
        _ = try await store.edit(key, text: "第一条", inputItems: [])
        let submission = try await store.beginSubmission(key)
        let persisted = try JSONDecoder().decode(DraftRecord.self, from: XCTUnwrap(files.data(for: key)))
        XCTAssertEqual(persisted.submission?.requestId, submission.requestId)
        XCTAssertEqual(persisted.submission?.operationId, submission.operationId)
        XCTAssertEqual(persisted.submission?.status, .submitting)
        _ = try await store.edit(key, text: "尚未发送的新输入", inputItems: [])
        let accepted = try await store.resolveSubmission(key, requestId: submission.requestId, outcome: .accepted)
        XCTAssertEqual(accepted.text, "尚未发送的新输入")
        XCTAssertEqual(accepted.submission?.status, .accepted)
        XCTAssertEqual(accepted.submission?.text, "")
    }

    func testAcceptedMatchingRevisionClearsDraftAtomically() async throws {
        let files = MemoryDraftFiles()
        let store = DraftStore(files: files)
        let key = makeDraftKey()
        _ = try await store.edit(key, text: "已提交", inputItems: [])
        let submission = try await store.beginSubmission(key)
        let record = try await store.resolveSubmission(key, requestId: submission.requestId, outcome: .accepted)
        XCTAssertEqual(record.text, "")
        XCTAssertEqual(record.submission?.status, .accepted)
        let restored = try await DraftStore(files: files).load(key)
        XCTAssertEqual(restored, record)
    }

    func testFailedSubmissionPersistenceDoesNotReturnPermissionToSend() async throws {
        let files = MemoryDraftFiles()
        let store = DraftStore(files: files)
        let key = makeDraftKey()
        let draft = try await store.edit(key, text: "原始输入", inputItems: [])
        files.failWrites = true
        var allowedToSend = false
        do { _ = try await store.beginSubmission(key); allowedToSend = true } catch {}
        XCTAssertFalse(allowedToSend)
        files.failWrites = false
        let recovered = try await store.load(key)
        XCTAssertEqual(draft, recovered)
    }

    func testLostAcknowledgementPersistenceRecoversUncertainWithoutClearingInput() async throws {
        let files = MemoryDraftFiles()
        let store = DraftStore(files: files)
        let key = makeDraftKey()
        _ = try await store.edit(key, text: "主机可能已收到", inputItems: [])
        let submission = try await store.beginSubmission(key)
        files.failWrites = true
        do { _ = try await store.resolveSubmission(key, requestId: submission.requestId, outcome: .accepted); XCTFail() }
        catch {}
        files.failWrites = false
        let recovered = try await store.load(key)
        XCTAssertEqual(recovered.text, "主机可能已收到")
        XCTAssertEqual(recovered.submission?.status, .uncertain)
        XCTAssertEqual(recovered.submission?.operationId, submission.operationId, "An uncertain write keeps its operation ID")
    }

    func testRestartRecoversUncertainAndIdenticalResendReusesOperationID() async throws {
        let files = MemoryDraftFiles()
        let first = DraftStore(files: files)
        let key = makeDraftKey()
        _ = try await first.edit(key, text: "可能正在执行", inputItems: [])
        let original = try await first.beginSubmission(key)
        let restarted = DraftStore(files: files)
        let recovered = try await restarted.load(key)
        XCTAssertEqual(recovered.submission?.status, .uncertain)
        XCTAssertEqual(recovered.submission?.operationId, original.operationId)
        // Android `PendingRemoteWrites`: the same payload keeps its operation ID, so the host runs it at most once.
        let resend = try await restarted.beginSubmission(key)
        XCTAssertEqual(resend.operationId, original.operationId)
        XCTAssertNotEqual(resend.requestId, original.requestId)
        do { _ = try await restarted.beginSubmission(key); XCTFail("A submission in flight cannot start twice") }
        catch { XCTAssertEqual(error as? PersistenceError, .submissionInProgress) }
    }

    func testUncertainResendReusesOperationOnlyForIdenticalUnexpiredDraft() async throws {
        let clock = TestClock(1_800_000_000)
        let files = MemoryDraftFiles()
        let store = DraftStore(files: files, now: { clock.date })
        let key = makeDraftKey()
        let items = [DraftInputItem(type: "skill", name: "检查", path: "skills/check")]
        _ = try await store.edit(key, text: "运行检查", inputItems: items)
        let first = try await store.beginSubmission(key)
        _ = try await store.resolveSubmission(key, requestId: first.requestId, outcome: .uncertain)
        let same = try await store.beginSubmission(key)
        XCTAssertEqual(same.operationId, first.operationId, "Identical text and items reuse the operation")
        _ = try await store.resolveSubmission(key, requestId: same.requestId, outcome: .uncertain)

        _ = try await store.edit(key, text: "运行检查", inputItems: [])
        let changedItems = try await store.beginSubmission(key)
        XCTAssertNotEqual(changedItems.operationId, first.operationId, "Removing an item is a new operation")
        _ = try await store.resolveSubmission(key, requestId: changedItems.requestId, outcome: .uncertain)
        _ = try await store.edit(key, text: "运行检查 ", inputItems: [])
        let padded = try await store.beginSubmission(key)
        XCTAssertEqual(padded.operationId, changedItems.operationId, "Text is sent trimmed (Android), so padding is the same operation")
        _ = try await store.resolveSubmission(key, requestId: padded.requestId, outcome: .uncertain)
        _ = try await store.edit(key, text: "运行全部检查", inputItems: [])
        let changedText = try await store.beginSubmission(key)
        XCTAssertNotEqual(changedText.operationId, changedItems.operationId, "Changed text is a new operation")
        _ = try await store.resolveSubmission(key, requestId: changedText.requestId, outcome: .rejected)
        let afterRefusal = try await store.beginSubmission(key)
        XCTAssertNotEqual(afterRefusal.operationId, changedText.operationId, "Only an uncertain result is retried with its ID")
        _ = try await store.resolveSubmission(key, requestId: afterRefusal.requestId, outcome: .uncertain)

        clock.advance(DraftStore.operationRetention + 1)
        let expired = try await store.beginSubmission(key)
        XCTAssertNotEqual(expired.operationId, afterRefusal.operationId, "Hosts refuse IDs older than 30 days")
        XCTAssertTrue(OperationID.isValid(expired.operationId))
        let reloaded = try await DraftStore(files: files).load(key)
        XCTAssertEqual(reloaded.submission?.operationId, expired.operationId)
    }

    func testDuplicateSubmitAndStaleResponseCannotChangeCurrentSubmission() async throws {
        let store = DraftStore(files: MemoryDraftFiles())
        let key = makeDraftKey()
        _ = try await store.edit(key, text: "只发一次", inputItems: [])
        let submission = try await store.beginSubmission(key)
        do { _ = try await store.beginSubmission(key); XCTFail() }
        catch { XCTAssertEqual(error as? PersistenceError, .submissionInProgress) }
        do { _ = try await store.resolveSubmission(key, requestId: UUID().uuidString, outcome: .accepted); XCTFail() }
        catch { XCTAssertEqual(error as? PersistenceError, .submissionMismatch) }
        let record = try await store.load(key)
        XCTAssertEqual(record.submission, submission)
        XCTAssertEqual(record.text, "只发一次")
    }

    func testCorruptAndUnknownSchemaDraftsAreNotOverwrittenByEdit() async throws {
        for data in [Data("broken".utf8), Data("{\"schemaVersion\":99}".utf8)] {
            let files = MemoryDraftFiles()
            let key = makeDraftKey()
            try files.write(data, for: key)
            let store = DraftStore(files: files)
            do { _ = try await store.edit(key, text: "不应覆盖", inputItems: []); XCTFail() }
            catch {}
            XCTAssertEqual(files.data(for: key), data)
        }
    }

    func testReadFailureCannotBeMistakenForEmptyDraft() async throws {
        let files = MemoryDraftFiles()
        let key = makeDraftKey()
        let store = DraftStore(files: files)
        _ = try await store.edit(key, text: "锁屏前草稿", inputItems: [])
        let saved = files.data(for: key)
        files.failReads = true
        do { _ = try await store.edit(key, text: "", inputItems: []); XCTFail() } catch {}
        XCTAssertEqual(files.data(for: key), saved)
    }

    func testDraftScopeSeparatesTargetsModesSessionsAndNewWorkspaces() async throws {
        let files = MemoryDraftFiles()
        let store = DraftStore(files: files)
        let binding = TestBindings.make().id
        let keys = [DraftKey(bindingID: binding, mode: "coding", sessionId: "session"),
                    DraftKey(bindingID: binding, mode: "office", sessionId: "session"),
                    DraftKey(bindingID: binding, mode: "coding", sessionId: "another"),
                    makeDraftKey(),
                    DraftKey.newConversation(bindingID: binding, mode: "coding", workspaceId: "w1", draftId: UUID()),
                    DraftKey.newConversation(bindingID: binding, mode: "coding", workspaceId: "w2", draftId: UUID())]
        for (index, key) in keys.enumerated() { _ = try await store.edit(key, text: String(index), inputItems: []) }
        for (index, key) in keys.enumerated() {
            let record = try await store.load(key)
            XCTAssertEqual(record.text, String(index))
        }
        try await store.removeAll(bindingID: binding)
        let otherTarget = try await store.load(keys[3])
        XCTAssertEqual(otherTarget.text, "3")
        do { _ = try await store.edit(keys[0], text: "迟到的保存", inputItems: []); XCTFail("Removed target cannot be resurrected") }
        catch { XCTAssertEqual(error as? PersistenceError, .bindingNotFound) }
        XCTAssertNil(files.data(for: keys[0]))
        await store.activateVerifiedBinding(binding)
        let removed = try await store.load(keys[0])
        XCTAssertEqual(removed, .empty)
    }

    func testAttachmentOnlySubmissionIsPersisted() async throws {
        let store = DraftStore(files: MemoryDraftFiles())
        let key = makeDraftKey()
        let item = DraftInputItem(type: "skill", name: "Synthetic", path: "/synthetic/skill")
        _ = try await store.edit(key, text: "", inputItems: [item])
        let submission = try await store.beginSubmission(key)
        XCTAssertEqual(submission.inputItems, [item])
    }

    func testPluginUsesMentionWireType() async throws {
        let store = DraftStore(files: MemoryDraftFiles())
        let key = makeDraftKey()
        let item = DraftInputItem(type: "mention", name: "Synthetic plugin", path: "/synthetic/plugin")
        _ = try await store.edit(key, text: "", inputItems: [item])
        let submission = try await store.beginSubmission(key)
        XCTAssertEqual(submission.inputItems, [item])
    }

    func testProtectedAtomicFileReplacementAndBindingRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MyCodex-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ProtectedDraftFiles(directory: directory)
        let key = makeDraftKey()
        let other = makeDraftKey()
        try files.write(Data("first".utf8), for: key)
        try files.write(Data("replacement".utf8), for: key)
        try files.write(Data("other binding".utf8), for: other)
        XCTAssertEqual(try files.read(key), Data("replacement".utf8))
        let savedURL = directory.appendingPathComponent(key.bindingID.storageKey).appendingPathComponent(key.filename)
        XCTAssertEqual(try savedURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        #if os(iOS) && !targetEnvironment(simulator)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: savedURL.path)[.protectionKey] as? FileProtectionType, .complete)
        #endif
        try files.removeAll(bindingID: key.bindingID)
        XCTAssertNil(try files.read(key))
        XCTAssertEqual(try files.read(other), Data("other binding".utf8))
    }

    private func makeDraftKey() -> DraftKey {
        DraftKey(bindingID: TestBindings.make().id, mode: "coding", sessionId: "synthetic-session")
    }

    /// The shape of a Cloud v1 registry record; only binding scopes are read back.
    nonisolated static func legacyRegistry(_ ids: [BindingID]) throws -> Data {
        let bindings: [JSONValue] = ids.map {
            .object(["id": .object(["tenantId": .string($0.tenantId), "hostId": .string($0.hostId), "deviceId": .string($0.deviceId)]),
                     "bindingId": .string(TestIDs.make()), "relayURL": .string("https://relay.example.invalid"), "hostName": .string("v1 电脑")])
        }
        return try JSONEncoder().encode(JSONValue.object(["schemaVersion": .int(1), "bindings": .array(bindings)]))
    }
}
