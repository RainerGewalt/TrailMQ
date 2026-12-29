package verification

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// What the broker's decision records say about one attempt.
//
// These are the values of the result file's deny_broker key, and the shell
// proof's (scripts/verify.sh) are the same six.
const (
	// BrokerDenied: exactly one refusal carries the attempt's client id and
	// names its user, its action and its topic.
	BrokerDenied = "denied"
	// BrokerAccepted: the publish is on record as allowed.
	BrokerAccepted = "accepted"
	// BrokerNone: nothing is recorded under the attempt's client id.
	BrokerNone = "none"
	// BrokerSeveral: more than one refusal carries the client id, so none of
	// them can be said to be this attempt's.
	BrokerSeveral = "several"
	// BrokerContradicted: a refusal carries the client id but describes a
	// different user, action, topic or time.
	BrokerContradicted = "contradicted"
	// BrokerUnreadable: the records could not be read or understood.
	BrokerUnreadable = "unreadable"
)

// Decision is what the broker recorded about an attempt.
type Decision struct {
	// State is one of the Broker… constants.
	State string
	// Why explains every state other than BrokerDenied, as a clause without
	// capital or full stop so it can be embedded or stood alone.
	Why string
	// Record is the refusal on one line, and Reason the broker's stated
	// reason. Both are set only for BrokerDenied.
	Record string
	Reason string

	// transient marks an answer that may be different a moment later: a
	// record that is not written yet, or an API that is briefly unavailable.
	transient bool
}

// Summary is the broker's side of the report, in a few words.
func (d Decision) Summary() string {
	switch d.State {
	case BrokerDenied:
		return "denied — " + d.Reason
	case BrokerAccepted:
		return "accepted — the publish is recorded as allowed"
	case BrokerNone:
		return "no decision is attributed to this attempt"
	case BrokerSeveral:
		return "not attributable — several records carry this run's client id"
	case BrokerContradicted:
		return "the records contradict the attempt"
	default:
		return "unknown — the decision records could not be read"
	}
}

// clause is the same fact as part of a sentence.
func (d Decision) clause() string {
	switch d.State {
	case BrokerDenied:
		return "the broker recorded a refusal"
	case BrokerAccepted:
		return "the broker recorded the publish as allowed"
	case BrokerNone:
		return "no broker decision is attributed to this attempt"
	case BrokerSeveral:
		return "several refusal records carry this run's client id"
	case BrokerContradicted:
		return "the refusal recorded under this run's client id does not match the attempt"
	default:
		return "the broker's decision records could not be read"
	}
}

// LookUpDecision asks the broker what it decided about an attempt.
//
// The source is the REST API's MQTT decision records, filtered by client id,
// because that is the only place a refusal is tied to the client that caused
// it. The backend's log line for the same refusal carries user, action and
// topic but no client id, so it cannot tell this attempt from an earlier run's
// or from somebody else's — which is why it is no longer read at all.
//
// The broker writes its record a moment after it has dealt with the publish,
// so the record is looked up for up to RecordWait — also when the client was
// acknowledged, because the record then says the same from the broker's side.
// A publish that was never sent cannot have produced a record; it is looked up
// once, and a record found then contradicts the client.
func (e *Environment) LookUpDecision(ctx context.Context, token string, attempt Attempt) Decision {
	if token == "" {
		return Decision{State: BrokerUnreadable,
			Why: "the API sign-in failed, so the decision records could not be read"}
	}
	wait := e.recordWait()
	if attempt.Client == ClientNotSent {
		wait = 0
	}

	path := "/audit/messages?clientId=" + url.QueryEscape(attempt.Spec.Publisher.ClientID) + "&limit=100"
	deadline := time.Now().Add(wait)

	for {
		decision := e.readDecision(ctx, token, path, attempt)
		if !decision.transient || !time.Now().Before(deadline) {
			return decision
		}

		select {
		case <-ctx.Done():
			return decision
		case <-time.After(500 * time.Millisecond):
		}
	}
}

func (e *Environment) readDecision(ctx context.Context, token, path string, attempt Attempt) Decision {
	body, resp, err := e.get(ctx, token, path)
	if err != nil {
		return Decision{State: BrokerUnreadable, transient: true,
			Why: "the API did not answer the lookup (" + firstLine(err.Error()) + ")"}
	}
	if resp.StatusCode != http.StatusOK {
		// Retried as well: the API limits request rates per client address,
		// and a second run or an open Web UI can use the budget up for a
		// second.
		return Decision{State: BrokerUnreadable, transient: true,
			Why: "the API did not answer the lookup (HTTP " + resp.Status + ")"}
	}
	return judgeRecords(body, attempt)
}

