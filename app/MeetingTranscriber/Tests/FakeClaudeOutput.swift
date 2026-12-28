#if !APPSTORE
    /// The lines `claude -p --output-format stream-json --verbose` prints, for
    /// every fake CLI whose run gets that far: the start of the session, a
    /// message with the model's thinking, one message per block of text, and the
    /// result. Text in pieces (`stream_event`) comes only with
    /// `--include-partial-messages`, which the app does not pass.
    enum FakeClaudeOutput {
        /// Shell lines that print a whole run. Each of `texts` is one message and
        /// stands in double quotes, so the shell expands variables in it. `end`
        /// is the last line, nil for a run that prints no result.
        static func lines(_ texts: String..., end: String? = result()) -> String {
            let start = [
                #"{"type":"system","subtype":"init","session_id":"s","tools":[],"mcp_servers":[],"model":"claude-sonnet"}"#,
                message(#"{"type":"thinking","thinking":"Not for the notes.","signature":"x"}"#),
            ].map(literal)
            let messages = texts.map { #"printf '\#(assistant("%s"))\n' "\#($0)""# }
            return (start + messages + [end].compactMap(\.self).map(literal)).joined(separator: "\n")
        }

        /// Shell lines that print `output` as it is.
        static func printing(_ output: [String]) -> String {
            output.map(literal).joined(separator: "\n")
        }

        /// The line of a message with `text`, and `fields` of the line itself, as
        /// JSON.
        static func assistant(_ text: String, fields: String? = nil) -> String {
            message(#"{"type":"text","text":"\#(text)"}"#, fields: fields)
        }

        /// The result line. `stopReason` is a JSON value; nil leaves the field out.
        static func result(stopReason: String? = #""end_turn""#, isError: Bool = false, text: String = "(the last text)") -> String {
            #"{"type":"result","subtype":"success","is_error":\#(isError),"num_turns":1,"result":"\#(text)","#
                + (stopReason.map { #""stop_reason":\#($0),"# } ?? "")
                + #""session_id":"s","terminal_reason":"\#(isError ? "api_error" : "completed")"}"#
        }

        private static func message(_ block: String, fields: String? = nil) -> String {
            #"{"type":"assistant",\#(fields.map { $0 + "," } ?? "")"message":{"id":"m","role":"assistant","content":[\#(block)],"stop_reason":null},"session_id":"s"}"#
        }

        private static func literal(_ line: String) -> String {
            #"printf '%s\n' '\#(line)'"#
        }
    }
#endif
