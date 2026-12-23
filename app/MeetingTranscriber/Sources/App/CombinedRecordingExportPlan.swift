import Audio
import Foundation

/// What "Export Combined Recording" makes of the files the user picked: the
/// combined file (`_mix`) of one recording, rebuilt from its app and mic
/// tracks with the mic delay its sidecar recorded, or copied when the
/// recording still has it. The rebuild is the one the recorder and the
/// "Keep combined recording" proof use (`AudioMixer.mix`), so for a
/// recording whose mix that proof removed it gives the removed file back.
/// The rules and their reasons are in `docs/architecture/pipeline.md`.
enum CombinedRecordingExportPlan {
    enum Source: Equatable {
        /// `AudioMixer.mix` of the two tracks with the recorded delay.
        case rebuild(app: URL, mic: URL, micDelay: TimeInterval)
        /// The recording still has its combined file.
        case copy(mix: URL)
    }

    struct Request: Equatable {
        let stem: String
        /// The folder the recording's files are in.
        let folder: URL
        let source: Source

        /// The container of the file written: the copied mix's own, else WAV,
        /// which is what the mixer writes.
        var fileExtension: String {
            switch source {
            case .rebuild: RecordingFileSuffix.wavExtension
            case let .copy(mix): mix.pathExtension
            }
        }

        /// The name the save panel offers: the one the app gives a mix.
        var suggestedName: String {
            stem + RecordingFileSuffix.kept(RecordingFileSuffix.mix, extension: fileExtension)
        }
    }

    enum Refusal: Error, Equatable {
        case notARecording
        case severalRecordings
        case oneTrack(stem: String)
        case noSidecar(stem: String)
        case sidecarWithoutTwoTracks(stem: String)
        case impossibleOffset(stem: String)
        case insideRecordingsFolder
        /// The container of what the write would make is no longer the one
        /// the save panel named the file after.
        case containerChanged(stem: String, from: String, to: String)

        var message: String {
            switch self {
            case .notARecording:
                "Select the _app and _mic tracks of a recording, or its _recording.json."

            case .severalRecordings:
                "Select the files of one recording at a time."

            case let .oneTrack(stem):
                "\(stem) has no pair of _app and _mic tracks and no combined file, so there is nothing to export. "
                    + "If they are there, select them too."

            case let .noSidecar(stem):
                "\(stem)\(RecordingSidecar.recordingFilenameSuffix) could not be read. It holds the offset between "
                    + "the two tracks, and without it the combined recording would come out shifted. If the file "
                    + "is there, select it together with the two tracks."

            case let .sidecarWithoutTwoTracks(stem):
                "The sidecar of \(stem) does not describe a recording with two tracks."

            case let .impossibleOffset(stem):
                "The sidecar of \(stem) holds an offset between the two tracks that is longer than the recording has "
                    + "room for. With a wrong offset the combined recording would come out shifted."

            case .insideRecordingsFolder:
                "Choose a folder other than the recording's own and the recordings folder: a file saved there "
                    + "looks like one of the app's own but is not tracked, so it is not removed with its recording "
                    + "and does not count toward the storage limit."

            case let .containerChanged(stem, from, to):
                "\(stem) changed while the save panel was open: its combined recording would now be saved as "
                    + "a .\(to) file, not the .\(from) file the name was chosen for. Export it again to save it "
                    + "as .\(to)."
            }
        }
    }

