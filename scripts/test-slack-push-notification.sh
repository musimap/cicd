#!/usr/bin/env bash
# Offline test for the steps-slack-push-notification payload builder.
#
# Runs the exact "Build Slack payload" step script from the composite action
# (extracted with yq) against hostile commit messages, then checks that each
# payload is valid JSON with the expected structure and text, that nothing in
# a message executed, and that the Slack 3000-character section limit holds.
# Nothing is sent to Slack.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ACTION_DIR="$ROOT/github-actions/_partials/steps-slack-push-notification"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

for tool in jq yq node; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "$tool required for this check" >&2
    exit 1
  fi
done

BUILD_SCRIPT="$TMP/build.sh"
yq e '.runs.steps[] | select(.id == "payload") | .run' "$ACTION_DIR/action.yaml" >"$BUILD_SCRIPT"
if [ ! -s "$BUILD_SCRIPT" ]; then
  echo "could not extract the payload step from action.yaml" >&2
  exit 1
fi

CANARY="$TMP/executed"
failures=0
cases=0

# Same shape as the message that broke the former inline YAML payloads: a
# subject, a blank line and a body line at column 0 (which ended the YAML
# block scalar), with semicolons and a colon in the body.
ORIGINAL_FAILURE='[patch] Record checkpoint status and follow-up plan

Handoff: workstream paused at the validated checkpoint; fixes pending; repair not executed anywhere; residual item recorded. Plan: agreed scope and findings for a future session.'

LONG_EMOJI="[patch] long body"$'\n\n'"$(for _ in $(seq 1 900); do printf '🎵 & '; done)"

# name|message pairs, NUL-separated so messages may contain anything.
build_cases() {
  printf '%s\0%s\0' "single-line" "[patch] Fix typo in README"
  printf '%s\0%s\0' "original-failure" "$ORIGINAL_FAILURE"
  printf '%s\0%s\0' "multiline-body" "[minor] Title"$'\n\n'"- item one"$'\n'"- item two"$'\n'"key: value"$'\n'"  indented: line"$'\n'"---"$'\n'"# not a comment"
  printf '%s\0%s\0' "quotes" "[patch] \"double\" and 'single' quotes, it's \"fine\""
  printf '%s\0%s\0' "backslashes" '[patch] C:\path\to\file \n \t \\ \" \u0041 trailing\'
  printf '%s\0%s\0' "unicode-emoji" "[patch] Ünïcödé — ✅ 🚀 🎵 日本語 العربية ‍👩‍💻"
  printf '%s\0%s\0' "markdown" '[patch] *bold* _italic_ ~strike~ `code` ```block``` > quote <https://example.com|link> <!channel> <@U123> & done'
  printf '%s\0%s\0' "json-yaml-specials" '{"text": "x"}, [1,2], key: value, - item, &anchor *alias !!str | > % @ ` # {{ }} ]]>'
  printf '%s\0%s\0' "shell-metacharacters" '$(touch '"$CANARY"') `touch '"$CANARY"'` ; touch '"$CANARY"' && echo $HOME | cat > '"$CANARY"' "$(id)" '"'"'; touch '"$CANARY"'; '"'"
  printf '%s\0%s\0' "expression-like" '${{ secrets.SLACK_WEBHOOK_URL }} ${{ github.token }} {{ .Values }} ${HOME} %{x}'
  printf '%s\0%s\0' "empty-message" ""
  printf '%s\0%s\0' "trailing-newlines" "[patch] Message with trailing newlines"$'\n\n\n'
  printf '%s\0%s\0' "long-emoji-body" "$LONG_EMOJI"
}

