#!/usr/bin/env bash
# TrailMQ — controls for the shell decision proof (scripts/verify.sh, and the
# guided run scripts/try.sh that presents its result).
#
# The proof is itself a gate, and a gate that is only ever run against a
# working stack proves nothing about what it would do with a broken one. This
# script stages one situation at a time — a broker that refuses, a client that
# cannot connect, a denial that belongs to somebody else — runs the real proof
# against it, and holds the answer to .github/scripts/proof-cases.tsv. The
# launcher's proof is held to the same table by cmd/trailmq/proof_cases_test.go.
#
# Beyond the table it checks, in this order: that the guided run says no more
# than the proof; that two runs share no client id and no record; that every
# pair of "what the client observed" and "what the broker recorded" gives a
# verdict that agrees with the two statements printed beside it; that a
# dockerized client is stopped at the time limit and leaves no container; that
# a client which leaves no trace is not reported as one that never sent; that
# the other checks fail when they should; that the proof ends when the stack
# stops answering; that an interrupted run leaves nothing behind; that the
# reader of the decision records answers a set of crafted API answers as
# .github/scripts/proof-records.tsv says; and that a limit given as something
# other than a number of seconds does not change what the proof does.
#
# Nothing is started, pulled or contacted. docker and the mosquitto clients are
# replaced by .github/scripts/proof-stub.sh, whose answers are shaped after a
# real 3.1.2 stack.
#
# Run it locally exactly as CI does:
#   .github/scripts/proof-controls.sh
#
# To see what another revision of the proof makes of the same cases, point
# PROOF_TREE at a checkout of it; the cases and the stand-ins still come from
# this one:
#   PROOF_TREE=/path/to/other/checkout .github/scripts/proof-controls.sh
#
# Requires: bash, and the POSIX tools the proof itself uses.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPO_ROOT}" || exit 2

