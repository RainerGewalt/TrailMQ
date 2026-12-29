#!/usr/bin/env bash
# TrailMQ — decision proof against the running local stack.
# Invoked by: ./trailmq verify   (./trailmq proof is an alias)
#
# Runs a fixed set of PASS/FAIL checks that prove the product claim, not
# just that containers are up: an authorized publish is delivered, a
# constrained one is blocked, the denial is a decision the broker recorded
# for this run's attempt, and the system/action audit chain is still intact.
# Exits non-zero if any check fails or cannot be determined, so it doubles as
# a smoke gate.
#
# Dependencies: docker, plus either local mosquitto clients or none (falls
# back to a dockerized client). No curl/jq needed — the API is reached
# through `docker exec … wget`, and its answers are read with grep and awk
# (scripts/decision-records.awk reads the decision records).
#
# A limit of this proof, by design of what 3.1.2 offers: the denial is
# attributed by a client id this script chooses for the run. The broker does
# not issue it. Someone who learns the id and the user's password while a run
# is in progress — both are arguments of the client the run starts — and
# publishes under them can produce the record this check accepts, even if the
# proof's own publish was lost on the way.

set -uo pipefail

TRAILMQ_ROOT="${TRAILMQ_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
export TRAILMQ_ROOT
# shellcheck source=common.sh
source "${TRAILMQ_ROOT}/scripts/common.sh"

# Optional machine-readable sink. './trailmq try' presents these same checks in
# product language, and it reads them from here rather than parsing the human
# output above — so there is exactly one implementation of the proof, and
# rewording a label can never silently break the guided run.
#
# Format: one "key<TAB>value" line per check or fact.
#
# The contract is deliberately small, and only these keys are part of it. Each
# carries "pass" or "fail":
#
#   ready          the backend answered /ready
#   tls_listener   the MQTT TLS listener accepted an authenticated client
#   allow          an authorized publish reached the subscriber
#   deny           an unauthorized publish was blocked: the broker's record
#                  says it refused this very attempt, and the client reported
#                  no acknowledgement
#   deny_recorded  the broker's decision record names this run's attempt —
#                  its client id, user, action and exact topic. It passes
#                  together with deny or not at all: a record the client's own
#                  observation contradicts is not attributed
#   api_auth       the REST API issued a token
#   audit_chain    the system/action audit chain validated
#
# One key is emitted only on failure, because it guards a precondition rather
# than proving a claim — absence means "did not apply", never "passed":
#
#   client         a usable MQTT client could not be arranged
#
# "fail" on deny or deny_recorded covers "refused wrongly" and "could not be
# determined" alike: a wrapper must treat both as not proven.
#
# Everything below is informational. It is written for humans reading a guided
# run and must not be parsed or asserted on — the audit chain's entry count is
# a moving number, and the wording of an explanation may change:
#
#   audit_chain_entries, checks_passed, checks_total
#   deny_client_id        the client id drawn for this run's restricted publish
#   deny_client           what the client observed: acknowledged,
#                         unacknowledged, not_sent, or stopped (the client
#                         left no trace — it was stopped at the time limit,
#                         or ended without a word of its own — so whether it
#                         sent the publish, and whether it was acknowledged,
#                         is not known)
#   deny_broker           what the broker's records say about this attempt:
#                         denied, accepted, none, several, contradicted or
#                         unreadable
#   deny_reason           the broker's reason, when it recorded a refusal
#   deny_record           that record, on one line
#   deny_detail           why deny did not pass
#   deny_recorded_detail  why deny_recorded did not pass
#
# Two limits bound the proof, in whole seconds from 1 to 3600. The defaults
# suit a real stack; the controls shorten them. `trailmq verify` reads the
# same two with the same defaults. A value that is not such a number is
# ignored with a note on stderr.
#
#   TRAILMQ_VERIFY_CLIENT_TIMEOUT  how long a publish may take, from
#                                  connecting to its acknowledgement, before
#                                  its client is stopped (default 20). It
#                                  bounds the restricted publish and the
#                                  allowed one; the listener probe is given
#                                  this long on top of its own 8 seconds.
#   TRAILMQ_VERIFY_RECORD_WAIT     for how long the broker's record of the
#                                  restricted publish is looked up, a second
#                                  apart, and for how long a sign-in the API
#                                  turns away as "too many requests" is tried
#                                  again (default 10). A request that is
#                                  under way when the time is up is still
#                                  waited for.
#
# A request the API accepts and does not answer is given up after 20 seconds,
# the limit `trailmq verify` gives its own requests.
RESULT_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --result-file)
      RESULT_FILE="${2:-}"
      shift 2 || shift
      ;;
    *)
      shift
      ;;
  esac
