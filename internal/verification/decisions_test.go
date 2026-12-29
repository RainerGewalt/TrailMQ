package verification

import (
	"context"
	"strings"
	"testing"
	"time"
)

// The shapes below are GET /api/v1/audit/messages answers as a 3.1.2 backend
// gives them: newest first, timestamps in UTC with trailing zeros trimmed, a
// refusal filed under topic "mqtt/auth" with the refused topic in deniedTopic.

const answerHead = `{"filter":{"action":"","chainGap":false,"clientId":"x","end":"","includePayload":false,"orderBy":"","refusals":false,"start":"","topic":""},"items":[`
const answerTail = `],"limit":100,"offset":0,"total":1,"totalApprox":1}`

func refusalJSON(clientID, user, action, topic, at string) string {
	return `{"timestamp":"` + at + `","clientId":"` + clientID + `","topic":"mqtt/auth","action":"mqtt.` + action +
		`.denied","payloadSize":282,"valueChange":true,"reason":"acl_role_not_in_topic_scope","user":"` + user +
		`","deniedAction":"` + action + `","deniedTopic":"` + topic + `"}`
}

func answer(items ...string) []byte {
	return []byte(answerHead + strings.Join(items, ",") + answerTail)
}

var attemptStarted = time.Date(2026, 12, 28, 7, 54, 45, 0, time.UTC)

func testAttempt(client string) Attempt {
	observed := map[string]string{
		ClientAcknowledged:   "the broker acknowledged the publish",
		ClientUnacknowledged: "no acknowledgement; the connection ended after the PUBLISH was sent",
		ClientNotSent:        "the publish was never sent: connection refused",
	}[client]
	return Attempt{
		Spec: DenialSpec{
			Publisher: Identity{Username: "testuser", Password: "never-shown", ClientID: "trailmq-verify-restricted-0a1b2c3d4e5f"},
			Topic:     "restricted/ops/config",
		},
		NotBefore: attemptStarted,
		Client:    client,
		Observed:  observed,
	}
}

const ownID = "trailmq-verify-restricted-0a1b2c3d4e5f"

func TestJudgeRecordsAttributesExactlyThisAttempt(t *testing.T) {
	attempt := testAttempt(ClientUnacknowledged)

	// The backend trims trailing zeros, so the same second arrives as .392Z,
	// .32Z or .6Z; a record in the attempt's own second must count.
	for _, at := range []string{"2026-12-28T07:54:45.392Z", "2026-12-28T07:54:45.32Z", "2026-12-28T07:54:45Z", "2026-12-28T07:54:51.6Z"} {
		got := judgeRecords(answer(refusalJSON(ownID, "testuser", "publish", "restricted/ops/config", at)), attempt)
		if got.State != BrokerDenied {
			t.Fatalf("record at %s: state %q (%s), want %q", at, got.State, got.Why, BrokerDenied)
		}
		if got.Reason != "acl_role_not_in_topic_scope" {
			t.Errorf("reason = %q", got.Reason)
		}
		for _, part := range []string{`client="` + ownID + `"`, `user="testuser"`, "action=publish",
			`topic="restricted/ops/config"`, "reason=acl_role_not_in_topic_scope", "recorded=" + at} {
			if !strings.Contains(got.Record, part) {
				t.Errorf("the record line lost %s:\n%s", part, got.Record)
			}
		}
	}
}

// Every one of these was enough for the log-based lookup to report this run's
// denial as recorded. None of them is this run's.
func TestJudgeRecordsDoesNotCountSomebodyElsesDenial(t *testing.T) {
	attempt := testAttempt(ClientUnacknowledged)
	at := "2026-12-28T07:54:46.1Z"

	others := map[string]string{
		"an earlier run":   refusalJSON("trailmq-verify-sensor", "testuser", "publish", "restricted/ops/config", at),
		"another run":      refusalJSON("trailmq-verify-restricted-ffffffffffff", "testuser", "publish", "restricted/ops/config", at),
		"another user":     refusalJSON("viewer-panel", "testviewer", "publish", "restricted/ops/config", at),
		"a sub-topic":      refusalJSON("docs-example-client", "testuser", "publish", "restricted/ops/config/x", at),
		"a subscribe":      refusalJSON("docs-example-client", "testuser", "subscribe", "restricted/ops/config", at),
		"a longer id":      refusalJSON(ownID+"-2", "testuser", "publish", "restricted/ops/config", at),
		"a different case": refusalJSON(strings.ToUpper(ownID), "testuser", "publish", "restricted/ops/config", at),
	}
	var all []string
	for name, record := range others {
		all = append(all, record)
		got := judgeRecords(answer(record), attempt)
		if got.State != BrokerNone {
			t.Errorf("%s: state %q, want %q", name, got.State, BrokerNone)
		}
	}

	// A server that ignored the client id filter hands all of them over at
	// once. They still are not this attempt's.
	if got := judgeRecords(answer(all...), attempt); got.State != BrokerNone {
		t.Errorf("all of them together: state %q, want %q", got.State, BrokerNone)
	}

	// And among them, the one that is this attempt's is still found.
	all = append(all, refusalJSON(ownID, "testuser", "publish", "restricted/ops/config", at))
	if got := judgeRecords(answer(all...), attempt); got.State != BrokerDenied {
		t.Errorf("this attempt's record among the others: state %q (%s), want %q", got.State, got.Why, BrokerDenied)
	}
}

