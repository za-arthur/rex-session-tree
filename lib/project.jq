# Projects Claude Code transcript lines to tiny records. Input: raw lines (jq -R).
# Unknown types, invalid lines and non-objects produce nothing.
def snip: (. // "") | tostring | gsub("[\\s\\p{Cc}]+"; " ") | ltrimstr(" ") | .[0:60];
def ptext:
  if (.message.content | type) == "string" then .message.content
  elif (.message.content | type) == "array" then
    ([.message.content[] | select(type == "object" and .type == "text") | .text] | first // null)
  else null end;
# A real user prompt (not a tool_result fan-out, meta or compact summary).
def is_real:
  .type == "user" and (.isSidechain != true) and (.isMeta != true) and (.isCompactSummary != true)
  and ((.message.content | type) == "string"
       or ((.message.content | type) == "array"
           and ([.message.content[] | select(type == "object" and .type == "tool_result")] | length) == 0));
def is_prompt($t):
  .type == "user" and (.isSidechain != true) and (.isMeta != true)
  and ((.origin.kind // "human") == "human")
  and ($t != null) and ($t | test("^\\s*<(command-|local-command|task-notification|system-reminder)") | not);
(try fromjson catch null)
| select(type == "object")
| . as $r
| ($r.type) as $ty
| if ($ty == "user" or $ty == "assistant" or $ty == "system" or $ty == "attachment") then
    ($r | ptext) as $pt
    | {
        type: $ty, uuid: $r.uuid, parentUuid: $r.parentUuid,
        isSidechain: (if $r.isSidechain == true then true else null end),
        timestamp: $r.timestamp, cwd: $r.cwd, gitBranch: $r.gitBranch,
        forkedFrom: (if ($r.forkedFrom | type) == "object" then $r.forkedFrom else null end),
        isPrompt: (if ($ty == "user" and ($r | is_prompt($pt))) then true else null end),
        snippet: (if ($ty == "user" and ($r | is_prompt($pt))) then ($pt | snip) else null end),
        realPrompt: (if ($r | is_real) then true else null end),
        rsnip: (if ($r | is_real) then (($pt // "") | gsub("<[^>]*>"; " ") | snip) else null end)
      }
  elif $ty == "custom-title" then {type: $ty, customTitle: $r.customTitle}
  elif $ty == "ai-title" then {type: $ty, aiTitle: $r.aiTitle}
  elif $ty == "last-prompt" then {type: $ty, leafUuid: $r.leafUuid, snippet: ($r.lastPrompt | snip)}
  elif $ty == "continued-in" then {type: $ty, continuedInSessionId: $r.continuedInSessionId, timestamp: $r.timestamp}
  elif $ty == "fork-context-ref" then {type: $ty, parentSessionId: $r.parentSessionId, parentLastUuid: $r.parentLastUuid}
  else empty end
| with_entries(select(.value != null))
