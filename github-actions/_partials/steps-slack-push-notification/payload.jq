# Builds the Slack incoming-webhook payload for a push notification.
#
# Every value arrives as a jq string argument (--arg); nothing is evaluated
# by a shell or by GitHub Actions, and jq serialises the result, so commit
# messages of any content produce valid JSON.
#
# Arguments: title, heading, details, message, repository, actor, branch
# (details, message and branch may be empty).
#
# Message layout (unchanged from the former inline YAML payloads):
#   <heading>
#   *Commit Message:* <message>
#
#   [<details>]
#   *Repository:* <repository>
#   [*Branch:* <branch>]
#   *Pushed by:* <actor>

# Slack mrkdwn requires &, < and > to be escaped in text. Escaping them in
# untrusted values also stops a commit message from producing links or
# mentions such as <!channel>. heading and details are caller-authored
# mrkdwn and are left as is.
def escape_mrkdwn: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");

# Slack limits a section text to 3000 characters, counted in UTF-16 code
# units (characters outside the BMP, such as most emoji, count twice).
def units: if . > 65535 then 2 else 1 end;
def utf16_length: explode | map(units) | add // 0;
def truncate_utf16($max):
  if utf16_length <= $max then .
  else
    explode
    | reduce .[] as $c ({out: [], n: 0, full: false};
        if .full then .
        elif .n + ($c | units) <= $max then .out += [$c] | .n += ($c | units)
        else .full = true
        end)
    | .out
    | implode
  end;

def section_limit: 3000;

($heading + "\n*Commit Message:* ") as $prefix
| ("\n\n"
   + (if $details == "" then "" else $details + "\n" end)
   + "*Repository:* " + ($repository | escape_mrkdwn)
   + (if $branch == "" then "" else "\n*Branch:* " + ($branch | escape_mrkdwn) end)
   + "\n*Pushed by:* " + ($actor | escape_mrkdwn)) as $suffix
| (section_limit - ($prefix | utf16_length) - ($suffix | utf16_length)) as $budget
| ($message | sub("\\s+$"; "")) as $trimmed
| (if $trimmed == "" then "_(no commit message)_"
   else ($trimmed | escape_mrkdwn)
   end) as $escaped
| (if ($escaped | utf16_length) <= $budget then $escaped
   else
     # Keep the start of the message and mark the cut; never leave half
     # of an escape sequence (&amp; &lt; &gt;) at the end.
     ($escaped | truncate_utf16([$budget - 1, 0] | max) | sub("&[a-z]{0,3}$"; "")) + "…"
   end) as $commit
| {
    text: $title,
    blocks: [
      {
        type: "section",
        text: { type: "mrkdwn", text: ($prefix + $commit + $suffix) }
      }
    ]
  }