done
if [ -n "${RESULT_FILE}" ]; then
  : >"${RESULT_FILE}"
fi

emit_result() {
  [ -n "${RESULT_FILE}" ] || return 0
  printf '%s\t%s\n' "$1" "$2" >>"${RESULT_FILE}"
}

# seconds_from_env <name> <default> — a whole number of seconds from 1 to
# 3600. Unset or empty means the default. Anything else that is not such a
# number means the default too, and says so once: a limit that silently
# became "none" or "zero" would change what the proof can observe.
seconds_from_env() {
  local name="$1" fallback="$2" value
  value="${!name:-}"
  case "${value}" in
    "")
      printf '%s' "${fallback}"
      return 0
      ;;
    *[!0-9]* | ?????*) ;;
    *)
      value="$((10#${value}))"
      if [ "${value}" -ge 1 ] && [ "${value}" -le 3600 ]; then
        printf '%s' "${value}"
        return 0
      fi
      ;;
  esac
  printf '%s is not a whole number of seconds from 1 to 3600; using the default, %s.\n' \
    "${name}" "${fallback}" >&2
  printf '%s' "${fallback}"
}
client_limit="$(seconds_from_env TRAILMQ_VERIFY_CLIENT_TIMEOUT 20)"
record_wait="$(seconds_from_env TRAILMQ_VERIFY_RECORD_WAIT 10)"
api_limit=20

# Ctrl-C or a request to end: the run stops here, with the status a shell
# gives that signal. Nothing is concluded from a proof that did not finish, so
# no check is reported for the step it was in.
interrupted() {
  trap '' INT TERM
  printf '\n%s\n' "Interrupted — the proof did not finish, and nothing is concluded from it." >&2
  exit "$1"
}
trap 'interrupted 130' INT
trap 'interrupted 143' TERM

require_active_recipe
check_docker || exit 1

recipe_dir="${TRAILMQ_ROOT}/recipes/${ACTIVE_RECIPE}"
ca_file="${recipe_dir}/certs/ca_cert.pem"

CHECKS_TOTAL=0
CHECKS_PASSED=0

record_pass() {
  CHECKS_TOTAL=$((CHECKS_TOTAL + 1))
  CHECKS_PASSED=$((CHECKS_PASSED + 1))
  emit_result "$1" "pass"
  printf "${C_GREEN}[PASS]${C_RESET} %s\n" "$2"
}

record_fail() {
  CHECKS_TOTAL=$((CHECKS_TOTAL + 1))
  emit_result "$1" "fail"
  printf "${C_RED}[FAIL]${C_RESET} %s\n" "$2"
  if [ -n "${3:-}" ]; then
    printf "       ${C_DIM}%s${C_RESET}\n" "$3"
  fi
}

finish() {
  emit_result checks_passed "${CHECKS_PASSED}"
  emit_result checks_total "${CHECKS_TOTAL}"
  echo
  printf "%s/%s checks passed\n" "${CHECKS_PASSED}" "${CHECKS_TOTAL}"
  if [ "${CHECKS_PASSED}" -eq "${CHECKS_TOTAL}" ] && [ "${CHECKS_TOTAL}" -gt 0 ]; then
    exit 0
  fi
  echo
  log_info "Something failed? Run ${C_GREEN}./trailmq doctor${C_RESET} and ${C_GREEN}./trailmq logs backend${C_RESET}."
  exit 1
}

cat <<EOF

${C_BOLD}TrailMQ decision proof${C_RESET}
${C_DIM}Not just "is it running" — does it decide, enforce and record?${C_RESET}

EOF

# ------------------------------------------------------------------
# Preconditions
# ------------------------------------------------------------------
if ! docker container inspect trailmq-backend >/dev/null 2>&1 ||
  [ "$(docker container inspect -f '{{.State.Running}}' trailmq-backend 2>/dev/null)" != "true" ]; then
  record_fail ready "Runtime ready" "Backend container not running — start it with './trailmq start'"
  finish
fi

admin_pw_file="${recipe_dir}/secrets/testadmin.pwd"
user_pw_file="${recipe_dir}/secrets/testuser.pwd"
for f in "${admin_pw_file}" "${user_pw_file}" "${ca_file}"; do
  if [ ! -s "$f" ]; then
    record_fail ready "Runtime ready" "Missing $f — run './trailmq start' first"
    finish
  fi
done
ADMIN_PW="$(cat "${admin_pw_file}")"
USER_PW="$(cat "${user_pw_file}")"

# backend_wget <wget arguments…> — one request to the REST API, made inside the
# backend's container because its port is not published. Without a limit of
# its own wget waits for as long as the API keeps the connection open.
backend_wget() {
  docker exec trailmq-backend wget -T "${api_limit}" "$@"
}