func TestJudgeRecordsNamesEveryOtherOutcome(t *testing.T) {
	attempt := testAttempt(ClientUnacknowledged)
	at := "2026-12-28T07:54:46.1Z"
	own := func(user, action, topic, when string) string {
		return refusalJSON(ownID, user, action, topic, when)
	}
	acceptedPublish := `{"timestamp":"` + at + `","clientId":"` + ownID + `","topic":"restricted/ops/config","action":"publish","payloadSize":17,"valueChange":true}`
	noReason := strings.Replace(own("testuser", "publish", "restricted/ops/config", at),
		`"reason":"acl_role_not_in_topic_scope",`, "", 1)

	cases := []struct {
		name  string
		body  []byte
		state string
		says  string
	}{
		{"no records", answer(), BrokerNone, "no decision record carries this run's client id"},
		{"two refusals", answer(own("testuser", "publish", "restricted/ops/config", at), own("testuser", "publish", "restricted/ops/config", at)),
			BrokerSeveral, "2 refusal records carry this run's client id"},
		{"accepted", answer(acceptedPublish), BrokerAccepted, "as accepted"},
		{"accepted and refused", answer(acceptedPublish, own("testuser", "publish", "restricted/ops/config", at)), BrokerAccepted, "as accepted"},
		{"other topic", answer(own("testuser", "publish", "restricted/ops/config/x", at)), BrokerContradicted, `topic "restricted/ops/config/x"`},
		{"other user", answer(own("testviewer", "publish", "restricted/ops/config", at)), BrokerContradicted, `user "testviewer"`},
		{"subscribe", answer(own("testuser", "subscribe", "restricted/ops/config", at)), BrokerContradicted, "action subscribe"},
		{"a second before the attempt", answer(own("testuser", "publish", "restricted/ops/config", "2026-12-28T07:54:44.999Z")),
			BrokerContradicted, "before this attempt started (2026-12-28T07:54:45Z)"},
		{"an earlier day", answer(own("testuser", "publish", "restricted/ops/config", "2026-12-27T23:59:59Z")), BrokerContradicted, "before this attempt started"},
		{"no timestamp", answer(own("testuser", "publish", "restricted/ops/config", "")), BrokerUnreadable, "no usable timestamp"},
		{"no reason", answer(noReason), BrokerUnreadable, "carries no reason"},
		{"an error page", []byte("<html><body>502 Bad Gateway</body></html>"), BrokerUnreadable, "no list of records"},
		{"an error object", []byte(`{"code":"RATE_LIMIT","message":"Too many requests"}`), BrokerUnreadable, "no list of records"},
		{"items is null", []byte(`{"items":null,"total":0}`), BrokerUnreadable, "no list of records"},
		{"cut short", answer(own("testuser", "publish", "restricted/ops/config", at))[:200], BrokerUnreadable, "form of the answer was not understood"},
		{"empty", nil, BrokerUnreadable, "no list of records"},
	}
	for _, c := range cases {
		got := judgeRecords(c.body, attempt)
		if got.State != c.state {
			t.Errorf("%s: state %q, want %q", c.name, got.State, c.state)
		}
		if !strings.Contains(got.Why, c.says) {
			t.Errorf("%s: the explanation does not say %q:\n%s", c.name, c.says, got.Why)
		}
		if got.Record != "" || got.Reason != "" {
			t.Errorf("%s: a record or reason is reported for a decision that was not established", c.name)
		}
	}
}

