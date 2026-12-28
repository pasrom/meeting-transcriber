import Core
import Foundation

/// Immutable identity of a Parakeet vocabulary configuration. The file revision
/// matters as much as the path: users commonly edit an existing terminology
/// file between meetings.
struct ParakeetVocabularyConfiguration: Equatable, Sendable {
    let path: String
    let bookmark: Data?
    let revision: WhisperVocabularyPrompt.FileRevision?

    /// The configuration for the file as it is on disk now; without a revision
    /// when the file cannot be reached.
    static func current(path: String, bookmark: Data?) -> Self {
        guard let vocabularyURL = VocabularyFileAccess.resolve(path: path, bookmark: bookmark) else {
            return Self(path: path, bookmark: bookmark, revision: nil)
        }
        let revision = VocabularyFileAccess.withAccess(to: vocabularyURL) { url in
            WhisperVocabularyPrompt.fileRevision(at: url.path)
        }
        return Self(path: path, bookmark: bookmark, revision: revision)
    }

    // swiftlint:disable:next discouraged_optional_collection
    func terms() -> [String]? {
        guard let vocabularyURL = VocabularyFileAccess.resolve(path: path, bookmark: bookmark) else { return nil }
        // swiftlint:disable:next discouraged_optional_collection
        return VocabularyFileAccess.withAccess(to: vocabularyURL) { url -> [String]? in
            guard let revision = WhisperVocabularyPrompt.fileRevision(at: url.path) else { return nil }
            return WhisperVocabularyPrompt.terms(fromFileAt: url.path, revision: revision)
        }
    }
}