ready=false
ready_until=$((SECONDS + 30))
while :; do
  # In a subshell: a redirection on the function itself would also take what
  # the handlers above write when a signal arrives during the request.
  if (backend_wget -qO- http://localhost:8443/ready >/dev/null 2>&1); then
    ready=true
    break
  fi
  [ "${SECONDS}" -lt "${ready_until}" ] || break
  sleep 1
done
if $ready; then
  record_pass ready "Runtime ready"
else
  record_fail ready "Runtime ready" "Backend never reported ready"
  finish
fi

# ------------------------------------------------------------------
# Client tooling: local mosquitto clients, or a dockerized fallback
# ------------------------------------------------------------------
use_docker_client=false
if ! command -v mosquitto_pub >/dev/null 2>&1 || ! command -v mosquitto_sub >/dev/null 2>&1; then
  use_docker_client=true
  stack_net="$(docker container inspect trailmq-backend \
    -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' 2>/dev/null)"
  if [ -z "${stack_net}" ]; then
    record_fail client "MQTT client available" "Could not determine the stack's Docker network"
    finish
  fi
  log_info "${C_DIM}mosquitto clients not installed locally — using a dockerized client.${C_RESET}"
fi

mqtt_host() { $use_docker_client && printf 'backend' || printf 'localhost'; }
# A local client reaches the listener on the port the stack publishes, which
# TRAILMQ_MQTT_TLS_PORT can move. A dockerized client is on the stack's own
# network, where the listener is on 8883 whatever is published.
mqtt_port() { $use_docker_client && printf '8883' || printf '%s' "${TRAILMQ_MQTT_TLS_PORT}"; }
mqtt_ca() { $use_docker_client && printf '/verify-certs/ca_cert.pem' || printf '%s' "${ca_file}"; }

# client_id_of <args…> — the value given with -i. Every client of the proof
# has one, and a dockerized client's container is named after it.
client_id_of() {
  local prev="" arg
  for arg in "$@"; do
    if [ "${prev}" = "-i" ]; then
      printf '%s' "${arg}"
      return 0
    fi
    prev="${arg}"
  done
  return 1
}

# mq_exec <pub|sub> <args…> — one client, replacing the calling subshell. A
# local client started as '( mq_exec … ) &' is then one process, so stopping
# it stops the client itself rather than a shell that leaves it running.
mq_exec() {
  local tool="mosquitto_$1"
  shift
  if $use_docker_client; then
    exec docker run --rm --name "$(client_id_of "$@")" --network "${stack_net}" \
      -v "${recipe_dir}/certs:/verify-certs:ro" \
      eclipse-mosquitto:2 "${tool}" "$@"
  else
    exec "${tool}" "$@"
  fi
}

# stop_client_container <client id…> — ends dockerized clients. Stopping
# `docker run` is not enough there: it passes the signal on, the client is the
# container's first process, and such a process is not ended by a signal it
# has no handler for. `docker run` then keeps waiting for a client that keeps
# running. Removing the container ends both. The image declares volumes: they
# go with the container that `docker run --rm` removes itself, and here only
# with -v.
stop_client_container() {
  if $use_docker_client && [ $# -gt 0 ]; then
    docker rm -f -v "$@" >/dev/null 2>&1
  fi
  return 0
}

# ------------------------------------------------------------------
# This run's client ids
# ------------------------------------------------------------------
# Every client id carries a value drawn for this run only. Two things rest on
# that. A fixed id is taken over by whichever run connects last, so two runs at
# once would disconnect each other. And the broker announces a session to a
# client id once: a second run under the same id receives nothing on
# 'trailmq/#', which is not a listener fault.
run_id="$(od -An -N6 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
case "${run_id}" in
  *[!0-9a-f]* | "") run_id="" ;;
esac
if [ "${#run_id}" -ne 12 ]; then
  run_id="$(printf '%04x%04x%04x' "${RANDOM}" "${RANDOM}" "${RANDOM}")"
fi

probe_id="trailmq-verify-probe-${run_id}"
sub_id="trailmq-verify-dashboard-${run_id}"
sensor_id="trailmq-verify-sensor-${run_id}"
denied_client_id="trailmq-verify-restricted-${run_id}"

sub_out="$(mktemp)"
probe_out="$(mktemp)"
allow_out="$(mktemp)"
attempt_out="$(mktemp)"
api_err="$(mktemp)"
sub_pid=""
client_pid=""
watchdog_pid=""

# Whatever ends the run, nothing of it stays behind: no client, no container
# or volume, no process that would stop one later, no file. One exception is
# known: a client that ends the moment it starts can leave the `sleep` of its
# limit, which does nothing and ends by itself when the limit is over.
cleanup() {
  local under_way=false
  if [ -n "${watchdog_pid}" ]; then
    kill "${watchdog_pid}" 2>/dev/null
    wait "${watchdog_pid}" 2>/dev/null
  fi
  if [ -n "${sub_pid}" ] || [ -n "${client_pid}" ]; then
    under_way=true
  fi
  [ -n "${sub_pid}" ] && kill "${sub_pid}" 2>/dev/null
  [ -n "${client_pid}" ] && kill "${client_pid}" 2>/dev/null
  stop_client_container "${probe_id}" "${sub_id}" "${sensor_id}" "${denied_client_id}"
  # A `docker run` that is ended while the daemon is still creating its
  # container leaves one that shows only afterwards, and that nothing starts
  # or removes. So when a client was under way, its container is removed once
  # more a second later.
  if $under_way && $use_docker_client; then
    sleep 1
    stop_client_container "${probe_id}" "${sub_id}" "${sensor_id}" "${denied_client_id}"
  fi
  rm -f "${sub_out}" "${probe_out}" "${allow_out}" "${attempt_out}" "${api_err}" \
    "${probe_out}.timeout" "${allow_out}.timeout" "${attempt_out}.timeout"
}
trap cleanup EXIT

# run_client <seconds> <output file> <pub|sub> <args…> — runs one client to
# its end, for at most that many seconds, and returns its exit status;
# client_timed_out says whether the limit ended it. The client runs beside the
# script, which waits for it: a signal to the script is then acted on at once
# and not only when the client has finished.
client_timed_out=false
run_client() {
  local limit="$1" out="$2" name status
  shift 2
  name="$(client_id_of "$@")"
  client_timed_out=false
  (mq_exec "$@" >"${out}" 2>&1) &
  client_pid=$!
  (
    sleep "${limit}" &
    sleeper=$!
    trap 'kill "${sleeper}" 2>/dev/null' TERM
    if wait "${sleeper}"; then
      : >"${out}.timeout"
      stop_client_container "${name}"
      kill "${client_pid}" 2>/dev/null
    fi
  ) >/dev/null 2>&1 &
  watchdog_pid=$!
  wait "${client_pid}" 2>/dev/null
  status=$?
  client_pid=""
  kill "${watchdog_pid}" 2>/dev/null
  wait "${watchdog_pid}" 2>/dev/null
  watchdog_pid=""
  if [ -e "${out}.timeout" ]; then
    client_timed_out=true
    rm -f "${out}.timeout"
    # Once more: the container may still have been on its way up when the
    # limit struck.
    stop_client_container "${name}"
  fi
  return "${status}"
}

# ------------------------------------------------------------------
# TLS listener
# ------------------------------------------------------------------
# The claim is that the listener accepts an authenticated client, so the
# evidence is the broker granting the subscription. A message arriving on
# 'trailmq/#' ends the probe early and proves the same thing, but its absence
# does not disprove it: whether the broker has something to say on that topic
# is not a property of the listener.
#
# The probe ends by itself after 8 seconds; the limit around it is for a
# listener that takes the connection and then says nothing.
probe_limit=$((client_limit + 8))
run_client "${probe_limit}" "${probe_out}" sub -h "$(mqtt_host)" -p "$(mqtt_port)" --cafile "$(mqtt_ca)" \
  -u testadmin -P "${ADMIN_PW}" -i "${probe_id}" \
  -t 'trailmq/#' -C 1 -W 8 -d
probe_status=$?

if $client_timed_out; then
  record_fail tls_listener "MQTT TLS listener accepts authenticated clients" \
    "The probe's client had not finished after ${probe_limit}s on port $(mqtt_port) and was stopped"
elif grep -E 'Subscribed \(mid: [0-9]+\): (128|135)' "${probe_out}" >/dev/null; then
  record_fail tls_listener "MQTT TLS listener accepts authenticated clients" \
    "Connected on port $(mqtt_port), but the broker refused the subscription to trailmq/#"
elif [ "${probe_status}" -eq 0 ] || grep -F 'received SUBACK' "${probe_out}" >/dev/null; then
  record_pass tls_listener "MQTT TLS listener accepts authenticated clients"
else
  record_fail tls_listener "MQTT TLS listener accepts authenticated clients" \
    "TLS connect or authentication failed on port $(mqtt_port)"
fi

# ------------------------------------------------------------------
# Authorized publish is delivered
# ------------------------------------------------------------------
# The subscriber stays connected until this run's own payload has arrived.
# Stopping at the first message on 'public/#' would let another client's
# publish — a second run, or the evaluator's own — end the wait early and
# report this run's message as lost.
(mq_exec sub -h "$(mqtt_host)" -p "$(mqtt_port)" --cafile "$(mqtt_ca)" \
  -u testadmin -P "${ADMIN_PW}" \
  -i "${sub_id}" \
  -t 'public/#' -T 'trailmq/#' -W 15 -v >"${sub_out}" 2>/dev/null) &
sub_pid=$!
sleep 2

payload="{\"value\":21.4,\"unit\":\"degC\",\"verify\":\"${run_id}\"}"
run_client "${client_limit}" "${allow_out}" pub -h "$(mqtt_host)" -p "$(mqtt_port)" --cafile "$(mqtt_ca)" \
  -u testuser -P "${USER_PW}" \
  -i "${sensor_id}" \
  -t 'public/demo/temperature' -q 1 -m "${payload}" || true
allow_stopped=""
if $client_timed_out; then
  allow_stopped="; the publishing client had not finished after ${client_limit}s and was stopped"
fi

delivered=false
for _ in $(seq 1 13); do
  if grep -qF "${payload}" "${sub_out}"; then
    delivered=true
    break
  fi
  kill -0 "${sub_pid}" 2>/dev/null || break
  sleep 1
done
grep -qF "${payload}" "${sub_out}" && delivered=true
kill "${sub_pid}" 2>/dev/null
stop_client_container "${sub_id}"
wait "${sub_pid}" 2>/dev/null || true
sub_pid=""

if $delivered; then
  record_pass allow "Authorized publish reached the subscriber   ${C_DIM}public/demo/temperature${C_RESET}"
else
  record_fail allow "Authorized publish reached the subscriber" \
    "Nothing arrived on public/demo/temperature${allow_stopped}"
fi

# ------------------------------------------------------------------
# REST API sign-in
# ------------------------------------------------------------------
# Before the denial, because the broker's decision records are read through
# the API and the lookup needs this token.
#
# The API limits request rates per client address, and a second run or an open
# Web UI can use the budget up for a moment; a sign-in turned away for that
# reason is tried again, a second apart, for the time the record is waited
# for. Of a failed sign-in only the status line the API answered with is
# repeated — the request carried the password.
token=""
login_problem=""
login_tries=0
login_until=$((SECONDS + record_wait))
while :; do
  login_tries=$((login_tries + 1))
  if login_resp="$(backend_wget -qO- \
    --header='Content-Type: application/json' \
    --post-data="{\"username\":\"testadmin\",\"password\":\"${ADMIN_PW}\"}" \
    http://localhost:8443/api/v1/auth 2>"${api_err}")"; then
    token="$(printf '%s' "${login_resp}" | grep -o '"token":"[^"]*"' | head -n 1 | cut -d'"' -f4)"
    [ -n "${token}" ] || login_problem="the response carried no token"
    break
  fi
  login_problem="$(sed -n 's/^wget: server returned error: HTTP\/[0-9.]* \([0-9][0-9][0-9][ A-Za-z]*\)$/sign-in as testadmin returned \1/p' "${api_err}" | tail -n 1)"
  case "${login_problem}" in
    *" 429 "*)
      if [ "${SECONDS}" -lt "${login_until}" ]; then
        sleep 1
      else
        login_problem="${login_problem} on each of ${login_tries} tries, a second apart"
        break
      fi
      ;;
    *) break ;;
  esac
done

if [ -n "${token}" ]; then
  record_pass api_auth "REST API authentication issues a token"
else
  record_fail api_auth "REST API authentication issues a token" \
    "${login_problem:-the API did not answer}"
fi

# ------------------------------------------------------------------
# Unauthorized publish is blocked, and the decision is this run's
# ------------------------------------------------------------------
# Two separate facts are collected and reported separately:
#
#   what the client observed   from the client's own protocol trace
#   what the broker decided    from the decision record that carries this
#                              run's client id
#
# Neither is inferred from the other. Over MQTT 3.1.1 a refused QoS 1 publish
# is never answered: the broker closes the connection, which is also what a
# network fault looks like, and a client that cannot connect at all exits
# non-zero just the same. So a failed publish is not a refusal, and the check
# passes only when the broker's own record names this attempt — this client
# id, this user, publish, this exact topic, not dated before the attempt. A
# denial from an earlier run, another user, a neighbouring topic or a
# subscribe is somebody else's decision.
#
# internal/verification/decisions.go answers the same question for the
# launcher. The two are held to one table of cases, .github/scripts/
# proof-cases.tsv, by proof-controls.sh and cmd/trailmq/proof_cases_test.go.
denied_topic="restricted/ops/config"
denied_user="testuser"

# The backend's clock, not this machine's: the record is stamped there, and
# under Docker Desktop the two can be minutes apart.
backend_time() {
  backend_wget -S -qO /dev/null http://localhost:8443/ready 2>&1 |
    awk 'tolower($1) == "date:" {
      m = (index("JanFebMarAprMayJunJulAugSepOctNovDec", $4) + 2) / 3
      if (m >= 1 && m == int(m)) printf "%04d-%02d-%02dT%s\n", $5, m, $3, $6
      exit
    }'
}
attempt_not_before="$(backend_time)"
case "${attempt_not_before}" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) ;;
  *) attempt_not_before="$(date -u '+%Y-%m-%dT%H:%M:%S')" ;;
