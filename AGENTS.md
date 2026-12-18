# AGENTS.md

If an AGENTS.md or CLAUDE.md exists higher in the tree, follow it too; on conflict, ask the creator.

## What this repo is

`coroutines` is a Zig 0.17.1 package with four coroutine modules: `state_machine` (stackless
step-based tasks), `io` (helpers on `std.Io`), `evented` (fibers on an evented `std.Io`) and
`rt` (a work-stealing runtime for stackless tasks that can wait). It uses only the standard
library; `src/vendor/` holds patched copies of two standard library files. `zig build test`
runs the tests.

| Path | Role |
| --- | --- |
| `src/` | the library; `src/root.zig` is the module root |
| `bench/` | benchmark binaries, comparison programs and recorded results |
| `docs/` | documentation vault |
| `brand/` | logo files |

## Documentation

Docs and specs are kept in Obsidian format. The repository root is the vault (`.obsidian/`);
notes live in `docs/` and start from `docs/Home.md`.

- Every note starts with YAML frontmatter: `title` and `tags` (the repository name plus the note
  type: `moc`, `overview`, `architecture`, `module`, `guide`, `reference`, `spec`, `research` or
  `adr`).
- Link notes with wiki-links (`[[Note]]`, `[[Note#Heading]]`, `[[Note|text]]`) and embed with
  `![[file]]`. Use Markdown links only for URLs and for source files and folders.
- Every new note is linked from `docs/Home.md` or from a note it links to. No orphan notes and no
  broken wiki-links.
- `README.md`, `AGENTS.md`, `CONTRIBUTING.md`, the changelog and the plan files stay plain GitHub
  Markdown.
- A change that alters behavior a note describes updates that note in the same pull request.