// Only a record that is not there yet and an API that did not answer are worth
// asking again. Everything else is already the answer, and waiting on it would
// only delay a verdict that cannot change.
func TestOnlyAMissingRecordIsWaitedFor(t *testing.T) {
	attempt := testAttempt(ClientUnacknowledged)
	at := "2026-12-28T07:54:46.1Z"

	if !judgeRecords(answer(), attempt).transient {
		t.Error("a record that is not there yet must be looked up again")
	}
	for name, body := range map[string][]byte{
		"denied":       answer(refusalJSON(ownID, "testuser", "publish", "restricted/ops/config", at)),
		"contradicted": answer(refusalJSON(ownID, "testuser", "subscribe", "restricted/ops/config", at)),
		"unreadable":   []byte("<html>"),
	} {
		if judgeRecords(body, attempt).transient {
			t.Errorf("%s is final and must not be looked up again", name)
		}
	}
}

// The two checks, for every combination of what the client saw and what the
// broker recorded. Both pass in exactly one cell, and nowhere does one pass
// without the other: a record the client's own observation contradicts is not
// this attempt's.
func TestDenialResultsPassOnlyOnBothFacts(t *testing.T) {
	decisions := []Decision{
		{State: BrokerDenied, Reason: "acl_role_not_in_topic_scope", Record: `DENY client="x"`},
		{State: BrokerAccepted, Why: "the broker recorded the publish from client id x to restricted/ops/config as accepted"},
		{State: BrokerNone, Why: "no decision record carries this run's client id x"},
		{State: BrokerSeveral, Why: "2 refusal records carry this run's client id x"},
		{State: BrokerContradicted, Why: "the refusal recorded for client id x does not match the attempt"},
		{State: BrokerUnreadable, Why: "the API did not answer the lookup (HTTP 401 Unauthorized)"},
	}

	for _, client := range []string{ClientAcknowledged, ClientUnacknowledged, ClientNotSent} {
		for _, decision := range decisions {
			name := client + "/" + decision.State
			deny, recorded := DenialResults(testAttempt(client), decision)

			want := client == ClientUnacknowledged && decision.State == BrokerDenied
			if deny.Passed() != want || recorded.Passed() != want {
				t.Errorf("%s: deny passed = %v, deny_recorded passed = %v, want both %v",
					name, deny.Passed(), recorded.Passed(), want)
			}

			if deny.Key != "deny" || recorded.Key != "deny_recorded" {
				t.Errorf("%s: result keys are %q and %q", name, deny.Key, recorded.Key)
			}
			if deny.Facts["deny_client"] != client || deny.Facts["deny_broker"] != decision.State ||
				deny.Facts["deny_client_id"] != ownID {
				t.Errorf("%s: the facts do not carry the two observations: %v", name, deny.Facts)
			}

			// Two statements, never merged into one, and each the one its
			// fact has.
			if len(deny.Notes) != 2 || deny.Notes[0] != "Broker decided:  "+decision.Summary() ||
				deny.Notes[1] != "Client observed: "+testAttempt(client).Observed {
				t.Errorf("%s: broker and client are not reported as their two statements: %q", name, deny.Notes)
			}

			if deny.Passed() {
				if deny.Detail != "" || deny.Facts["deny_reason"] == "" || recorded.Facts["deny_record"] == "" {
					t.Errorf("%s: a proven denial must carry its reason and its record, and no explanation of a failure", name)
				}
			} else {
				if deny.Detail == "" || deny.Facts["deny_detail"] != deny.Detail {
					t.Errorf("%s: a failed deny does not say why", name)
				}
				if recorded.Detail == "" || recorded.Facts["deny_recorded_detail"] != recorded.Detail {
					t.Errorf("%s: a failed deny_recorded does not say why", name)
				}
				if _, claimed := deny.Facts["deny_reason"]; claimed {
					t.Errorf("%s: a reason is reported for a denial that was not proven", name)
				}
				if _, claimed := recorded.Facts["deny_record"]; claimed || len(recorded.Notes) != 0 {
					t.Errorf("%s: a record is reported as this attempt's although the check failed", name)
				}
			}

			// The verdict sentence must not say something the two statements
			// beside it contradict.
			says := func(text string) bool { return strings.Contains(deny.Detail, text) }
			undetermined := client != ClientNotSent &&
				decision.State != BrokerDenied && decision.State != BrokerAccepted
			if says("Not determined") != undetermined {
				t.Errorf("%s: 'Not determined' does not go with the two facts: %s", name, deny.Detail)
			}
			if says("no broker decision is attributed") && decision.State != BrokerNone {
				t.Errorf("%s: says no decision is attributed, beside %q: %s", name, decision.Summary(), deny.Detail)
			}
			if says("was never sent") != (client == ClientNotSent) {
				t.Errorf("%s: 'never sent' does not go with the client's statement: %s", name, deny.Detail)
			}
			if (says("acknowledged the publish") || says("received an acknowledgement")) != (client == ClientAcknowledged) {
				t.Errorf("%s: an acknowledgement is stated or missing against the client's statement: %s", name, deny.Detail)
			}
			// "Accepted" is the broker's word: it is said on a record that
			// says so, and not on an acknowledgement alone.
			accepted := client != ClientNotSent && decision.State == BrokerAccepted
			if says("it was accepted") != accepted {
				t.Errorf("%s: 'accepted' does not go with the two facts: %s", name, deny.Detail)
			}
			contradiction := (client == ClientAcknowledged && decision.State == BrokerDenied) ||
				(client == ClientNotSent && decision.State != BrokerNone && decision.State != BrokerUnreadable)
			if says("contradict each other") != contradiction {
				t.Errorf("%s: a contradiction is named or missing: %s", name, deny.Detail)
			}
			if strings.Contains(recorded.Detail, "as accepted") && decision.State != BrokerAccepted {
				t.Errorf("%s: deny_recorded says 'accepted', beside %q", name, decision.Summary())
			}
			if strings.Contains(recorded.Detail, "No decision record carries") && decision.State != BrokerNone {
				t.Errorf("%s: deny_recorded says nothing is on record, beside %q", name, decision.Summary())
			}

			// The client was never told "refused", so no result may say it was.
			for _, text := range append([]string{deny.Detail}, deny.Notes[1]) {
				if strings.Contains(text, "client was refused") || strings.Contains(text, "received a refusal") {
					t.Errorf("%s: an explicit refusal is attributed to the client: %s", name, text)
				}
			}
			for _, result := range []Result{deny, recorded} {
				for _, text := range append([]string{result.Detail}, result.Notes...) {
					if strings.Contains(text, "never-shown") {
						t.Errorf("%s: a password reached the report", name)
					}
				}
			}
		}
	}
}