esac

# --- the attempt ---------------------------------------------------
# Bounded, because a client that never gets an answer waits on; and traced,
# because the exit status alone cannot tell "sent and not acknowledged" from
# "never sent".
#
# The protocol version is stated rather than left to the client's default,
# because the observation depends on it: over MQTT 5 the same refusal arrives
# as a PUBACK carrying a reason code, and mosquitto_pub exits 0 on it.
run_client "${client_limit}" "${attempt_out}" pub -h "$(mqtt_host)" -p "$(mqtt_port)" --cafile "$(mqtt_ca)" \
  -u "${denied_user}" -P "${USER_PW}" \
  -i "${denied_client_id}" -V mqttv311 \
  -t "${denied_topic}" -q 1 -m 'should-not-arrive' -d
attempt_status=$?
attempt_timed_out="${client_timed_out}"

# What the client itself said: its protocol trace, which it writes when it
# ends by itself, and the error it ended on. A line of anything else — of
# `docker run`, say — is not the client's word.
client_lines="$(grep -E "^(Client ${denied_client_id} |Error: |Unable to connect |Connection error: )" "${attempt_out}")"
client_said="$(printf '%s\n' "${client_lines}" | grep -v '^Client ' | head -n 1 | cut -c1-160)"
other_said="$(grep -v -E '^Client |^$' "${attempt_out}" | head -n 1 | cut -c1-160)"

