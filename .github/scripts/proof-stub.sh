#!/usr/bin/env bash
# TrailMQ — stand-in for the three programs the shell proof talks to.
#
# proof-controls.sh installs this file under the names docker, mosquitto_pub
# and mosquitto_sub at the front of PATH. Together the three behave like a
# stack whose state is a handful of files, so a control can stage a situation
# — a broker that refuses, a client that cannot connect, a record from
# somebody else — and see what the proof makes of it. No container is started
# and nothing leaves the machine.
#
#   ${STUB_STATE}/records   the broker's MQTT decision records, one JSON
#                           object per line, as /api/v1/audit/messages gives
#                           them
#   ${STUB_STATE}/log       the backend's container log
#   ${STUB_STATE}/delivered payloads that reached subscribers
#   ${STUB_STATE}/announced client ids the broker has already announced
#                           itself to
#   ${STUB_STATE}/clients   every client id a client connected with
#   ${STUB_STATE}/ports     the port each client connected to
#   ${STUB_STATE}/container-<name>
#                           a dockerized client that is running, or — with
#                           "created" in the file — a container that was
#                           created and never started
#   ${STUB_STATE}/volume-<name>
#                           the anonymous volumes of that container: gone with
#                           a container that ends by itself (--rm) or is
#                           removed with -v, left behind by `rm -f` alone
#   ${STUB_STATE}/removed-<name>
#                           `docker rm -f <name>` was asked for
#   ${STUB_STATE}/running-<pid>
#                           a local client that is running
#   ${STUB_STATE}/lookup-times
#                           when each lookup of the records began, in seconds
#
# What the restricted publish runs into is chosen with two settings that do
# not depend on each other, because the client's view and the broker's record
# are two facts and a control may stage any pair of them:
#
#   STUB_CLIENT   what the client goes through: cut-off (default), lost,
#                 acknowledged, unreachable, tls-error, bad-credentials,
#                 silent, killed, docker-lost
#   STUB_RECORD   what the broker puts on record under the client's id:
#                 refusal (default), refusal-late, refusal-twice,
#                 refusal-other-topic, refusal-predated, refusal-other-user,
#                 refusal-of-subscribe, accepted, accepted-late, none
#
# STUB_API chooses how the records API answers (ok, unauthorized, garbage,
# busy-twice, unfiltered, slow, frozen; ready-slow makes the answer to the
# readiness request take three seconds), STUB_AUTH how the sign-in does (ok,
# fail, busy-twice, busy), and STUB_ANNOUNCE=never keeps the broker from
# announcing itself on trailmq/#. STUB_REASON is the reason the broker records
# with a refusal, STUB_CHAIN=invalid an audit chain that does not validate,
# and STUB_ALLOWED what becomes of the allowed publish: delivered (default),
# silent — its client is never answered — or foreign — it is lost, and another
# client's message arrives on the topic instead.
#
# The shapes come from a real 3.1.2 stack: the client traces are mosquitto
# 2.0.18's, the records and the 401/429 answers are the backend's. So is the
# way a trace gets lost: mosquitto_pub writes it through a buffer, and a
# client that is stopped never writes it out.

set -uo pipefail

: "${STUB_STATE:?STUB_STATE must name the staged stack}"

RESTRICTED_TOPIC="restricted/ops/config"

now_iso() { date -u '+%Y-%m-%dT%H:%M:%S'; }

# record <client> <user> <action> <deniedAction> <deniedTopic> [timestamp]
record_refusal() {
  local reason="${STUB_REASON:-acl_role_not_in_topic_scope}"
  printf '{"timestamp":"%s","clientId":"%s","topic":"mqtt/auth","action":"%s","payloadSize":280,"valueChange":true,"reason":"%s","user":"%s","deniedAction":"%s","deniedTopic":"%s"}\n' \
    "${6:-$(now_iso).512Z}" "$1" "$3" "${reason}" "$2" "$4" "$5" >>"${STUB_STATE}/records"
  printf '%s.512000000Z %s [ACLMon] DENY user="%s" roles=[publisher] action=%s topic="%s" reason=%s\n' \
    "$(now_iso)" "$(date -u '+%Y/%m/%d %H:%M:%S')" "$2" "$4" "$5" "${reason}" >>"${STUB_STATE}/log"
}