// judgeRecords decides what the API's answer says about an attempt. Separated
// from the request so every way of being wrong can be tested against real
// answer shapes without a running stack.
//
// The rules, in order, are those of scripts/decision-records.awk, which reads
// the same answers for the shell proof. .github/scripts/proof-records.tsv
// lists crafted answers and what each of the two must make of them.
func judgeRecords(body []byte, attempt Attempt) Decision {
	records, err := readRecords(body)
	if err != nil {
		return Decision{State: BrokerUnreadable, Why: err.Error()}
	}

	id := attempt.Spec.Publisher.ClientID
	topic := attempt.Spec.Topic
	user := attempt.Spec.Publisher.Username

	// The server filters by client id already. Filtering again means a server
	// that ignored the filter cannot hand over somebody else's refusal.
	var refusals, accepted int
	var found auditRecord
	for _, record := range records {
		if record.ClientID != id {
			continue
		}
		switch {
		case strings.HasSuffix(record.Action, ".denied") || record.DeniedAction != "":
			refusals++
			found = record
		case (record.Action == "publish" || record.Action == "value_change") && record.Topic == topic:
			// A message the broker took is recorded as "value_change" when
			// its payload differs from the topic's last one, and as "publish"
			// otherwise.
			accepted++
		}
	}

	switch {
	case accepted > 0:
		return Decision{State: BrokerAccepted,
			Why: "the broker recorded the publish from client id " + id + " to " + topic + " as accepted"}
	case refusals == 0:
		return Decision{State: BrokerNone, transient: true,
			Why: "no decision record carries this run's client id " + id +
				"; denials from earlier runs, other users or other topics are not counted"}
	case refusals > 1:
		return Decision{State: BrokerSeveral,
			Why: fmt.Sprintf("%d refusal records carry this run's client id %s; exactly one was expected, so the attempt cannot be attributed", refusals, id)}
	}

	if found.Action != "mqtt.publish.denied" || found.DeniedAction != "publish" ||
		found.DeniedTopic != topic || found.User != user {
		action := found.DeniedAction
		if action == "" {
			action = "?"
		}
		return Decision{State: BrokerContradicted,
			Why: fmt.Sprintf("the refusal recorded for client id %s does not match the attempt: it names user %q, action %s, topic %q",
				id, found.User, action, found.DeniedTopic)}
	}

	at, ok := parseRecordTime(found.Timestamp)
	if !ok {
		return Decision{State: BrokerUnreadable,
			Why: "the record for client id " + id + " carries no usable timestamp"}
	}
	// Compared by the second. The reference comes from an HTTP Date header,
	// which has no finer resolution, and the client id is unique to the run —
	// the time only has to rule out a record that is plainly older.
	notBefore := attempt.NotBefore.UTC().Truncate(time.Second)
	if at.UTC().Truncate(time.Second).Before(notBefore) {
		return Decision{State: BrokerContradicted,
			Why: fmt.Sprintf("the refusal recorded for client id %s is dated %s, before this attempt started (%s)",
				id, found.Timestamp, notBefore.Format("2006-01-02T15:04:05Z"))}
	}
	if found.Reason == "" {
		return Decision{State: BrokerUnreadable,
			Why: "the record for client id " + id + " carries no reason"}
	}

	return Decision{
		State:  BrokerDenied,
		Reason: found.Reason,
		Record: fmt.Sprintf("DENY client=%q user=%q action=%s topic=%q reason=%s recorded=%s",
			id, found.User, found.DeniedAction, found.DeniedTopic, found.Reason, found.Timestamp),
	}
}

