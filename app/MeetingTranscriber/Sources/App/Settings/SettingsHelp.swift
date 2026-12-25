import AudioTapLib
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

    static let echoCancellation =
        """
        Removes the remote voices from the microphone audio with an on-device \
        model. Because it works on the audio rather than on the text, the \
        cleaned track is also what speaker detection sees.

        After a meeting, it only runs on recordings already reported as \
        affected, and replaces the transcript option below wherever both are \
        on. With live captions on, it also cleans the microphone captions for \
        the whole meeting, which takes extra processor time even when you use \
        headphones and there is no echo to remove.

        The saved recording is not changed: what is kept on disk stays the \
        audio your devices captured.
        """

    static let echoDedup =
        """
        When a meeting is held on loudspeakers, the microphone picks the remote \
        voices up as well and they are transcribed twice. With this on, the \
        second copy is left out of the transcript.

        Only applies to recordings already reported as affected, and only the \
        written transcript is shortened: nothing is removed from the recording.

        It is not exact, which is why it is off: a quiet remark you make while \
        the far end is talking can be taken for part of the echo and left out \
        of the transcript.
        """

    static let vad =
        "Voice Activity Detection trims silent stretches out of the recording before " +
        "transcription, which speeds up processing and can improve accuracy. Enable it " +
        "for long or pause-heavy recordings; disable it if you notice speech being cut off."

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
        5. Local Markdown backups are kept by default. Leave "Skip local markdown \
        file on success" off to keep all meeting notes locally.

        Only Title is required. Tags and Date are used when the database has a \
        recognized column; use "Add Optional Columns" to create them. If Notion \
        export fails, the local Markdown file is kept. The job finishes first and \
        the export runs in the background. If a request times \
        out while a page is being created, a retry can leave a second page in \
        the database.

        Speaker names are only added to Tags when "Include speaker names \
        as tags" is enabled. Re-exporting after speaker naming replaces \
        the exported page content, including text edited in Notion. \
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
            A hook is a program or script of yours that the app starts when something is finished. It gets one line of \
            JSON on its standard input, which says what is finished and where the files are, and copies of the notes, the \
            transcript or the recording in the folder it starts in.

            The app does not wait for it, and a hook that fails changes nothing about the meeting. It has ten minutes. \
            Failed runs are listed here until the app quits, and are only started again when you say so.

            A hook does not get the permissions you gave Meeting Transcriber, such as the microphone. For what macOS \
            protects, which can include files in Documents, Desktop or Downloads, macOS may ask you separately, or \
            refuse. A shell script can be refused without a question, so let yours read the copies. If macOS does not let \
            the app keep its permissions from a hook, the hook is not started and the list says so.

            Once a hook was told where the notes are, the file stays, also when Notion's "Skip local markdown file on \
            success" is on.
            """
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
        "No LLM summarization will be generated. Raw transcripts are retained if no meeting notes are saved."

    static let openAIConnection =
        """
        Endpoint: a base URL such as http://localhost:1234/v1, or the full \
        chat-completions URL. Both work.

        API key: leave it empty if the server needs no authentication.

        Advanced:
        - Authentication: sent as a bearer token, or unchanged in a custom HTTP \
        header such as api-key.
        - Temperature and Top P are sent only when switched on; off leaves the \
        server's own default. Some servers reject both together, and reasoning \
        models often reject any value.
        """
}