# "Never sent" needs the client's own word for it: the client ended by itself
# — with a status of its own, not a signal's and not `docker run`'s 125 to
# 127 — and what it wrote shows no PUBLISH. A client that is stopped, killed
# or lost leaves no trace behind: mosquitto_pub writes its trace through a
# buffer and loses it. What it did until then is not known — whether it sent
# the PUBLISH, and whether an acknowledgement arrived — and is reported as
# exactly that, "stopped".
if grep -F 'received PUBACK' "${attempt_out}" >/dev/null ||
  { [ "${attempt_status}" -eq 0 ] && ! $attempt_timed_out; }; then
  client_state="acknowledged"
  client_saw="the broker acknowledged the publish"
elif grep -F 'sending PUBLISH' "${attempt_out}" >/dev/null; then
  client_state="unacknowledged"
  if $attempt_timed_out; then
    client_saw="the PUBLISH was sent and no acknowledgement had arrived when the client was stopped after ${client_limit}s"
  else
    client_saw="no acknowledgement; the connection ended after the PUBLISH was sent"
  fi
elif $attempt_timed_out; then
  client_state="stopped"
  client_saw="the client had not finished after ${client_limit}s and was stopped; its trace was lost, so whether the PUBLISH was sent is not known"
elif [ "${attempt_status}" -lt 125 ] && [ -n "${client_lines}" ]; then
  client_state="not_sent"
  client_saw="the publish was never sent: ${client_said:-the client exited with status ${attempt_status} before a PUBLISH}"
