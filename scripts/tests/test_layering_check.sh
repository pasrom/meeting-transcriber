#!/usr/bin/env bash
# Regression test for scripts/ci/layering-check.
#
# The check's whole job is to fail, and a gate that has never been seen to fire
# proves nothing: on the real tree it passes, which is also what a check that
# reads no file at all would do. Each case below builds a small sources folder
# in a temp dir, plants one kind of violation, and asserts the exit status and
# that the report names the offending file:
#   - a lower layer naming a type of a higher one          -> exit 1
#   - a sideways use the layer graph does not allow        -> exit 1
#   - a Swift file directly in Sources or in another folder -> exit 1
#   - a package import the layer may not use               -> exit 1
#   - an import of a layer the layer may not use           -> exit 1
#   - a type declared inside an indented `#if` block        -> still counted
#   - a name inside a string interpolation                 -> still counted
#   - a layer that logs without its `Logger` alias          -> exit 1
#   - an import with an access modifier or attribute       -> still checked
#   - a global with nonisolated(unsafe) or private(set), or
#     a later or nested binding of one let/var              -> still counted
#   - an overload of the file's own function declared in a
#     layer it may not use                                  -> exit 1
#   - a regex literal holding a brace, also inside `#if`    -> later
#     declarations are still counted
#   - a name after a division, also after `reduce(0, /)`    -> still counted
#   - a declaration after a leading block comment, also
#     after one spanning lines inside `#if`, or after a
#     `;`, or with an escaped name (`repeat`)                -> still counted
# and that the allowed shapes (down the graph, names only in comments or
# string text, Detection importing AudioTapLib, a private declaration in
# another layer, the type arguments of a generic initializer, also several
# or nested ones or after a comment, a member declared inside a type, also
# after a comment spanning lines, the keyword an escaped name spells, a
# typealias declared in the file's own layer while another layer declares
# the same name) pass. The whole file runs in about a second.

set -uo pipefail   # NOT -e: keep running after a failed case

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHECK="$REPO_ROOT/scripts/ci/layering-check"

FAILED=0
WORK="$(mktemp -d)"
OUT="$WORK/out.txt"

run_test() {
    local name="$1"
    printf '%s ... ' "$name"
    if "$name"; then printf 'PASS\n'; else printf 'FAIL\n'; FAILED=1; fi
}

# put <relative path> <content>: write a file into a fresh fixture tree.
fresh() { rm -rf "$WORK/src"; mkdir -p "$WORK/src"; }
put() {
    mkdir -p "$(dirname "$WORK/src/$1")"
    printf '%s\n' "$2" > "$WORK/src/$1"
}
check() { "$CHECK" --sources "$WORK/src" > "$OUT" 2>&1; }

# A tree every case starts from: one type per layer, each used only from above.
base_tree() {
    fresh
    put Core/Settings.swift 'struct Settings {}'
    put Audio/Recorder.swift 'final class Recorder { let s = Settings() }'
    put SpeechProcessing/Engine.swift 'struct Engine { let r: Recorder }'
    put Detection/Detector.swift 'struct Detector { let s: Settings }'
    put ProtocolGen/Generator.swift 'struct Generator { let s: Settings }'
    put Pipeline/Queue.swift 'final class Queue { var e: Engine?; var d: Detector?; var g: Generator? }'
    put Automation/Server.swift 'final class Server { let q = Queue() }'
    put App/AppState.swift 'final class AppState { let server = Server(); let q = Queue() }'
}

expect_pass() {
    check
    local status=$?
    if [ "$status" -eq 0 ]; then return 0; fi
    echo; echo "    expected exit 0, got $status:"; sed 's/^/    /' "$OUT"; return 1
}

# expect_fail <file the report must name>
expect_fail() {
    check
    local status=$?
    if [ "$status" -eq 1 ] && grep -q "error: $1" "$OUT"; then return 0; fi
    echo; echo "    expected exit 1 naming $1, got $status:"; sed 's/^/    /' "$OUT"; return 1
}

test_clean_tree_passes() {
    base_tree
    expect_pass && grep -q "8 files" "$OUT"
}

test_upward_type_use_fails() {
    base_tree
    put Core/Paths.swift 'enum Paths { static let q: Queue? = nil }'
    expect_fail "Core/Paths.swift"
}

test_sideways_use_fails() {
    base_tree
    put Detection/Window.swift 'struct Window { let e: Engine }'
    expect_fail "Detection/Window.swift"
}

test_extension_of_higher_type_fails() {
    base_tree
    put SpeechProcessing/Engine+Queue.swift 'extension Queue { func drain() {} }'
    expect_fail "SpeechProcessing/Engine+Queue.swift"
}

test_file_directly_in_sources_fails() {
    base_tree
    put Loose.swift 'struct Loose {}'
    expect_fail "Loose.swift: not in a layer folder"
}