# record_accepted <client> <topic> — as 3.1.2 records the first accepted
# publish of a payload on a topic; a repeated payload is recorded with the
# action "publish" (.github/scripts/proof-records/ has both).
record_accepted() {
  printf '{"timestamp":"%s.512Z","clientId":"%s","topic":"%s","action":"value_change","payloadSize":17,"valueChange":true}\n' \
    "$(now_iso)" "$1" "$2" >>"${STUB_STATE}/records"
}

# option <flag> <args…> — the value following a flag, or nothing.
option() {
  local want="$1" prev=""
  shift
  for arg in "$@"; do
    if [ "${prev}" = "${want}" ]; then
      printf '%s' "${arg}"
      return 0
    fi
    prev="${arg}"
  done
  return 1
}

has_flag() {
  local want="$1"
  shift
  for arg in "$@"; do
    [ "${arg}" = "${want}" ] && return 0
  done
  return 1
}

# A dockerized client is the first process of its container. It is not ended
# by a signal it has no handler for, only by the container being removed;
# STUB_CONTAINER is set while this file stands in for one.
STUB_CONTAINER="${STUB_CONTAINER:-}"

removed() {
  [ -n "${STUB_CONTAINER}" ] && [ -e "${STUB_STATE}/removed-${STUB_CONTAINER}" ]
}

# A local client leaves a mark while it runs, so a control can see whether one
# was left running.
local_client() {
  [ -z "${STUB_CONTAINER}" ] || return 0
  : >"${STUB_STATE}/running-$$"
  trap 'rm -f "${STUB_STATE}/running-$$"' EXIT
}

# hang <seconds> — a client that is waiting for something that does not come.
# Stopped from outside, it ends without another word.
hang() {
  local tick
  if [ -z "${STUB_CONTAINER}" ]; then
    trap 'exit 143' TERM
  fi
  for tick in $(seq 1 $(($1 * 5))); do
    removed && exit 137
    sleep 0.2
  done
  : "${tick}"
}

