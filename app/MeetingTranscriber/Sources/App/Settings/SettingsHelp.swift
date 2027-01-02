import AudioTapLib
import Core
import Foundation

/// Short, plain-English explanations for settings options, surfaced via ``HelpBadge``.
///
/// Kept out of the view bodies so those stay lint- and type-check-friendly
/// (no inline string literals inflating SwiftUI expression type-checking), and
/// so the help copy is auditable in one place.
enum SettingsHelp {
    static let boostQuietBuiltInMic =
        """
        When another app turns on voice processing (a browser or FaceTime \
        call, for example), macOS records your Mac's built-in microphone far \
        quieter for every other app, often too quiet to transcribe. With this \
        on, the recording lifts it back to a normal level. Background noise is \
        lifted with it. An external microphone avoids the problem.
        """

    static let echoRemoval =
        """
        When a meeting is held on loudspeakers, the microphone picks the remote \
        voices up as well and they are transcribed twice. The saved recording \
        is never changed, and after a meeting only recordings already reported \
        as affected are treated.

        Transcript leaves the second copy out of the text. It is not exact: a \
        quiet remark you make while the far end is talking can be taken for \
        part of the echo and left out.

        Microphone Audio removes the remote voices with an on-device model \
        before transcription, so speaker detection gets the cleaned track too. \
        With live captions on, it also cleans the microphone captions for the \
        whole meeting, which takes extra processor time even when you use \
        headphones and there is no echo to remove.
        """

    static let vad =
        """
        Voice Activity Detection trims silent stretches out of the audio before transcription, which speeds up \
        processing and can improve accuracy. Enable it for long or pause-heavy recordings; disable it if you notice \
        speech being cut off.

        It works on files with one audio track, such as an imported file or a recording of the microphone alone. A call \
        recorded with your microphone has two tracks, and both are transcribed in full.

        If no speech is found in a file, the whole file is transcribed, so that a wrong verdict loses no words.
        """

    static let silentCaptureChannel =
        "Turns the menu bar red when one capture channel goes silent while the other " +
        "still carries audio, for example a muted microphone or a dropped app-audio tap. " +
        "You are notified only when a channel actually stops delivering audio, not when " +
        "it is merely quiet, so muting yourself is not reported as a fault. Turning this " +
        "off removes the colour, not the warnings: a channel that stops delivering is " +
        "still reported."

    static let silentTrackWatchdog =
        """
        When the app-audio track has carried only silence for \
        \(Int(SilentTrackWatchdogLimits.secondsOfZerosBeforeRebuild)) seconds, or has \
        delivered nothing at all since the capture started, while the \
        meeting app still reports playing audio, rebuild the capture, at most \
        once every \(Int(SilentTrackWatchdogLimits.secondsBetweenRebuilds)) seconds \
        and \(SilentTrackWatchdogLimits.rebuildsPerRecording) times per recording. \
        After \(SilentTrackWatchdogLimits.rebuildsWithoutSignal) rebuilds that do \
        not bring the audio back it stops, and tells you once your microphone \
        shows the call is live.

        Off by default because it is not yet known to help: each rebuild loses \
        at least half a second of audio, and a far end that is genuinely silent looks \
        the same. Every attempt is written to the diagnostic log, which is what \
        a report about a silent app track needs.
        """

    static let diarization =
        """
        A call recorded with your microphone has two tracks, the call audio and the microphone. The speakers of each \
        are told apart separately.

        Sortformer finds up to \(DiarizerMode.sortformer.speakerCap) speakers per track and Nemotron 3 up to \
        \(DiarizerMode.nemotron.speakerCap). Offline has no such limit when it detects the count itself; switch to it for \
        meetings with more participants.

        Offline can be given a number of speakers. With both on Any, the count is detected. A minimum or a maximum \
        steps in when the detected count falls outside it, and a maximum can now and then raise a result that looked in \
        range up to the maximum. The same value in both forces exactly that many speakers (and over-splits a smaller \
        meeting).
        """

