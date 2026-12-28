package verification

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/RainerGewalt/TrailMQ/internal/mqtt"
)

// connect opens an authenticated MQTT session over TLS against the broker.
func (e *Environment) connect(ctx context.Context, id Identity) (*mqtt.Client, error) {
	return mqtt.Connect(ctx, mqtt.Options{
		Address:  e.Endpoints.MQTTOverTLS(),
		ClientID: id.ClientID,
		Username: id.Username,
		Password: id.Password,
		CACert:   e.caCert,
		// The demo certificate is issued for localhost among other names, and
		// the address may carry a non-default port.
		ServerName: "localhost",
	})
}

// AuthenticatedMQTT proves the TLS listener accepts a valid identity.
//
// It subscribes as well as connecting: a broker that accepts a connection but
// refuses every subscription has not demonstrated a usable listener.
func (e *Environment) AuthenticatedMQTT(ctx context.Context, id Identity) Result {
	const key, title = "tls_listener", "MQTT TLS listener accepts authenticated clients"

	client, err := e.connect(ctx, id)
	if err != nil {
		return fail(key, title, "TLS connect or authentication failed on "+
			e.Endpoints.MQTTOverTLS()+": "+firstLine(err.Error()))
	}
	defer client.Close()

	if err := client.Subscribe(ctx, "trailmq/#", 0); err != nil {
		return fail(key, title, "connected, but subscribing failed: "+firstLine(err.Error()))
	}
	return pass(key, title)
}

// DeliverySpec describes one publish and the observation that proves it
// arrived.
type DeliverySpec struct {
	Publisher  Identity
	Subscriber Identity
	// Filter is what the subscriber listens on; Topic is what the publisher
	// sends to. They differ so a scenario can prove a wildcard subscription
	// receives a specific topic.
	Filter  string
	Topic   string
	Payload []byte
	// Wait bounds how long delivery may take.
	Wait time.Duration
}

func (s DeliverySpec) wait() time.Duration {
	if s.Wait <= 0 {
		return 15 * time.Second
	}
	return s.Wait
}

// PublishAndObserve proves an authorized publish reaches a subscriber.
//
// The distinction this makes is the whole point: the payload is observed
// arriving at a second, independently authenticated client, not merely
// acknowledged by the broker. "Accepted" and "delivered" are different claims,
// and only the second one says the message got somewhere.
func (e *Environment) PublishAndObserve(ctx context.Context, spec DeliverySpec) Result {
	const key = "allow"
	title := "Authorized publish reached the subscriber"

	subscriber, err := e.connect(ctx, spec.Subscriber)
	if err != nil {
		return fail(key, title, "the subscriber could not connect: "+firstLine(err.Error()))
	}
	defer subscriber.Close()

	if err := subscriber.Subscribe(ctx, spec.Filter, 1); err != nil {
		return fail(key, title, "the subscriber could not subscribe to "+spec.Filter+
			": "+firstLine(err.Error()))
	}

	publisher, err := e.connect(ctx, spec.Publisher)
	if err != nil {
		return fail(key, title, "the publisher could not connect: "+firstLine(err.Error()))
	}
	defer publisher.Close()

	if err := publisher.Publish(ctx, spec.Topic, spec.Payload, 1); err != nil {
		if errors.Is(err, mqtt.ErrUnacknowledged) {
			return fail(key, title, "the broker did not acknowledge a publish that should have been allowed: "+
				spec.Publisher.Username+" → "+spec.Topic)
		}
		return fail(key, title, "publishing failed: "+firstLine(err.Error()))
	}

	// Messages other than the one under test can arrive on a wildcard filter,
	// so the payload is matched rather than the first delivery counted.
	deadline := time.Now().Add(spec.wait())
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return fail(key, title, "nothing arrived on "+spec.Filter+
				" within "+spec.wait().String())
		}

		msg, err := subscriber.Receive(ctx, remaining)
		if err != nil {
			return fail(key, title, "nothing arrived on "+spec.Filter+": "+firstLine(err.Error()))
		}
		if msg.Topic == spec.Topic && bytes.Equal(msg.Payload, spec.Payload) {
			return pass(key, title).withFact("delivered_topic", msg.Topic)
		}
	}
}