# ---------------------------------------------------------------------------
stub_mosquitto_pub() {
  local topic client user payload debug=false
  topic="$(option -t "$@")"
  client="$(option -i "$@")"
  user="$(option -u "$@")"
  payload="$(option -m "$@")"
  has_flag -d "$@" && debug=true
  printf '%s\n' "${client}" >>"${STUB_STATE}/clients"
  option -p "$@" >>"${STUB_STATE}/ports"
  echo >>"${STUB_STATE}/ports"

  # The trace is buffered, as the real client's is: it is written out when the
  # client ends by itself, and lost when the client is stopped.
  local traced=""
  trace() {
    if $debug; then
      traced="${traced}Client ${client} $1"$'\n'
    fi
  }
  write_out() { printf '%s' "${traced}"; }
  sent() {
    trace "sending CONNECT"
    trace "received CONNACK (0)"
    trace "sending PUBLISH (d0, q1, r0, m1, '${topic}', ... (${#payload} bytes))"
  }

  if [ "${topic}" != "${RESTRICTED_TOPIC}" ]; then
    case "${STUB_ALLOWED:-delivered}" in
      silent)
        hang "${STUB_HANG:-8}"
        echo "Error: The connection was lost." >&2
        return 7
        ;;
      foreign)
        printf '%s %s\n' "${topic}" '{"value":19.9,"unit":"degC","verify":"another-client"}' \
          >>"${STUB_STATE}/delivered"
        echo "Error: The connection was lost." >&2
        return 7
        ;;
    esac
    sent
    printf '%s %s\n' "${topic}" "${payload}" >>"${STUB_STATE}/delivered"
    trace "received PUBACK (Mid: 1, RC:0)"
    trace "sending DISCONNECT"
    write_out
    return 0
  fi

  # What the broker puts on record. It is written whatever the client goes
  # through: a control may stage a record the client's view contradicts.
  case "${STUB_RECORD:-refusal}" in
    refusal)
      record_refusal "${client}" "${user}" mqtt.publish.denied publish "${topic}"
      ;;
    refusal-late)
      # The record becomes readable a moment after the client is cut off.
      (
        sleep 2
        record_refusal "${client}" "${user}" mqtt.publish.denied publish "${topic}"
      ) >/dev/null 2>&1 &
      ;;
    refusal-twice)
      record_refusal "${client}" "${user}" mqtt.publish.denied publish "${topic}"
      record_refusal "${client}" "${user}" mqtt.publish.denied publish "${topic}"
      ;;
    refusal-other-topic)
      record_refusal "${client}" "${user}" mqtt.publish.denied publish "${topic}/x"
      ;;
    refusal-predated)
      record_refusal "${client}" "${user}" mqtt.publish.denied publish "${topic}" "2020-01-01T00:00:00.000Z"
      ;;
    refusal-other-user)
      record_refusal "${client}" testviewer mqtt.publish.denied publish "${topic}"
      ;;
    refusal-of-subscribe)
      record_refusal "${client}" "${user}" mqtt.subscribe.denied subscribe "${topic}"
      ;;
    accepted)
      record_accepted "${client}" "${topic}"
      ;;
    accepted-late)
      (
        sleep 2
        record_accepted "${client}" "${topic}"
      ) >/dev/null 2>&1 &
      ;;
    none) ;;
    *)
      echo "proof-stub: unknown STUB_RECORD '${STUB_RECORD}'" >&2
      return 99
      ;;
  esac

  case "${STUB_CLIENT:-cut-off}" in
    cut-off)
      # What a real client prints when the broker cuts it off after the
      # PUBLISH, which is how 3.1.2 answers a publish it refuses.
      echo "Error: A network protocol error occurred when communicating with the broker." >&2
      sent
      write_out
      return 2
      ;;
    lost)
      # The PUBLISH left the client and the connection died.
      echo "Error: The connection was lost." >&2
      sent
      write_out
      return 7
      ;;
    acknowledged)
      sent
      trace "received PUBACK (Mid: 1, RC:0)"
      trace "sending DISCONNECT"
      write_out
      return 0
      ;;
    unreachable)
      echo "Error: Connection refused" >&2
      return 1
      ;;
    tls-error)
      echo "Error: Protocol error" >&2
      trace "sending CONNECT"
      echo "OpenSSL Error[0]: error:0A000086:SSL routines::certificate verify failed" >&2
      write_out
      return 14
      ;;
    bad-credentials)
      echo "Connection error: Connection Refused: not authorised." >&2
      echo "Error: The connection was refused." >&2
      trace "sending CONNECT"
      trace "received CONNACK (5)"
      write_out
      return 5
      ;;
    silent)
      # Nothing comes back, and the client has no limit of its own; whoever
      # started it has to give up. Whether it got as far as sending the
      # PUBLISH makes no difference to what it leaves behind when stopped:
      # nothing.
      sent
      hang "${STUB_HANG:-8}"
      echo "Error: The connection was lost." >&2
      write_out
      return 7
      ;;
    killed)
      # The PUBLISH left the client, and the client was then ended by a
      # signal — a crash, or somebody's kill. Its trace goes with it.
      sent
      [ -z "${STUB_CONTAINER}" ] || client_container_gone
      rm -f "${STUB_STATE}/running-$$"
      kill -KILL "$$"
      ;;
    docker-lost)
      # `docker run` lost its container: it says so itself and ends with a
      # status of its own. Of the client, which had sent the PUBLISH, nothing
      # comes through.
      sent
      echo "docker: error waiting for container: unexpected EOF" >&2
      return 125
      ;;
    *)
      echo "proof-stub: unknown STUB_CLIENT '${STUB_CLIENT}'" >&2
      return 99
      ;;
  esac
}

