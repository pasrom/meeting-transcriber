import Core
import Foundation
import Observation
import SwiftUI

/// What an API key field shows and what is typed into it.
///
/// The saved key arrives late: macOS may ask the user before it hands the key
/// out, so it is read in the background and the field works meanwhile. What the
/// user typed always wins over it. Nothing typed reaches the Keychain before
/// `commit`, so a half-typed key is never what a job starting meanwhile uses.
@Observable
@MainActor
final class APIKeyDraft {
    enum State {
        case reading, known, unreadable, notSaved
    }

    var text = ""
    /// The key in use as far as this field knows: the one read, or the last one
    /// committed. Empty while that is unknown (`state`) and when there is none.
    var saved: String { answer.value ?? "" }

    private var answer = KeychainReading.missing
    private(set) var state = State.reading

    @ObservationIgnored private var key: StoredAPIKey
    /// The saved key arrived under something typed, so the user never saw that
    /// there is one, and emptying the field again is no wish to delete it.
    @ObservationIgnored private var isSavedKeyUnseen = false
    /// Counts what makes an answer still under way stale.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private(set) var reading: Task<Void, Never>?

    @ObservationIgnored private let announce: (String) -> Void

    /// `announce` speaks through VoiceOver.
    init(
        _ key: StoredAPIKey,
        announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() },
    ) {
        self.key = key
        self.announce = announce
        read()
    }

    var isEdited: Bool {
        text != saved
    }

    /// One line for below the field, when it cannot show what is saved.
    var notice: String? {
        switch state {
        case .reading, .known: nil
        case .unreadable: "The saved key could not be read. It is kept until you enter a new one."
        case .notSaved: "The last change could not be saved in the Keychain."
        }
    }

    /// Starts over with another key, as after a switch to another connection.
    func show(_ key: StoredAPIKey) {
        self.key = key
        text = ""
        answer = .missing
        isSavedKeyUnseen = false
        read()
    }

    /// Hands an edit over to be saved, and says whether there was one.
    @discardableResult
    func commit() -> Bool {
        guard isEdited else { return false }
        if text.isEmpty, isSavedKeyUnseen {
            text = saved
            isSavedKeyUnseen = false
            return false
        }
        let committed = text
        answer = committed.isEmpty ? .missing : .found(committed)
        state = .known
        isSavedKeyUnseen = false
        turn += 1
        key.save(committed)
        followSave()
        return true
    }

    /// The saved key, once a read under way has its answer. Whoever else on the pane
    /// needs it takes it from here: reading it again could have macOS ask again.
    func savedKey() async -> KeychainReading {
        var waitedFor: Task<Void, Never>?
        while reading != waitedFor {
            waitedFor = reading
            await waitedFor?.value
        }
        return answer
    }

    /// Reads the key again if that was refused, for when the user asks for it.
    func retryRefusedRead() {
        if answer == .failed { read() }
    }

    /// Goes back to what is in the Keychain if the save on its way fails. A key
    /// that was typed stays in the field as an edit, and the next commit tries again.
    private func followSave() {
        Task { [weak self, key, turn] in
            let worked = await key.lastSaveWorked()
            guard let self, !worked, turn == self.turn else { return }
            answer = .missing
            read()
            if let notice { announce(notice) }
        }
    }

    /// That the last save failed goes on being said, whatever the read brings.
    private func read() {
        state = key.hasFailedSave ? .notSaved : .reading
        turn += 1
        // Handed over by a field that is gone, so this one takes over to tell.
        let isSaving = key.isSaving
        reading = Task { [weak self, key, turn] in
            let answer = await key.read()
            guard let self, turn == self.turn else { return }
            let wasEdited = isEdited
            self.answer = answer
            switch answer {
            case let .found(key):
                if !wasEdited { text = key }
                isSavedKeyUnseen = isEdited
                state = .known

            case .missing:
                state = .known

            case .failed:
                state = .unreadable
            }
            if self.key.hasFailedSave { state = .notSaved }
            if isSaving { followSave() }
        }
    }
}
