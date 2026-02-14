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
# Queuing / batching:
#   Multiple concurrent hook invocations are serialised via a lockfile. When a
#   test run is already in progress the new invocation appends its files to a
#   shared queue and allows the stop (the running instance will pick them up).
#   After each jest run the lock holder drains the queue; if new files appeared
#   it runs one more batched pass instead of N concurrent runs.
#
set -euo pipefail

# ── Shared paths for queuing ─────────────────────────────────────────────────
LOCK_DIR="/tmp/claude-jest-hook.lock"
QUEUE_FILE="/tmp/claude-jest-hook.queue"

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
  exit 0
fi

# ── Extract edited file paths from the transcript ─────────────────────────────
# The transcript is JSONL (one JSON object per line).
# We look for tool-use entries whose tool name is "Write" or "Edit" and pull
# out the file_path from the tool input.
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
  exit 0
fi

# ── Build a file list (filter to files that still exist on disk) ──────────────
FILE_LIST=()
while IFS= read -r f; do
  [ -n "$f" ] && [ -f "$f" ] && FILE_LIST+=("$f")
done <<< "$EDITED_FILES"

if [ ${#FILE_LIST[@]} -eq 0 ]; then
  exit 0
fi

# ── Resolve project directory ─────────────────────────────────────────────────
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(echo "$INPUT" | jq -r '.cwd // "."')}"

# ── Queuing: try to acquire the lock ─────────────────────────────────────────
# mkdir is atomic on all POSIX systems — exactly one process will succeed.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  # Another test run is in progress. Append our files to the shared queue
  # so the lock holder can pick them up.
  printf '%s\n' "${FILE_LIST[@]}" >> "$QUEUE_FILE"
  # Allow this stop — the running instance will cover our files.
  exit 0
fi

# We hold the lock — make sure we release it on exit.
cleanup() { rm -rf "$LOCK_DIR"; }
trap cleanup EXIT

# ── Resolve jest binary ──────────────────────────────────────────────────────
cd "$PROJECT_DIR"

if [ -x "./node_modules/.bin/jest" ]; then
  JEST="./node_modules/.bin/jest"
elif command -v npx &>/dev/null; then
  JEST="npx jest"
else
  exit 0
fi

# ── Run jest in a loop, draining the queue after each pass ────────────────────
# Start with the files we already collected.
BATCH_FILES=("${FILE_LIST[@]}")
FINAL_EXIT=0
FINAL_OUTPUT=""
ALL_TESTED_FILES=()

while true; do
  # De-duplicate the batch (sort -u on newline-separated paths).
  UNIQUE_BATCH=()
  while IFS= read -r uf; do
    [ -n "$uf" ] && [ -f "$uf" ] && UNIQUE_BATCH+=("$uf")
  done <<< "$(printf '%s\n' "${BATCH_FILES[@]}" | sort -u)"

  if [ ${#UNIQUE_BATCH[@]} -eq 0 ]; then
    break
  fi

  ALL_TESTED_FILES+=("${UNIQUE_BATCH[@]}")

  TEST_OUTPUT=$($JEST --findRelatedTests "${UNIQUE_BATCH[@]}" --no-coverage 2>&1) && TEST_EXIT=0 || TEST_EXIT=$?
  FINAL_OUTPUT="$TEST_OUTPUT"
  FINAL_EXIT=$TEST_EXIT

  # ── Drain the queue ──────────────────────────────────────────────────────
  # Other hook invocations may have appended files while we were running.
  BATCH_FILES=()
  if [ -f "$QUEUE_FILE" ]; then
    while IFS= read -r qf; do
      [ -n "$qf" ] && BATCH_FILES+=("$qf")
    done < "$QUEUE_FILE"
    rm -f "$QUEUE_FILE"
  fi

  # If the queue was empty, we're done.
  if [ ${#BATCH_FILES[@]} -eq 0 ]; then
    break
  fi

  # Otherwise loop to run one more batched pass with the new files.
done

# ── Evaluate result ───────────────────────────────────────────────────────────
if [ "$FINAL_EXIT" -eq 0 ]; then
  exit 0
fi

# ── Tests failed → block the stop ─────────────────────────────────────────────
FILE_BULLET_LIST=$(printf '  - %s\n' "${ALL_TESTED_FILES[@]}")
TRIMMED_OUTPUT=$(echo "$FINAL_OUTPUT" | tail -80)

REASON=$(printf 'Jest tests failed for edited files. Fix the failing tests before stopping.\n\nEdited files:\n%s\n\nTest output (last 80 lines):\n%s' "$FILE_BULLET_LIST" "$TRIMMED_OUTPUT")

jq -n --arg reason "$REASON" '{"decision":"block","reason":$reason}'

exit 0
