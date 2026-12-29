package scenario

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"strings"

	"github.com/RainerGewalt/TrailMQ/internal/verification"
)

// Outcome is what running one step produced.
//
// It carries both the narrative from the scenario file and the observation
// from the probe, so a presenter can show either without re-deriving one from
// the other.
type Outcome struct {
	Step Step
	// Actor is the participant, when the step had one.
	Actor Actor
	// Result is the probe's observation.
	Result verification.Result
	// Technical is the disclosure-level-3 detail, as ordered label/value
	// pairs. Ordered because it is read as a record, not a map.
	Technical []Field
}

type Field struct {
	Label string
	Value string
}

func (o Outcome) Succeeded() bool { return o.Result.Passed() }

// Run executes a scenario against a running evaluation.
//
// Every step goes through the verification probes rather than through
// scenario-specific code. That is what keeps a demonstration honest: the demo
// can only show what the product proof can also assert, and the two cannot
// drift into telling different stories about the same behaviour.
func Run(ctx context.Context, sc *Scenario, env *verification.Environment) ([]Outcome, error) {
	outcomes := make([]Outcome, 0, len(sc.Steps))

	r, err := newRun(sc, env)
	if err != nil {
		return outcomes, err
	}

	for _, step := range sc.Steps {
		outcome, err := r.step(ctx, step)
		if err != nil {
			return outcomes, err
		}
		outcomes = append(outcomes, outcome)

		// A scenario is a narrative: once one step has not happened, the
		// following ones would describe consequences of an event that did not
		// occur.
		if !outcome.Succeeded() {
			break
		}
	}
	return outcomes, nil
}

// run is the state one execution of a scenario carries between its steps.
type run struct {
	sc  *Scenario
	env *verification.Environment

	// id marks every client id of this execution. The broker attributes a
	// decision record by client id, so the plant-facing name alone would let
	// yesterday's demonstration stand in for today's.
	id string

	// recorded holds, per topic, what the broker recorded about the publish a
	// publish_denied step attempted. A decision_record step reports that —
	// the record of this execution's own attempt — instead of searching for
	// any denial of the topic.
	recorded map[string]verification.Result
}

func newRun(sc *Scenario, env *verification.Environment) (*run, error) {
	raw := make([]byte, 4)
	if _, err := rand.Read(raw); err != nil {
		return nil, fmt.Errorf("could not draw a run id: %w", err)
	}
	return &run{
		sc:       sc,
		env:      env,
		id:       hex.EncodeToString(raw),
		recorded: map[string]verification.Result{},
	}, nil
}

func (r *run) step(ctx context.Context, step Step) (Outcome, error) {
	env := r.env
	outcome := Outcome{Step: step}

	switch step.Kind {
	case PublishDenied:
		actor, id, err := r.identity(step.Actor)
		if err != nil {
			return outcome, err
		}
		outcome.Actor = actor

		deny, recorded := env.ProveDenial(ctx, r.readerToken(ctx), verification.DenialSpec{
			Publisher: id,
			Topic:     step.Topic,
			Payload:   []byte(step.Payload),
		})
		r.recorded[step.Topic] = recorded

		outcome.Result = deny
		outcome.Technical = []Field{
			{"Client", id.ClientID},
			{"Identity", actor.Identity},
			{"Action", "publish"},
			{"Topic", step.Topic},
		}
		// A decision is named only where the proof established one. For a
		// step that failed, the observations below are the whole account.
		if deny.Passed() {
			outcome.Technical = append(outcome.Technical, Field{"Decision", "DENIED"})
		}
		outcome.Technical = append(outcome.Technical, observations(deny)...)

	case PublishDelivered:
		actor, publisher, err := r.identity(step.Actor)
		if err != nil {
			return outcome, err
		}
		outcome.Actor = actor

		_, observer, err := r.identity(step.Observer)
		if err != nil {
			return outcome, err
		}

		payload := []byte(step.Payload)
		outcome.Result = env.PublishAndObserve(ctx, verification.DeliverySpec{
			Publisher:  publisher,
			Subscriber: observer,
			Filter:     step.Filter,
			Topic:      step.Topic,
			Payload:    payload,
		})
		outcome.Technical = []Field{
			{"Client", publisher.ClientID},
			{"Identity", actor.Identity},
			{"Action", "publish"},
			{"Topic", step.Topic},
			{"Observed on", step.Filter},
			{"Decision", decisionWord(outcome.Result.Passed(), "ALLOWED", "NOT DELIVERED")},
		}

	case DecisionRecord:
		recorded, attempted := r.recorded[step.Topic]
		if !attempted {
			// Nothing is looked up: a denial of this topic found without an
			// attempt of this execution behind it would be somebody else's.
			recorded = verification.Result{
				Key:    "deny_recorded",
				Title:  "Denial recorded and attributed to this attempt",
				Status: verification.Fail,
				Detail: "No publish to " + step.Topic + " was attempted earlier in this scenario, so there is no decision of this run to look up.",
			}
		}
		outcome.Result = recorded
		outcome.Technical = []Field{{"Topic", step.Topic}}
		if record, ok := outcome.Result.Facts["deny_record"]; ok {
			outcome.Technical = append(outcome.Technical, Field{"Record", record})
		}

	default:
		return outcome, fmt.Errorf("step %q has unknown kind %q", step.ID, step.Kind)
	}

	return outcome, nil
}

// identity binds a scenario actor to a real evaluation identity.
//
// The client id is the scenario's plant-facing name followed by this
// execution's id — "line07-hmi-3f9a1c2e" — so the decision record still reads
// in plant vocabulary and can still be told apart from every other time the
// scenario was shown.
func (r *run) identity(key string) (Actor, verification.Identity, error) {
	actor, ok := r.sc.Actor(key)
	if !ok {
		return Actor{}, verification.Identity{}, fmt.Errorf("the scenario does not define actor %q", key)
	}

	id, err := r.env.Identity(actor.Identity, actor.Client+"-"+r.id)
	if err != nil {
		return actor, verification.Identity{}, fmt.Errorf(
			"actor %q needs the evaluation identity %q: %w", actor.Key, actor.Identity, err)
	}
	return actor, id, nil
}

// readerToken signs in as the evaluation's administrator, whose role may read
// the decision records. A failed sign-in yields no token, and the lookup then
// reports the decision as not determined rather than guessing.
func (r *run) readerToken(ctx context.Context) string {
	admin, err := r.env.Identity("testadmin", "")
	if err != nil {
		return ""
	}
	_, token := r.env.APIAuthentication(ctx, admin)
	return token
}

// observations turns a result's notes — "Broker decided: …", "Client
// observed: …" — into fields, keeping the two statements apart.
func observations(result verification.Result) []Field {
	var fields []Field
	for _, note := range result.Notes {
		label, value, ok := strings.Cut(note, ":")
		if !ok {
			continue
		}
		fields = append(fields, Field{strings.TrimSpace(label), strings.TrimSpace(value)})
	}
	return fields
}

func decisionWord(ok bool, expected, unexpected string) string {
	if ok {
		return expected
	}
	return unexpected
}