// DenialSpec describes a publish the access policy is expected to refuse.
//
// Publisher.ClientID has to be unique to the run and used for nothing else:
// it is the only thing that ties the broker's decision record to this attempt
// rather than to an earlier run or another client of the same user.
type DenialSpec struct {
	Publisher Identity
	Topic     string
	Payload   []byte
}

// What a client observed of its own publish.
//
// These are the values of the result file's deny_client key. The shell proof
// has the same three and a fourth, "stopped", for a client that left no
// trace; see DenialResults.
const (
	// ClientAcknowledged: the broker sent a PUBACK.
	ClientAcknowledged = "acknowledged"
	// ClientUnacknowledged: the PUBLISH was sent and no PUBACK came back.
	ClientUnacknowledged = "unacknowledged"
	// ClientNotSent: the PUBLISH never left — the client could not connect,
	// was not let in, or could not write.
	ClientNotSent = "not_sent"
)

// Attempt is one publish and what its client observed.
type Attempt struct {
	Spec DenialSpec
	// NotBefore is the backend's time just before the attempt. A decision
	// record dated earlier cannot be this attempt's.
	NotBefore time.Time
	// Client is one of the Client… constants.
	Client string
	// Observed says the same in words, including the client's own error.
	Observed string
}

// AttemptPublish sends a QoS 1 publish and reports what the client saw.
//
// It draws no conclusion. MQTT 3.1.1 has no negative acknowledgement: TrailMQ
// answers a publish its policy denies by closing the connection, and a network
// fault does the same. A client that could not even connect has seen less
// still. Whether the broker refused the publish is established separately, by
// LookUpDecision, from the broker's own record.
func (e *Environment) AttemptPublish(ctx context.Context, spec DenialSpec) Attempt {
	attempt := Attempt{Spec: spec, NotBefore: e.backendTime(ctx)}

	// One limit for the whole attempt, from connecting to the acknowledgement.
	limit := e.clientTimeout()
	ctx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()

	client, err := mqtt.Connect(ctx, mqtt.Options{
		Address:    e.Endpoints.MQTTOverTLS(),
		ClientID:   spec.Publisher.ClientID,
		Username:   spec.Publisher.Username,
		Password:   spec.Publisher.Password,
		CACert:     e.caCert,
		ServerName: "localhost",
		Timeout:    limit,
		AckTimeout: limit,
	})
	if err != nil {
		attempt.Client = ClientNotSent
		attempt.Observed = "the publish was never sent: " + firstLine(err.Error())
		return attempt
	}
	defer client.Close()

	err = client.Publish(ctx, spec.Topic, spec.Payload, 1)
	switch {
	case err == nil:
		attempt.Client = ClientAcknowledged
		attempt.Observed = "the broker acknowledged the publish"
	case errors.Is(err, mqtt.ErrUnacknowledged) && errors.Is(err, mqtt.ErrClosed):
		attempt.Client = ClientUnacknowledged
		attempt.Observed = "no acknowledgement; the connection ended after the PUBLISH was sent"
	case errors.Is(err, mqtt.ErrUnacknowledged):
		attempt.Client = ClientUnacknowledged
		attempt.Observed = fmt.Sprintf("the PUBLISH was sent and no acknowledgement had arrived when the client was stopped after %ds",
			int(limit/time.Second))
	default:
		attempt.Client = ClientNotSent
		attempt.Observed = "the publish was never sent: " + firstLine(err.Error())
	}
	return attempt
}

// backendTime reads the stack's clock from the Date header of its readiness
// endpoint, falling back to this machine's.
//
// The decision record is stamped inside the stack. Under Docker Desktop that
// clock belongs to a virtual machine and can drift from the host's, so a
// comparison against the local clock could reject a genuine record or admit a
// stale one.
func (e *Environment) backendTime(ctx context.Context) time.Time {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, e.Endpoints.Ready(), nil)
	if err == nil {
		if resp, err := httpClient().Do(req); err == nil {
			resp.Body.Close()
			if at, err := http.ParseTime(resp.Header.Get("Date")); err == nil {
				return at.UTC()
			}
		}
	}
	return time.Now().UTC().Truncate(time.Second)
}

// Payload builds a payload that is unique to this run, so an observation
// cannot be satisfied by a retained or replayed message from an earlier one.
func Payload(format string, args ...any) []byte {
	return []byte(fmt.Sprintf(format, args...))
}