    /// The export of the recording `picked` belongs to: any of its tracks
    /// (either container) and its sidecar, all of one stem in one folder.
    /// What was not picked is looked for beside what was. A combined file
    /// there is copied; otherwise both tracks and a readable sidecar that
    /// names both are needed, and the delay is the sidecar's.
    /// `readSidecar` is given the folder and the stem and reads the sidecar a
    /// re-import goes by (`RecordingSidecar.readForReimport`: the record-only
    /// `_meta.json`, else `_recording.json`); a picked sidecar is one of those
    /// two, since all picks share that folder and stem.
    static func request(
        for picked: [URL],
        isFile: (URL) -> Bool,
        readSidecar: (_ folder: URL, _ stem: String) -> RecordingSidecar?,
    ) -> Result<Request, Refusal> {
        struct Key: Hashable {
            let folder: String
            let stem: String
        }
        var keys: Set<Key> = []
        var pickedTracks: [String: [URL]] = [:]
        for url in picked {
            let name = url.lastPathComponent
            let folder = url.deletingLastPathComponent().standardizedFileURL.path
            if let track = RecordingFileSuffix.keptTrack(of: name) {
                keys.insert(Key(folder: folder, stem: track.stem))
                pickedTracks[track.suffix, default: []].append(url)
            } else if let stem = sidecarStem(of: name) {
                keys.insert(Key(folder: folder, stem: stem))
            } else {
                return .failure(.notARecording)
            }
        }
        guard keys.count <= 1 else { return .failure(.severalRecordings) }
        guard let key = keys.first, let first = picked.first else { return .failure(.notARecording) }
        let folder = first.deletingLastPathComponent()

        // The picked file of `suffix`, else the one beside, WAV first; either
        // only when `isFile` takes it, so a picked mix at zero bytes is no
        // more a combined file than one found beside. A picked file is the
        // same file as its candidate, but its URL is the one the panel
        // granted, so it goes first.
        func file(_ suffix: String) -> URL? {
            let candidates = RecordingFileSuffix.keptExtensions.map { fileExtension in
                folder.appendingPathComponent(key.stem + RecordingFileSuffix.kept(suffix, extension: fileExtension))
            }
            let picked = pickedTracks[suffix] ?? []
            let pickedHits = candidates.compactMap { candidate in
                picked.first { $0.lastPathComponent == candidate.lastPathComponent }
            }
            return (pickedHits + candidates).first(where: isFile)
        }

        if let mix = file(RecordingFileSuffix.mix) {
            return .success(Request(stem: key.stem, folder: folder, source: .copy(mix: mix)))
        }
        guard let app = file(RecordingFileSuffix.app), let mic = file(RecordingFileSuffix.mic) else {
            return .failure(.oneTrack(stem: key.stem))
        }
        guard let sidecar = readSidecar(folder, key.stem) else { return .failure(.noSidecar(stem: key.stem)) }
        guard sidecar.files.app != nil, sidecar.files.mic != nil else {
            return .failure(.sidecarWithoutTwoTracks(stem: key.stem))
        }
        guard let micDelay = sidecar.usableMicDelay(app: app, mic: mic) else {
            return .failure(.impossibleOffset(stem: key.stem))
        }
        return .success(Request(
            stem: key.stem, folder: folder, source: .rebuild(app: app, mic: mic, micDelay: micDelay),
        ))
    }

    /// Why `destination` is refused, or nil: never in the folder of the
    /// recording it comes from (which also keeps it off the recording's own
    /// files) or in the recordings folder of any of `outputFolders`, where it
    /// would look like the app's own file and nothing would track it.
    static func refusal(forDestination destination: URL, of request: Request, outputFolders: [URL]) -> Refusal? {
        // Resolved, which also gives an existing folder's own spelling, so
        // another letter case of it on a volume that ignores case is the same.
        func canonical(_ url: URL) -> String {
            url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        let folder = canonical(destination.deletingLastPathComponent())
        let refused = (outputFolders.map(recordingsFolder(of:)) + [request.folder]).map(canonical)
        return refused.contains(folder) ? .insideRecordingsFolder : nil
    }

    /// Whether `url` is a non-empty regular file once links are followed:
    /// what the plan takes for a picked file and one found beside the picked
    /// ones, so a folder, a dangling link or a mix a crash left at zero bytes
    /// under a track's name is not one (the tracks are rebuilt instead).
    static func isRegularFile(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        return attributes?[.type] as? FileAttributeType == .typeRegular && (attributes?[.size] as? Int ?? 0) > 0
    }

    /// `<output>/recordings`, where the app keeps a processed recording.
    static func recordingsFolder(of outputFolder: URL) -> URL {
        outputFolder.appendingPathComponent("recordings", isDirectory: true)
    }

    private static func sidecarStem(of name: String) -> String? {
        for suffix in [RecordingSidecar.filenameSuffix, RecordingSidecar.recordingFilenameSuffix] where name.hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        return nil
    }
}
