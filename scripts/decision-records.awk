# TrailMQ — what the broker's decision records say about one attempt.
# Used by scripts/verify.sh:
#
#   awk -v cid=<client id> -v user=<user> -v topic=<topic> \
#       -v notbefore=<YYYY-MM-DDTHH:MM:SS, UTC> -f decision-records.awk
#
# Standard input is the answer of GET /api/v1/audit/messages?clientId=<id>.
# The output is one line, "state<US>explanation<US>record<US>reason", where
# <US> is the unit separator: it keeps empty fields apart, which a tab would
# not. The state is one of
#
#   denied        exactly one refusal carries the client id and names the
#                 user, the action "publish" and the exact topic, not dated
#                 before the attempt
#   accepted      the publish is on record as allowed
#   none          nothing is recorded under the client id
#   several       more than one refusal carries the client id
#   contradicted  a refusal carries the client id and describes another
#                 user, action, topic or time
#   unreadable    the answer could not be read as a list of records
#
# The answer is read as JSON, not searched for text: a key counts only where
# it stands in a record itself, never inside a nested value or a string. What
# this reader cannot follow is "unreadable", never "denied". It does not
# decode \u escapes above U+007F; an answer that uses one is unreadable here.
#
# internal/verification/records.go applies the same rules for the launcher,
# and .github/scripts/proof-records.tsv holds both to the same answers.
#
# POSIX awk only. Run it under LC_ALL=C, so a character is a byte.

function answer(state, why, line, reason) {
  printf "%s\037%s\037%s\037%s\n", state, why, line, reason
  exit
}

function fail(kind) {
  if (problem == "") problem = kind
  return 0
}

function ws(   c) {
  while (pos <= total) {
    c = substr(body, pos, 1)
    if (c != " " && c != "\t" && c != "\n" && c != "\r") return
    pos++
  }
}

function hex4(h,   i, n, d) {
  n = 0
  for (i = 1; i <= 4; i++) {
    d = index("0123456789abcdef", substr(h, i, 1))
    if (d == 0 || length(h) != 4) return -1
    n = n * 16 + d - 1
  }
  return n
}

# string: the character at pos opens a string. Leaves its text in str, and
# sets str_ctl when the text holds a control character.
function string(   out, c, e, code) {
  out = ""; str_ctl = 0; pos++
  while (pos <= total) {
    c = substr(body, pos, 1)
    if (c == "\"") { pos++; str = out; return 1 }
    if (c == "\\") {
      e = substr(body, pos + 1, 1)
      if (e == "\"" || e == "\\" || e == "/") { out = out e; pos += 2; continue }
      if (e == "b" || e == "f" || e == "n" || e == "r" || e == "t") {
        str_ctl = 1; out = out " "; pos += 2; continue
      }
      if (e == "u") {
        code = hex4(tolower(substr(body, pos + 2, 4)))
        if (code < 0 || code > 127) return fail("form")
        if (code < 32 || code == 127) { str_ctl = 1; out = out " " }
        else out = out sprintf("%c", code)
        pos += 6; continue
      }
      return fail("form")
    }
    if (index(CONTROLS, c) > 0) return fail("form")
    if (c == "\177") str_ctl = 1
    out = out c; pos++
  }
  return fail("form")
}

# literal: a number, true, false or null. Sets lit_null for null.
function literal(   start, c, lit) {
  start = pos
  while (pos <= total) {
    c = substr(body, pos, 1)
    if (c == "," || c == "]" || c == "}" || c == " " || c == "\t" || c == "\n" || c == "\r") break
    pos++
  }
  lit = substr(body, start, pos - start)
  lit_null = (lit == "null")
  if (lit == "true" || lit == "false" || lit == "null") return 1
  if (lit ~ /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?$/) return 1
  return fail("form")
}

# skip: any value, read and discarded. depth counts the open containers.
function skip(depth,   c) {
  ws(); c = substr(body, pos, 1)
  if (c == "\"") return string()
  if (c == "{") {
    if (depth > 32) return fail("form")
    pos++; ws()
    if (substr(body, pos, 1) == "}") { pos++; return 1 }
    while (1) {
      ws()
      if (substr(body, pos, 1) != "\"") return fail("form")
      if (!string()) return 0
      ws()
      if (substr(body, pos, 1) != ":") return fail("form")
      pos++
      if (!skip(depth + 1)) return 0
      ws(); c = substr(body, pos, 1); pos++
      if (c == ",") continue
      if (c == "}") return 1
      return fail("form")
    }
  }
  if (c == "[") {
    if (depth > 32) return fail("form")
    pos++; ws()
    if (substr(body, pos, 1) == "]") { pos++; return 1 }
    while (1) {
      if (!skip(depth + 1)) return 0
      ws(); c = substr(body, pos, 1); pos++
      if (c == ",") continue
      if (c == "]") return 1
      return fail("form")
    }
  }
  return literal()
}

# record: one object of the list. Only its own keys are kept; a nested value
# is skipped, so a key inside it cannot pass for the record's.
function record(   c, key) {
  n++; pos++; ws()
  if (substr(body, pos, 1) == "}") { pos++; return 1 }
  while (1) {
    ws()
    if (substr(body, pos, 1) != "\"") return fail("form")
    if (!string()) return 0
    key = str
    # A key given twice has no single value.
    if ((n, key) in seen) return fail("form")
    seen[n, key] = 1
    ws()
    if (substr(body, pos, 1) != ":") return fail("form")
    pos++; ws()
    c = substr(body, pos, 1)
    if (c == "\"") {
      if (!string()) return 0
      if (key in needed) {
        if (str_ctl) return fail("form")
        val[n, key] = str
      }
    } else if (c == "{" || c == "[") {
      if (key in needed) return fail("form")
      if (!skip(1)) return 0
    } else {
      if (!literal()) return 0
      # null stands for "not given"; any other non-text value is not a value
      # this check can compare.
      if ((key in needed) && !lit_null) return fail("form")
    }
    ws(); c = substr(body, pos, 1); pos++
    if (c == ",") continue
    if (c == "}") return 1
    return fail("form")
  }
}