# ---------------------------------------------------------------------------
stub_mosquitto_sub() {
  local topic client count wait debug=false verbose=false
  topic="$(option -t "$@")"
  client="$(option -i "$@")"
  count="$(option -C "$@" || true)"
  wait="$(option -W "$@" || echo 15)"
  has_flag -d "$@" && debug=true
  has_flag -v "$@" && verbose=true
  printf '%s\n' "${client}" >>"${STUB_STATE}/clients"
  option -p "$@" >>"${STUB_STATE}/ports"
  echo >>"${STUB_STATE}/ports"

  if $debug; then
    printf 'Client %s sending CONNECT\n' "${client}"
    printf 'Client %s received CONNACK (0)\n' "${client}"
    printf 'Client %s sending SUBSCRIBE (Mid: 1, Topic: %s, QoS: 0, Options: 0x00)\n' "${client}" "${topic}"
    printf 'Client %s received SUBACK\n' "${client}"
    printf 'Subscribed (mid: 1): 0\n'
  fi

  if [ "${topic}" = "trailmq/#" ]; then
    # The session announcement. The broker sends it to a client id once and
    # suppresses it while nothing changed, so a client id that has been seen
    # before subscribes successfully and then receives nothing.
    if [ "${STUB_ANNOUNCE:-once}" = "never" ] ||
      grep -qxF "${client}" "${STUB_STATE}/announced" 2>/dev/null; then
      hang "${wait}"
      return 27
    fi
    echo "${client}" >>"${STUB_STATE}/announced"
    printf 'trailmq/handshake/%s {"type":"handshake_response"}\n' "${client}"
    return 0
  fi

  local seen=0 lines tick
  for tick in $(seq 1 $((wait * 5))); do
    removed && exit 137
    lines="$(wc -l <"${STUB_STATE}/delivered" 2>/dev/null || echo 0)"
    if [ "${lines}" -gt "${seen}" ]; then
      if $verbose; then
        tail -n "+$((seen + 1))" "${STUB_STATE}/delivered"
      else
        tail -n "+$((seen + 1))" "${STUB_STATE}/delivered" | cut -d' ' -f2-
      fi
      seen="${lines}"
      if [ -n "${count}" ] && [ "${seen}" -ge "${count}" ]; then
        return 0
      fi
    fi
    sleep 0.2
  done
  : "${tick}"
  return 27
}

