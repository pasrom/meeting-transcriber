#!/usr/bin/env python3
"""Word error rate and word recall of a transcript against a reference
transcript, for the Bluetooth headset e2e lane (scripts/e2e-bt-headset.sh).

Both files are transcripts as the app writes them: one block per line,
`[MM:SS] Label: text`, `[H:MM:SS] Label: text` or `[MM:SS] text`. The stamp
and a leading speaker label are dropped, and so are lines that are bracketed
as a whole (the recording note, mic-mute markers). The text is normalised the
way the quality suite's WERCalculator does it: lowercase, the same punctuation
turned into spaces, umlauts and compounds left alone.

  WER     (substitutions + deletions + insertions) / reference words, from a
          word-level Levenshtein alignment; can exceed 1.
  recall  reference words the alignment matched / reference words: how much
          of what was said came through, blind to extra words.

transcript_wer.py REFERENCE HYPOTHESIS [--max-wer X] [--min-recall Y]
Prints one line `wer=... recall=... ref_words=... hyp_words=...`; exit 0 when
the limits given hold, 1 when one does not, 2 for an unreadable file or an
empty reference.
"""

import argparse
import re
import sys

PUNCTUATION = set(".,!?;:\"()[]{}<>\u2014\u2013-")
STAMP = re.compile(r"^\[\d{1,2}:\d{2}(?::\d{2})?\]\s*")
# A speaker label: a few words without punctuation, then ": ". Applied only
# right after a stamp, so a colon inside the spoken text is left alone.
LABEL = re.compile(r"^\w[\w .'-]{0,39}?:\s+")


def spoken_text(text):
    out = []
    for line in text.splitlines():
        line = line.strip()
        stamped = STAMP.match(line)
        if stamped:
            line = LABEL.sub("", line[stamped.end():], count=1)
        elif line.startswith("[") and line.endswith("]"):
            continue
        out.append(line)
    return " ".join(out)


def tokenise(text):
    cleaned = "".join(" " if ch in PUNCTUATION else ch for ch in text)
    return cleaned.lower().split()


def align(ref, hyp):
    """(errors, matches) of a minimal-edit alignment."""
    # Each cell holds (edits, -matches) so that among equal edit counts the
    # alignment with more matches wins; tuples compare in that order.
    prev = [(j, 0) for j in range(len(hyp) + 1)]
    for i in range(1, len(ref) + 1):
        cur = [(i, 0)]
        for j in range(1, len(hyp) + 1):
            if ref[i - 1] == hyp[j - 1]:
                diag = (prev[j - 1][0], prev[j - 1][1] - 1)
            else:
                diag = (prev[j - 1][0] + 1, prev[j - 1][1])
            up = (prev[j][0] + 1, prev[j][1])
            left = (cur[j - 1][0] + 1, cur[j - 1][1])
            cur.append(min(diag, up, left))
        prev = cur
    edits, neg_matches = prev[-1]
    return edits, -neg_matches


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("reference")
    ap.add_argument("hypothesis")
    ap.add_argument("--max-wer", type=float)
    ap.add_argument("--min-recall", type=float)
    args = ap.parse_args(argv)
    try:
        with open(args.reference, encoding="utf-8") as f:
            ref = tokenise(spoken_text(f.read()))
        with open(args.hypothesis, encoding="utf-8") as f:
            hyp = tokenise(spoken_text(f.read()))
    except (OSError, UnicodeDecodeError) as error:
        print("unreadable: %s" % error)
        return 2
    if not ref:
        print("the reference transcript holds no words")
        return 2
    errors, matches = align(ref, hyp)
    wer, recall = errors / len(ref), matches / len(ref)
    print("wer=%.3f recall=%.3f ref_words=%d hyp_words=%d" % (wer, recall, len(ref), len(hyp)))
    failed = False
    if args.max_wer is not None and wer > args.max_wer:
        print("VIOLATION wer %.3f above %.3f" % (wer, args.max_wer))
        failed = True
    if args.min_recall is not None and recall < args.min_recall:
        print("VIOLATION recall %.3f below %.3f" % (recall, args.min_recall))
        failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
