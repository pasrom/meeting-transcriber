/// A finalised utterance with its source channel and rendered speaker label.
/// `speaker` starts as the channel-default fallback and can be replaced by
/// the live match for this line. Later registry renames do not relabel it.
struct LiveCaptionLine: Hashable, Codable {
    let channel: LiveCaptionChannel
    let text: String
    let speaker: String
}