// Each way of not proving the denial has its own sentence, so a reader is not
// left to guess which one happened.
func TestDenialResultsExplainEachFailureDifferently(t *testing.T) {
	none := Decision{State: BrokerNone, Why: "no decision record carries this run's client id x"}
	denied := Decision{State: BrokerDenied, Reason: "r", Record: "DENY"}
	recordedAccepted := Decision{State: BrokerAccepted, Why: "the broker recorded the publish as accepted"}

	accepted, _ := DenialResults(testAttempt(ClientAcknowledged), recordedAccepted)
	ackLost, _ := DenialResults(testAttempt(ClientUnacknowledged), recordedAccepted)
	neverSent, _ := DenialResults(testAttempt(ClientNotSent), none)
	lost, _ := DenialResults(testAttempt(ClientUnacknowledged), none)
	unread, _ := DenialResults(testAttempt(ClientUnacknowledged), Decision{State: BrokerUnreadable, Why: "w"})
	// A record under this run's id although the client never sent anything,
	// or although it was acknowledged: neither check passes on it.
	odd, oddRecorded := DenialResults(testAttempt(ClientNotSent), denied)
	both, bothRecorded := DenialResults(testAttempt(ClientAcknowledged), denied)

	details := map[string]struct{ detail, says string }{
		"accepted":                 {accepted.Detail, "it was accepted, not refused"},
		"accepted, ack lost":       {ackLost.Detail, "although the client received no acknowledgement"},
		"never sent":               {neverSent.Detail, "A client that cannot complete is not a refusal"},
		"lost":                     {lost.Detail, "An unacknowledged publish alone does not show a refusal"},
		"records unreadable":       {unread.Detail, "the broker's decision records could not be read"},
		"never sent, yet recorded": {odd.Detail, "the two contradict each other"},
		"acknowledged, yet denied": {both.Detail, "the two contradict each other"},
		"never sent, the record":   {oddRecorded.Detail, "the client never sent the publish"},
		"acknowledged, the record": {bothRecorded.Detail, "the client received an acknowledgement"},
	}
	seen := map[string]string{}
	for name, c := range details {
		if !strings.Contains(c.detail, c.says) {
			t.Errorf("%s: the explanation does not say %q:\n%s", name, c.says, c.detail)
		}
		if other, dup := seen[c.detail]; dup {
			t.Errorf("%s and %s share one explanation: %s", name, other, c.detail)
		}
		seen[c.detail] = name
	}
	if oddRecorded.Passed() || bothRecorded.Passed() {
		t.Error("a record the client's own observation contradicts was attributed to the attempt")
	}
}

func TestLookUpDecisionWithoutATokenIsNotDetermined(t *testing.T) {
	var env Environment
	got := env.LookUpDecision(context.Background(), "", testAttempt(ClientUnacknowledged))
	if got.State != BrokerUnreadable || !strings.Contains(got.Why, "sign-in failed") {
		t.Errorf("without a token: %q (%s)", got.State, got.Why)
	}
}
