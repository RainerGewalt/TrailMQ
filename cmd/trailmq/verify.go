package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/RainerGewalt/TrailMQ/internal/output"
	"github.com/RainerGewalt/TrailMQ/internal/provision"
	"github.com/RainerGewalt/TrailMQ/internal/verification"
)

// cmdVerify runs the decision proof.
//
// It is deliberately thin. Every check below is a probe in
// internal/verification, so the demo scenarios can make the same observations
// without a second implementation — and so this file stays a statement of
// which claims are proven, in what order, rather than of how.
func cmdVerify(out, errOut *output.Printer, args []string) int {
	resultFile := ""
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--result-file":
			if i+1 >= len(args) {
				errOut.Fail("--result-file needs a path")
				return exitUsage
			}
			resultFile = args[i+1]
			i++
		default:
			errOut.Fail("Unknown option for 'verify': %s", args[i])
			return exitUsage
		}
	}

	s, err := openSession(true)
	if err != nil {
		return reportSetupError(errOut, err)
	}

	ctx := context.Background()
	if !requireDocker(ctx, errOut) {
		return exitEnvironment
	}

	env, err := verification.Open(ctx, s.recipe, s.points, s.project)
	if err != nil {
		errOut.Fail("The evaluation is not ready to be verified.")
		errOut.Detail(err.Error())
		errOut.Detail("Run 'trailmq quickstart' first.")
		return exitEnvironment
	}

	env.ClientTimeout = secondsFromEnv(errOut, "TRAILMQ_VERIFY_CLIENT_TIMEOUT", verification.DefaultClientTimeout)
	env.RecordWait = secondsFromEnv(errOut, "TRAILMQ_VERIFY_RECORD_WAIT", verification.DefaultRecordWait)

	// Every client id carries a value drawn for this run. The broker's
	// decision record is attributed by client id, so an id shared between
	// runs would let one run's refusal stand in for another's — and two runs
	// at the same time would take over each other's sessions.
	run, err := runID()
	if err != nil {
		errOut.Fail("Could not draw a run id: %s", err)
		return exitEnvironment
	}

	identity := func(user, role string) (verification.Identity, bool) {
		id, err := env.Identity(user, "trailmq-verify-"+role+"-"+run)
		if err != nil {
			errOut.Fail("%s", err.Error())
			return id, false
		}
		return id, true
	}
	probe, ok := identity("testadmin", "probe")
	if !ok {
		return exitEnvironment
	}
	admin, ok := identity("testadmin", "dashboard")
	if !ok {
		return exitEnvironment
	}
	publisher, ok := identity("testuser", "sensor")
	if !ok {
		return exitEnvironment
	}
	// Used for the restricted publish and nothing else, so every record under
	// this id is about that one attempt.
	restricted, ok := identity("testuser", "restricted")
	if !ok {
		return exitEnvironment
	}

	out.Title("TrailMQ decision proof")
	out.Dim("Not just \"is it running\" — does it decide, enforce and record?")
	out.Blank()

	report := newReport(out, resultFile)

	// The runtime has to answer before anything else means anything.
	if !report.record(env.RuntimeReady(ctx, 30*time.Second)) {
		return report.finish(errOut)
	}

	report.record(env.AuthenticatedMQTT(ctx, probe))

	// An allowed publish, observed arriving at a second authenticated client.
	// The payload is unique to this run so a replayed message cannot satisfy it.
	const allowedTopic = "public/demo/temperature"
	report.record(env.PublishAndObserve(ctx, verification.DeliverySpec{
		Publisher:  publisher,
		Subscriber: admin,
		Filter:     "public/#",
		Topic:      allowedTopic,
		Payload:    verification.Payload(`{"value":21.4,"unit":"degC","verify":"%s"}`, run),
	}))

	// Signed in before the denial, because the broker's decision records are
	// read through the API and the lookup needs this token.
	apiResult, token := env.APIAuthentication(ctx, admin)
	report.record(apiResult)

	// The same user, a namespace its role does not reach. What the client
	// observed and what the broker decided are collected separately; the two
	// checks pass only when the broker's own record names this attempt.
	const deniedTopic = "restricted/ops/config"
	deny, recorded := env.ProveDenial(ctx, token, verification.DenialSpec{
		Publisher: restricted,
		Topic:     deniedTopic,
		Payload:   []byte("should-not-arrive"),
	})
	report.record(deny)
	report.record(recorded)

	report.record(env.AuditIntegrity(ctx, token))

	if version := env.BackendVersion(ctx); version != "" {
		out.Blank()
		out.Dim("Backend    %s", version)
		out.Dim("Recipe     %s", s.recipe.Name)
		out.Dim("Checked    %s", time.Now().UTC().Format(time.RFC3339))
	}

	// The closing statement is drawn from the same counters as the exit status
	// and the result file, so it cannot claim more than the checks established.
	out.Blank()
	if report.passed == report.total {
		out.Title("That is the difference")
		out.Println("  TrailMQ applied the configured access rules, refused the unauthorized")
		out.Println("  action, and kept its decision record.")
		out.Blank()
		out.Printf("  See it: %s → Activity → filter Outcome: Denied\n", out.Link(s.points.WebUI()))
		out.Dim("  This run's refusal carries the client id %s", restricted.ClientID)
		out.Println("  Sign in as testadmin — 'trailmq credentials' prints the password.")
	} else {
		out.Title("Not proven in this run")
		out.Printf("  %d of %d checks failed. This run does not claim that TrailMQ enforced and\n",
			report.total-report.passed, report.total)
		out.Println("  recorded the access decision; each check above reports only what it")
		out.Println("  observed.")
	}

	return report.finish(errOut)
}

