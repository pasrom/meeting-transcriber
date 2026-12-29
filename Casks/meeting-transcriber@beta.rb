cask "meeting-transcriber@beta" do
  version "1.0.0-rc.1"
  sha256 "PLACEHOLDER"

  url "https://github.com/pasrom/meeting-transcriber/releases/download/v#{version}/MeetingTranscriber-#{version}.dmg"
  name "Meeting Transcriber (Beta)"
  desc "Auto-transcribe and summarize meetings (pre-release)"
  homepage "https://github.com/pasrom/meeting-transcriber"

  conflicts_with cask: "meeting-transcriber"
  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "MeetingTranscriber.app"

  uninstall login_item: "MeetingTranscriber"

  # Not here, because they are the user's own: recordings, live transcripts, voice
  # profiles, templates and the queue of unfinished jobs in Application Support.
  # The settings stay with the queue: without them, the app could write the notes of
  # a waiting meeting with its default provider and not with the one the user chose.
  # Nor ~/Library/Application Support/FluidAudio, the speech and speaker models:
  # every app built on FluidAudio shares that folder.
  zap quit:  "app.meetingtranscriber",
      trash: [
        "~/.meeting-transcriber",
        "~/Library/Application Support/MeetingTranscriber/.rpc-token",
        "~/Library/Application Support/MeetingTranscriber/.secrets",
        "~/Library/Application Support/MeetingTranscriber/app.meetingtranscriber.lock",
        "~/Library/Application Support/MeetingTranscriber/app.meetingtranscriber.running",
        "~/Library/Application Support/MeetingTranscriber/huggingface",
        "~/Library/Application Support/MeetingTranscriber/ipc/pipeline_log.jsonl",
        "~/Library/Application Support/MeetingTranscriber/Protocol Templates/.legacy-prompt-migrated",
        "~/Library/Application Support/MeetingTranscriber/recognition_log.jsonl",
        "~/Library/Application Support/MeetingTranscriber/stage_timing.jsonl",
        "~/Library/Caches/app.meetingtranscriber",
        "~/Library/Caches/com.meetingtranscriber.app",
        "~/Library/HTTPStorages/app.meetingtranscriber",
        "~/Library/HTTPStorages/com.meetingtranscriber.app",
        "~/Library/Logs/MeetingTranscriber",
      ],
      rmdir: "~/Library/Application Support/MeetingTranscriber"
end
