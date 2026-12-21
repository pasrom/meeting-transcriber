/// A finalised utterance with its source channel and rendered speaker label.
/// `speaker` starts as the channel-default fallback and can be replaced by
/// the live match for this line. Later registry renames do not relabel it.
package struct LiveCaptionLine: Hashable, Codable {
    package let channel: LiveCaptionChannel
    package let text: String
    package let speaker: String

    package init(channel: LiveCaptionChannel, text: String, speaker: String) {
        self.channel = channel
        self.text = text
        self.speaker = speaker
    }
}
