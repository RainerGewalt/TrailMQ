# Quickstart: from clone to a verified MQTT decision

This is the shortest path to a successful TrailMQ evaluation. It starts the
stack, proves one allowed and one blocked MQTT action, and shows you where to
review the result.

## Before you start

You need:

- Docker 20.10 or newer;
- Docker Compose v2 (`docker compose`, not the legacy `docker-compose`);
- Bash on Linux, macOS, or WSL;
- internet access for the first Docker image pull.

On Windows without WSL, use the installer instead — see
[On Windows](../README.md#on-windows). It drives the same Docker stack.

You do **not** need a local MQTT client for the automated proof. TrailMQ uses a
temporary Docker client when `mosquitto_pub` and `mosquitto_sub` are absent.

## The one-command version

```bash
git clone https://github.com/RainerGewalt/TrailMQ.git
cd TrailMQ
./trailmq try
```

`try` performs every step on this page in order — prerequisites, setup, start,
readiness, the decision proof — then summarizes what TrailMQ allowed, what it
refused, and why, and opens the Web UI.

The rest of this page is the same sequence as separate, reproducible commands.
Use it when you want each step's raw output, or when you are scripting the
evaluation.

## 1. Start the evaluation stack

```bash
git clone https://github.com/RainerGewalt/TrailMQ.git
cd TrailMQ
./trailmq quickstart
```

On the first run, Docker may need a few minutes to download the images. The
launcher then:

1. selects the `secure-mqtt-core` recipe;
2. creates local self-signed certificates;
3. creates a JWT secret;
4. generates local passwords for `testadmin` and `testuser`;
5. starts the Docker Compose stack.

All generated state is gitignored.

## 2. Run the decision proof

```bash
./trailmq verify
```

After the images are available, this normally takes about 30 seconds. It exits
non-zero when a check fails, so it also works as a local smoke test.

Expected result:

```text
[PASS] Runtime ready
[PASS] MQTT TLS listener accepts authenticated clients
[PASS] Authorized publish reached the subscriber   public/demo/temperature
[PASS] REST API authentication issues a token
[PASS] Unauthorized publish was blocked            restricted/ops/config
       Broker decided:  denied — acl_role_not_in_topic_scope
       Client observed: no acknowledgement; the connection ended after the PUBLISH was sent
[PASS] Denial recorded and attributed to this attempt
       DENY client="trailmq-verify-restricted-…" user="testuser" action=publish topic="restricted/ops/config" reason=acl_role_not_in_topic_scope recorded=…
[PASS] System/action audit chain intact

7/7 checks passed
```

This is the core product proof: authenticated traffic flows, unauthorized
traffic is blocked, the reason is attributable, and the recorded system/action
history still forms a valid hash chain.

The two denial checks report two things separately: what the broker decided,
read from its decision record, and what the client observed. Over MQTT 3.1.1 a
refused publish is not answered — the broker closes the connection, which a
network fault does too — so the client's failure alone proves nothing. The
checks pass together or not at all, and only when the record names this run's
attempt — its client id, which is drawn fresh for every run, the user, the
action, the exact topic, and a time not before the attempt — and the client
reported no acknowledgement. A client that had to be stopped, or ended without
leaving a trace, reports nothing: whether it was acknowledged is then not
known, the proof says so, and the record decides. A denial left behind by an
earlier run, another user or another topic is not counted. If the attempt
cannot be attributed — the publish was not sent, the record is missing or says
"accepted", the client's observation contradicts the record, or the API cannot
be read — both checks fail and say which, and the run does not claim that the
denial was enforced.

One limit of this attribution: the client id is chosen by the proof, not issued
by the broker. Someone who learns the id and the user's password while a run is
in progress — both are arguments of the client the run starts — and publishes
under them can produce the record the checks accept, even if the proof's own
publish was lost on the way.

The restricted publish is given 20 seconds (`TRAILMQ_VERIFY_CLIENT_TIMEOUT`),
and its record is looked up for 10 seconds (`TRAILMQ_VERIFY_RECORD_WAIT`); both
take whole seconds from 1 to 3600. A request the API accepts and does not
answer is given up after 20 seconds.

## 3. Read the decision

Print the generated login and local endpoints:

```bash
./trailmq credentials
./trailmq open
```

Open **http://localhost/trailmq/**, log in as `testadmin`, open **Activity**,
and filter for **Outcome: Denied**. The publish that `verify` just blocked is
the row you are looking for, and it carries its own explanation:

```text
Actor       testuser
Client      the MQTT client id that connected
Topic       restricted/ops/config
Event       Publish refused — no rule brings this topic into scope for any
            role this identity holds
Outcome     Denied
Evidence    Recorded
Integrity   Outside validated scope
```

Those last three columns answer three different questions, and the UI says so
above the table: whether the operation was permitted, whether it was written
down, and whether the validated chain covers that record. `Outside validated
scope` is a stated limit, not a defect — see
[trust and evidence scope](../README.md#trust-and-evidence-scope).

The **Access** surface is not read-only: create evaluation users and topic
rules there, or drive the same operations through the REST API and
`recipes/secure-mqtt-core/config.yaml`.

## What was created

| Path | Purpose |
| --- | --- |
| `.trailmq/active-recipe` | remembers the selected recipe |
| `recipes/secure-mqtt-core/certs/` | generated local CA and server certificate |
| `recipes/secure-mqtt-core/secrets/` | generated JWT secret and evaluation passwords |
| `recipes/secure-mqtt-core/data/` | runtime database and state |
| `recipes/secure-mqtt-core/logs/` | local logs |
| `recipes/secure-mqtt-core/audit-archive/` | archived audit material |

Do not commit or share generated credentials, private keys, runtime databases,
or audit exports.

## Your next useful step

| If you want to… | Continue with |
| --- | --- |
| understand the differentiator | [Why not just use a broker?](scenarios/00-why-not-just-a-broker.md) |
| send data from your own code | [Connect an MQTT client](connect-a-client.md) |
| test authorization failures | [Denied by design](scenarios/02-denied-actions.md) |
| govern a new namespace | [Govern a namespace](scenarios/03-governed-namespace.md) |
| test history integrity | [Tamper evidence](scenarios/04-tamper-evidence.md) |
| understand current limits | [Evaluation boundaries](../README.md#trust-and-evidence-scope) |

## Daily commands

```bash
./trailmq status       # runtime and audit status
./trailmq logs         # follow stack logs
./trailmq down         # stop, keep local data
./trailmq start        # start or repair the setup
./trailmq reset        # remove runtime data, keep certs and credentials
```

`reset` asks for confirmation. `purge` removes all generated state for the
active recipe, including certificates and credentials.

## If something fails

Run the built-in diagnosis first:

```bash
./trailmq doctor
```

For port conflicts, certificate problems, credential-policy errors, and
delivery symptoms, see [Troubleshooting](troubleshooting.md).

## Security note about user removal

The evaluation uses `authsyncmode: "merge"`. Removing a user from
`config.yaml` does not by itself remove a user already stored in the runtime
database. Use [Access management](access-management.md) when adding, rotating,
or revoking an evaluation identity.