test_file_in_unknown_folder_fails() {
    base_tree
    put Settings/Row.swift 'struct Row {}'
    expect_fail "Settings/Row.swift: not in a layer folder"
}

test_package_import_fails() {
    base_tree
    put Core/Model.swift 'import FluidAudio
struct Model {}'
    expect_fail "Core/Model.swift"
}

test_speechprocessing_imports_only_its_packages() {
    base_tree
    put SpeechProcessing/Asr.swift 'import AudioTapLib
import FluidAudio
import WhisperKit
struct Asr {}'
    expect_pass || return 1
    put SpeechProcessing/Echo.swift 'import CLocalVQE
struct Echo {}'
    expect_fail "SpeechProcessing/Echo.swift"
}

test_pipeline_imports_only_its_packages() {
    base_tree
    put Pipeline/Stage.swift 'import AudioTapLib
import FluidAudio
import WhisperKit
struct Stage {}'
    expect_pass || return 1
    put Pipeline/Echo.swift 'import CLocalVQE
struct Echo {}'
    expect_fail "Pipeline/Echo.swift"
}

test_automation_imports_no_package() {
    base_tree
    put Automation/Events.swift '#if !APPSTORE
    import AudioTapLib
    struct Events {}
#endif'
    expect_fail "Automation/Events.swift"
}

test_layer_import_follows_the_graph() {
    base_tree
    put SpeechProcessing/Allowed.swift 'import Audio
import Core
struct Allowed {}'
    expect_pass || return 1
    put SpeechProcessing/Sideways.swift '@testable import Detection
struct Sideways {}'
    expect_fail "SpeechProcessing/Sideways.swift"
}

test_detection_may_import_audiotaplib() {
    base_tree
    put Detection/Mic.swift 'import AudioTapLib
struct Mic {}'
    expect_pass
}

test_indented_if_declaration_is_counted() {
    base_tree
    put Automation/Snapshot.swift '#if !APPSTORE
    struct Snapshot {}
#endif'
    put Pipeline/Job.swift 'struct Job { var s: Snapshot? }'
    expect_fail "Pipeline/Job.swift"
}

test_comments_and_string_text_are_ignored() {
    base_tree
    # shellcheck disable=SC2016  # Swift source text; the backticks are not shell
    put Core/Notes.swift '// Queue is above; /* so is Engine */
/// Mentions `AppState` in a doc comment.
let notesText = "Queue and \"Engine\" in a string"
let notesBlock = """
    Server in a multi-line string
    """'
    expect_pass
}

test_string_interpolation_is_counted() {
    base_tree
    put Core/Describe.swift 'func describe() -> String { "queue: \(Queue.self)" }'
    expect_fail "Core/Describe.swift"
}

test_global_function_is_counted() {
    base_tree
    put App/Helpers.swift 'func appOnlyHelper() -> Int { 1 }'
    put SpeechProcessing/Uses.swift 'let speechValue = appOnlyHelper()'
    expect_fail "SpeechProcessing/Uses.swift"
}

test_import_with_modifier_is_checked() {
    local prefix ok=0
    for prefix in internal private fileprivate public package @_implementationOnly @preconcurrency \
        "@preconcurrency internal"; do
        base_tree
        put Core/Model.swift "$prefix import FluidAudio
struct Model {}"
        expect_fail "Core/Model.swift" || { echo "    (prefix: $prefix)"; ok=1; }
    done
    return "$ok"
}

test_global_with_modifier_is_counted() {
    local decl ok=0
    for decl in 'nonisolated(unsafe) var counter = 0' 'private(set) var counter = 0' \
        '@MainActor nonisolated(unsafe) var counter = 0'; do
        base_tree
        put App/Counter.swift "$decl"
        put Core/Use.swift 'func bump() -> Int { counter }'
        expect_fail "Core/Use.swift" || { echo "    (declaration: $decl)"; ok=1; }
    done
    return "$ok"
}

test_every_binding_is_counted() {
    local decl ok=0
    for decl in 'let first = 0, counter = 1' 'var first: [Int: Int] = [:], counter = (1, 2)' \
        'let (first, counter) = (0, 1)' 'let ((first, second), counter) = ((1, 2), 3)'; do
        base_tree
        put App/Counter.swift "$decl"
        put Core/Use.swift 'func bump() -> Int { counter }'
        expect_fail "Core/Use.swift" || { echo "    (declaration: $decl)"; ok=1; }
    done
    return "$ok"
}

test_overload_in_forbidden_layer_fails() {
    base_tree
    put Core/Display.swift 'func display(_ x: String) {}
func show() { display(42) }'
    put App/Display+Int.swift 'func display(_ x: Int) {}'
    expect_fail "Core/Display.swift"
}