// DenialResults turns the two observations into the two checks of the proof.
//
// There is one verdict, and the two checks stand or fall with it: the publish
// counts as blocked ("deny"), and the record as this attempt's
// ("deny_recorded"), only when the broker recorded a refusal under this run's
// client id and the client sent the publish and was left without an
// acknowledgement. Each alone is not enough — a client is cut off by a network
// fault exactly as it is by a refusal, and a record the client's own
// observation contradicts is not this attempt's. Every other pair is a
// different outcome, a contradiction or not determined, and each says which.
//
// "It was accepted" is said only on a record that says so. An acknowledgement
// the client received is the client's observation; where the records do not
// confirm it, the outcome is not determined.
//
// The sentence is put together from the two facts reported beside it, as
// "Broker decided" and "Client observed". No explicit refusal is attributed to
// the client: over MQTT 3.1.1 it never receives one.
//
// The table is the shell proof's (scripts/verify.sh), which has one more
// client state: a mosquitto client that is stopped, killed or lost leaves no
// trace, so the shell proof cannot always tell whether the PUBLISH was sent
// or acknowledged. This client always can.
func DenialResults(attempt Attempt, decision Decision) (deny, recorded Result) {
	const (
		denyKey, denyTitle         = "deny", "Unauthorized publish was blocked"
		recordedKey, recordedTitle = "deny_recorded", "Denial recorded and attributed to this attempt"
	)
	topic, user, id := attempt.Spec.Topic, attempt.Spec.Publisher.Username, attempt.Spec.Publisher.ClientID

	var why, recordedWhy string
	switch {
	case attempt.Client == ClientUnacknowledged && decision.State == BrokerDenied:
		// The one pair that proves the denial.
	case attempt.Client == ClientAcknowledged && decision.State == BrokerDenied:
		why = "The client received an acknowledgement, yet a refusal is recorded under this run's client id: the two contradict each other, so the refusal is not attributed to this attempt."
		recordedWhy = "A refusal is recorded under this run's client id " + id +
			", but the client received an acknowledgement, so the record is not attributed to this attempt."
	case attempt.Client == ClientAcknowledged && decision.State == BrokerAccepted:
		why = "The broker acknowledged the publish to " + topic + " from " + user +
			" and recorded it as allowed: it was accepted, not refused."
	case attempt.Client == ClientAcknowledged:
		why = "Not determined: the client received an acknowledgement, but " + decision.clause() +
			", so the records do not confirm that the publish was accepted."
	case attempt.Client == ClientNotSent && (decision.State == BrokerNone || decision.State == BrokerUnreadable):
		why = "The restricted publish was never sent, so nothing was decided. A client that cannot complete is not a refusal."
	case attempt.Client == ClientNotSent:
		why = "The restricted publish was never sent, yet the broker's records carry this run's client id: the two contradict each other, so nothing is attributed to this attempt."
		if decision.State == BrokerDenied {
			recordedWhy = "A refusal is recorded under this run's client id " + id +
				", but the client never sent the publish, so the record is not attributed to this attempt."
		}
	case decision.State == BrokerAccepted:
		why = "The broker recorded the publish to " + topic + " from " + user +
			" as allowed, although the client received no acknowledgement: it was accepted, not refused."
	default:
		why = "Not determined: the publish was sent and not acknowledged, but " + decision.clause() +
			". An unacknowledged publish alone does not show a refusal."
	}

	if why == "" {
		deny = pass(denyKey, denyTitle).
			withFact("deny_reason", decision.Reason).
			// Kept for readers of earlier result files. A refusal at connect
			// no longer passes: it is not a decision about this topic.
			withFact("denied_at", "publish")
	} else {
		deny = fail(denyKey, denyTitle, why).withFact("deny_detail", why)
	}
	deny = deny.
		withFact("deny_client_id", id).
		withFact("deny_client", attempt.Client).
		withFact("deny_broker", decision.State)
	deny.Notes = []string{
		"Broker decided:  " + decision.Summary(),
		"Client observed: " + attempt.Observed,
	}

	if why == "" {
		recorded = pass(recordedKey, recordedTitle).withFact("deny_record", decision.Record)
		recorded.Notes = []string{decision.Record}
	} else {
		if recordedWhy == "" {
			recordedWhy = sentence(decision.Why)
		}
		recorded = fail(recordedKey, recordedTitle, recordedWhy).withFact("deny_recorded_detail", recordedWhy)
	}
	return deny, recorded
}

// ProveDenial makes the attempt, asks the broker what it decided, and returns
// the two checks. token is an API token of an identity allowed to read the
// decision records; an empty one fails both checks as not determined.
func (e *Environment) ProveDenial(ctx context.Context, token string, spec DenialSpec) (deny, recorded Result) {
	attempt := e.AttemptPublish(ctx, spec)
	decision := e.LookUpDecision(ctx, token, attempt)
	return DenialResults(attempt, decision)
}

// sentence turns an explanation clause into a line of its own.
func sentence(clause string) string {
	if clause == "" {
		return ""
	}
	return strings.ToUpper(clause[:1]) + clause[1:] + "."
}