run_case() {
  local name="$1" message="$2" details="$3" include_branch="$4"
  local out_dir="$TMP/$name-$include_branch"
  mkdir -p "$out_dir"
  : >"$out_dir/github_output"
  rm -f "$CANARY"

  if ! env -i PATH="$PATH" \
    GITHUB_ACTION_PATH="$ACTION_DIR" \
    RUNNER_TEMP="$out_dir" \
    GITHUB_OUTPUT="$out_dir/github_output" \
    TITLE=":construction_worker: *WorkLog* updated!" \
    HEADING=":construction_worker: The *Worklog* has been updated!" \
    DETAILS="$details" \
    INCLUDE_BRANCH="$include_branch" \
    COMMIT_MESSAGE="$message" \
    REPOSITORY="musimap/example" \
    ACTOR="example-user" \
    REF_NAME="main" \
    bash "$BUILD_SCRIPT" >"$out_dir/stdout" 2>"$out_dir/stderr"; then
    echo "FAIL [$name]: build step exited non-zero: $(cat "$out_dir/stderr")"
    return 1
  fi

  local payload
  payload="$(sed -n 's/^path=//p' "$out_dir/github_output")"
  if [ ! -s "$payload" ]; then
    echo "FAIL [$name]: no payload path in GITHUB_OUTPUT"
    return 1
  fi
  if [ -e "$CANARY" ]; then
    echo "FAIL [$name]: content of the commit message was executed"
    return 1
  fi
  # Same parser as slackapi/slack-github-action for *.json payload files.
  if ! node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$payload"; then
    echo "FAIL [$name]: payload is not valid JSON"
    return 1
  fi

  # Expected text, computed independently of payload.jq for short messages.
  local expected_message
  expected_message="$(MSG="$message" node -e '
    let m = process.env.MSG.replace(/\s+$/, "");
    m = m === "" ? "_(no commit message)_"
      : m.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
    process.stdout.write(m);')"

  MSG="$expected_message" DETAILS="$details" BRANCH_ON="$include_branch" node -e '
    const p = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const fail = (why) => { console.log("FAIL [" + process.argv[2] + "]: " + why); process.exit(1); };
    const keys = Object.keys(p).sort().join(",");
    if (keys !== "blocks,text") fail("unexpected top-level keys " + keys);
    if (p.text !== ":construction_worker: *WorkLog* updated!") fail("fallback text changed");
    if (!Array.isArray(p.blocks) || p.blocks.length !== 1) fail("expected exactly one block");
    const b = p.blocks[0];
    if (b.type !== "section" || b.text.type !== "mrkdwn") fail("unexpected block type");
    const t = b.text.text;
    if (t.length > 3000) fail("section text is " + t.length + " UTF-16 units (> 3000)");
    const head = ":construction_worker: The *Worklog* has been updated!\n*Commit Message:* ";
    let tail = "\n\n" + (process.env.DETAILS ? process.env.DETAILS + "\n" : "") + "*Repository:* musimap/example";
    if (process.env.BRANCH_ON === "true") tail += "\n*Branch:* main";
    tail += "\n*Pushed by:* example-user";
    if (!t.startsWith(head)) fail("heading line changed");
    if (!t.endsWith(tail)) fail("trailing lines changed: " + JSON.stringify(t.slice(-200)));
    const got = t.slice(head.length, t.length - tail.length);
    const want = process.env.MSG;
    if (want.length + head.length + tail.length <= 3000) {
      if (got !== want) fail("commit message altered: " + JSON.stringify(got.slice(0, 200)));
    } else {
      if (!got.endsWith("…")) fail("long message not marked as truncated");
      if (!want.startsWith(got.slice(0, -1))) fail("truncated message is not a prefix of the original");
      if (/&[a-z]{0,3}$/.test(got.slice(0, -1))) fail("truncation left a partial escape sequence");
      if (/[\ud800-\udbff]$/.test(got.slice(0, -1))) fail("truncation split a surrogate pair");
    }
    for (const bad of ["<!channel>", "<@U123>", "<https://"]) {
      if (t.includes(bad)) fail("unescaped Slack control sequence " + bad);
    }
  ' "$payload" "$name" || return 1
  return 0
}

while IFS= read -r -d '' name && IFS= read -r -d '' message; do
  for variant in plain front-wip; do
    cases=$((cases + 1))
    if [ "$variant" = "plain" ]; then
      run_case "$name" "$message" "" "false" || failures=$((failures + 1))
    else
      run_case "$name" "$message" "*Tag:* dev-latest" "true" || failures=$((failures + 1))
    fi
  done
done < <(build_cases)

if [ "$failures" -ne 0 ]; then
  echo "$failures of $cases cases failed" >&2
  exit 1
fi
echo "OK: $cases payload cases valid (JSON, structure, text, no execution, length limit)"
