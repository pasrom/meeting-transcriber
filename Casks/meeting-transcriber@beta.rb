cask "meeting-transcriber@beta" do
  version "1.0.0-rc.1"
  sha256 "PLACEHOLDER"

  url "https://github.com/pasrom/meeting-transcriber/releases/download/v#{version}/MeetingTranscriber-#{version}.dmg"
  name "Meeting Transcriber (Beta)"
  desc "Auto-transcribe and summarize meetings (pre-release)"
  homepage "https://github.com/pasrom/meeting-transcriber"

  conflicts_with cask: [
    "meeting-transcriber",
    "meetingtranscriber",
  ]
  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "MeetingTranscriber.app"

  uninstall login_item: "MeetingTranscriber"

  # Everything goes to the Trash, the user's templates and the recordings in the
  # app's folder too. Folder and settings have to go together: 0.12.0 takes what is
  # left of the folder for an existing install, and without settings it then uses
  # the Claude CLI for notes, without asking the user to choose a provider.
  # Not here: ~/Library/Application Support/FluidAudio, the speech and speaker
  # models, which other apps built on FluidAudio use too.
  zap quit:  "app.meetingtranscriber",
      trash: [
        "~/.meeting-transcriber",
        "~/Library/Application Support/MeetingTranscriber",
        "~/Library/Caches/app.meetingtranscriber",
        "~/Library/Caches/com.meetingtranscriber.app",
        "~/Library/HTTPStorages/app.meetingtranscriber",
        "~/Library/HTTPStorages/com.meetingtranscriber.app",
        "~/Library/Logs/MeetingTranscriber",
        "~/Library/Preferences/app.meetingtranscriber.plist",
        "~/Library/Preferences/com.meetingtranscriber.app.plist",
      ]
end
