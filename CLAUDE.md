@AGENTS.md

## Claude Code only

<!-- Keep this file to the import plus Claude-specific notes; repo knowledge belongs in AGENTS.md. Last verified 2026-11-16. -->
- Claude Code loads this file only for sessions whose working directory is this tree. A session or subagent started in the default checkout (`faults-lab/service-beds`, an older `develop`) or in another repo gets that place's instructions instead. When you dispatch a subagent, give it this tree's absolute path (`faults-lab/worktrees/service-beds-atropos-daemon`) and tell it to read `AGENTS.md` here first.
- The `vendor/` trees hold copies of atropos-go's own `AGENTS.md` and of OpenTelemetry's and pgx's `AGENTS.md`/`CLAUDE.md`. They describe those libraries, not this repo; ignore them.
- Auto memory under `~/.claude/projects/` is machine-local and keyed by the launch directory. It is not a substitute for `AGENTS.md`: put durable repo facts there.
