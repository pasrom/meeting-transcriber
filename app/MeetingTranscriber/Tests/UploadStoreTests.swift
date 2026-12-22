#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    import XCTest

    /// `UploadStore` on a temp folder: admission, the file's life from `.part`
    /// to its final name, the unused uploads and their limit, the folder bound
    /// and the start sweep. Over sockets: `DebugRPCServerUploadTests`.
    @MainActor
    // swiftlint:disable:next attributes balanced_xctest_lifecycle
    final class UploadStoreTests: XCTestCase {
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var dir: URL!

        override func setUp() async throws {
            try await super.setUp()
            dir = try makeTempDirectory(prefix: "upload_store").appendingPathComponent("uploads", isDirectory: true)
        }

        private func makeStore(
            limits: UploadStore.Limits = UploadStore.Limits(),
            ffmpeg: Bool = false,
            available: Int64? = nil,
            randomBytes: @escaping (Int) throws -> [UInt8] = UploadStore.secureRandomBytes,
        ) -> UploadStore {
            UploadStore(
                directory: dir, limits: limits, ffmpegAvailable: { ffmpeg },
                availableCapacity: { _ in available }, randomBytes: randomBytes,
            )
        }

        private func admitted(_ store: UploadStore, _ filename: String = "clip.wav", length: Int = 4) throws -> any UploadSink {
            try store.admit(filename: filename, declaredLength: length).get()
        }

        /// Admit, write and finish one upload, then register it.
        @discardableResult
        private func store(_ store: UploadStore, _ filename: String = "clip.wav") throws -> (id: String, url: URL) {
            let sink = try admitted(store, filename)
            try sink.write(Data("RIFF".utf8))
            let url = try sink.finish()
            let id = try XCTUnwrap(store.register(url, title: UploadStore.title(fromFilename: filename)))
            return (id, url)
        }

        private func names() -> Set<String> {
            Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        }

        private func mode(_ url: URL) throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        }

        private func refusal(_ result: Result<any UploadSink, UploadStore.Refusal>) -> UploadStore.Refusal? {
            if case let .failure(refusal) = result { return refusal }
            return nil
        }

        // MARK: - The file

        func testTheFolderIsOwnerOnlyAndTheFileIsWrittenAsPartThenRenamed() throws {
            let store = makeStore()
            let sink = try XCTUnwrap(try admitted(store) as? FileUploadSink)
            XCTAssertEqual(try mode(dir), 0o700)
            XCTAssertEqual(try mode(sink.partURL), 0o600)
            XCTAssertEqual(sink.partURL.lastPathComponent, sink.finalURL.lastPathComponent + ".part")

            try sink.write(Data("RIFF".utf8))
            let url = try sink.finish()

            XCTAssertEqual(url, sink.finalURL)
            XCTAssertEqual(names(), [url.lastPathComponent], "the .part file outlived the rename")
            XCTAssertEqual(try Data(contentsOf: url), Data("RIFF".utf8))
            XCTAssertEqual(try mode(url), 0o600)
        }

        /// The mode is put back on a folder that already exists with a wider one.
        func testAnExistingFolderIsMadeOwnerOnlyAgain() throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            _ = try admitted(makeStore())
            XCTAssertEqual(try mode(dir), 0o700)
        }

        func testDiscardRemovesThePartialFileAndASecondEndDoesNothing() throws {
            let store = makeStore()
            let sink = try admitted(store)
            try sink.write(Data("RI".utf8))
            XCTAssertEqual(store.inFlight.withLock { $0 }, 1)

            sink.discard()
            sink.discard()

            XCTAssertEqual(names(), [])
            XCTAssertEqual(store.inFlight.withLock { $0 }, 0, "a second discard released the slot again")
            XCTAssertThrowsError(try sink.finish(), "a discarded sink finished")
            XCTAssertEqual(store.inFlight.withLock { $0 }, 0)
        }

        func testFinishReleasesTheSlotOnce() throws {
            let store = makeStore()
            let sink = try admitted(store)
            _ = try sink.finish()
            sink.discard()
            XCTAssertEqual(store.inFlight.withLock { $0 }, 0)
            XCTAssertEqual(names().count, 1, "a discard after finish deleted the stored file")
        }

        func testTheIDIs32LowercaseHexAndNamesTheFile() throws {
            let (id, url) = try store(makeStore(), "Clip.M4A")
            XCTAssertTrue(UploadStore.isWellFormedID(id))
            XCTAssertEqual(url.lastPathComponent, "\(id).m4a", "the extension is stored lowercased")
        }

        // MARK: - Admission

        /// The import panel's list, pinned by name: the upload route and the
        /// panel accept the same extensions.
        func testTheAcceptedExtensionsAreThoseOfTheImportPanel() {
            let store = makeStore()
            for ext in ["wav", "mp3", "m4a", "aif", "aiff", "flac", "amr", "opus", "ogg", "oga", "3gp", "3g2", "mp4", "m4v", "mov"] {
                XCTAssertTrue(store.acceptsExtension(ext), "\(ext) refused")
            }
            for ext in ["txt", "pdf", "zip", "exe", "html"] {
                XCTAssertFalse(store.acceptsExtension(ext), "\(ext) accepted")
            }
        }

        func testMKVAndWebMOnlyWithFFmpeg() {
            XCTAssertEqual(refusal(makeStore(ffmpeg: false).admit(filename: "a.webm", declaredLength: 4)), .unsupportedType)
            XCTAssertNil(refusal(makeStore(ffmpeg: true).admit(filename: "a.webm", declaredLength: 4)))
            XCTAssertNil(refusal(makeStore(ffmpeg: true).admit(filename: "a.mkv", declaredLength: 4)))
        }

        func testABadFilenameOrAnEmptyBodyIsABadRequest() {
            let store = makeStore()
            XCTAssertEqual(refusal(store.admit(filename: nil, declaredLength: 4)), .badRequest)
            XCTAssertEqual(refusal(store.admit(filename: "", declaredLength: 4)), .badRequest)
            XCTAssertEqual(refusal(store.admit(filename: "clip", declaredLength: 4)), .badRequest)
            XCTAssertEqual(refusal(store.admit(filename: "clip.%ZZ", declaredLength: 4)), .badRequest, "undecodable")
            XCTAssertEqual(refusal(store.admit(filename: "clip.toolong", declaredLength: 4)), .badRequest)
            XCTAssertEqual(refusal(store.admit(filename: "clip.wav", declaredLength: 0)), .badRequest)
            XCTAssertEqual(refusal(store.admit(filename: "clip.txt", declaredLength: 4)), .unsupportedType)
        }

        /// The value is percent-decoded first, so an encoded dot counts.
        func testAnEncodedDotSeparatesTheExtension() {
            XCTAssertNil(refusal(makeStore().admit(filename: "clip%2Ewav", declaredLength: 4)))
        }

        /// No fallback to a weaker ID.
        func testAFailingRandomSourceRefuses() {
            let store = makeStore { _ in throw CocoaError(.featureUnsupported) }
            XCTAssertEqual(refusal(store.admit(filename: "clip.wav", declaredLength: 4)), .failed)
            XCTAssertEqual(names(), [])
            XCTAssertEqual(store.inFlight.withLock { $0 }, 0)
        }

        func testAMalformedIDIsRecognisedBeforeAnyLookup() {
            XCTAssertFalse(UploadStore.isWellFormedID("../../etc/passwd"))
            XCTAssertFalse(UploadStore.isWellFormedID(String(repeating: "A", count: 32)), "upper case")
            XCTAssertFalse(UploadStore.isWellFormedID(String(repeating: "a", count: 31)))
            XCTAssertTrue(UploadStore.isWellFormedID(String(repeating: "0", count: 32)))
        }

        func testAThirdUploadWhileTwoAreReceivedIsBusy() throws {
            let store = makeStore()
            let first = try admitted(store)
            _ = try admitted(store)
            XCTAssertEqual(refusal(store.admit(filename: "c.wav", declaredLength: 4)), .busy)

            first.discard()

            XCTAssertNil(refusal(store.admit(filename: "c.wav", declaredLength: 4)), "a discarded upload kept its slot")
        }

        /// The file could not be created: the slot taken for it comes back.
        func testASinkThatCannotBeCreatedGivesItsSlotBack() {
            let noFile: UploadStore.SinkFactory = { _, _ in nil }
            let store = UploadStore(directory: dir, ffmpegAvailable: { false }, availableCapacity: { _ in nil }, makeSink: noFile)

            XCTAssertEqual(refusal(store.admit(filename: "a.wav", declaredLength: 4)), .failed)
            XCTAssertEqual(store.inFlight.withLock { $0 }, 0, "a failed creation kept its slot")
        }

        func testTooLittleFreeSpaceRefuses() {
            var limits = UploadStore.Limits()
            limits.freeSpaceReserve = 100
            let store = makeStore(limits: limits, available: 1000)
            XCTAssertEqual(refusal(store.admit(filename: "a.wav", declaredLength: 901)), .insufficientStorage)
            XCTAssertNil(refusal(store.admit(filename: "a.wav", declaredLength: 900)))
        }

        // MARK: - Unused uploads and the folder bound

        /// A cap other than the default: with two unused allowed, the third
        /// stored upload drops the oldest file and its ID.
        func testAnUploadOverTheUnusedLimitDropsTheOldest() throws {
            var limits = UploadStore.Limits()
            limits.maxUnused = 2
            let store = makeStore(limits: limits)
            let oldest = try self.store(store)
            let middle = try self.store(store)
            let newest = try self.store(store)

            XCTAssertEqual(store.unused.map(\.id), [middle.id, newest.id])
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.url.path), "the oldest unused file stayed")
        }

        /// The folder at its limit with nothing unused: every file belongs to a
        /// job or is in flight, so the upload is refused and nothing dropped.
        func testAFullFolderWithNothingUnusedRefuses() throws {
            var limits = UploadStore.Limits()
            limits.maxStored = 2
            let store = makeStore(limits: limits)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for name in [String(repeating: "a", count: 32) + ".wav", String(repeating: "b", count: 32) + ".wav"] {
                try Data().write(to: dir.appendingPathComponent(name))
            }

            XCTAssertEqual(refusal(store.admit(filename: "c.wav", declaredLength: 4)), .full)
            XCTAssertEqual(names().count, 2)
        }

        /// With one unused upload the new one is admitted, and the unused one
        /// goes only once the new one is stored completely; a new upload that
        /// fails midway costs nothing.
        func testAFullFolderDropsAnUnusedUploadOnlyWhenTheNewOneIsComplete() throws {
            var limits = UploadStore.Limits()
            limits.maxStored = 2
            let store = makeStore(limits: limits)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent(String(repeating: "a", count: 32) + ".wav")) // a job's
            let victim = try self.store(store)

            let failing = try admitted(store)
            try failing.write(Data("RI".utf8))
            XCTAssertTrue(FileManager.default.fileExists(atPath: victim.url.path), "dropped before the new upload was stored")
            failing.discard()
            XCTAssertEqual(store.unused.map(\.id), [victim.id], "a failed upload cost an unused one")

            let fresh = try self.store(store)

            XCTAssertEqual(store.unused.map(\.id), [fresh.id])
            XCTAssertFalse(FileManager.default.fileExists(atPath: victim.url.path))
            XCTAssertEqual(names().count, 2)
        }

        /// The folder filled with files jobs own while the upload arrived, and
        /// no older unused upload is left to drop: the new file is discarded
        /// and the upload refused, never stored behind a 200.
        func testACompletedUploadWithNothingLeftToDropIsDiscarded() throws {
            var limits = UploadStore.Limits()
            limits.maxStored = 2
            let store = makeStore(limits: limits)
            let sink = try admitted(store)
            try sink.write(Data("RIFF".utf8))
            for name in [String(repeating: "a", count: 32) + ".wav", String(repeating: "b", count: 32) + ".wav"] {
                try Data().write(to: dir.appendingPathComponent(name))
            }

            let url = try sink.finish()
            XCTAssertNil(store.register(url, title: "Late"))

            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the refused upload stayed on disk")
            XCTAssertEqual(store.unused, [])
            XCTAssertEqual(names().count, 2)
        }

        /// Two uploads whose files are both at rest before either is recorded
        /// (both completed before the main actor took either): the first to be
        /// recorded counts the other's file too, drops the victim, is still
        /// over the limit with nothing older to drop, and is refused; the
        /// second then fits. Pinned so the order is a known one, not a
        /// promise that both complete.
        func testTwoUploadsAtRestBeforeEitherIsRecordedRefuseTheFirst() throws {
            var limits = UploadStore.Limits()
            limits.maxStored = 3
            let store = makeStore(limits: limits)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for letter in ["d", "e"] {
                try Data().write(to: dir.appendingPathComponent(String(repeating: letter, count: 32) + ".wav"))
            }
            let victim = try self.store(store)
            let first = try admitted(store)
            let second = try admitted(store)
            try first.write(Data("RIFF".utf8))
            try second.write(Data("RIFF".utf8))
            let firstURL = try first.finish()
            let secondURL = try second.finish()

            XCTAssertNil(store.register(firstURL, title: "First"), "the first recorded fitted after all")
            let secondID = try XCTUnwrap(store.register(secondURL, title: "Second"))

            XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path), "the refused upload stayed on disk")
            XCTAssertFalse(FileManager.default.fileExists(atPath: victim.url.path), "the victim was kept")
            XCTAssertEqual(store.unused.map(\.id), [secondID])
        }

        /// Two uploads admitted against one unused victim: the first to
        /// complete drops the victim, the second the first, by the same
        /// oldest-unused rule; an upload still arriving is not counted at
        /// completion, so the first is not refused for the second's partial
        /// file.
        func testTwoUploadsAdmittedAgainstOneVictimBothComplete() throws {
            var limits = UploadStore.Limits()
            limits.maxStored = 2
            let store = makeStore(limits: limits)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent(String(repeating: "a", count: 32) + ".wav"))
            _ = try self.store(store)
            let first = try admitted(store)
            let second = try admitted(store)
            try first.write(Data("RIFF".utf8))
            try second.write(Data("RIFF".utf8))

            let firstID = try XCTUnwrap(store.register(first.finish(), title: "First"))
            XCTAssertEqual(store.unused.map(\.id), [firstID])
            let secondID = try XCTUnwrap(store.register(second.finish(), title: "Second"))

            XCTAssertEqual(store.unused.map(\.id), [secondID])
            XCTAssertEqual(names().count, 2)
        }

        func testAStrayFileIsNeitherCountedNorSwept() throws {
            var limits = UploadStore.Limits()
            limits.maxStored = 1
            let store = makeStore(limits: limits)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent(".DS_Store"))
            try Data().write(to: dir.appendingPathComponent("notes.txt"))

            XCTAssertNil(refusal(store.admit(filename: "a.wav", declaredLength: 4)), "a stray file was counted")
            store.sweep(keeping: [])

            XCTAssertTrue(names().isSuperset(of: [".DS_Store", "notes.txt"]))
        }

        /// The listener can report ready more than once; a second sweep would
        /// delete this server's own unused upload.
        func testTheSweepRunsOncePerStore() throws {
            let store = makeStore()
            store.sweep(keeping: [])
            let (id, url) = try self.store(store)

            store.sweep(keeping: [])

            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "a second sweep deleted an unused upload")
            XCTAssertEqual(store.unused.map(\.id), [id])
        }

        func testTheSweepKeepsANamedFileAndRemovesTheRest() throws {
            let store = makeStore()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let named = String(repeating: "a", count: 32) + ".wav"
            let unnamed = String(repeating: "b", count: 32) + ".m4a"
            let partial = String(repeating: "c", count: 32) + ".wav.part"
            for name in [named, unnamed, partial] {
                try Data().write(to: dir.appendingPathComponent(name))
            }

            store.sweep(keeping: [named])

            XCTAssertEqual(names(), [named])
        }

        // MARK: - Title

        func testTheTitleIsTheCleanedStemOfTheLastPathComponent() {
            XCTAssertEqual(UploadStore.title(fromFilename: "Weekly%20Sync.m4a"), "Weekly Sync")
            XCTAssertEqual(UploadStore.title(fromFilename: "a%2Fb%2Fstandup.wav"), "standup")
            XCTAssertEqual(UploadStore.title(fromFilename: "C%3A%5CUsers%5Cme%5Cclip.wav"), "clip", "a Windows path")
            XCTAssertEqual(UploadStore.title(fromFilename: "a%E2%80%A8b%E2%80%A9c.wav"), "abc", "line and paragraph separators")
            XCTAssertEqual(UploadStore.title(fromFilename: "x%0Ay.wav"), "xy")
            XCTAssertEqual(UploadStore.title(fromFilename: "a+b.wav"), "a+b", "a plus is not a space")
            XCTAssertEqual(UploadStore.title(fromFilename: String(repeating: "t", count: 100) + ".wav").count, 80)
            XCTAssertEqual(UploadStore.title(fromFilename: ".wav"), "Upload")
            XCTAssertEqual(UploadStore.title(fromFilename: nil), "Upload")
        }
    }
#endif