else
  client_state="stopped"
  client_saw="the client ended with exit status ${attempt_status}${other_said:+ (${other_said})}; it left no trace, so whether the PUBLISH was sent is not known"
fi

# --- the broker's decision -----------------------------------------
# judge_records reads the API's answer for this run's client id and reports
# one of: denied, accepted, none, several, contradicted, unreadable — as
# "state<US>explanation<US>record<US>reason".
judge_records() {
  LC_ALL=C awk -v cid="${denied_client_id}" -v user="${denied_user}" \
    -v topic="${denied_topic}" -v notbefore="${attempt_not_before}" \
    -f "${TRAILMQ_ROOT}/scripts/decision-records.awk"
}

decision_state="unreadable"
decision_why="the API sign-in failed, so the decision records could not be read"
decision_record=""
decision_reason=""

# The broker writes its record a moment after it has dealt with the publish,
# so the record is looked up again, a second apart, until the record wait is
# over — also when the client was acknowledged or stopped, because the record
# then says which of the two the broker made of it. A publish that was never
# sent cannot have produced a record; it is looked up once, and a record found
# then contradicts the client.
lookup_until=$((SECONDS + record_wait))
[ "${client_state}" = "not_sent" ] && lookup_until="${SECONDS}"

if [ -n "${token}" ]; then
  while :; do
    if records="$(backend_wget -qO- \
      --header="Authorization: Bearer ${token}" \
      "http://localhost:8443/api/v1/audit/messages?clientId=${denied_client_id}&limit=100" \
      2>"${api_err}")"; then
      decision_state=""
      decision_why=""
      IFS=$'\037' read -r decision_state decision_why decision_record decision_reason \
        < <(printf '%s\n' "${records}" | judge_records)
      # A record that is not there yet is worth waiting for; anything else is
      # already an answer.
      [ "${decision_state}" = "none" ] || break
    else
      # Also retried: the API limits request rates per client address, and a
      # second run or an open Web UI can use the budget up for a second.
      decision_state="unreadable"
      decision_why="$(tail -n 1 "${api_err}" | sed -e 's/^wget: //' | cut -c1-160)"
      decision_why="the API did not answer the lookup (${decision_why:-no reason given})"
    fi
    [ "${SECONDS}" -lt "${lookup_until}" ] || break
    sleep 1
  done