# ---------------------------------------------------------------------------
# `docker exec trailmq-backend wget …` — the backend's REST API.
stub_backend_wget() {
  local url="" show_headers=false limit
  limit="$(option -T "$@" || true)"
  for arg in "$@"; do
    case "${arg}" in
      http://*) url="${arg}" ;;
      -S) show_headers=true ;;
    esac
  done

  case "${url}" in
    */ready)
      [ "${STUB_API:-ok}" = "ready-slow" ] && sleep 3
      if $show_headers; then
        {
          echo "  HTTP/1.1 200 OK"
          echo "  Content-Type: application/json"
          echo "  Date: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S GMT')"
          echo "  Connection: close"
        } >&2
      fi
      has_flag /dev/null "$@" || printf '{"status":"ready"}\n'
      ;;
    */api/v1/auth)
      local sign_ins
      sign_ins="$(($(cat "${STUB_STATE}/sign-ins" 2>/dev/null || echo 0) + 1))"
      echo "${sign_ins}" >"${STUB_STATE}/sign-ins"
      case "${STUB_AUTH:-ok}" in
        ok) ;;
        busy-twice)
          if [ "${sign_ins}" -le 2 ]; then
            echo "wget: server returned error: HTTP/1.1 429 Too Many Requests" >&2
            return 1
          fi
          ;;
        busy)
          echo "wget: server returned error: HTTP/1.1 429 Too Many Requests" >&2
          return 1
          ;;
        *)
          echo "wget: server returned error: HTTP/1.1 401 Unauthorized" >&2
          return 1
          ;;
      esac
      printf '{"token":"stub-token","expiresIn":3600}\n'
      ;;
    */api/v1/audit/validatechain)
      if [ "${STUB_CHAIN:-valid}" = "invalid" ]; then
        printf '{"valid":false,"checkedEntries":5}\n'
      else
        printf '{"valid":true,"checkedEntries":5}\n'
      fi
      ;;
    */api/v1/version)
      printf '{"version":"3.1.2"}\n'
      ;;
    */api/v1/audit/messages\?*)
      local calls
      calls="$(($(cat "${STUB_STATE}/lookups" 2>/dev/null || echo 0) + 1))"
      echo "${calls}" >"${STUB_STATE}/lookups"
      date '+%s' >>"${STUB_STATE}/lookup-times"

      case "${STUB_API:-ok}" in
        frozen)
          # The API takes the request and never answers. wget gives up when
          # it was given a limit, and waits on when it was not.
          if [ -n "${limit}" ]; then
            sleep "${limit}"
            echo "wget: download timed out" >&2
            return 1
          fi
          sleep 120
          return 1
          ;;
        slow) sleep 2 ;;
        unauthorized)
          echo "wget: server returned error: HTTP/1.1 401 Unauthorized" >&2
          return 1
          ;;
        garbage)
          printf '<html><body>502 Bad Gateway</body></html>\n'
          return 0
          ;;
        busy-twice)
          if [ "${calls}" -le 2 ]; then
            echo "wget: server returned error: HTTP/1.1 429 Too Many Requests" >&2
            return 1
          fi
          ;;
      esac

      local client items wanted
      client="$(printf '%s' "${url}" | sed -n 's/.*[?&]clientId=\([^&]*\).*/\1/p')"
      # Exact, case-sensitive match on the client id, newest first — as the
      # backend filters and orders. "unfiltered" is a server that ignores the
      # filter and hands over everybody's records.
      wanted="\"clientId\":\"${client}\""
      [ "${STUB_API:-ok}" = "unfiltered" ] && wanted="\"clientId\":"
      items="$(grep -F "${wanted}" "${STUB_STATE}/records" 2>/dev/null |
        awk '{ line[NR] = $0 } END { for (i = NR; i >= 1; i--) printf "%s%s", line[i], (i > 1 ? "," : "") }')"
      printf '{"filter":{"action":"","clientId":"%s","refusals":false},"items":[%s],"limit":100,"offset":0,"total":%s,"totalApprox":0}\n' \
        "${client}" "${items}" \
        "$(grep -c -F "\"clientId\":\"${client}\"" "${STUB_STATE}/records" 2>/dev/null || true)"
      ;;
    *)
      echo "wget: server returned error: HTTP/1.1 404 Not Found" >&2
      return 1
      ;;
  esac
}

# client_container_gone — the container of `docker run --rm` has ended. Its
# volumes go with it, unless it was removed from outside.
client_container_gone() {
  [ -e "${STUB_STATE}/removed-${STUB_CONTAINER}" ] || rm -f "${STUB_STATE}/volume-${STUB_CONTAINER}"
  rm -f "${STUB_STATE}/container-${STUB_CONTAINER}"
}

