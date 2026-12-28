# Contributing to TrailMQ

This public repository contains the Docker-first evaluation package for
TrailMQ: launcher scripts, starter-kit recipes, configuration examples, and
documentation.

The proprietary backend and frontend source code are not part of this
repository. Contributions here should therefore focus on the public evaluation
surface.

## Useful contribution areas

- README and docs improvements
- clearer quickstart and troubleshooting guidance
- recipe configuration improvements
- safer local defaults
- shell script fixes for the public CLI
- examples that make local evaluation easier
- issue reports with reproducible first-run failures

## Before opening a change

Every pull request against `master` runs the public distribution gate. Run it
yourself first, from the repository root:

```bash
.github/scripts/check-distribution.sh
```

It takes well under a minute and checks what this repository publishes: that the
Compose stack parses and still honours the documented port overrides, that the
launcher scripts are sound, that `recipe.yaml`, `nginx.conf`, `config.yaml` and
Compose still agree about images and ports, that the hardened defaults are still
declared, and that the documented first run is still reachable from a fresh
clone.

It needs Docker Compose v2 and `jq`. Nothing is started, built or published, and
no image other than the pinned `shellcheck` linter is pulled.

If your change touches the gate itself, also run its negative controls, which
re-break the distribution one regression at a time and confirm each is caught:

```bash
.github/scripts/negative-controls.sh
```

If your change touches the decision proof (`scripts/verify.sh`,
`scripts/try.sh`, `scripts/decision-records.awk` or `internal/verification`),
run its controls. They stage one situation at a time — a broker that refuses, a
client that cannot connect, a denial left behind by someone else — and hold the
proof's answer to the table in `.github/scripts/proof-cases.tsv`:

```bash
.github/scripts/proof-controls.sh
go test ./cmd/trailmq/ ./internal/verification/
```

The first is the shell proof, the second the launcher's; both read the same
table and are expected to agree. A new way for the proof to be wrong belongs in
that table first. Neither needs Docker: the stack is replaced by stand-ins. The
shell controls take about five minutes.

Beside the table, both sides check three more things: that two runs share no
client id and the second is not judged on the first's record; that for every
pair of "what the client observed" and "what the broker recorded" the verdict
sentence, the two printed statements and the result-file keys do not contradict
each other; and that the two readers of the decision records — awk in the shell
proof, Go in the launcher — give the crafted answers in
`.github/scripts/proof-records/` the states listed in
`.github/scripts/proof-records.tsv`. An answer that one reader could take for a
refusal and the other not belongs in that list.

The shell controls also stage what the table has no column for: a client that
is killed or lost and leaves no trace, which must be reported as "not known"
and not as "never sent"; an audit chain that does not validate; another
client's message arriving in place of the proof's own; an API that accepts a
request and never answers; and a run that is asked to end while a client is
waiting, which must leave no client, container, process or file behind.

What the denial check does not show: it attributes the broker's record to the
run by a client id the proof chooses itself. The broker does not issue it, so a
second party that knows the id and the user's password during a run can produce
a record the check accepts.

If Docker is not available to you, say so in the pull request — CI will run the
gate either way.

## Pull request scope

Keep changes small and reviewable. A good public-repo change should explain:

- what user-facing problem it solves
- which files changed
- how it was verified
- whether it changes evaluation behavior, ports, credentials, or data paths

Do not commit generated runtime data, certificates, secrets, logs, local
database files, or audit archives.

## Licensing

By submitting a contribution, you agree that it can be used under the TrailMQ
license terms described in [LICENSE](LICENSE).

Read section 5 of that file before contributing. It is a rights grant, not only
a usage term: by submitting an issue, documentation improvement, recipe, script
or other contribution, you grant the copyright holder a perpetual, worldwide,
royalty-free licence to use, modify, distribute and **commercialize** that
contribution as part of TrailMQ.

That is stated here rather than left in the LICENSE alone, because it is the
term a contributor is most likely to want to know about in advance.