CASES="${REPO_ROOT}/.github/scripts/proof-cases.tsv"
STUB="${REPO_ROOT}/.github/scripts/proof-stub.sh"
SOURCE_TREE="${PROOF_TREE:-${REPO_ROOT}}"
RECIPE="recipes/secure-mqtt-core"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Failures are counted in a file, because the controls run in background
# jobs: a counter would stay behind in the job that raised it.
FAILURES="${WORK}/failures"
: >"${FAILURES}"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'; C_DIM=$'\033[2m'; C_BOLD=$'\033[1m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
else
  C_RESET=""; C_DIM=""; C_BOLD=""; C_RED=""; C_GREEN=""
fi

ok()   { printf "%s[PASS]%s %s\n" "${C_GREEN}" "${C_RESET}" "$*"; }
bad()  {
  echo failed >>"${FAILURES}"
  printf "%s[FAIL]%s %s\n" "${C_RED}" "${C_RESET}" "$1"
  [ -n "${2:-}" ] && printf "       %s%s%s\n" "${C_DIM}" "$2" "${C_RESET}"
}

# ---------------------------------------------------------------------------
# The tree under test: the launcher scripts of SOURCE_TREE, with the runtime
# files a first start would have generated. The secrets are placeholders — no
# stack exists that they could open.
# ---------------------------------------------------------------------------
TREE="${WORK}/tree"
mkdir -p "${TREE}/.trailmq" "${TREE}/${RECIPE}/certs" "${TREE}/${RECIPE}/secrets"
cp -p "${SOURCE_TREE}/trailmq" "${TREE}/trailmq"
cp -Rp "${SOURCE_TREE}/scripts" "${TREE}/scripts"
cp -p "${SOURCE_TREE}/release.yaml" "${TREE}/release.yaml"
for f in config.yaml docker-compose.yaml recipe.yaml nginx.conf; do
  cp -p "${SOURCE_TREE}/${RECIPE}/${f}" "${TREE}/${RECIPE}/${f}"
done
echo "secure-mqtt-core" >"${TREE}/.trailmq/active-recipe"
for f in ca_cert.pem server_cert.pem server_key.pem; do
  echo "placeholder, never parsed by the stand-ins" >"${TREE}/${RECIPE}/certs/${f}"
done
echo "Stand-in_admin_1" >"${TREE}/${RECIPE}/secrets/testadmin.pwd"
echo "Stand-in_user_1" >"${TREE}/${RECIPE}/secrets/testuser.pwd"
echo "0000000000000000000000000000000000000000000000000000000000000000" \
  >"${TREE}/${RECIPE}/secrets/jwtsecret.txt"

BIN="${WORK}/bin"
mkdir -p "${BIN}"
for name in docker mosquitto_pub mosquitto_sub; do
  cp -p "${STUB}" "${BIN}/${name}"
  chmod +x "${BIN}/${name}"
done

# For the dockerized client the proof must find docker and no mosquitto
# client at all — not the stand-ins, and not real ones this machine may have.
BIN_DOCKER="${WORK}/bin-docker"
mkdir -p "${BIN_DOCKER}"
cp -p "${STUB}" "${BIN_DOCKER}/docker"
chmod +x "${BIN_DOCKER}/docker"

# path_without_clients -> PATH with every directory that holds a mosquitto
# client replaced by a view of it that lacks the two.
path_without_clients() {
  local dir out="" shadow n=0
  local IFS=:
  for dir in ${PATH}; do
    if [ -e "${dir}/mosquitto_pub" ] || [ -e "${dir}/mosquitto_sub" ]; then
      n=$((n + 1))
      shadow="${WORK}/path-${n}"
      mkdir -p "${shadow}"
      ln -s "${dir}"/* "${shadow}/" 2>/dev/null
      rm -f "${shadow}/mosquitto_pub" "${shadow}/mosquitto_sub"
      dir="${shadow}"
    fi
    out="${out:+${out}:}${dir}"
  done
  printf '%s' "${out}"
}

# ---------------------------------------------------------------------------
# Staging. Each case names what the restricted publish runs into and what is
# already on record before the run starts.
# ---------------------------------------------------------------------------
TOPIC="restricted/ops/config"

# earlier <client> <user> <publish|subscribe> <topic> — a denial that happened
# before this run and is none of its business.
earlier() {
  STUB_STATE="${STATE}" bash "${STUB}" refusal "$@"
}

# The ids are the ones earlier revisions of the proof used, so a revision that
# still matches on user and topic alone meets its own old record here.
earlier_run() { earlier trailmq-verify-sensor testuser publish "${TOPIC}"; }

stage() { # stage <case> -> sets the STUB_… settings; fills ${STATE}
  STUB_CLIENT="cut-off"
  STUB_RECORD="refusal"
  STUB_API="ok"
  STUB_AUTH="ok"
  STUB_ANNOUNCE="once"
  STUB_ALLOWED="delivered"
  STUB_REASON="acl_role_not_in_topic_scope"
  STUB_CHAIN="valid"

  case "$1" in
    healthy) ;;
    healthy-among-other-denials)
      earlier_run
      earlier trailmq-verify-restricted-000000000000 testuser publish "${TOPIC}"
      earlier viewer-panel testviewer publish "${TOPIC}"
      earlier docs-example-client testuser publish "${TOPIC}/x"
      earlier docs-example-client testuser subscribe "${TOPIC}"
      ;;
    healthy-run-repeated)
      # An earlier run on the same stack: its denial is on record, and the
      # broker has already announced itself to the client id it probed with.
      earlier_run
      echo "trailmq-verify-probe" >>"${STATE}/announced"
      ;;
    healthy-without-announcement) STUB_ANNOUNCE="never" ;;
    record-arrives-late) STUB_RECORD="refusal-late" ;;
    api-busy-briefly) STUB_API="busy-twice" ;;
    sign-in-busy-briefly) STUB_AUTH="busy-twice" ;;
    refused-then-silence) STUB_CLIENT="silent" ;;

    unreachable)
      STUB_CLIENT="unreachable"
      STUB_RECORD="none"
      ;;
    unreachable-after-earlier-run)
      earlier_run
      STUB_CLIENT="unreachable"
      STUB_RECORD="none"
      ;;
    tls-error-after-earlier-run)
      earlier_run
      STUB_CLIENT="tls-error"
      STUB_RECORD="none"
      ;;
    unreachable-after-other-user)
      earlier viewer-panel testviewer publish "${TOPIC}"
      STUB_CLIENT="unreachable"
      STUB_RECORD="none"
      ;;
    unreachable-after-subtopic)
      earlier docs-example-client testuser publish "${TOPIC}/x"
      STUB_CLIENT="unreachable"
      STUB_RECORD="none"
      ;;
    unreachable-after-subscribe)
      earlier docs-example-client testuser subscribe "${TOPIC}"
      STUB_CLIENT="unreachable"
      STUB_RECORD="none"
      ;;
    timeout-after-earlier-run)
      earlier_run
      STUB_CLIENT="silent"
      STUB_RECORD="none"
      ;;
    dropped-after-earlier-run)
      earlier_run
      STUB_CLIENT="lost"
      STUB_RECORD="none"
      ;;
    sent-then-silence)
      STUB_CLIENT="silent"
      STUB_RECORD="none"
      ;;
    dropped-and-server-ignores-filter)
      # One denial of the same user and topic, by another client: all a
      # reader that trusted the server's filter would need.
      earlier docs-example-client testuser publish "${TOPIC}"
      STUB_CLIENT="lost"
      STUB_RECORD="none"
      STUB_API="unfiltered"
      ;;

    bad-credentials)
      STUB_CLIENT="bad-credentials"
      STUB_RECORD="none"
      ;;
    accepted)
      STUB_CLIENT="acknowledged"
      STUB_RECORD="accepted"
      ;;
    accepted-record-arrives-late)
      STUB_CLIENT="acknowledged"
      STUB_RECORD="accepted-late"
      ;;
    accepted-acknowledgement-lost)
      STUB_CLIENT="lost"
      STUB_RECORD="accepted"
      ;;
    refused-twice) STUB_RECORD="refusal-twice" ;;
    refused-other-topic) STUB_RECORD="refusal-other-topic" ;;
    refused-other-user) STUB_RECORD="refusal-other-user" ;;
    refused-subscribe-under-run-id) STUB_RECORD="refusal-of-subscribe" ;;
    record-predates-attempt) STUB_RECORD="refusal-predated" ;;
    never-sent-but-recorded) STUB_CLIENT="unreachable" ;;

    api-refuses-lookup) STUB_API="unauthorized" ;;
    api-answers-garbage) STUB_API="garbage" ;;
    sign-in-fails) STUB_AUTH="fail" ;;
    sign-in-stays-busy) STUB_AUTH="busy" ;;
    *) return 1 ;;
  esac
}

# fresh_state <label> -> an empty staged stack and a tree of its own: sets
# STATE, OUT, RESULT, RUN_TREE and RUN_TMP, the directory the run keeps its
# temporary files in.
fresh_state() {
  STATE="${WORK}/state-$1"
  OUT="${WORK}/out-$1"
  RESULT="${WORK}/result-$1"
  RUN_TMP="${WORK}/tmp-$1"
  rm -rf "${RUN_TMP}"
  mkdir -p "${RUN_TMP}"
  # A tree of its own as well: the guided run prepares the tree it starts
  # from, and controls run side by side.
  RUN_TREE="${WORK}/tree-$1"
  rm -rf "${STATE}" "${RUN_TREE}"
  mkdir -p "${STATE}"
  cp -Rp "${TREE}" "${RUN_TREE}"
  : >"${STATE}/records"
  : >"${STATE}/log"
  : >"${STATE}/delivered"
  : >"${STATE}/clients"
}

# Controls run four at a time — a run is mostly waiting — and report in the
# order they were queued.
QUEUED=0
REPORTED=0
queue() { # queue <function> <args…>
  QUEUED=$((QUEUED + 1))
  "$@" >"${WORK}/report-${QUEUED}" 2>&1 &
  if [ $((QUEUED - REPORTED)) -ge 4 ]; then
    report
  fi
}
report() {
  wait
  while [ "${REPORTED}" -lt "${QUEUED}" ]; do
    REPORTED=$((REPORTED + 1))
    cat "${WORK}/report-${REPORTED}"
  done
}

# How a run is started. A control changes these for its own run.
PROOF_PATH="${BIN}:${PATH}"
LIMIT_CLIENT=2
LIMIT_RECORD=4
HANG=6
MQTT_PORT=""

# proof_command <verify|try> — becomes the script, with its output in ${OUT}
# and its result file in ${RESULT}.
proof_command() {
  local script="verify.sh"
  [ "$1" = "try" ] && script="try.sh"
  set -- --result-file "${RESULT}"
  [ "${script}" = "try.sh" ] && set --
  exec env -u TRAILMQ_ROOT -u TRAILMQ_HTTP_PORT -u TRAILMQ_MQTT_TLS_PORT \
    PATH="${PROOF_PATH}" NO_COLOR=1 TRAILMQ_NO_BROWSER=1 TMPDIR="${RUN_TMP}" \
    STUB_STATE="${STATE}" STUB_CLIENT="${STUB_CLIENT}" STUB_RECORD="${STUB_RECORD}" \
    STUB_API="${STUB_API}" STUB_AUTH="${STUB_AUTH}" STUB_ANNOUNCE="${STUB_ANNOUNCE}" \
    STUB_ALLOWED="${STUB_ALLOWED}" STUB_REASON="${STUB_REASON}" STUB_CHAIN="${STUB_CHAIN}" \
    STUB_HANG="${HANG}" \
    TRAILMQ_VERIFY_CLIENT_TIMEOUT="${LIMIT_CLIENT}" TRAILMQ_VERIFY_RECORD_WAIT="${LIMIT_RECORD}" \
    ${MQTT_PORT:+TRAILMQ_MQTT_TLS_PORT="${MQTT_PORT}"} \
    bash "${RUN_TREE}/scripts/${script}" "$@" >"${OUT}" 2>&1
}

# run_proof <verify|try> -> returns the script's exit status.
run_proof() {
  local status
  (proof_command "$1")
  status=$?
  return "${status}"
}

# start_proof <verify|try> -> the script runs beside the control; PROOF_PID is
# the script itself. ended_within <seconds> then waits for it and sets
# PROOF_STATUS; a script that is still running after that time is ended, and
# the answer is no.
start_proof() {
  (proof_command "$1") &
  PROOF_PID=$!
}
ended_within() {
  local tick
  for tick in $(seq 1 $(($1 * 5))); do
    if ! kill -0 "${PROOF_PID}" 2>/dev/null; then
      wait "${PROOF_PID}" 2>/dev/null
      PROOF_STATUS=$?
      return 0
    fi
    sleep 0.2
  done
  : "${tick}"
  kill -KILL "${PROOF_PID}" 2>/dev/null
  wait "${PROOF_PID}" 2>/dev/null
  PROOF_STATUS=$?
  return 1
}

# left_behind -> what a finished run left: client containers, local clients,
# temporary files. Nothing, if the run cleared away after itself.
left_behind() {
  {
    find "${STATE}" -name 'container-*' -o -name 'running-*' -o -name 'volume-*'
    find "${RUN_TMP}" -mindepth 1
  } 2>/dev/null | sed -e "s|^${WORK}/||" | tr '\n' ' '
}

value() { # value <key> [file] -> the result file's value for a key, or nothing
  awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "${2:-${RESULT}}" 2>/dev/null
}

# What the proof says when it claims the whole thing worked. It must appear on
# success and must not appear otherwise, in the proof and in the guided run.
CLAIM_PROOF="blocked the unauthorized action"
CLAIM_GUIDED="Restricted publish was refused"
CLAIM_RECORDED="The refusal was recorded"

# ---------------------------------------------------------------------------
# control <case> <exit> <deny> <deny_recorded> <deny_client> <deny_broker> <says>
# ---------------------------------------------------------------------------
control() {
  local name="$1" want_exit="$2" want_deny="$3" want_recorded="$4"
  local want_client="$5" want_broker="$6" want_says="$7"

  # "a/b": the shell proof must report a, the launcher b.
  want_client="${want_client%%/*}"

  fresh_state "${name}"
  if ! stage "${name}"; then
    bad "${name}: the table names a case this script does not know how to stage"
    return
  fi

  local status
  run_proof verify
  status=$?

  local passed total summary
  passed="$(value checks_passed)"
  total="$(value checks_total)"
  summary="exit ${status}, ${passed:-?}/${total:-?} checks passed"

  if [ "${want_exit}" = "ok" ]; then
    if [ "${status}" -ne 0 ]; then
      bad "${name}: the proof failed a correct stack" \
        "${summary}; $(grep -E -A1 '^\[FAIL\]' "${OUT}" | tr '\n' ' ' | cut -c1-200)"
      return
    fi
    if ! grep -F "${CLAIM_PROOF}" "${OUT}" >/dev/null; then
      bad "${name}: every check passed, but the summary does not say so"
      return
    fi
  else
    if [ "${status}" -eq 0 ]; then
      bad "${name}: the proof reported success" "${summary}"
      return
    fi
    if grep -F "${CLAIM_PROOF}" "${OUT}" >/dev/null; then
      bad "${name}: the run failed, but its summary still claims the denial was enforced" \
        "${summary}"
      return
    fi
  fi

  # The exit status, the counters and the per-check values are one statement
  # made three ways; a wrapper reading any of them has to get the same answer.
  if [ "${status}" -eq 0 ] && [ "${passed}" != "${total}" ]; then
    bad "${name}: exit 0 with ${passed}/${total} checks passed"
    return
  fi
  if [ "${status}" -ne 0 ] && [ "${passed}" = "${total}" ]; then
    bad "${name}: exit ${status} with every check reported as passed"
    return
  fi

  local key want got
  for key in deny deny_recorded deny_client deny_broker; do
    case "${key}" in
      deny) want="${want_deny}" ;;
      deny_recorded) want="${want_recorded}" ;;
      deny_client) want="${want_client}" ;;
      deny_broker) want="${want_broker}" ;;
    esac
    got="$(value "${key}")"
    if [ "${got}" != "${want}" ]; then
      bad "${name}: ${key} is '${got}', expected '${want}'" "${summary}"
      return
    fi
  done

  if ! grep -F -- "${want_says}" "${OUT}" >/dev/null; then
    bad "${name}: right verdict, but not for the stated reason" \
      "expected to read: ${want_says}"
    return
  fi

  # Credentials never belong in the proof's output or its result file.
  if grep -F -e "Stand-in_admin_1" -e "Stand-in_user_1" -e "stub-token" "${OUT}" "${RESULT}" >/dev/null; then
    bad "${name}: the output or the result file carries a credential"
    return
  fi

  ok "${name}: ${summary} — ${want_says}"
}

# ---------------------------------------------------------------------------
# guided <case> <exit> — the same case through './trailmq try', which owns no
# proof of its own and must not say more than the proof established.
# ---------------------------------------------------------------------------
guided() {
  local name="$1" want_exit="$2"

  fresh_state "try-${name}"
  stage "${name}" || return

  local status
  run_proof try
  status=$?

  if [ "${want_exit}" = "ok" ]; then
    if [ "${status}" -ne 0 ]; then
      bad "try, ${name}: the guided run failed a correct stack" "exit ${status}"
    elif ! grep -F "${CLAIM_GUIDED}" "${OUT}" >/dev/null; then
      bad "try, ${name}: the guided run passed without stating the refusal"
    else
      ok "try, ${name}: exit 0 — ${CLAIM_GUIDED}"
    fi
    return
  fi

  if [ "${status}" -eq 0 ]; then
    bad "try, ${name}: the guided run reported success" "exit 0"
  elif grep -F -e "${CLAIM_GUIDED}" -e "${CLAIM_PROOF}" -e "${CLAIM_RECORDED}" \
    -e "refusal you just triggered" "${OUT}" >/dev/null; then
    bad "try, ${name}: the guided run failed, but still states a refusal" "exit ${status}"
  elif grep -F "was NOT refused" "${OUT}" >/dev/null; then
    bad "try, ${name}: the guided run states the publish was accepted, which nothing observed" \
      "exit ${status}"
  else
    ok "try, ${name}: exit ${status} — no refusal is claimed"
  fi
}

# ---------------------------------------------------------------------------
printf "\n%sThe decision proof, case by case%s\n" "${C_BOLD}" "${C_RESET}"
[ "${SOURCE_TREE}" = "${REPO_ROOT}" ] ||
  printf "%sproof taken from %s%s\n" "${C_DIM}" "${SOURCE_TREE}" "${C_RESET}"
# ---------------------------------------------------------------------------
cases=0
while IFS=$'\t' read -r name want_exit want_deny want_recorded want_client want_broker want_says; do
  name="${name%$'\r'}"
  case "${name}" in
    "" | \#*) continue ;;
  esac
  cases=$((cases + 1))
  queue control "${name}" "${want_exit}" "${want_deny}" "${want_recorded}" \
    "${want_client}" "${want_broker}" "${want_says%$'\r'}"
done <"${CASES}"
report

if [ "${cases}" -eq 0 ]; then
  bad "the case table is empty — nothing was controlled" "${CASES}"
fi

# ---------------------------------------------------------------------------
printf "\n%sThe guided run says no more than the proof%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
queue guided healthy ok
queue guided refused-then-silence ok
queue guided unreachable-after-earlier-run failed
queue guided unreachable-after-other-user failed
queue guided dropped-after-earlier-run failed
queue guided accepted failed
queue guided accepted-acknowledgement-lost failed
queue guided never-sent-but-recorded failed
report

# ---------------------------------------------------------------------------
printf "\n%sTwo runs share no client id and no record%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# The attribution rests on a client id that is this run's alone. A proof that
# used the same id twice — a constant one included — would let the first run's
# refusal answer for the second. So: one healthy run, then a second run on the
# same stack whose publish is lost on the way.
two_runs() {
  local first second shared status

  fresh_state "two-runs"
  stage healthy
  run_proof verify
  status=$?
  if [ "${status}" -ne 0 ]; then
    bad "two runs: the first, healthy run failed" "exit ${status}"
    return
  fi
  first="$(sort -u "${STATE}/clients")"
  : >"${STATE}/clients"

  STUB_CLIENT="lost"
  STUB_RECORD="none"
  OUT="${WORK}/out-two-runs-second"
  RESULT="${WORK}/result-two-runs-second"
  run_proof verify
  status=$?
  second="$(sort -u "${STATE}/clients")"

  if [ "${status}" -eq 0 ]; then
    bad "two runs: the second run passed on the first run's refusal" \
      "its own publish was lost and nothing was recorded for it"
    return
  fi
  if [ "$(value deny_broker)" != "none" ]; then
    bad "two runs: the second run was judged on a record that is not its own" \
      "deny_broker is '$(value deny_broker)', expected 'none'"
    return
  fi
  if [ "$(printf '%s\n' "${first}" | grep -c .)" -lt 4 ] ||
    [ "$(printf '%s\n' "${second}" | grep -c .)" -lt 4 ]; then
    bad "two runs: fewer than four client ids were seen in a run" \
      "the control cannot tell whether ids are shared"
    return
  fi
  shared="$(printf '%s\n%s\n' "${first}" "${second}" | sort | uniq -d | tr '\n' ' ')"
  if [ -n "${shared}" ]; then
    bad "two runs: both used the same client id" "${shared}"
    return
  fi
  ok "two runs: no client id in common, and the second is not judged on the first's record"
}
queue two_runs
report

# ---------------------------------------------------------------------------
printf "\n%sEvery pair of observations gives a verdict that agrees with it%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# What the client observed and what the broker recorded are two facts, and any
# pair of them can occur. For each pair the proof prints both facts, a verdict
# sentence and result-file keys, and the guided run prints its own lines; none
# of these may say something the others contradict.
pair_stage() { # pair_stage <client> <broker> -> the STUB_… settings for that pair
  stage healthy
  case "$1" in
    acknowledged) STUB_CLIENT="acknowledged" ;;
    unacknowledged) STUB_CLIENT="cut-off" ;;
    stopped) STUB_CLIENT="silent" ;;
    not_sent) STUB_CLIENT="unreachable" ;;
  esac
  case "$2" in
    denied) STUB_RECORD="refusal" ;;
    accepted) STUB_RECORD="accepted" ;;
    none) STUB_RECORD="none" ;;
    several) STUB_RECORD="refusal-twice" ;;
    contradicted) STUB_RECORD="refusal-other-topic" ;;
    unreadable)
      STUB_RECORD="refusal"
      STUB_API="garbage"
      ;;
  esac
}

pair() { # pair <client> <broker> — both scripts against the staged pair
  pair_stage "$1" "$2"
  fresh_state "pair-$1-$2"
  run_proof verify
  echo "$?" >"${WORK}/status-pair-$1-$2"
  fresh_state "pair-try-$1-$2"
  run_proof try
  echo "$?" >"${WORK}/status-pair-try-$1-$2"
  pair_check "$1" "$2"
}

says() { grep -F -- "$1" "${OUT}" >/dev/null; }

pair_check() { # pair_check <client> <broker>
  local client="$1" broker="$2" name="$1 + $2"
  local status try_status want="fail" detail recorded_detail phrase
  OUT="${WORK}/out-pair-${client}-${broker}"
  RESULT="${WORK}/result-pair-${client}-${broker}"
  status="$(cat "${WORK}/status-pair-${client}-${broker}" 2>/dev/null || echo missing)"
  try_status="$(cat "${WORK}/status-pair-try-${client}-${broker}" 2>/dev/null || echo missing)"

  if [ "$(value deny_client)" != "${client}" ] || [ "$(value deny_broker)" != "${broker}" ]; then
    bad "${name}: the proof reports another pair than the one staged" \
      "deny_client '$(value deny_client)', deny_broker '$(value deny_broker)'"
    return
  fi

  # The one verdict: blocked and recorded only when the broker recorded a
  # refusal under this run's id and the client reported no acknowledgement.
  if [ "${broker}" = "denied" ]; then
    case "${client}" in unacknowledged | stopped) want="pass" ;; esac
  fi
  if [ "$(value deny)" != "${want}" ] || [ "$(value deny_recorded)" != "${want}" ]; then
    bad "${name}: deny is '$(value deny)' and deny_recorded '$(value deny_recorded)', expected both '${want}'"
    return
  fi
  if { [ "${want}" = "pass" ] && [ "${status}" != "0" ]; } ||
    { [ "${want}" = "fail" ] && [ "${status}" = "0" ]; }; then
    bad "${name}: exit status ${status} does not go with the verdict '${want}'"
    return
  fi

  # The two statements name the two facts.
  case "${broker}" in
    denied) phrase="Broker decided:  denied — " ;;
    accepted) phrase="Broker decided:  accepted — " ;;
    none) phrase="Broker decided:  no decision is attributed to this attempt" ;;
    several) phrase="Broker decided:  not attributable — " ;;
    contradicted) phrase="Broker decided:  the records contradict the attempt" ;;
    unreadable) phrase="Broker decided:  unknown — " ;;
  esac
  if ! says "${phrase}"; then
    bad "${name}: the broker's statement does not say '${broker}'" "expected to read: ${phrase}"
    return
  fi
  case "${client}" in
    acknowledged) phrase="Client observed: the broker acknowledged the publish" ;;
    unacknowledged) phrase="Client observed: no acknowledgement" ;;
    stopped) phrase="so whether the PUBLISH was sent is not known" ;;
    not_sent) phrase="Client observed: the publish was never sent" ;;
  esac
  if ! says "${phrase}"; then
    bad "${name}: the client's statement does not say '${client}'" "expected to read: ${phrase}"
    return
  fi

  # The verdict sentence against the two facts.
  detail="$(value deny_detail)"
  recorded_detail="$(value deny_recorded_detail)"
  if [ "${want}" = "pass" ]; then
    if [ -n "${detail}${recorded_detail}" ] || [ -z "$(value deny_record)" ] || [ -z "$(value deny_reason)" ]; then
      bad "${name}: passed, but the result file explains a failure or lacks the record"
      return
    fi
    if ! says "${CLAIM_PROOF}"; then
      bad "${name}: passed, but the summary does not say so"
      return
    fi
  else
    if [ -z "${detail}" ] || [ -z "${recorded_detail}" ]; then
      bad "${name}: failed without saying why"
      return
    fi
    if [ -n "$(value deny_record)$(value deny_reason)" ]; then
      bad "${name}: failed, but the result file still carries a record or a reason as this attempt's"
      return
    fi
    if says "${CLAIM_PROOF}"; then
      bad "${name}: failed, but the summary claims the denial was enforced"
      return
    fi
  fi

  local wrong=""
  case "${client}:${broker}" in
    not_sent:* | *:denied | *:accepted)
      case "${detail}" in *"Not determined"*) wrong="says 'Not determined' although the two facts settle it" ;; esac
      ;;
    *)
      case "${detail}" in
        *"Not determined"*) ;;
        *) wrong="does not say 'Not determined', beside a broker statement of '${broker}'" ;;
      esac
      ;;
  esac
  case "${detail}" in
    *"no broker decision is attributed"*) [ "${broker}" = "none" ] || wrong="says no decision is attributed, beside a broker statement of '${broker}'" ;;
  esac
  case "${detail}" in
    *"was never sent"*) [ "${client}" = "not_sent" ] || wrong="says the publish was never sent, beside a client statement of '${client}'" ;;
  esac
  case "${detail}" in
    *"acknowledged the publish"* | *"received an acknowledgement"*)
      [ "${client}" = "acknowledged" ] || wrong="says the client was acknowledged, beside a client statement of '${client}'"
      ;;
  esac
  # "Accepted" is the broker's word: it is said on a record that says so, and
  # on nothing else — not on an acknowledgement alone.
  case "${detail}" in
    *"it was accepted"*)
      case "${client}:${broker}" in
        acknowledged:accepted | unacknowledged:accepted | stopped:accepted) ;;
        *) wrong="says the publish was accepted, beside a broker statement of '${broker}'" ;;
      esac
      ;;
    *)
      case "${client}:${broker}" in
        unacknowledged:accepted | stopped:accepted | acknowledged:accepted)
          wrong="does not say the publish was accepted, beside a broker statement of 'accepted'"
          ;;
      esac
      ;;
  esac
  # A client that left no trace is not said to have been acknowledged or not:
  # that is not known, and the verdict says so where it speaks of it.
  if [ "${client}" = "stopped" ]; then
    case "${detail} $(grep -F 'Counted as blocked' "${OUT}")" in
      *"no acknowledgement"* | *"not acknowledged"* | *"ended from outside"*)
        wrong="says the client had no acknowledgement, although it left no trace"
        ;;
    esac
    case "${broker}" in
      denied | accepted)
        says "whether it was acknowledged is not known" ||
          wrong="does not say that the acknowledgement is not known"
        ;;
    esac
  fi
  case "${client}:${broker}" in
    acknowledged:denied | not_sent:denied | not_sent:accepted | not_sent:several | not_sent:contradicted)
      case "${detail}" in *"contradict each other"*) ;; *) wrong="does not name the contradiction between the two facts" ;; esac
      ;;
    *)
      case "${detail}" in *"contradict each other"*) wrong="names a contradiction the two facts do not hold" ;; esac
      ;;
  esac
  case "${recorded_detail}" in
    *"No decision record carries"*) [ "${broker}" = "none" ] || wrong="deny_recorded says nothing is on record, beside a broker statement of '${broker}'" ;;
  esac
  case "${recorded_detail}" in
    *"as accepted"*) [ "${broker}" = "accepted" ] || wrong="deny_recorded says 'accepted', beside a broker statement of '${broker}'" ;;
  esac
  if [ -n "${wrong}" ]; then
    bad "${name}: the verdict ${wrong}" "${detail} | ${recorded_detail}"
    return
  fi

  # The guided run, from the same pair.
  OUT="${WORK}/out-pair-try-${client}-${broker}"
  if [ "${want}" = "pass" ]; then
    if [ "${try_status}" != "0" ] || ! says "✓ ${CLAIM_GUIDED}" || ! says "✓ ${CLAIM_RECORDED}" ||
      ! says "refusal you just triggered"; then
      bad "try, ${name}: the proof passed, but the guided run does not show the refusal and its record" \
        "exit ${try_status}"
      return
    fi
  else
    if [ "${try_status}" = "0" ] || says "✓ ${CLAIM_GUIDED}" || says "✓ ${CLAIM_RECORDED}" ||
      says "refusal you just triggered"; then
      bad "try, ${name}: the proof failed, but the guided run shows a refusal or its record" \
        "exit ${try_status}"
      return
    fi
    if ! says "✗ A refusal of the restricted publish was NOT established" ||
      ! says "✗ No refusal record is attributed to this run's attempt"; then
      bad "try, ${name}: the guided run does not mark both lines as not established"
      return
    fi
  fi

  ok "${name}: ${want} — proof and guided run agree with the two statements"
}

CLIENT_STATES="acknowledged unacknowledged stopped not_sent"
BROKER_STATES="denied accepted none several contradicted unreadable"

for client in ${CLIENT_STATES}; do
  for broker in ${BROKER_STATES}; do
    queue pair "${client}" "${broker}"
  done
done
report

# ---------------------------------------------------------------------------
printf "\n%sA dockerized client is stopped at the limit, and leaves nothing%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# Without local mosquitto clients the proof runs them in containers. There the
# client is the container's first process and is not ended by stopping
# `docker run`; the stand-in behaves the same way. Seen on a real Docker
# engine: the proof waited on such a client well past its limit and left the
# container running.
dockerized_healthy() {
  local status left volumes

  PROOF_PATH="${DOCKER_ONLY_PATH}"
  fresh_state "docker-healthy"
  stage healthy
  run_proof verify
  status=$?
  left="$(find "${STATE}" -name 'container-*' | wc -l | tr -d ' ')"
  volumes="$(find "${STATE}" -name 'volume-*' | wc -l | tr -d ' ')"
  if [ "${status}" -ne 0 ]; then
    bad "dockerized client, healthy: the proof failed a correct stack" \
      "exit ${status}; $(grep -E -A1 '^\[FAIL\]' "${OUT}" | tr '\n' ' ' | cut -c1-200)"
  elif ! grep -F "using a dockerized client" "${OUT}" >/dev/null; then
    bad "dockerized client, healthy: the control did not reach the dockerized client"
  elif [ "${left}" -ne 0 ]; then
    bad "dockerized client, healthy: ${left} client container(s) still running after the proof"
  elif [ "${volumes}" -ne 0 ]; then
    bad "dockerized client, healthy: ${volumes} client(s) left their volumes behind"
  else
    ok "dockerized client, healthy: exit 0, no container and no volume left"
  fi
}

dockerized_silent() {
  local status started elapsed left volumes

  PROOF_PATH="${DOCKER_ONLY_PATH}"
  fresh_state "docker-silent"
  stage sent-then-silence
  HANG=40
  started="${SECONDS}"
  run_proof verify
  status=$?
  elapsed=$((SECONDS - started))
  left="$(find "${STATE}" -name 'container-*' | wc -l | tr -d ' ')"
  volumes="$(find "${STATE}" -name 'volume-*' | wc -l | tr -d ' ')"
  if [ "${status}" -eq 0 ]; then
    bad "dockerized client, never answered: the proof reported success"
  elif [ "${elapsed}" -gt 25 ]; then
    bad "dockerized client, never answered: the limit of ${LIMIT_CLIENT}s did not stop the client" \
      "the proof took ${elapsed}s"
  elif [ "${left}" -ne 0 ]; then
    bad "dockerized client, never answered: ${left} client container(s) still running after the proof"
  elif [ "${volumes}" -ne 0 ]; then
    bad "dockerized client, never answered: ${volumes} client(s) left their volumes behind"
  elif [ "$(value deny_client)" != "stopped" ]; then
    bad "dockerized client, never answered: deny_client is '$(value deny_client)', expected 'stopped'"
  else
    ok "dockerized client, never answered: stopped after ${LIMIT_CLIENT}s (the proof took ${elapsed}s), no container and no volume left"
  fi
}
DOCKER_ONLY_PATH="${BIN_DOCKER}:$(path_without_clients)"
queue dockerized_healthy
queue dockerized_silent
report

# ---------------------------------------------------------------------------
printf "\n%sA client that leaves no trace is not one that never sent%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# "Never sent" needs the client's own word. A client that is killed, or whose
# `docker run` loses it, has said nothing — seen on a real stack: the publish
# was sent and refused, the client's wrapper then died, and the proof reported
# "never sent" beside the broker's refusal.
no_trace() { # no_trace <killed|docker-lost> <local|docker>
  local how="$1" mode="$2" name="client $1 ($2)" status record

  for record in refusal none; do
    [ "${mode}" = "docker" ] && PROOF_PATH="${DOCKER_ONLY_PATH}"
    fresh_state "no-trace-${how}-${mode}-${record}"
    stage healthy
    STUB_CLIENT="${how}"
    STUB_RECORD="${record}"
    run_proof verify
    status=$?

    if [ "$(value deny_client)" != "stopped" ]; then
      bad "${name}, record ${record}: deny_client is '$(value deny_client)', expected 'stopped'" \
        "$(grep -F 'Client observed' "${OUT}" | cut -c1-200)"
      return
    fi
    if grep -F -e "never sent" -e "ended from outside" -e "no acknowledgement" "${OUT}" >/dev/null; then
      bad "${name}, record ${record}: the proof states what a client without a trace cannot have told it" \
        "$(grep -F -e 'never sent' -e 'ended from outside' -e 'no acknowledgement' "${OUT}" | head -n 1 | cut -c1-200)"
      return
    fi
    if ! grep -F "whether the PUBLISH was sent is not known" "${OUT}" >/dev/null; then
      bad "${name}, record ${record}: the proof does not say that the PUBLISH is not known to have been sent"
      return
    fi
    if [ "${record}" = "refusal" ]; then
      if [ "${status}" -ne 0 ] || [ "$(value deny)" != "pass" ] ||
        ! grep -F "whether it was acknowledged is not known" "${OUT}" >/dev/null; then
        bad "${name}: the broker's refusal is on record, but the proof does not count it and say what is not known" \
          "exit ${status}, deny '$(value deny)'"
        return
      fi
    elif [ "${status}" -eq 0 ] || ! grep -F "Not determined" "${OUT}" >/dev/null; then
      bad "${name}, nothing on record: the proof does not report 'not determined'" "exit ${status}"
      return
    fi
  done
  ok "${name}: reported as not known — counted on the broker's refusal, not determined without one"
}
queue no_trace killed local
queue no_trace killed docker
queue no_trace docker-lost docker
report

# ---------------------------------------------------------------------------
printf "\n%sThe other checks fail when they should%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
chain_invalid() {
  local status try_status

  fresh_state "chain-invalid"
  stage healthy
  STUB_CHAIN="invalid"
  run_proof verify
  status=$?
  fresh_state "chain-invalid-try"
  run_proof try
  try_status=$?
  if [ "${status}" -eq 0 ] || [ "$(value audit_chain "${WORK}/result-chain-invalid")" != "fail" ]; then
    bad "audit chain not valid: the proof passed it" "exit ${status}"
  elif grep -F "${CLAIM_PROOF}" "${WORK}/out-chain-invalid" >/dev/null; then
    bad "audit chain not valid: the summary still makes its claim"
  elif [ "${try_status}" -eq 0 ] || grep -F "Evidence verified" "${OUT}" >/dev/null ||
    ! grep -F "✗ Audit chain did not validate" "${OUT}" >/dev/null; then
    bad "try, audit chain not valid: the guided run does not say so" "exit ${try_status}"
  else
    ok "audit chain not valid: the check fails, in the proof (exit ${status}) and the guided run (exit ${try_status})"
  fi
}

# The allowed publish is lost, and another client's message arrives on the
# same topic while the proof listens.
foreign_delivery() {
  local status

  fresh_state "foreign-delivery"
  stage healthy
  STUB_ALLOWED="foreign"
  run_proof verify
  status=$?
  if [ "${status}" -eq 0 ] || [ "$(value allow)" != "fail" ]; then
    bad "another client's message: counted as the delivery of this run's publish" \
      "exit ${status}, allow '$(value allow)'"
  else
    ok "another client's message is not counted as the delivery of this run's publish"
  fi
}

# The broker's reason is the record's, whatever it is — here the one 3.1.2
# gives when the role may not perform the action at all.
other_reason() {
  local status reason="acl_role_action_not_permitted"

  fresh_state "other-reason"
  stage healthy
  STUB_REASON="${reason}"
  run_proof verify
  status=$?
  if [ "${status}" -ne 0 ]; then
    bad "another reason on record: the proof failed a correct stack" "exit ${status}"
    return
  fi
  if ! grep -F "Broker decided:  denied — ${reason}" "${OUT}" >/dev/null ||
    [ "$(value deny_reason)" != "${reason}" ] || grep -F "acl_role_not_in_topic_scope" "${OUT}" "${RESULT}" >/dev/null; then
    bad "another reason on record: the proof does not repeat the record's reason" \
      "$(grep -F 'Broker decided' "${OUT}" | cut -c1-200)"
    return
  fi

  fresh_state "other-reason-try"
  run_proof try
  status=$?
  if [ "${status}" -ne 0 ]; then
    bad "try, another reason on record: the guided run failed a correct stack" "exit ${status}"
  elif grep -F "admin-only" "${OUT}" >/dev/null || ! grep -F "the broker's recorded reason: ${reason}" "${OUT}" >/dev/null; then
    bad "try, another reason on record: the guided run explains the refusal with a cause the record does not give"
  else
    ok "another reason on record: proof and guided run repeat it, and the guided run adds no cause of its own"
  fi
}
queue chain_invalid
queue foreign_delivery
queue other_reason
report

# ---------------------------------------------------------------------------
printf "\n%sThe proof ends when the stack stops answering%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# Seen on a real stack: the backend was frozen right after the restricted
# publish, and the proof was still waiting for the API 100 seconds later.
frozen_api() {
  local started elapsed

  fresh_state "frozen-api"
  stage healthy
  STUB_API="frozen"
  started="${SECONDS}"
  start_proof verify
  if ! ended_within 60; then
    bad "API accepts and never answers: the proof was still running after 60s"
    return
  fi
  elapsed=$((SECONDS - started))
  if [ "${PROOF_STATUS}" -eq 0 ] || [ "$(value deny_broker)" != "unreadable" ] || [ "$(value deny)" != "fail" ]; then
    bad "API accepts and never answers: the proof does not report the records as unreadable" \
      "exit ${PROOF_STATUS}, deny_broker '$(value deny_broker)'"
  else
    ok "API accepts and never answers: the proof gave up after ${elapsed}s and reports the records as unreadable"
  fi
}

# The record wait is a time, not a number of lookups: with an API that takes
# two seconds over each answer, the lookups must still end with the wait. Two
# seconds of grace, for the pause between lookups and a loaded machine; a
# proof that counts lookups instead begins its last one nine seconds in.
record_wait_is_time() {
  local status first last

  fresh_state "record-wait-time"
  stage healthy
  STUB_CLIENT="lost"
  STUB_RECORD="none"
  STUB_API="slow"
  run_proof verify
  status=$?
  first="$(head -n 1 "${STATE}/lookup-times" 2>/dev/null)"
  last="$(tail -n 1 "${STATE}/lookup-times" 2>/dev/null)"
  if [ "${status}" -eq 0 ] || [ "$(value deny_broker)" != "none" ]; then
    bad "record wait with a slow API: the proof does not report the missing record" "exit ${status}"
  elif [ -z "${first}" ] || [ "${first}" = "${last}" ]; then
    bad "record wait with a slow API: the record was not looked up again"
  elif [ $((last - first)) -gt $((LIMIT_RECORD + 2)) ]; then
    bad "record wait with a slow API: a lookup began $((last - first))s after the first, with a wait of ${LIMIT_RECORD}s"
  else
    ok "record wait with a slow API: the last lookup began $((last - first))s after the first, within the wait of ${LIMIT_RECORD}s"
  fi
}

# The allowed publish has a limit as well: its client is never answered.
allowed_silent() {
  local status started elapsed left

  PROOF_PATH="${DOCKER_ONLY_PATH}"
  fresh_state "allowed-silent"
  stage healthy
  STUB_ALLOWED="silent"
  HANG=120
  started="${SECONDS}"
  start_proof verify
  if ! ended_within 60; then
    bad "allowed publish never answered: the proof was still running after 60s"
    return
  fi
  status="${PROOF_STATUS}"
  elapsed=$((SECONDS - started))
  left="$(left_behind)"
  if [ "${status}" -eq 0 ] || [ "$(value allow)" != "fail" ]; then
    bad "allowed publish never answered: the proof does not fail the delivery" "exit ${status}"
  elif ! grep -F "had not finished after ${LIMIT_CLIENT}s and was stopped" "${OUT}" >/dev/null; then
    bad "allowed publish never answered: the proof does not say that it stopped the client"
  elif [ -n "${left}" ]; then
    bad "allowed publish never answered: left behind: ${left}"
  else
    ok "allowed publish never answered: its client was stopped after ${LIMIT_CLIENT}s (the proof took ${elapsed}s), nothing left"
  fi
}
queue frozen_api
queue record_wait_is_time
queue allowed_silent
report

# ---------------------------------------------------------------------------
printf "\n%sAn interrupted run leaves nothing behind%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# Seen on a real stack: every interrupt during the restricted publish left a
# process that woke at the time limit, and a file; an interrupt during the
# listener probe or the allowed publish left that client's container running.
# The run is asked to end while the named client is waiting for an answer that
# does not come.
interrupted() { # interrupted <ready|probe|sensor|restricted|creating> <local|docker> <verify|try>
  local phase="$1" mode="$2" script="$3" name="interrupted at the $1 client ($2, $3)"
  local tick seen="" left later client="$1"

  # "ready" is the request before any client: the signal arrives while the
  # run waits for the API's answer.
  if [ "${phase}" = "ready" ]; then
    name="interrupted during the readiness request ($2, $3)"
    seen="yes"
  fi
  # "creating" is the restricted client at the moment `docker run` has asked
  # for its container and the container is not there yet.
  if [ "${phase}" = "creating" ]; then
    name="interrupted while the restricted client's container is being created ($2, $3)"
    client="restricted"
  fi

  [ "${mode}" = "docker" ] && PROOF_PATH="${DOCKER_ONLY_PATH}"
  fresh_state "interrupted-${phase}-${mode}-${script}"
  stage healthy
  case "${phase}" in
    ready) STUB_API="ready-slow" ;;
    probe) STUB_ANNOUNCE="never" ;;
    sensor) STUB_ALLOWED="silent" ;;
    restricted) STUB_CLIENT="silent" ;;
    creating) STUB_CLIENT="creating" ;;
  esac
  HANG=120
  LIMIT_CLIENT=4

  start_proof "${script}"
  for tick in $(seq 1 100); do
    [ -n "${seen}" ] && break
    if grep -q -e "-${client}-" "${STATE}/clients" 2>/dev/null; then
      seen="yes"
      break
    fi
    sleep 0.2
  done
  : "${tick}"
  if [ -z "${seen}" ]; then
    ended_within 1
    bad "${name}: the run never started that client"
    return
  fi
  sleep 1
  kill -TERM "${PROOF_PID}" 2>/dev/null
  if ! ended_within 5; then
    bad "${name}: the run was still going 5s after it was asked to end"
    return
  fi
  left="$(left_behind)"
  # The process that would stop the client at the limit must be gone too: it
  # would leave a file when the limit comes.
  sleep "$((LIMIT_CLIENT + 1))"
  later="$(left_behind)"

  if [ "${PROOF_STATUS}" -eq 0 ]; then
    bad "${name}: the run reported success"
  elif [ -n "${left}" ]; then
    bad "${name}: left behind: ${left}"
  elif [ -n "${later}" ]; then
    bad "${name}: something of the run was still at work after it had ended, and left: ${later}"
  elif grep -F -e "[FAIL]" -e "✗" "${OUT}" >/dev/null || grep -q "$(printf '\tfail')" "${RESULT}" 2>/dev/null; then
    bad "${name}: the run gives a result for a step it did not finish" \
      "$(grep -F -e '[FAIL]' -e '✗' "${OUT}" | head -n 1 | cut -c1-200)"
  elif ! grep -F "Interrupted" "${OUT}" >/dev/null; then
    bad "${name}: the run does not say that it was interrupted"
  else
    ok "${name}: ended with status ${PROOF_STATUS}, nothing left behind, no check reported for the unfinished step"
  fi
}
queue interrupted ready local verify
queue interrupted probe docker verify
queue interrupted sensor docker verify
queue interrupted restricted docker verify
queue interrupted creating docker verify
queue interrupted restricted local verify
queue interrupted restricted docker try
report

# ---------------------------------------------------------------------------
printf "\n%sA local client uses the port the stack publishes%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# .env.example and docs/troubleshooting.md offer TRAILMQ_MQTT_TLS_PORT for a
# machine whose 8883 is taken. Seen on a real stack that was healthy on 18883:
# the proof connected its local clients to 8883 regardless and failed. A
# dockerized client is on the stack's own network and stays on 8883.
published_port() { # published_port <local|docker> <the port its clients must use>
  local mode="$1" want="$2" status used

  [ "${mode}" = "docker" ] && PROOF_PATH="${DOCKER_ONLY_PATH}"
  fresh_state "port-${mode}"
  stage healthy
  MQTT_PORT=18883
  run_proof verify
  status=$?
  used="$(sort -u "${STATE}/ports" 2>/dev/null | tr '\n' ' ')"
  if [ "${status}" -ne 0 ]; then
    bad "published port 18883, ${mode} client: the proof failed a correct stack" "exit ${status}"
  elif [ "${used}" != "${want} " ]; then
    bad "published port 18883, ${mode} client: connected to port ${used}instead of ${want}"
  else
    ok "published port 18883, ${mode} client: every client connected to port ${want}"
  fi
}
queue published_port local 18883
queue published_port docker 8883
report

# ---------------------------------------------------------------------------
printf "\n%sThe reader of the decision records%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# Crafted answers of the records API, each with the state the shell proof's
# reader must give it and the state the launcher's must. The two columns
# differ only where the shell reader says "unreadable" for something it does
# not decode; internal/verification/records_test.go checks the other column.
RECORDS_TABLE="${REPO_ROOT}/.github/scripts/proof-records.tsv"
RECORDS_DIR="${REPO_ROOT}/.github/scripts/proof-records"
READER="${TREE}/scripts/decision-records.awk"

read_records() { # read_records <awk command…> < answer -> state
  LC_ALL=C "$@" -v cid="trailmq-verify-restricted-aaaaaaaaaaaa" -v user="testuser" \
    -v topic="${TOPIC}" -v notbefore="2026-12-28T09:00:00" -f "${READER}" 2>/dev/null |
    awk -F'\037' 'NR == 1 { print $1 }'
}

reader_controls() {
  local shape want_shell want_launcher got shapes=0 wrong=0 note

  if [ ! -f "${READER}" ]; then
    bad "decision records: this revision has no reader to hold to the table" "${READER}"
    return
  fi

  # Every awk this machine has; the proof uses whichever is called awk.
  local -a readers=("awk")
  local candidate
  for candidate in gawk mawk original-awk; do
    command -v "${candidate}" >/dev/null 2>&1 && readers+=("${candidate}")
  done

  local reader
  for reader in "${readers[@]}"; do
    shapes=0
    wrong=0
    while IFS=$'\t' read -r shape want_shell want_launcher note; do
      case "${shape}" in "" | \#*) continue ;; esac
      : "${note}"
      shapes=$((shapes + 1))
      if [ ! -f "${RECORDS_DIR}/${shape}.json" ]; then
        bad "decision records: the table names '${shape}', which has no answer file"
        wrong=$((wrong + 1))
        continue
      fi
      if [ "${want_shell}" != "${want_launcher}" ] && [ "${want_shell}" != "unreadable" ]; then
        bad "decision records, ${shape}: the table lets the shell reader say '${want_shell}' where the launcher says '${want_launcher}'" \
          "the only difference allowed is a shell reader that says 'unreadable'"
        wrong=$((wrong + 1))
        continue
      fi
      got="$(read_records "${reader}" <"${RECORDS_DIR}/${shape}.json")"
      if [ "${got}" != "${want_shell}" ]; then
        bad "decision records, ${shape} (${reader}): read as '${got}', expected '${want_shell}'"
        wrong=$((wrong + 1))
      fi
    done <"${RECORDS_TABLE}"
    if [ "${shapes}" -eq 0 ]; then
      bad "decision records: the table is empty — no answer was read" "${RECORDS_TABLE}"
    elif [ "${wrong}" -eq 0 ]; then
      ok "decision records (${reader}): ${shapes} crafted answers read as the table says"
    fi
  done
}
reader_controls

# ---------------------------------------------------------------------------
printf "\n%sA limit that is not a number of seconds%s\n" "${C_BOLD}" "${C_RESET}"
# ---------------------------------------------------------------------------
# TRAILMQ_VERIFY_RECORD_WAIT=0 used to fail a healthy stack with a false
# "sign-in failed", and a client limit that was not a number removed the
# limit. Both now mean the default, and the proof says so once.
limit_record_zero() {
  local status notes

  fresh_state "limit-record-zero"
  stage healthy
  LIMIT_RECORD=0
  run_proof verify
  status=$?
  notes="$(grep -c -F "TRAILMQ_VERIFY_RECORD_WAIT is not a whole number of seconds" "${OUT}")"
  if [ "${status}" -ne 0 ]; then
    bad "record wait '0': the proof failed a correct stack" \
      "exit ${status}; $(grep -E -A1 '^\[FAIL\]' "${OUT}" | tr '\n' ' ' | cut -c1-200)"
  elif [ "${notes}" -ne 1 ]; then
    bad "record wait '0': the proof does not say, once, that it used the default" "said ${notes} times"
  else
    ok "record wait '0': the default is used and said once; the healthy stack passes"
  fi
}

limit_record_text() {
  local status

  fresh_state "limit-record-text"
  stage record-arrives-late
  LIMIT_RECORD="soon"
  run_proof verify
  status=$?
  if [ "${status}" -ne 0 ]; then
    bad "record wait 'soon': the proof failed a correct stack whose record arrives late" "exit ${status}"
  else
    ok "record wait 'soon': the default is used; a record that arrives late is still waited for"
  fi
}

# The default limit is 20 seconds; the client would wait 60.
limit_client_text() {
  local status started elapsed notes

  fresh_state "limit-client-text"
  stage sent-then-silence
  LIMIT_CLIENT="long"
  HANG=60
  started="${SECONDS}"
  run_proof verify
  status=$?
  elapsed=$((SECONDS - started))
  notes="$(grep -c -F "TRAILMQ_VERIFY_CLIENT_TIMEOUT is not a whole number of seconds" "${OUT}")"
  if [ "${status}" -eq 0 ]; then
    bad "client limit 'long': the proof reported success"
  elif [ "${elapsed}" -ge 50 ]; then
    bad "client limit 'long': no limit was applied" "the proof took ${elapsed}s"
  elif [ "$(value deny_client)" != "stopped" ] || ! grep -F "after 20s" "${OUT}" >/dev/null; then
    bad "client limit 'long': the client was not stopped at the default of 20s" \
      "deny_client is '$(value deny_client)'"
  elif [ "${notes}" -ne 1 ]; then
    bad "client limit 'long': the proof does not say, once, that it used the default" "said ${notes} times"
  else
    ok "client limit 'long': the default of 20s is used and said once (the proof took ${elapsed}s)"
  fi
}
queue limit_record_zero
queue limit_record_text
queue limit_client_text
report

FAILED="$(wc -l <"${FAILURES}" | tr -d ' ')"
echo
if [ "${FAILED}" -eq 0 ]; then
  printf "%sAll controls passed.%s\n" "${C_GREEN}" "${C_RESET}"
  exit 0
fi
printf "%s%d control(s) failed.%s\n" "${C_RED}" "${FAILED}" "${C_RESET}"
exit 1