function list(   c) {
  ws()
  if (substr(body, pos, 1) != "[") return fail("list")
  pos++; ws()
  if (substr(body, pos, 1) == "]") { pos++; return 1 }
  while (1) {
    ws()
    if (substr(body, pos, 1) != "{") return fail("form")
    if (!record()) return 0
    ws(); c = substr(body, pos, 1); pos++
    if (c == ",") continue
    if (c == "]") return 1
    return fail("form")
  }
}

function document(   c, key, listed) {
  listed = 0; pos++; ws()
  if (substr(body, pos, 1) == "}") pos++
  else while (1) {
    ws()
    if (substr(body, pos, 1) != "\"") return fail("form")
    if (!string()) return 0
    key = str
    ws()
    if (substr(body, pos, 1) != ":") return fail("form")
    pos++
    if (key == "items") {
      if (listed) return fail("form")
      listed = 1
      if (!list()) return 0
    } else if (!skip(1)) return 0
    ws(); c = substr(body, pos, 1); pos++
    if (c == ",") continue
    if (c == "}") break
    return fail("form")
  }
  ws()
  if (pos <= total) return fail("form")
  if (!listed) return fail("list")
  return 1
}

# usable_time: UTC, to the second or finer, and a date that exists.
function usable_time(t,   y, mo, d, days) {
  if (t !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9](\.[0-9]+)?Z$/) return 0
  y = substr(t, 1, 4) + 0; mo = substr(t, 6, 2) + 0; d = substr(t, 9, 2) + 0
  if (mo < 1 || mo > 12 || d < 1) return 0
  if (substr(t, 12, 2) + 0 > 23 || substr(t, 15, 2) + 0 > 59 || substr(t, 18, 2) + 0 > 59) return 0
  days = 31
  if (mo == 4 || mo == 6 || mo == 9 || mo == 11) days = 30
  if (mo == 2) days = (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)) ? 29 : 28
  return d <= days
}

BEGIN {
  for (i = 1; i < 32; i++) CONTROLS = CONTROLS sprintf("%c", i)
  count = split("timestamp clientId topic action user reason deniedAction deniedTopic", names, " ")
  for (i = 1; i <= count; i++) needed[names[i]] = 1

  NO_LIST = "the answer carried no list of records"
  NO_FORM = "the form of the answer was not understood"
}

{ body = body $0 "\n" }

END {
  # Compared as text, whatever they look like.
  cid = cid ""; user = user ""; topic = topic ""; notbefore = notbefore ""

  total = length(body); pos = 1; n = 0; problem = ""
  ws()
  if (substr(body, pos, 1) != "{") answer("unreadable", NO_LIST, "", "")
  if (!document()) answer("unreadable", (problem == "list" ? NO_LIST : NO_FORM), "", "")

  # The server filters by client id already. Filtering again means a server
  # that ignored the filter cannot hand over somebody else's refusal.
  refusals = 0; accepted = 0; found = 0
  for (i = 1; i <= n; i++) {
    if ((val[i, "clientId"] "") != cid) continue
    act = val[i, "action"] ""
    if (act ~ /\.denied$/ || (val[i, "deniedAction"] "") != "") {
      refusals++
      found = i
    } else if ((act == "publish" || act == "value_change") && (val[i, "topic"] "") == topic) {
      # A message the broker took is recorded as "value_change" when its
      # payload differs from the topic's last one, and as "publish" otherwise.
      accepted++
    }
  }

  if (accepted > 0)
    answer("accepted", "the broker recorded the publish from client id " cid " to " topic " as accepted", "", "")
  if (refusals == 0)
    answer("none", "no decision record carries this run's client id " cid "; denials from earlier runs, other users or other topics are not counted", "", "")
  if (refusals > 1)
    answer("several", refusals " refusal records carry this run's client id " cid "; exactly one was expected, so the attempt cannot be attributed", "", "")

  r_user = val[found, "user"] ""; r_action = val[found, "deniedAction"] ""
  r_topic = val[found, "deniedTopic"] ""; r_reason = val[found, "reason"] ""
  r_at = val[found, "timestamp"] ""
  if ((val[found, "action"] "") != "mqtt.publish.denied" || r_action != "publish" || r_topic != topic || r_user != user)
    answer("contradicted", "the refusal recorded for client id " cid " does not match the attempt: it names user \"" r_user "\", action " (r_action == "" ? "?" : r_action) ", topic \"" r_topic "\"", "", "")
  if (!usable_time(r_at))
    answer("unreadable", "the record for client id " cid " carries no usable timestamp", "", "")
  if (substr(r_at, 1, 19) < notbefore)
    answer("contradicted", "the refusal recorded for client id " cid " is dated " r_at ", before this attempt started (" notbefore "Z)", "", "")
  if (r_reason == "")
    answer("unreadable", "the record for client id " cid " carries no reason", "", "")

  answer("denied", "", "DENY client=\"" cid "\" user=\"" r_user "\" action=" r_action " topic=\"" r_topic "\" reason=" r_reason " recorded=" r_at, r_reason)
}
