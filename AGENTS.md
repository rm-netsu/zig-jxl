# Working conventions for AI agents

This file pins down how AI agents are expected to work in this repository.
It complements the README (build commands, layout) — the points below are
about *how* work is shaped, not what the code does.

## Language is English, everywhere

Everything that lands in the repository is English: code, comments,
identifiers, commit messages, documentation, devlogs, reports. Conversation
outside the repository follows the language of the channel it happens in.

## One logical change per commit

Never pile a batch of unrelated edits into a single commit: logically
different edits go into different commits. A change set that is a composite
of several self-sufficient steps is split into one commit per step. Every
commit must be self-contained — it builds, and `zig build test` passes, at
its own tree (for encoder changes: the claimed output property, e.g.
byte-identical codestreams, holds at its own tree too).

## Commit messages: short semantic titles, report in devlog/*.md

- The title is short, in semantic-commit style: `type(scope): imperative
  subject` — `feat`, `fix`, `perf`, `refactor`, `docs`, `test`, `chore`,
  `build`.
- The body, after the first line, may elaborate briefly — what and why,
  plus the headline measurement — but without fanaticism.
- The detailed report lives in an **atomic `devlog/*.md` file** committed
  together with the change it documents: exactly what changed, why this
  form, the alternatives researched and rejected, and the measurement
  methodology with numbers. If the work is a composite of several
  self-sufficient steps, it is split into one commit per step and each
  step's commit carries its own devlog file. Name the files
  `devlog/YYYY-MM-DD-<short-slug>.md`.

## Reports never cite test-material filenames

Devlogs, benchmark reports and commit bodies refer to images and other test
fixtures by sha256 prefix or an assigned ordinal ID (e.g. `#3(d985d99c)`),
never by their filenames.

## Delivering the result

The result of the work is committed to the repository, and the deliverable
sent to the user is an archive of the repository **including `.git`**,
unless explicitly agreed otherwise.