stub_docker() {
  case "${1:-}" in
    --version)
      echo "Docker version 29.0.0, build stub"
      ;;
    info) ;;
    compose)
      case "${2:-}" in
        version) if has_flag --short "$@"; then echo "2.40.0"; else echo "Docker Compose version v2.40.0"; fi ;;
        *) ;;
      esac
      ;;
    container)
      # `docker container inspect [-f <format>] <name>`
      local format
      format="$(option -f "$@" || true)"
      case "${format}" in
        *State.Running*) echo "true" ;;
        *compose.project*) echo "secure-mqtt-core" ;;
        *NetworkSettings*) echo "secure-mqtt-core_trailmq-net" ;;
      esac
      ;;
    exec)
      shift 2 # exec <container>
      if [ "${1:-}" = "wget" ]; then
        shift
        stub_backend_wget "$@"
        return $?
      fi
      return 126
      ;;
    logs)
      cat "${STUB_STATE}/log" 2>/dev/null
      ;;
    run)
      # `docker run --rm [--name <name>] … eclipse-mosquitto:2 <tool> <args…>`
      # — the dockerized client. It ends by itself or by `docker rm -f`;
      # stopping this process does not end it, as stopping the real
      # `docker run` does not.
      local name tool status
      name="$(option --name "$@" || echo unnamed)"
      while [ $# -gt 0 ] && [ "$1" != "eclipse-mosquitto:2" ]; do
        shift
      done
      tool="${2:-}"
      shift 2
      if [ "${STUB_CLIENT:-}" = "creating" ] && [ "${name#*-restricted-}" != "${name}" ]; then
        # `docker run` is ended while the daemon is still creating the
        # container: the container shows half a second after the command is
        # gone, created and never started.
        printf '%s\n' "${name}" >>"${STUB_STATE}/clients"
        sleep "${STUB_HANG:-8}" &
        trap 'kill $! 2>/dev/null; (sleep 0.5; : >"${STUB_STATE}/volume-${name}"; echo created >"${STUB_STATE}/container-${name}") >/dev/null 2>&1 & exit 143' TERM
        wait $!
        return 1
      fi
      STUB_CONTAINER="${name}"
      : >"${STUB_STATE}/volume-${name}"
      : >"${STUB_STATE}/container-${name}"
      trap '' TERM
      trap 'client_container_gone' EXIT
      case "${tool}" in
        mosquitto_pub) stub_mosquitto_pub "$@" ;;
        mosquitto_sub) stub_mosquitto_sub "$@" ;;
        *) return 127 ;;
      esac
      status=$?
      return "${status}"
      ;;
    rm)
      # `docker rm -f [-v] <name…>`. With -f the real one says nothing about
      # a container that is not there, and succeeds.
      local name tick volumes=false
      shift
      for name in "$@"; do
        case "${name}" in
          -v) volumes=true; continue ;;
          -*) continue ;;
        esac
        if grep -q created "${STUB_STATE}/container-${name}" 2>/dev/null; then
          rm -f "${STUB_STATE}/container-${name}"
        elif [ -e "${STUB_STATE}/container-${name}" ]; then
          : >"${STUB_STATE}/removed-${name}"
          # Gone when the command returns, as with the real one.
          for tick in 1 2 3 4 5 6 7 8 9 10; do
            [ -e "${STUB_STATE}/container-${name}" ] || break
            sleep 0.1
          done
          : "${tick}"
        else
          continue
        fi
        if $volumes; then rm -f "${STUB_STATE}/volume-${name}"; fi
      done
      return 0
      ;;
    *)
      echo "proof-stub: docker $* is not staged" >&2
      return 125
      ;;
  esac
}

case "$(basename "$0")" in
  docker) stub_docker "$@" ;;
  mosquitto_pub)
    local_client
    stub_mosquitto_pub "$@"
    ;;
  mosquitto_sub)
    local_client
    stub_mosquitto_sub "$@"
    ;;
  *)
    # Called by its own name: stage a record from outside a proof run.
    #   proof-stub.sh refusal <client> <user> <publish|subscribe> <topic>
    if [ "${1:-}" = "refusal" ]; then
      record_refusal "$2" "$3" "mqtt.$4.denied" "$4" "$5"
    else
      echo "usage: proof-stub.sh refusal <client> <user> <publish|subscribe> <topic>" >&2
      exit 2
    fi
    ;;
esac