test_same_layer_typealias_shadows_other_layers() {
    base_tree
    put Core/Logger.swift 'typealias Logger = Int'
    put Audio/Logger.swift 'typealias Logger = Int'
    put Pipeline/Logger.swift 'typealias Logger = Int'
    put App/Logger.swift 'typealias Logger = Int'
    put Audio/Use.swift 'func makeAudio() -> Logger { 0 }'
    put Pipeline/Use.swift 'func makePipeline() -> Logger { 0 }'
    expect_pass
}

test_private_declaration_elsewhere_is_ignored() {
    base_tree
    put Core/Row.swift 'struct Container { struct Row {} }
func helper() -> Container.Row { Container.Row() }'
    put App/List.swift 'private struct Row {}
private func helper() {}
fileprivate let rowCount = 0'
    put Core/Count.swift 'func count() -> Int { let rowCount = 1; return rowCount }'
    expect_pass
}

test_regex_literal_does_not_hide_later_declarations() {
    local literal ok=0
    for literal in '/[{]/' '#/[{]/#' '#/
    [{]
    /#'; do
        base_tree
        put App/Match.swift "func matches(_ s: String) -> Bool { s.contains($literal) }
struct Later {}"
        put Core/Use.swift 'struct UsesLater { let l: Later }'
        expect_fail "Core/Use.swift" || { echo "    (literal: $literal)"; ok=1; }
    done
    return "$ok"
}

test_division_is_not_a_regex() {
    local expr ok=0
    for expr in 'a / 2 + MemoryLayout<Queue>.size / 2' '[2, 3].reduce(24, /) + appOnly/2'; do
        base_tree
        put App/Value.swift 'let appOnly = 42'
        put Core/Ratio.swift "func ratio(_ a: Int) -> Int { $expr }"
        expect_fail "Core/Ratio.swift" || { echo "    (expression: $expr)"; ok=1; }
    done
    return "$ok"
}

test_regex_literal_in_if_does_not_hide_later_declarations() {
    base_tree
    put App/Marker.swift 'func marker() -> Regex<Substring> {
#if DEBUG
    /[{]/
#else
    /abc/
#endif
}
struct Later {}'
    put Core/Use.swift 'struct UsesLater { let l: Later }'
    expect_fail "Core/Use.swift"
}

test_generic_initializer_declares_one_name() {
    base_tree
    put App/Index.swift 'let probeIndex = Dictionary<String, Int>()'
    put Core/Count.swift 'func count() -> Int { 0 }'
    expect_pass
}

test_three_generic_arguments_declare_one_name() {
    base_tree
    put App/Index.swift 'struct ProbeTriple<First, Second, Third> {}
let probeIndex = ProbeTriple<String, Int, Bool>()'
    put Core/Count.swift 'func count() -> Int { 0 }'
    expect_pass
}

test_nested_generic_arguments_declare_one_name() {
    local init ok=0
    for init in 'Dictionary<String, Array<Int>>()' 'ProbeTriple<Array<Int>, Int, Dictionary<String, Bool>>()' \
        'ProbeTriple<(Int) -> Int, Int, Bool>()'; do
        base_tree
        put App/Index.swift "struct ProbeTriple<First, Second, Third> {}
let probeIndex = $init"
        put Core/Count.swift 'func count() -> Int { 0 }'
        expect_pass || { echo "    (initializer: $init)"; ok=1; }
    done
    return "$ok"
}

test_comment_before_generic_arguments_declares_one_name() {
    base_tree
    put App/Index.swift 'let probeIndex = Dictionary /* keys by name */ <String, Int>()'
    put Core/Count.swift 'func count() -> Int { 0 }'
    expect_pass
}

test_leading_block_comment_keeps_column() {
    local decl ok=0
    for decl in '/* compatibility */ struct Later {}' '/* a */ /* b */ struct Later {}' '/* platform */ #if os(macOS)
    struct Later {}
#endif'; do
        base_tree
        put App/Probe.swift "$decl"
        put Core/Use.swift 'struct Use { let value: Later }'
        expect_fail "Core/Use.swift" || { echo "    (declaration: $decl)"; ok=1; }
    done
    return "$ok"
}

test_multiline_block_comment_keeps_source_column() {
    base_tree
    put App/Box.swift 'struct Box {
    /* note
     */ let counter = 0
}'
    put Core/Count.swift 'func count(_ counter: Int) -> Int { counter }'
    expect_pass || return 1
    base_tree
    put App/Probe.swift '#if os(macOS)
    /* note
     */ /* a */ /* b */ /* c */ struct Later {}
#endif'
    put Core/Use.swift 'struct Use { let value: Later }'
    expect_fail "Core/Use.swift"
}

