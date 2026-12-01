# Changelog

Version sections describe source changes. Publication status and dates live on
[GitHub Releases](https://github.com/blebaron/quill/releases).

## 0.3.0

- Opt-in age-based expiry for new recordings. `quill expiry` previews deadlines and looks up age-removal receipts. Expiry is off by default; when enabled, the default window is 14 elapsed days from capture end.
- The feather dropdown shows the running recorder's version.
- The menu bar shows transcription activity or failure beside the feather, independently of whether a recording is running.
- See the [expiry, upgrade and rollback notes](docs/releases/v0.3.0.md).

## 0.2.0

- `quill remove <session-id> --confirm` removes the managed files of one completed, transcribed recording. Busy or held recordings are blocked; unrelated files stay in place.
- `quill disposition <session-id>` reports the removal receipt without reading a transcript. Quill reserves removed IDs so retrying cannot remove a later recording.
- Restart the recorder when upgrading the CLI. See the [upgrade and rollback notes](docs/releases/v0.2.0.md). This version adds no automatic expiry.

## 0.1.0

### Changed

- Pin FluidAudio to 0.17.7. The offline diarizer now checks active/assigned
  clusters rather than the initial cluster count when applying speaker-count
  constraints. Automatic clustering and speaker partitions can change.
- Explicit-count reruns reject missing tracks, nonpositive counts, diarization
  failures, absent results and mismatched returned timeline counts before
  replacing existing transcript/speaker artifacts.
- Generated recording guidance explains count targets, identity uncertainty
  and rerun risks. It refers to the recording owner rather than a specific user.

### Added

- `quill --version` and matching embedded version metadata.
- Synthetic clustering, artifact-preservation, invalid-request, guide and
  version regressions.
- Source-release checklist and upgrade/rollback documentation.

### Limits

- A count match does not establish identities, clean voice separation or the
  final number of transcript labels.
- Successful reruns still replace generated artifacts and rerun ASR. Back up
  the session first; words, timestamps and labels may change.
- Full processing-health results and uncertain-candidate review are not yet
  implemented. E5RT warnings are not resolved by this release.