    static let compressKeptRecordings =
        """
        After a meeting is processed, its recording in the output folder's recordings folder is converted to FLAC: \
        _mix.flac, _app.flac and _mic.flac instead of the .wav files. Each file is checked against its WAV before \
        the WAV is removed.

        Recordings made before this was switched on, imported files and record-only recordings stay as they are. \
        Older versions of the app do not pair FLAC tracks when they are imported again.
        """

    static let keepCombinedRecording =
        """
        When off, a processed recording with two tracks loses its combined file (_mix) once its app and microphone \
        tracks and its _recording.json are checked to rebuild it exactly. Those three files stay, and importing the \
        two tracks again still works. Keep the _recording.json: it holds the offset between the tracks.

        Recordings with one track, recordings processed while this was on, imported files and record-only recordings \
        keep every file.
        """

    static let exportCombinedRecording =
        """
        Select the _app and _mic tracks of one recording, or its _recording.json. A recording that still has its \
        combined file gets a copy of it. For one without, it is rebuilt from the two tracks with the offset in the \
        _recording.json. Without a readable _recording.json nothing is exported, since the tracks would not line up.
        """

    static let recordingRetention =
        """
        Counted from the recording date. With 0 days, a recording is deleted right after it was processed.

        A recording is deleted only after its meeting notes were saved, or its \
        transcript when no AI provider is set. A recording waiting for speaker names is kept until they are given or \
        skipped, or the naming wait set under \(SettingID.staleNamingTimeout.tab.label) runs out.

        Only audio this app recorded and moved into the output folder is affected: imported files, record-only \
        recordings and recordings processed before version 0.10 are never deleted.
        """

    static let recordingStorageLimit =
        """
        The recordings deleted are those fully processed before the notification: their meeting notes were saved, or \
        their transcript when no AI provider is set. One fully processed later, also after a retry, is only deleted \
        after a notification of its own.

        The rules of Delete old recordings decide which recordings can go, so only audio this app recorded. \
        Recordings that cannot go yet still count toward the limit.
        """

    static let notionExport =
        """
        Sends each finished set of meeting notes (and the full transcript when it is \
        included) to a Notion database.

        Setup:
        1. In Notion, create an internal integration at notion.so/profile/\
        integrations and copy its token.
        2. Share the target page or database with that integration: open it in \
        Notion → "..." → "Connect to" → your integration. The integration only \
        sees content explicitly shared with it.
        3. Paste the token here and press "Test Connection".
        4. Choose an existing database, or create a "Meeting Transcriber" \
        database under one of your shared pages.
        5. Local Markdown backups are kept by default. Leave "Skip local Markdown \
        file on success" off to keep all meeting notes locally.

        Only Title is required. Tags and Date are used when the database has a \
        recognized column; use "Add Optional Columns" to create them. If Notion \
        export fails, the local Markdown file is kept. The job finishes first and \
        the export runs in the background. If a request times \
        out while a page is being created, a retry can leave a second page in \
        the database.

        Speaker names are only added to Tags when "Include speaker names \
        as tags" is enabled. Exporting again, as after speaker naming, replaces \
        the page's title, date, tags and text, including what was edited in Notion. \
        Sub-pages, databases, images and embeds added under the page are kept.
        """

    static let asymmetricSilenceWarning =
        "How long the condition must last before the indicator turns red and, for a channel " +
        "that has stopped delivering, before you are notified. Lower reacts faster to a dead " +
        "channel; higher ignores natural speaking pauses."

    /// `ProtocolGenerator.extractTitle`'s rule, for whoever writes a template.
    /// It holds for every template, the built-in one included.
    static let templateTitleHeading =
        """
        The first line that starts with "# " is the meeting title. It names the Notion page and, when Name files \
        with AI meeting title is on, the files. Start sections with "##".
        """

