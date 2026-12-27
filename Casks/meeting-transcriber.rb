cask "meeting-transcriber" do
  version "1.0.0"
  sha256 "PLACEHOLDER"

  url "https://github.com/pasrom/meeting-transcriber/releases/download/v#{version}/MeetingTranscriber-#{version}.dmg"
  name "Meeting Transcriber"
  desc "Auto-transcribe and summarize meetings"
  homepage "https://github.com/pasrom/meeting-transcriber"

  conflicts_with cask: "meeting-transcriber@beta"
  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "MeetingTranscriber.app"

  # Not here: ~/Library/Application Support/FluidAudio, the speech and speaker
  # models. Every app built on FluidAudio shares that folder.
  zap trash: [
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
