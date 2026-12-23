"""CWB Remote accounts helper: usage, the active account, and switch-all.

Runs inside WSL. The Windows host starts `cwb-accounts serve` and talks JSON
lines over stdin/stdout. Standard library only. It never reads a token or a
credentials file: sign-in state comes from `claude auth status --json` and
`codex login status` (exit code), usage from `ccpool list --json` and from
Codex's own rollout files.
"""

VERSION = "0.1.0"
