import Foundation

/// Writes/refreshes `AGENTS.md` in the recordings root — a plain-English
/// orientation doc for another AI agent pointed at this directory (or at one
/// session folder inside it), so it knows how to read `transcript.md`/
/// `transcript.json` without re-deriving the schema from scratch.
///
/// Content is versioned via the leading HTML comment rather than diffed
/// against disk: bump `version` whenever `content` changes so a stale copy
/// left over from an older quill build gets overwritten on next launch,
/// while a byte-identical file (or a user's own edits, once they've bumped
/// past the current version some other way) is left alone.
///
/// Keep this in sync with `TranscriptionCoordinator.swift`'s `Transcript`/
/// `Transcript.Segment` schema and `rendered(title:)` — this doc is the only
/// place that schema is explained to whoever/whatever reads a recordings
/// folder next, so a change on one side that doesn't land here goes
/// unnoticed rather than causing an error.
enum RecordingsAgentsDoc {
    static let filename = "AGENTS.md"

    static func ensureUpToDate(root: URL) {
        let url = root.appendingPathComponent(filename)
        if let existing = try? String(contentsOf: url, encoding: .utf8),
            installedVersion(of: existing) == version
        {
            return
        }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func installedVersion(of text: String) -> Int? {
        guard let firstLine = text.split(separator: "\n", maxSplits: 1).first else { return nil }
        guard firstLine.hasPrefix(versionPrefix), firstLine.hasSuffix(versionSuffix) else { return nil }
        let digits = firstLine.dropFirst(versionPrefix.count).dropLast(versionSuffix.count)
        return Int(digits.trimmingCharacters(in: .whitespaces))
    }

    private static let version = 8
    private static let versionPrefix = "<!-- quill:agents-doc-version:"
    private static let versionSuffix = "-->"

    private static let content = """
        \(versionPrefix) \(version) \(versionSuffix)
        # Recordings directory — agent notes

        This directory holds sessions recorded by `quill`, a menu-bar meeting
        recorder. Each subdirectory is one session, named by start time
        (`YYYY.MM.DD-HHMM`, e.g. `2026.07.30-1101`). You've likely been pointed at
        either this whole directory or one specific session folder.

        You almost never need the audio (`mic.caf` / `system.caf`). For
        understanding what was discussed, use these two files per session:

        ## `transcript.md` — read this first

        Source disposition: `quill disposition <session-id>` returns a JSON receipt
        without reading a transcript. Only after explicit authorization for that
        recording, use `quill remove <session-id> --confirm`. Approval of notes
        does not authorize removal. A missing source without a receipt is unknown.
        `quill expiry <session-id>` reports `expiresAt` (Expires at, UTC) for
        enrolled recordings. Review does not pause expiry. Only a `removed`
        receipt with `reason: age` confirms the source expired.

        Human-readable, chronological. Each line is:

        ```
        **[MM:SS] <speaker> (<track>):** <text>
        ```

        Timestamps are relative to session start. `<track>` is `mic` (the
        default input device) or `system` (Mac playback). It says where the
        audio came from, **not who spoke**. `<speaker>` is either `Speaker 1`,
        `Speaker 2`, ... (session-local voice clusters numbered by first
        appearance) or `Unassigned speaker` (diarization disabled, failed, or
        unable to match this segment). An unassigned segment is not a new
        person. A cluster may be wrong or split; even a numbered speaker is
        **not a verified identity**. Ask the recording owner to confirm identities before
        attributing statements or actions. Older transcripts may contain the
        legacy `me`/`them` labels; those were track fallbacks, not identity
        confirmations. No name catalog is currently available.

        Segments can be short and choppy (ASR breaks on pauses, not necessarily on
        sentence boundaries) — read several consecutive lines from the same speaker
        as one thought, not each line in isolation.

        **Tail caution:** it's easy to forget to stop a recording. If the last few
        minutes of a transcript degrade into short, fragmented lines without
        back-and-forth, the recording may have continued after the meeting.
        Check context; do not discard a legitimate solo discussion or closing speech.

        **Missing lines are intentional.** Recording without headphones means the mic
        also picks up whatever the speakers are playing, so far-end speech would
        otherwise show up twice — once from the system track, again a moment later
        as apparent mic speech. quill detects these and omits them here; see
        `transcript.json`'s `echo` field below if you need the raw, undeduplicated
        version.

        ## `transcript.json` — same content, structured

        ```json
        {
          "created_at": "...",
          "engine": "parakeet",
          "model": "parakeet-tdt-0.6b-v2-coreml",
          "segments": [
            {"start_ms": 310, "end_ms": 1910, "speaker": "Unassigned speaker", "track": "mic", "text": "..."},
            {"start_ms": 2130, "end_ms": 2400, "speaker": "Speaker 1", "track": "system", "text": "...", "echo": true}
          ]
        }
        ```

        Use this over the `.md` if you need to do timestamp math or filter/aggregate
        programmatically — one segment per object, same speaker labels and
        separate track provenance as above.
        Unlike `transcript.md`, this includes every segment: `echo: true` marks ones
        quill judged to be acoustic echo of the other track rather than real local
        speech (see above). Skip those too unless you specifically need the raw
        view — the key is only present at all when true, so absence means "not
        flagged as echo," not "confirmed real."

        ## If everyone shows up as one `Speaker N`

        Diarization can badly under-count on a single mic track with several
        people in the room — a whole meeting sometimes collapses into one
        `Speaker 1`, even though the transcript text clearly has multiple
        people talking (different names addressed, back-and-forth turns,
        distinct topics/opinions). `speakers.json` having only one entry with
        most of the session's talk time is a warning. This can be a diarization
        limitation even on usable audio; speaker count alone does not establish
        recording quality. See `.issues/rca-002-diarization-speaker-collapse.md`
        in the quill repo for historical context.

        If you're confident this happened and you know (or can ask) the
        actual number of voices that spoke audibly, you can request a rerun:

        ```
        quill rediarize <session-dir> --mic-speakers <n> [--system-speakers <n>]
        ```

        This reruns ASR and diarization. The count is a target, not proof of
        identities or clean separation. A missing requested track, invalid count,
        diarization failure or mismatched returned timeline count fails without
        replacing existing transcript/speaker files. On success it still replaces
        `transcript.json`/`transcript.md`/`speakers.json`; back them up first.
        Text and timestamps can change too. Guessing the count can make the
        partition worse; count matched is not a quality verdict.

        ## If a transcript is missing, empty, or looks wrong

        If `transcript.json`/`transcript.md` are missing, empty, partial, or just
        look stale/wrong for a session, you don't need to delete them by hand
        before quill will retry (that used to be the only workaround). Run:

        ```
        quill retranscribe <session-dir>
        ```

        This forces a full re-transcription pass regardless of whether transcript
        files already exist, overwriting `transcript.json`/`transcript.md` and
        `speakers.json` for that session once the pass succeeds. `mic.caf`,
        `system.caf`, and `meta.json` are never touched. There's no confirmation
        prompt — it always overwrites — so don't run it on a session whose current
        transcript you still need to keep.

        ## Other files, only if you need them

        - `meta.json` — session start/end time (ISO 8601, UTC) and total duration.
          Useful for "when did this happen" / "how long was it" questions.
        - `speakers.json` — one entry per matched speaker cluster with its source
          track, total talk time and voice embedding (float vector). There is
          no entry for unassigned turns. The embedding isn't matched against
          a person or another session yet and does not verify identity.
        - `transcribe.log` — pipeline log for that session. Only check this if
          `transcript.json`/`.md` are missing or look wrong — it'll say what failed
          (e.g. "diarization skipped for system.caf: noSpeechDetected", which is
          normal for in-person meetings, not an error).

        ## If `transcript.json` is missing

        The session is still queued or mid-transcription (or the daemon crashed
        before finishing) — quill retries automatically on next launch. Don't try to
        read `mic.caf`/`system.caf` directly; just wait or check `transcribe.log`.
        """
}