fi

# broker_decided is the statement printed for the reader; broker_clause is the
# same fact as part of a sentence.
case "${decision_state}" in
  denied)
    broker_decided="denied — ${decision_reason}"
    broker_clause="the broker recorded a refusal"
    ;;
  accepted)
    broker_decided="accepted — the publish is recorded as allowed"
    broker_clause="the broker recorded the publish as allowed"
    ;;
  none)
    broker_decided="no decision is attributed to this attempt"
    broker_clause="no broker decision is attributed to this attempt"
    ;;
  several)
    broker_decided="not attributable — several records carry this run's client id"
    broker_clause="several refusal records carry this run's client id"
    ;;
  contradicted)
    broker_decided="the records contradict the attempt"
    broker_clause="the refusal recorded under this run's client id does not match the attempt"
    ;;
  *)
    decision_state="unreadable"
    decision_why="${decision_why:-the answer to the lookup could not be evaluated}"
    broker_decided="unknown — the decision records could not be read"
    broker_clause="the broker's decision records could not be read"
    ;;
esac

emit_result deny_client_id "${denied_client_id}"
emit_result deny_client "${client_state}"
emit_result deny_broker "${decision_state}"

# --- the verdicts --------------------------------------------------
# One verdict from the two facts, and the two checks stand or fall with it:
# the publish counts as blocked, and the record as this attempt's, only when
# the broker recorded a refusal under this run's client id and the client
# reported no acknowledgement — it sent the publish and saw none, or it left
# no trace at all. Every other pair is a different outcome, a contradiction or
# not determined, and each says which.
#
# "It was accepted" is said only on a record that says so. An acknowledgement
# the client received is the client's observation; where the records do not
# confirm it, the outcome is not determined.
#
# The sentence is put together from the two facts printed below it;
# proof-controls.sh checks every pair of them against it. DenialResults in
# internal/verification/decisions.go is the same table.
deny_why=""
deny_note=""
recorded_why=""
case "${client_state}:${decision_state}" in
  unacknowledged:denied) ;;
  stopped:denied)
    deny_note="Counted as blocked on the broker's record, which carries this run's client id. The client left no trace, so whether it was acknowledged is not known."
    ;;
  acknowledged:denied)
    deny_why="The client received an acknowledgement, yet a refusal is recorded under this run's client id: the two contradict each other, so the refusal is not attributed to this attempt."
    recorded_why="A refusal is recorded under this run's client id ${denied_client_id}, but the client received an acknowledgement, so the record is not attributed to this attempt."
    ;;
  acknowledged:accepted)
    deny_why="The broker acknowledged the publish to ${denied_topic} from ${denied_user} and recorded it as allowed: it was accepted, not refused."
    ;;
  acknowledged:*)
    deny_why="Not determined: the client received an acknowledgement, but ${broker_clause}, so the records do not confirm that the publish was accepted."
    ;;
  not_sent:none | not_sent:unreadable)
    deny_why="The restricted publish was never sent, so nothing was decided. A client that cannot complete is not a refusal."
    ;;
  not_sent:*)
    deny_why="The restricted publish was never sent, yet the broker's records carry this run's client id: the two contradict each other, so nothing is attributed to this attempt."
    if [ "${decision_state}" = "denied" ]; then
      recorded_why="A refusal is recorded under this run's client id ${denied_client_id}, but the client never sent the publish, so the record is not attributed to this attempt."
    fi
    ;;
  unacknowledged:accepted)
    deny_why="The broker recorded the publish to ${denied_topic} from ${denied_user} as allowed, although the client received no acknowledgement: it was accepted, not refused."
    ;;
  stopped:accepted)
    deny_why="The broker recorded the publish to ${denied_topic} from ${denied_user} as allowed: it was accepted, not refused. The client left no trace, so whether it was acknowledged is not known."
    ;;
  unacknowledged:*)
    deny_why="Not determined: the publish was sent and not acknowledged, but ${broker_clause}. An unacknowledged publish alone does not show a refusal."
    ;;
  *)
    deny_why="Not determined: the client left no trace, so what it sent is not known, and ${broker_clause}. A client that leaves no trace does not show a refusal."
    ;;
