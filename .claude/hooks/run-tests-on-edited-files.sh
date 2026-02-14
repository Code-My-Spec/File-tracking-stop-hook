#!/usr/bin/env bash
#
# Claude Code Stop / SubagentStop hook
#
# Parses the session transcript to find every file that was edited (via the
# Write or Edit tools), then runs `jest --findRelatedTests` against that list.
#
# If any test fails the hook outputs a "block" decision so Claude keeps going
# and fixes the failures instead of stopping.
#
# Works for both Stop and SubagentStop events:
#   - Stop          → reads the main transcript_path
#   - SubagentStop  → reads the agent_transcript_path (the subagent's own transcript)
#
set -euo pipefail

# ── Read hook input from stdin ────────────────────────────────────────────────
INPUT=$(cat)

# ── Guard: prevent infinite loops ─────────────────────────────────────────────
# If we already blocked once and Claude is trying to stop again, let it go.
STOP_HOOK_ACTIVE=$(echo "$INPUT" | jq -r '.stop_hook_active // false')
if [ "$STOP_HOOK_ACTIVE" = "true" ]; then
  exit 0
fi

# ── Determine which transcript to inspect ─────────────────────────────────────
HOOK_EVENT=$(echo "$INPUT" | jq -r '.hook_event_name // "Stop"')

if [ "$HOOK_EVENT" = "SubagentStop" ]; then
  TRANSCRIPT=$(echo "$INPUT" | jq -r '.agent_transcript_path // empty')
else
  TRANSCRIPT=$(echo "$INPUT" | jq -r '.transcript_path // empty')
fi

if [ -z "$TRANSCRIPT" ] || [ ! -f "$TRANSCRIPT" ]; then
  # No transcript available – nothing to check, allow stop.
  exit 0
fi

# ── Extract edited file paths from the transcript ─────────────────────────────
# The transcript is JSONL (one JSON object per line).
# We look for tool-use entries whose tool name is "Write" or "Edit" and pull
# out the file_path from the tool input.
#
# jq -s  reads the whole JSONL file into an array so we can filter/map.
EDITED_FILES=$(
  jq -s '
    [ .[]
      | select(
          .type == "tool_use"
          and (.name == "Write" or .name == "Edit")
        )
      | .input.file_path // empty
    ] | unique | .[]
  ' "$TRANSCRIPT" 2>/dev/null || true
)

# Also try alternate transcript shapes where tool info is nested differently
if [ -z "$EDITED_FILES" ]; then
  EDITED_FILES=$(
    jq -s '
      [ .[]
        | select(
            (.type == "tool" or .type == "tool_use" or .type == "tool_result")
            and (
              .tool_name == "Write" or .tool_name == "Edit"
              or .name == "Write" or .name == "Edit"
            )
          )
        | (.tool_input.file_path // .input.file_path // empty)
      ] | unique | .[]
    ' "$TRANSCRIPT" 2>/dev/null || true
  )
fi

if [ -z "$EDITED_FILES" ]; then
  # No files were edited in this session – nothing to test.
  exit 0
fi

# ── Build a file list for jest ────────────────────────────────────────────────
# Filter to files that actually exist on disk (some may have been deleted).
FILE_LIST=()
while IFS= read -r f; do
  [ -n "$f" ] && [ -f "$f" ] && FILE_LIST+=("$f")
done <<< "$EDITED_FILES"

if [ ${#FILE_LIST[@]} -eq 0 ]; then
  exit 0
fi

# ── Resolve project directory & run jest ──────────────────────────────────────
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(echo "$INPUT" | jq -r '.cwd // "."')}"
cd "$PROJECT_DIR"

# Prefer the local project jest; fall back to a global one.
if [ -x "./node_modules/.bin/jest" ]; then
  JEST="./node_modules/.bin/jest"
elif command -v npx &>/dev/null; then
  JEST="npx jest"
else
  # jest is not available – skip testing, allow stop.
  exit 0
fi

# Run jest with --findRelatedTests so it picks up test files that cover the
# edited source files, rather than trying to run the source files as tests.
TEST_OUTPUT=$($JEST --findRelatedTests "${FILE_LIST[@]}" --no-coverage 2>&1) && TEST_EXIT=0 || TEST_EXIT=$?

if [ "$TEST_EXIT" -eq 0 ]; then
  # All tests pass – allow Claude to stop.
  exit 0
fi

# ── Tests failed → block the stop ─────────────────────────────────────────────
# Build a concise list of edited files for the reason message.
FILE_BULLET_LIST=$(printf '  - %s\n' "${FILE_LIST[@]}")

# Trim test output to last 80 lines to keep the reason readable.
TRIMMED_OUTPUT=$(echo "$TEST_OUTPUT" | tail -80)

# Use jq to build valid JSON (handles special chars in test output safely).
REASON=$(printf 'Jest tests failed for edited files. Fix the failing tests before stopping.\n\nEdited files:\n%s\n\nTest output (last 80 lines):\n%s' "$FILE_BULLET_LIST" "$TRIMMED_OUTPUT")

jq -n --arg reason "$REASON" '{"decision":"block","reason":$reason}'

exit 0