test_declarations_after_semicolon_are_counted() {
    local decl ok=0
    for decl in 'struct First {}; struct Later {}' 'let first = 0; struct Later {}' \
        'struct First { let a = 0; let b = 1 }; struct Later {}'; do
        base_tree
        put App/Probe.swift "$decl"
        put Core/Use.swift 'struct Use { let value: Later }'
        expect_fail "Core/Use.swift" || { echo "    (declaration: $decl)"; ok=1; }
    done
    return "$ok"
}

test_escaped_identifier_is_counted() {
    local pair ok=0
    # shellcheck disable=SC2016  # Swift source text; the backticks are not shell
    for pair in 'func `repeat`() -> Int { 42 }|func use() -> Int { `repeat`() }' \
        'let `repeat` = 42|func use() -> Int { `repeat` }' 'struct `Type` {}|struct Use { let value: `Type` }' \
        'struct Later {}|struct Use { let value: `Later` }'; do
        base_tree
        put App/Probe.swift "${pair%%|*}"
        put Core/Use.swift "${pair#*|}"
        expect_fail "Core/Use.swift" || { echo "    (case: $pair)"; ok=1; }
    done
    return "$ok"
}

test_escaped_name_matches_only_escaped_uses() {
    local pair ok=0
    # shellcheck disable=SC2016  # Swift source text; the backticks are not shell
    for pair in 'let `class` = 42|final class User {}' 'let `repeat` = 42|func loop() { repeat {} while false }' \
        'func `repeat`() {}|func loop() { repeat {} while false }' 'struct `Type` {}|func kind() -> Any.Type { Int.self }'; do
        base_tree
        put App/Probe.swift "${pair%%|*}"
        put Core/Use.swift "${pair#*|}"
        expect_pass || { echo "    (case: $pair)"; ok=1; }
    done
    return "$ok"
}

test_member_declaration_is_not_global() {
    base_tree
    put App/Box.swift 'struct Box {
    let counter = 0
    func helper() {}
}'
    put Core/Count.swift 'func count() -> Int { let counter = 1; return counter }'
    expect_pass || return 1
    put App/Box.swift 'struct Box {
    /* note */ let counter = 0
    let first = 0; func helper() {}
}'
    expect_pass
}

# Without the alias a bare `Logger(` is os.Logger wherever `os` is imported.
test_logging_layer_without_the_alias_fails() {
    base_tree
    put Core/Logger.swift 'typealias Logger = AppLogger'
    put Detection/Watcher.swift 'let log = Logger(subsystem: "a", category: "b")'
    expect_fail "Detection/Watcher.swift (Detection) logs"
}

# Declared in another file of the layer, also inside `#if`; a mention in a
# comment is no logging.
test_logging_layer_with_the_alias_passes() {
    base_tree
    put Detection/Logger.swift "$(printf '#if !APPSTORE\n    typealias Logger = Core.AppLogger\n#endif')"
    put Detection/Watcher.swift 'private let log = Logger(subsystem: "a", category: "b")'
    put Audio/Note.swift '// Logger( is not used here'
    expect_pass
}

run_test test_clean_tree_passes
run_test test_upward_type_use_fails
run_test test_sideways_use_fails
run_test test_extension_of_higher_type_fails
run_test test_file_directly_in_sources_fails
run_test test_file_in_unknown_folder_fails
run_test test_package_import_fails
run_test test_speechprocessing_imports_only_its_packages
run_test test_pipeline_imports_only_its_packages
run_test test_automation_imports_no_package
run_test test_layer_import_follows_the_graph
run_test test_detection_may_import_audiotaplib
run_test test_indented_if_declaration_is_counted
run_test test_comments_and_string_text_are_ignored
run_test test_string_interpolation_is_counted
run_test test_global_function_is_counted
run_test test_import_with_modifier_is_checked
run_test test_global_with_modifier_is_counted
run_test test_every_binding_is_counted
run_test test_overload_in_forbidden_layer_fails
run_test test_same_layer_typealias_shadows_other_layers
run_test test_private_declaration_elsewhere_is_ignored
run_test test_regex_literal_does_not_hide_later_declarations
run_test test_division_is_not_a_regex
run_test test_regex_literal_in_if_does_not_hide_later_declarations
run_test test_generic_initializer_declares_one_name
run_test test_three_generic_arguments_declare_one_name
run_test test_nested_generic_arguments_declare_one_name
run_test test_comment_before_generic_arguments_declares_one_name
run_test test_leading_block_comment_keeps_column
run_test test_multiline_block_comment_keeps_source_column
run_test test_declarations_after_semicolon_are_counted
run_test test_escaped_identifier_is_counted
run_test test_escaped_name_matches_only_escaped_uses
run_test test_member_declaration_is_not_global

run_test test_logging_layer_without_the_alias_fails
run_test test_logging_layer_with_the_alias_passes

rm -rf "$WORK"
exit "$FAILED"