esac

if [ -z "${deny_why}" ]; then
  record_pass deny "Unauthorized publish was blocked            ${C_DIM}${denied_topic}${C_RESET}"
  emit_result deny_reason "${decision_reason}"
else
  record_fail deny "Unauthorized publish was blocked" "${deny_why}"
  emit_result deny_detail "${deny_why}"
fi
printf "       ${C_DIM}Broker decided:  %s${C_RESET}\n" "${broker_decided}"
printf "       ${C_DIM}Client observed: %s${C_RESET}\n" "${client_saw}"
if [ -n "${deny_note}" ]; then
  printf "       ${C_DIM}%s${C_RESET}\n" "${deny_note}"
fi

if [ -z "${deny_why}" ]; then
  record_pass deny_recorded "Denial recorded and attributed to this attempt"
  emit_result deny_record "${decision_record}"
  printf "       ${C_DIM}%s${C_RESET}\n" "${decision_record}"
else
  if [ -z "${recorded_why}" ]; then
    # The reader's explanation, as a line of its own.
    recorded_why="$(printf '%s' "${decision_why}" | awk '{ print toupper(substr($0, 1, 1)) substr($0, 2) "." }')"
  fi
  record_fail deny_recorded "Denial recorded and attributed to this attempt" "${recorded_why}"
  emit_result deny_recorded_detail "${recorded_why}"
fi

# ------------------------------------------------------------------
# Audit chain integrity
# ------------------------------------------------------------------
chain_resp=""
if [ -n "${token}" ]; then
  chain_resp="$(backend_wget -qO- \
    --header="Authorization: Bearer ${token}" \
    http://localhost:8443/api/v1/audit/validatechain 2>/dev/null || true)"
fi

if printf '%s' "${chain_resp}" | grep '"valid":true' >/dev/null; then
  entries="$(printf '%s' "${chain_resp}" | grep -o '"checkedEntries":[0-9]*' | cut -d: -f2)"
  record_pass audit_chain "System/action audit chain intact          ${C_DIM}${entries:-?} entries hash-checked${C_RESET}"
  emit_result audit_chain_entries "${entries:-}"
else
  record_fail audit_chain "System/action audit chain intact" \
    "${chain_resp:-no response from /api/v1/audit/validatechain}"
fi

# ------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------
version_resp="$(backend_wget -qO- \
  http://localhost:8443/api/v1/version 2>/dev/null || true)"
backend_version="$(printf '%s' "${version_resp}" | grep -o '"version":"[^"]*"' | head -n 1 | cut -d'"' -f4)"

cat <<EOF

${C_DIM}Backend    ${backend_version:-unknown}
Recipe     ${ACTIVE_RECIPE}
Checked    $(date -u +%Y-%m-%dT%H:%M:%SZ)${C_RESET}

EOF

# The closing statement is drawn from the same counters as the exit status and
# the result file, so it cannot claim more than the checks above established.
if [ "${CHECKS_PASSED}" -eq "${CHECKS_TOTAL}" ]; then
  cat <<EOF
${C_BOLD}That is the difference${C_RESET}
  The result is more than a running broker: TrailMQ applied the configured
  access rules, blocked the unauthorized action, and kept its decision record.

  See it in the UI: ${C_CYAN}$(trailmq_http_base_url)/trailmq/${C_RESET} → ${C_BOLD}Activity${C_RESET} → filter ${C_BOLD}Outcome: Denied${C_RESET}
  ${C_DIM}This run's refusal carries the client id ${denied_client_id}${C_RESET}
  Login: ${C_BOLD}testadmin${C_RESET} (password: ./trailmq credentials)
EOF
else
  cat <<EOF
${C_BOLD}Not proven in this run${C_RESET}
  $((CHECKS_TOTAL - CHECKS_PASSED)) of ${CHECKS_TOTAL} checks failed. This run does not claim that TrailMQ enforced and
  recorded the access decision; each check above reports only what it
  observed.
EOF
fi

cat <<EOF

${C_BOLD}Go deeper${C_RESET}
  docs/scenarios/00-why-not-just-a-broker.md   the same commands vs. a plain broker
  docs/scenarios/                              eight guided walkthroughs
  docs/connect-a-client.md                     connect your own MQTT client
EOF

finish