// report accumulates results, prints them, and writes the machine-readable
// result file.
//
// The result-file keys are a published contract: the guided run reads them
// instead of parsing human output, so a reworded label can never silently
// break it. These seven carry "pass" or "fail" and match the shell proof's
// keys exactly:
//
//	ready, tls_listener, allow, api_auth, deny, deny_recorded, audit_chain
//
// "fail" on deny or deny_recorded covers "refused wrongly" and "could not be
// determined" alike: a reader must treat both as not proven.
//
// Everything else is informational and must not be asserted on. It is the
// shell proof's set — audit_chain_entries, checks_passed, checks_total,
// deny_client_id, deny_client, deny_broker, deny_reason, deny_record,
// deny_detail and deny_recorded_detail, with the same values — plus two facts
// only this implementation reports:
//
//	delivered_topic  the topic the payload actually arrived on
//	denied_at        "publish" when the denial was proven. Kept for readers
//	                 of earlier result files; a refusal at connect is no
//	                 longer counted as a denial of the topic.
//
// Consumers read by key, so additional keys are safe; the shell proof's
// readers ignore them.
type report struct {
	out    *output.Printer
	path   string
	lines  []string
	passed int
	total  int
}

func newReport(out *output.Printer, path string) *report {
	r := &report{out: out, path: path}
	if path != "" {
		// Truncated up front: a stale file from an earlier run must never be
		// mistaken for this one's result.
		_ = os.WriteFile(path, nil, 0o644)
	}
	return r
}

func (r *report) record(result verification.Result) bool {
	r.total++
	label := result.Title
	if result.Passed() {
		r.passed++
		r.out.OK("%s", label)
		r.emit(result.Key, "pass")
	} else {
		r.out.Fail("%s", label)
		if result.Detail != "" {
			r.out.Detail(result.Detail)
		}
		r.emit(result.Key, "fail")
	}

	keys := make([]string, 0, len(result.Facts))
	for k := range result.Facts {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		r.emit(k, result.Facts[k])
	}
	for _, note := range result.Notes {
		r.out.Detail(note)
	}

	return result.Passed()
}

func (r *report) emit(key, value string) {
	if r.path == "" {
		return
	}
	r.lines = append(r.lines, key+"\t"+value)
}

func (r *report) finish(errOut *output.Printer) int {
	r.emit("checks_passed", strconv.Itoa(r.passed))
	r.emit("checks_total", strconv.Itoa(r.total))

	if r.path != "" && len(r.lines) > 0 {
		if err := os.WriteFile(r.path, []byte(strings.Join(r.lines, "\n")+"\n"), 0o644); err != nil {
			errOut.Warn("Could not write the result file: %s", err)
		}
	}

	r.out.Blank()
	r.out.Println(fmt.Sprintf("%d/%d checks passed", r.passed, r.total))

	if r.passed == r.total && r.total > 0 {
		return exitOK
	}
	r.out.Blank()
	r.out.Dim("Something failed? Run 'trailmq doctor' and 'trailmq status'.")
	return exitFailure
}

// runID draws the value that marks every client id of one run.
func runID() (string, error) {
	raw := make([]byte, 6)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw), nil
}

// secondsFromEnv reads a whole number of seconds, from 1 to 3600, from the
// environment. The names, the defaults and the rule are the shell proof's
// (scripts/verify.sh): unset or empty means the default, and so does anything
// else that is not such a number — said once, because a limit that silently
// became something else would change what the proof can observe.
func secondsFromEnv(errOut *output.Printer, name string, fallback int) time.Duration {
	value := os.Getenv(name)
	if value == "" {
		return time.Duration(fallback) * time.Second
	}
	if len(value) <= 4 && strings.Trim(value, "0123456789") == "" {
		if n, err := strconv.Atoi(value); err == nil && n >= 1 && n <= 3600 {
			return time.Duration(n) * time.Second
		}
	}
	errOut.Println(fmt.Sprintf("%s is not a whole number of seconds from 1 to 3600; using the default, %d.", name, fallback))
	return time.Duration(fallback) * time.Second
}

// cmdCredentials prints the generated evaluation logins.
//
// It exists because the first-run flow produces credentials and an evaluator
// needs them again five minutes later. Sending someone to a file path under a
// recipe directory is a poor answer anywhere, and a worse one on Windows.
func cmdCredentials(out, errOut *output.Printer) int {
	s, err := openSession(true)
	if err != nil {
		return reportSetupError(errOut, err)
	}

	creds := provision.Credentials(s.recipe)
	if len(creds) == 0 {
		errOut.Fail("No evaluation credentials have been generated yet.")
		errOut.Detail("Run 'trailmq quickstart' to create them.")
		return exitEnvironment
	}

	out.Title("Evaluation login")
	for _, user := range provision.EvaluationUsers {
		if password, ok := creds[user]; ok {
			out.Field(user, password)
		}
	}
	out.Blank()
	out.Dim("Local evaluation only. Sign in at %s", s.points.WebUI())
	return exitOK
}
