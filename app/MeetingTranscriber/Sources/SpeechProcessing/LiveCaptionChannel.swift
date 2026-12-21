/// Which capture source a caption came from. Distinct from the displayed
/// speaker label — the channel identifies the audio source, the label is
/// resolved live by matching the speech against the enrolled
/// `speakers.json` registry (or falls back to `LiveCaptionsState.micLabel`
/// / `.appLabel` when no match is confident enough). String raw values
/// double as the RPC wire format — the
/// `/state.liveCaptions.recentFinals[].channel` JSON field carries
/// `"mic"` / `"app"` directly.
package enum LiveCaptionChannel: String, Hashable, Codable {
    case mic
    case app
}