    static let aiTitleForFilenames =
        """
        Names the files after the meeting title in the notes: the first line that starts with "# ", with or \
        without a label and " - " before the title. Notes without such a line keep the date-based name. In a \
        template of your own, write sections with "##".
        """

    static let addFrontmatterToNotes =
        """
        Starts the notes file with a YAML block for Obsidian, Dataview and similar tools: date, start time, \
        duration in minutes, meeting app and named speakers. A value the app does not know is left out. The \
        Notion page does not get it. A template of your own should not ask for frontmatter as well.
        """

    #if !APPSTORE
        static let hooks =
            """
            A hook is started when something is finished. Copy Notes to a Folder, Obsidian and Webhook are part of the \
            app and change only with an update of it. Each says what it sends or writes before you add it.

            You can also add a program or script of yours. It gets one line of \
            JSON on its standard input, which says what is finished and where the files are, and copies of the notes, the \
            transcript or the recording in the folder it starts in. With the event for a finished transcript it gets the \
            transcript also when the app does not keep one. With a notes provider it comes after the notes.

            One program of yours can also suggest speaker names, if you turn that on and agree: it gets everything that \
            was said, and the naming window offers its names as buttons. It has a minute.

            The app does not wait for it, and a hook that fails changes nothing about the meeting. It has ten minutes. \
            Failed runs are listed here until the app quits, and are only started again when you say so.

            A hook does not get the permissions you gave Meeting Transcriber, such as the microphone. For what macOS \
            protects, which can include files in Documents, Desktop or Downloads, macOS may ask you separately, or \
            refuse. A shell script can be refused without a question, so let yours read the copies. If macOS does not let \
            the app keep its permissions from a hook, the hook is not started and the list says so.

            Once a hook was told where the notes are, the file stays, also when Notion's "Skip local Markdown file on \
            success" is on.
            """
    #endif

    static let logging =
        """
        Verbose diagnostic logging writes down details of recording, transcription, speaker detection and meeting \
        notes generation.

        Export Diagnostics saves the last 30 minutes of the log as a redacted file, to attach to a bug report.
        """
        + "\n\n"
        + loggingFolder

    #if APPSTORE
        private static let loggingFolder =
            "For something longer ago, the logs of the last 30 days are in the app's log folder. "
                + "Open Diagnostic Logs Folder shows that folder."
    #else
        private static let loggingFolder =
            "For something longer ago, the logs of the last 30 days are in ~/Library/Logs/MeetingTranscriber/."
    #endif

    static let customVocabulary =
        "Helps transcription recognize the names and terms listed in your vocabulary file."

    static let customVocabularyWhisperKit = customVocabulary + "\n\n"
        + "Experimental with WhisperKit: on busy audio it can leave out whole sentences. "
        + "Parakeet is the better engine for vocabulary."

    static let openAIProvider =
        """
        Sends the transcript to a server that speaks the OpenAI chat-completions API: \
        a local one such as LM Studio or Ollama, or a hosted one.

        Each connection keeps its own endpoint, model and API key. Meeting notes use \
        the selected one. A new connection copies the current settings but not the key.
        """

    static let claudeCLIProvider =
        """
        Runs the selected Claude CLI binary to write the meeting notes.

        The API key is optional: leave it empty to use your "claude login" session. \
        Set one only if that session can't stay signed in.
        """

    static let noProvider =
        "No meeting notes are written. The raw transcript is kept."

    static let openAIConnection =
        """
        Endpoint: a base URL such as http://localhost:1234/v1, or the full \
        chat-completions URL. Both work.

        API key: leave it empty if the server needs no authentication.

        \(SettingsFold.connectionOptions.title):
        - Authentication: sent as a bearer token, or unchanged in a custom HTTP \
        header such as api-key.
        - Temperature and Top P are sent only when switched on; off leaves the \
        server's own default. Some servers reject both together, and reasoning \
        models often reject any value.
        """
}
