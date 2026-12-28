package main

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/RainerGewalt/TrailMQ/internal/output"
)

// The decision proof is itself a gate, and a gate that is only ever run
// against a working stack proves nothing about what it would do with a broken
// one. These tests stage one situation at a time — a broker that refuses, a
// client that cannot connect, a denial that belongs to somebody else — run the
// real `trailmq verify` against it, and hold the answer to
// .github/scripts/proof-cases.tsv.
//
// The shell proof is held to the same table by
// .github/scripts/proof-controls.sh, so a situation the two implementations
// answer differently fails one of the two.
//
// Nothing is started or contacted. The stack is a TLS listener that speaks
// enough MQTT 3.1.1, an HTTP server that answers like the REST API, and this
// test binary standing in for the docker command. Their answers are shaped
// after a real 3.1.2 stack.
//
// The test drives the launcher only through run() and its documented
// environment, so it can be compiled against any revision of the proof.

const (
	standInSwitch = "TRAILMQ_TEST_STAND_IN"
	standInLog    = "TRAILMQ_TEST_BACKEND_LOG"

	restrictedPrefix = "restricted/"
	proofTopic       = "restricted/ops/config"

	standInAdminPassword = "Stand-in_admin_1"
	standInUserPassword  = "Stand-in_user_1"
	standInToken         = "stand-in-token"

	// What the launcher says when it claims the whole proof held. It must
	// appear on success and must not appear otherwise.
	proofClaim = "kept its decision record"
)

// TestMain lets this binary be the docker command of the staged stack. The
// launcher asks docker whether the engine is there and which containers run;
// a revision that still reads decisions from the container log asks for that
// too, and gets the staged stack's log.
func TestMain(m *testing.M) {
	if os.Getenv(standInSwitch) == "docker" {
		os.Exit(standInDocker(os.Args[1:]))
	}
	code := m.Run()
	if standInDir != "" {
		os.RemoveAll(standInDir)
	}
	os.Exit(code)
}

func standInDocker(args []string) int {
	has := func(want string) bool {
		for _, arg := range args {
			if arg == want {
				return true
			}
		}
		return false
	}

	switch {
	case len(args) > 0 && (args[0] == "version" || args[0] == "info"):
		fmt.Println("29.0.0")
	case has("compose") && has("version"):
		fmt.Println("2.40.0")
	case has("compose") && has("ps"):
		for _, service := range []string{"backend", "frontend", "reverse-proxy"} {
			fmt.Printf(`{"Name":"trailmq-%s","Service":"%s","State":"running","Health":"healthy"}`+"\n",
				service, service)
		}
	case len(args) > 0 && args[0] == "logs":
		log, _ := os.ReadFile(os.Getenv(standInLog))
		os.Stdout.Write(log)
	default:
		fmt.Fprintf(os.Stderr, "stand-in docker: %s is not staged\n", strings.Join(args, " "))
		return 125
	}
	return 0
}

var (
	standInOnce sync.Once
	standInDir  string
	standInErr  error
)

// installStandInDocker puts a copy of this binary at the front of PATH under
// docker's name.
func installStandInDocker(t *testing.T) {
	t.Helper()
	standInOnce.Do(func() {
		self, err := os.Executable()
		if err != nil {
			standInErr = err
			return
		}
		dir, err := os.MkdirTemp("", "trailmq-stand-in-")
		if err != nil {
			standInErr = err
			return
		}
		name := "docker"
		if runtime.GOOS == "windows" {
			name = "docker.exe"
		}
		source, err := os.ReadFile(self)
		if err != nil {
			standInErr = err
			return
		}
		if err := os.WriteFile(filepath.Join(dir, name), source, 0o755); err != nil {
			standInErr = err
			return
		}
		standInDir = dir
	})
	if standInErr != nil {
		t.Fatalf("could not install the stand-in docker: %v", standInErr)
	}
	t.Setenv("PATH", standInDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv(standInSwitch, "docker")
	// Under -race a Go program waits a second before exiting, which the
	// launcher would pay on each of its docker calls. Only processes started
	// from here read this.
	t.Setenv("GORACE", strings.TrimSpace(os.Getenv("GORACE")+" atexit_sleep_ms=0"))
}

// ---------------------------------------------------------------------------
// The staged stack
// ---------------------------------------------------------------------------

type stagedRecord map[string]any

type stagedStack struct {
	t *testing.T

	mu sync.Mutex
	// What the restricted publish runs into and what the broker puts on
	// record for it — two settings that do not depend on each other, because
	// the client's view and the broker's record are two facts and a test may
	// stage any pair of them. Read through behaviour().
	//
	//   fault   cut-off (default), dropped, silent, acknowledged — the PUBLISH
	//           reaches the broker; unreachable, timeout, no-connack,
	//           tls-error, bad-credentials — it does not
	//   record  refusal (default), refusal-late, refusal-twice,
	//           refusal-other-topic, refusal-predated, refusal-other-user,
	//           refusal-of-subscribe, accepted, accepted-late, none
	fault  string
	record string
	// How the records API and the sign-in answer.
	api  string
	auth string
	// chain "invalid": the audit chain does not validate. allowed "foreign":
	// the allowed publish is acknowledged, and what reaches the subscribers
	// on its topic is another client's message.
	chain   string
	allowed string

	records     []stagedRecord
	logPath     string
	lookups     int
	signIns     int
	clientIDs   []string
	subscribers []*stagedSession
	// armed is set once an allowed publish has been delivered. The proof
	// makes its restricted attempt next, so a fault that has to strike before
	// the client says who it is strikes the first connection after that.
	armed bool
	// sawRestricted records that a restricted publish reached the broker.
	sawRestricted bool
	held          []net.Conn

	listener    net.Listener
	apiListener net.Listener
	serving     *tls.Config
	stranger    *tls.Config
	caPEM       []byte
	apiServer   *http.Server
	mqttPort    string
	httpPort    string
}

type stagedSession struct {
	conn     net.Conn
	clientID string
	user     string
	filters  []string
	write    sync.Mutex
	// silenced: the broker no longer answers this client.
	silenced bool
}

func newStagedStack(t *testing.T) *stagedStack {
	t.Helper()
	s := &stagedStack{t: t, fault: "cut-off", record: "refusal", api: "ok", auth: "ok"}

	var err error
	s.serving, s.caPEM, err = selfSignedTLS()
	if err != nil {
		t.Fatal(err)
	}
	s.stranger, _, err = selfSignedTLS()
	if err != nil {
		t.Fatal(err)
	}

	s.logPath = filepath.Join(t.TempDir(), "backend.log")
	if err := os.WriteFile(s.logPath, nil, 0o644); err != nil {
		t.Fatal(err)
	}

	s.listener, err = net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	_, s.mqttPort, _ = net.SplitHostPort(s.listener.Addr().String())

	s.apiListener, err = net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	_, s.httpPort, _ = net.SplitHostPort(s.apiListener.Addr().String())
	s.apiServer = &http.Server{Handler: s.apiHandler()}

	t.Cleanup(func() {
		s.listener.Close()
		s.apiServer.Close()
		s.mu.Lock()
		defer s.mu.Unlock()
		for _, conn := range s.held {
			conn.Close()
		}
	})
	return s
}

func selfSignedTLS() (*tls.Config, []byte, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	serial, err := rand.Int(rand.Reader, big.NewInt(1<<62))
	if err != nil {
		return nil, nil, err
	}
	template := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               pkix.Name{CommonName: "staged TrailMQ"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  true,
		DNSNames:              []string{"localhost"},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1")},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return nil, nil, err
	}
	config := &tls.Config{
		Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}},
		MinVersion:   tls.VersionTLS12,
	}
	return config, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), nil
}

// refusal puts a denial on record: in the API's records, and in the backend
// log as the broker writes it — without a client id.
func (s *stagedStack) refusal(clientID, user, action, topic string, at time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.records = append(s.records, stagedRecord{
		"timestamp":    at.UTC().Format("2006-01-02T15:04:05.000Z"),
		"clientId":     clientID,
		"topic":        "mqtt/auth",
		"action":       "mqtt." + action + ".denied",
		"payloadSize":  280,
		"valueChange":  true,
		"reason":       "acl_role_not_in_topic_scope",
		"user":         user,
		"deniedAction": action,
		"deniedTopic":  topic,
	})

	now := time.Now().UTC()
	line := fmt.Sprintf("%s %s [ACLMon] DENY user=%q roles=[publisher] action=%s topic=%q reason=acl_role_not_in_topic_scope\n",
		now.Format(time.RFC3339Nano), now.Format("2006/01/02 15:04:05"), user, action, topic)
	if f, err := os.OpenFile(s.logPath, os.O_APPEND|os.O_WRONLY, 0o644); err == nil {
		f.WriteString(line)
		f.Close()
	}
}

func (s *stagedStack) accepted(clientID, topic string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.records = append(s.records, stagedRecord{
		"timestamp": time.Now().UTC().Format("2006-01-02T15:04:05.000Z"),
		"clientId":  clientID,
		"topic":     topic,
		// As 3.1.2 records the first accepted publish of a payload on a
		// topic; a repeated payload is recorded with the action "publish".
		"action":      "value_change",
		"payloadSize": 17,
		"valueChange": true,
	})
}

// earlierRun is a denial left behind by an earlier proof. The client id is
// the one earlier revisions of the proof used for every run.
func (s *stagedStack) earlierRun() {
	s.refusal("trailmq-verify-sensor", "testuser", "publish", proofTopic, time.Now())
}

// behaviour reports what is staged for the restricted publish.
func (s *stagedStack) behaviour() (fault, record string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.fault, s.record
}

// set stages what the restricted publish runs into and what is recorded.
func (s *stagedStack) set(fault, record string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.fault, s.record = fault, record
}

// seen returns the client ids that have connected so far, and forgets them.
func (s *stagedStack) seen() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	ids := s.clientIDs
	s.clientIDs = nil
	return ids
}

// stage arranges the named case. The names are the table's; the shell
// controls stage the same situations under the same names.
func (s *stagedStack) stage(name string) bool {
	now := time.Now()

	switch name {
	case "healthy":
	case "healthy-among-other-denials":
		s.earlierRun()
		s.refusal("trailmq-verify-restricted-000000000000", "testuser", "publish", proofTopic, now)
		s.refusal("viewer-panel", "testviewer", "publish", proofTopic, now)
		s.refusal("docs-example-client", "testuser", "publish", proofTopic+"/x", now)
		s.refusal("docs-example-client", "testuser", "subscribe", proofTopic, now)
	case "healthy-run-repeated":
		// For the shell proof this row also withholds the broker's session
		// announcement, which its listener check used to wait for. The
		// launcher never depended on that; what remains here is the earlier
		// run's denial.
		s.earlierRun()
	case "healthy-without-announcement":
		// This stack never announces itself; the launcher does not wait for
		// it either.
	case "record-arrives-late":
		s.record = "refusal-late"
	case "api-busy-briefly":
		s.api = "busy-twice"
	case "sign-in-busy-briefly":
		s.auth = "busy-twice"
	case "refused-then-silence":
		s.fault = "silent"

	case "unreachable":
		s.fault, s.record = "unreachable", "none"
	case "unreachable-after-earlier-run":
		s.earlierRun()
		s.fault, s.record = "unreachable", "none"
	case "timeout-after-earlier-run":
		s.earlierRun()
		s.fault, s.record = "timeout", "none"
	case "tls-error-after-earlier-run":
		s.earlierRun()
		s.fault, s.record = "tls-error", "none"
	case "unreachable-after-other-user":
		s.refusal("viewer-panel", "testviewer", "publish", proofTopic, now)
		s.fault, s.record = "unreachable", "none"
	case "unreachable-after-subtopic":
		s.refusal("docs-example-client", "testuser", "publish", proofTopic+"/x", now)
		s.fault, s.record = "unreachable", "none"
	case "unreachable-after-subscribe":
		s.refusal("docs-example-client", "testuser", "subscribe", proofTopic, now)
		s.fault, s.record = "unreachable", "none"
	case "dropped-after-earlier-run":
		s.earlierRun()
		s.fault, s.record = "dropped", "none"
	case "sent-then-silence":
		s.fault, s.record = "silent", "none"
	case "dropped-and-server-ignores-filter":
		// One denial of the same user and topic, by another client: all a
		// reader that trusted the server's filter would need.
		s.refusal("docs-example-client", "testuser", "publish", proofTopic, now)
		s.fault, s.record = "dropped", "none"
		s.api = "unfiltered"

	case "bad-credentials":
		s.fault, s.record = "bad-credentials", "none"
	case "accepted":
		s.fault, s.record = "acknowledged", "accepted"
	case "accepted-record-arrives-late":
		s.fault, s.record = "acknowledged", "accepted-late"
	case "accepted-acknowledgement-lost":
		s.fault, s.record = "dropped", "accepted"
	case "refused-twice":
		s.record = "refusal-twice"
	case "refused-other-topic":
		s.record = "refusal-other-topic"
	case "refused-other-user":
		s.record = "refusal-other-user"
	case "refused-subscribe-under-run-id":
		s.record = "refusal-of-subscribe"
	case "record-predates-attempt":
		s.record = "refusal-predated"
	case "never-sent-but-recorded":
		s.fault = "unreachable"

	case "api-refuses-lookup":
		s.api = "unauthorized"
	case "api-answers-garbage":
		s.api = "garbage"
	case "sign-in-fails":
		s.auth = "fail"
	case "sign-in-stays-busy":
		s.auth = "busy"
	default:
		return false
	}
	return true
}

// write puts on record what is staged for the restricted publish of a client.
// It is written whatever the client goes through: a test may stage a record
// the client's view contradicts.
func (s *stagedStack) write(record, clientID, user, topic string, now time.Time) {
	switch record {
	case "refusal":
		s.refusal(clientID, user, "publish", topic, now)
	case "refusal-late":
		// The record becomes readable a moment after the client is cut off.
		go func() {
			time.Sleep(1500 * time.Millisecond)
			s.refusal(clientID, user, "publish", topic, time.Now())
		}()
	case "refusal-twice":
		s.refusal(clientID, user, "publish", topic, now)
		s.refusal(clientID, user, "publish", topic, now)
	case "refusal-other-topic":
		s.refusal(clientID, user, "publish", topic+"/x", now)
	case "refusal-predated":
		s.refusal(clientID, user, "publish", topic, time.Date(2020, 1, 1, 0, 0, 0, 0, time.UTC))
	case "refusal-other-user":
		s.refusal(clientID, "testviewer", "publish", topic, now)
	case "refusal-of-subscribe":
		s.refusal(clientID, user, "subscribe", topic, now)
	case "accepted":
		s.accepted(clientID, topic)
	case "accepted-late":
		go func() {
			time.Sleep(1500 * time.Millisecond)
			s.accepted(clientID, topic)
		}()
	case "none":
	}
}

// reaches reports whether a staged fault lets the PUBLISH get to the broker.
func reaches(fault string) bool {
	switch fault {
	case "unreachable", "timeout", "no-connack", "tls-error", "bad-credentials":
		return false
	}
	return true
}

// --- the broker -------------------------------------------------------------

func (s *stagedStack) acceptLoop() {
	for {
		conn, err := s.listener.Accept()
		if err != nil {
			return
		}

		s.mu.Lock()
		struck := s.armed
		if struck {
			s.armed = false
		}
		s.mu.Unlock()

		config := s.serving
		fault, _ := s.behaviour()
		if struck {
			switch fault {
			case "timeout":
				// Accepted and never answered.
				s.mu.Lock()
				s.held = append(s.held, conn)
				s.mu.Unlock()
				continue
			case "tls-error":
				config = s.stranger
			}
		}
		go s.serve(tls.Server(conn, config), struck)
	}
}

func (s *stagedStack) serve(conn net.Conn, struck bool) {
	defer conn.Close()
	session := &stagedSession{conn: conn}
	defer s.forget(session)

	for {
		conn.SetReadDeadline(time.Now().Add(30 * time.Second))
		kind, flags, body, err := readMQTTPacket(conn)
		if err != nil {
			return
		}

		switch kind {
		case 1: // CONNECT
			session.clientID, session.user = parseConnect(body)
			s.mu.Lock()
			s.clientIDs = append(s.clientIDs, session.clientID)
			s.mu.Unlock()
			if fault, _ := s.behaviour(); struck && fault == "bad-credentials" {
				session.send(2, 0, []byte{0, 5})
				return
			} else if struck && fault == "no-connack" {
				// The connection is taken, TLS and all, and CONNECT is never
				// answered.
				session.silenced = true
				continue
			}
			session.send(2, 0, []byte{0, 0})

		case 8: // SUBSCRIBE
			id := body[:2]
			filter, _ := mqttString(body[2:])
			s.mu.Lock()
			session.filters = append(session.filters, filter)
			s.subscribers = append(s.subscribers, session)
			s.mu.Unlock()
			session.send(9, 0, append(append([]byte{}, id...), 0))

		case 3: // PUBLISH
			topic, rest := mqttString(body)
			qos := (flags >> 1) & 3
			var id []byte
			if qos > 0 {
				id, rest = rest[:2], rest[2:]
			}
			if !s.publish(session, topic, rest, id) {
				return
			}

		case 12: // PINGREQ
			if !session.silenced {
				session.send(13, 0, nil)
			}

		case 14: // DISCONNECT
			return
		}
	}
}

// publish handles one PUBLISH and reports whether the connection stays open.
func (s *stagedStack) publish(session *stagedSession, topic string, payload, id []byte) bool {
	fault, record := s.behaviour()

	if !strings.HasPrefix(topic, restrictedPrefix) || session.user == "testadmin" {
		if s.allowed == "foreign" {
			payload = []byte(`{"value":19.9,"unit":"degC","verify":"another-client"}`)
		}
		s.deliver(topic, payload)
		// Armed before the acknowledgement, so the proof cannot open its next
		// connection ahead of the fault.
		s.mu.Lock()
		s.armed = true
		s.mu.Unlock()
		if !reaches(fault) {
			// The restricted publish will not get here, so what is staged as
			// on record for it is written now. The proof names its clients
			// "trailmq-verify-<role>-<run>", which gives the id of the one it
			// has yet to start.
			if restricted := strings.Replace(session.clientID, "-sensor-", "-restricted-", 1); restricted != session.clientID {
				// Dated a moment ahead: the proof takes its reference time
				// only when it starts the attempt, and the record is staged
				// as that attempt's.
				s.write(record, restricted, session.user, proofTopic, time.Now().Add(2*time.Second))
			}
		}
		if fault == "unreachable" {
			s.listener.Close()
		}
		if id != nil {
			session.send(4, 0, id)
		}
		return true
	}

	s.mu.Lock()
	s.sawRestricted = true
	s.mu.Unlock()

	s.write(record, session.clientID, session.user, topic, time.Now())

	switch fault {
	case "acknowledged":
		if id != nil {
			session.send(4, 0, id)
		}
		return true
	case "dropped":
		// The connection ends without a word.
		return false
	case "silent":
		// Nothing comes back and the connection stays open; the client has
		// to give up by itself.
		session.silenced = true
		return true
	}

	// A refused publish is answered the way 3.1.2 answers it: a DISCONNECT
	// packet, which MQTT 3.1.1 does not define for servers, and a closed
	// connection. No PUBACK.
	session.send(14, 0, nil)
	return false
}

func (s *stagedStack) deliver(topic string, payload []byte) {
	s.mu.Lock()
	targets := append([]*stagedSession{}, s.subscribers...)
	s.mu.Unlock()

	var body []byte
	body = binary.BigEndian.AppendUint16(body, uint16(len(topic)))
	body = append(body, topic...)
	body = append(body, payload...)

	for _, target := range targets {
		for _, filter := range target.filters {
			if filter == topic || (strings.HasSuffix(filter, "/#") && strings.HasPrefix(topic, strings.TrimSuffix(filter, "#"))) {
				target.send(3, 0, body)
				break
			}
		}
	}
}

func (s *stagedStack) forget(session *stagedSession) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i, known := range s.subscribers {
		if known == session {
			s.subscribers = append(s.subscribers[:i], s.subscribers[i+1:]...)
			return
		}
	}
}

func (c *stagedSession) send(kind, flags byte, body []byte) {
	c.write.Lock()
	defer c.write.Unlock()

	packet := []byte{kind<<4 | flags}
	n := len(body)
	for {
		digit := byte(n % 128)
		n /= 128
		if n > 0 {
			digit |= 0x80
		}
		packet = append(packet, digit)
		if n == 0 {
			break
		}
	}
	c.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	c.conn.Write(append(packet, body...))
}

func readMQTTPacket(r io.Reader) (kind, flags byte, body []byte, err error) {
	var header [1]byte
	if _, err = io.ReadFull(r, header[:]); err != nil {
		return
	}
	kind, flags = header[0]>>4, header[0]&0x0f

	length, shift := 0, 0
	for {
		var b [1]byte
		if _, err = io.ReadFull(r, b[:]); err != nil {
			return
		}
		length |= int(b[0]&0x7f) << shift
		if b[0]&0x80 == 0 {
			break
		}
		shift += 7
	}
	body = make([]byte, length)
	_, err = io.ReadFull(r, body)
	return
}

func mqttString(b []byte) (string, []byte) {
	if len(b) < 2 {
		return "", nil
	}
	n := int(binary.BigEndian.Uint16(b))
	if len(b) < 2+n {
		return "", nil
	}
	return string(b[2 : 2+n]), b[2+n:]
}

func parseConnect(body []byte) (clientID, user string) {
	_, rest := mqttString(body) // protocol name
	if len(rest) < 4 {
		return "", ""
	}
	flags := rest[1]
	rest = rest[4:] // level, flags, keepalive
	clientID, rest = mqttString(rest)
	if flags&0x80 != 0 {
		user, _ = mqttString(rest)
	}
	return clientID, user
}

// --- the REST API -----------------------------------------------------------

func (s *stagedStack) apiHandler() http.Handler {
	mux := http.NewServeMux()

	authorized := func(w http.ResponseWriter, r *http.Request) bool {
		if r.Header.Get("Authorization") == "Bearer "+standInToken {
			return true
		}
		http.Error(w, `{"code":"UNAUTHORIZED"}`, http.StatusUnauthorized)
		return false
	}

	mux.HandleFunc("/ready", func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"status":"ready"}`)
	})
	mux.HandleFunc("/api/v1/version", func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"version":"3.1.2"}`)
	})
	mux.HandleFunc("/api/v1/auth", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		s.signIns++
		signIns := s.signIns
		s.mu.Unlock()

		switch {
		case s.auth == "ok":
		case s.auth == "busy-twice" && signIns > 2:
		case s.auth == "busy" || s.auth == "busy-twice":
			http.Error(w, `{"code":"RATE_LIMIT","message":"Too many requests"}`, http.StatusTooManyRequests)
			return
		default:
			http.Error(w, `{"code":"UNAUTHORIZED"}`, http.StatusUnauthorized)
			return
		}
		io.WriteString(w, `{"token":"`+standInToken+`","expiresIn":3600}`)
	})
	mux.HandleFunc("/api/v1/audit/validatechain", func(w http.ResponseWriter, r *http.Request) {
		if !authorized(w, r) {
			return
		}
		if s.chain == "invalid" {
			io.WriteString(w, `{"valid":false,"checkedEntries":5}`)
			return
		}
		io.WriteString(w, `{"valid":true,"checkedEntries":5}`)
	})
	mux.HandleFunc("/api/v1/audit/messages", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		s.lookups++
		lookups := s.lookups
		s.mu.Unlock()

		switch s.api {
		case "unauthorized":
			http.Error(w, `{"code":"UNAUTHORIZED"}`, http.StatusUnauthorized)
			return
		case "garbage":
			io.WriteString(w, "<html><body>502 Bad Gateway</body></html>")
			return
		case "busy-twice":
			if lookups <= 2 {
				http.Error(w, `{"code":"RATE_LIMIT","message":"Too many requests"}`, http.StatusTooManyRequests)
				return
			}
		}
		if !authorized(w, r) {
			return
		}

		// Exact, case-sensitive match on the client id, newest first — as the
		// backend filters and orders. "unfiltered" is a server that ignores
		// the filter and hands over everybody's records.
		wanted := r.URL.Query().Get("clientId")
		items := []stagedRecord{}
		s.mu.Lock()
		for i := len(s.records) - 1; i >= 0; i-- {
			if wanted == "" || s.api == "unfiltered" || s.records[i]["clientId"] == wanted {
				items = append(items, s.records[i])
			}
		}
		s.mu.Unlock()

		json.NewEncoder(w).Encode(map[string]any{
			"filter": map[string]any{"clientId": wanted, "refusals": false},
			"items":  items, "limit": 100, "offset": 0, "total": len(items),
		})
	})
	return mux
}

// ---------------------------------------------------------------------------
// The installation the launcher finds
// ---------------------------------------------------------------------------

// install lays out a prepared installation pointing at the staged stack, as a
// first start would have left it. The secrets are placeholders.
//
// It also starts the stack: the case is staged by then, and nothing changes
// how the stack behaves once it is serving.
func (s *stagedStack) install(t *testing.T) {
	t.Helper()
	root := t.TempDir()

	go s.acceptLoop()
	go s.apiServer.Serve(s.apiListener)

	copyFile := func(parts ...string) {
		data, err := os.ReadFile(repoFile(t, parts...))
		if err != nil {
			t.Fatal(err)
		}
		target := filepath.Join(append([]string{root}, parts...)...)
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(target, data, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	copyFile("release.yaml")
	copyFile("recipes", "secure-mqtt-core", "docker-compose.yaml")
	copyFile("recipes", "secure-mqtt-core", "config.yaml")
	copyFile("scenarios", "unauthorized-machine-command.json")

	write := func(content string, parts ...string) {
		target := filepath.Join(append([]string{root}, parts...)...)
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(target, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("secure-mqtt-core\n", ".trailmq", "active-recipe")
	write(string(s.caPEM), "recipes", "secure-mqtt-core", "certs", "ca_cert.pem")
	write(standInAdminPassword+"\n", "recipes", "secure-mqtt-core", "secrets", "testadmin.pwd")
	write(standInUserPassword+"\n", "recipes", "secure-mqtt-core", "secrets", "testuser.pwd")

	t.Setenv("TRAILMQ_ROOT", root)
	t.Setenv("TRAILMQ_RELEASE_CONTRACT", "")
	t.Setenv("TRAILMQ_STATE_DIR", "")
	t.Setenv("TRAILMQ_HTTP_PORT", s.httpPort)
	t.Setenv("TRAILMQ_MQTT_TLS_PORT", s.mqttPort)
	t.Setenv("NO_COLOR", "1")
	t.Setenv(standInLog, s.logPath)
	// Short enough for a test, long enough for a loaded machine. Revisions
	// that do not know these settings wait their built-in times instead.
	t.Setenv("TRAILMQ_VERIFY_CLIENT_TIMEOUT", "2")
	t.Setenv("TRAILMQ_VERIFY_RECORD_WAIT", "4")

	installStandInDocker(t)
}

// ---------------------------------------------------------------------------
// The table
// ---------------------------------------------------------------------------

type proofCase struct {
	name, exit, deny, recorded, client, broker, says string
}

func readProofCases(t *testing.T) []proofCase {
	t.Helper()
	f, err := os.Open(repoFile(t, ".github", "scripts", "proof-cases.tsv"))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()

	var cases []proofCase
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := strings.TrimRight(scanner.Text(), "\r")
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Split(line, "\t")
		if len(fields) != 7 {
			t.Fatalf("the case table has a row with %d columns, want 7: %q", len(fields), line)
		}
		// "a/b" in deny_client: the shell proof must report a, the launcher b.
		client := fields[4]
		if _, launcher, both := strings.Cut(client, "/"); both {
			client = launcher
		}
		cases = append(cases, proofCase{fields[0], fields[1], fields[2], fields[3], client, fields[5], fields[6]})
	}
	if len(cases) == 0 {
		t.Fatal("the case table is empty — nothing would be controlled")
	}
	return cases
}

func readResultFile(t *testing.T, path string) map[string]string {
	t.Helper()
	values := map[string]string{}
	data, err := os.ReadFile(path)
	if err != nil {
		return values
	}
	for _, line := range strings.Split(string(data), "\n") {
		if key, value, ok := strings.Cut(line, "\t"); ok {
			values[key] = value
		}
	}
	return values
}

func TestProofCases(t *testing.T) {
	for _, c := range readProofCases(t) {
		t.Run(c.name, func(t *testing.T) {
			stack := newStagedStack(t)
			if !stack.stage(c.name) {
				t.Fatalf("the table names a case this test does not know how to stage")
			}
			stack.install(t)

			resultPath := filepath.Join(t.TempDir(), "result.tsv")
			code, stdout, stderr := exercise(t, "verify", "--result-file", resultPath)
			result := readResultFile(t, resultPath)
			summary := fmt.Sprintf("exit %d, %s/%s checks passed",
				code, result["checks_passed"], result["checks_total"])

			claims := strings.Contains(stdout, proofClaim)
			if c.exit == "ok" {
				if code != exitOK {
					t.Fatalf("the proof failed a correct stack (%s):\n%s%s", summary, stdout, stderr)
				}
				if !claims {
					t.Fatalf("every check passed, but the summary does not say so:\n%s", stdout)
				}
			} else {
				if code == exitOK {
					t.Fatalf("the proof reported success (%s):\n%s", summary, stdout)
				}
				if claims {
					t.Fatalf("the run failed, but its summary still claims the denial was enforced (%s):\n%s",
						summary, stdout)
				}
			}

			// The exit status, the counters and the per-check values are one
			// statement made three ways.
			allPassed := result["checks_passed"] == result["checks_total"]
			if (code == exitOK) != allPassed {
				t.Fatalf("exit status and counters disagree: %s", summary)
			}

			for key, want := range map[string]string{
				"deny": c.deny, "deny_recorded": c.recorded,
				"deny_client": c.client, "deny_broker": c.broker,
			} {
				if got := result[key]; got != want {
					t.Errorf("%s is %q, want %q (%s)", key, got, want, summary)
				}
			}
			if !strings.Contains(stdout, c.says) {
				t.Errorf("right verdict, but not for the stated reason.\nexpected to read: %s\n%s", c.says, stdout)
			}

			// A fault meant for the restricted attempt must have struck it,
			// or the case shows nothing.
			stack.mu.Lock()
			reached := stack.sawRestricted
			stack.mu.Unlock()
			if c.client == "not_sent" && reached {
				t.Errorf("the staged fault did not strike the restricted attempt: the broker received it")
			}

			data, _ := os.ReadFile(resultPath)
			for _, secret := range []string{standInAdminPassword, standInUserPassword, standInToken} {
				if strings.Contains(stdout+stderr+string(data), secret) {
					t.Errorf("the output or the result file carries a credential")
				}
			}
		})
	}
}

// The attribution rests on a client id that is this run's alone. A proof that
// used the same id twice — a constant one included — would let the first run's
// refusal answer for the second. So: one healthy run, then a second run on the
// same stack whose publish is lost on the way.
func TestTwoRunsShareNoClientIDAndNoRecord(t *testing.T) {
	stack := newStagedStack(t)
	stack.install(t)

	if code, stdout, stderr := exercise(t, "verify"); code != exitOK {
		t.Fatalf("the first, healthy run failed (exit %d):\n%s%s", code, stdout, stderr)
	}
	first := stack.seen()

	stack.set("dropped", "none")
	resultPath := filepath.Join(t.TempDir(), "result.tsv")
	code, stdout, _ := exercise(t, "verify", "--result-file", resultPath)
	second := stack.seen()

	if code == exitOK {
		t.Fatalf("the second run passed on the first run's refusal; its own publish was lost:\n%s", stdout)
	}
	if got := readResultFile(t, resultPath)["deny_broker"]; got != "none" {
		t.Errorf("the second run was judged on a record that is not its own: deny_broker is %q, want %q", got, "none")
	}

	if len(first) < 4 || len(second) < 4 {
		t.Fatalf("fewer than four clients connected in a run (%d, %d): the test cannot tell whether ids are shared",
			len(first), len(second))
	}
	used := map[string]bool{}
	for _, id := range first {
		used[id] = true
	}
	for _, id := range second {
		if used[id] {
			t.Errorf("both runs used the client id %s", id)
		}
	}
}

// The restricted publish is given TRAILMQ_VERIFY_CLIENT_TIMEOUT as a whole —
// two seconds here — whether the peer falls silent before TLS, before it
// answers CONNECT, or after it has taken the PUBLISH.
func TestTheRestrictedPublishIsGivenUpAtTheLimit(t *testing.T) {
	for fault, want := range map[string]struct{ client, says string }{
		"timeout":    {"not_sent", "Client observed: the publish was never sent"},
		"no-connack": {"not_sent", "Client observed: the publish was never sent"},
		"silent":     {"unacknowledged", "no acknowledgement had arrived when the client was stopped after 2s"},
	} {
		t.Run(fault, func(t *testing.T) {
			stack := newStagedStack(t)
			stack.set(fault, "none")
			stack.install(t)
			t.Setenv("TRAILMQ_VERIFY_RECORD_WAIT", "1")

			resultPath := filepath.Join(t.TempDir(), "result.tsv")
			started := time.Now()
			code, stdout, _ := exercise(t, "verify", "--result-file", resultPath)
			took := time.Since(started)

			if code == exitOK {
				t.Fatalf("the proof reported success:\n%s", stdout)
			}
			if got := readResultFile(t, resultPath)["deny_client"]; got != want.client {
				t.Errorf("deny_client is %q, want %q", got, want.client)
			}
			if !strings.Contains(stdout, want.says) {
				t.Errorf("the output does not say %q:\n%s", want.says, stdout)
			}
			// The limit of 2s, the record wait of 1s and the other checks:
			// well under 10s. Without a limit on the whole attempt this run
			// takes as long as the peer stays silent.
			if took > 10*time.Second {
				t.Errorf("the run took %s; the limit of 2s did not end the restricted publish", took.Round(time.Second))
			}
		})
	}
}

// The two limits are whole seconds from 1 to 3600. Anything else means the
// default, said once — the shell proof's rule, and its sentence.
func TestALimitThatIsNotSecondsMeansTheDefault(t *testing.T) {
	const name = "TRAILMQ_VERIFY_RECORD_WAIT"
	for value, want := range map[string]struct {
		seconds int
		noted   bool
	}{
		"":      {10, false},
		"1":     {1, false},
		"0020":  {20, false},
		"3600":  {3600, false},
		"0":     {10, true},
		"3601":  {10, true},
		"00020": {10, true},
		"-5":    {10, true},
		"+5":    {10, true},
		" 5":    {10, true},
		"5s":    {10, true},
		"1.5":   {10, true},
		"soon":  {10, true},
	} {
		t.Setenv(name, value)
		var said strings.Builder
		got := secondsFromEnv(output.New(&said), name, 10)
		if got != time.Duration(want.seconds)*time.Second {
			t.Errorf("%q: %v, want %ds", value, got, want.seconds)
		}
		note := name + " is not a whole number of seconds from 1 to 3600; using the default, 10.\n"
		if want.noted && said.String() != note {
			t.Errorf("%q: said %q, want %q", value, said.String(), note)
		}
		if !want.noted && said.Len() != 0 {
			t.Errorf("%q: said %q, want nothing", value, said.String())
		}
	}
}

// With a record wait of "0" a healthy stack still passes: the default is used
// for the wait and for the sign-in, and the proof says so once.
func TestAHealthyStackPassesWithARecordWaitOfZero(t *testing.T) {
	stack := newStagedStack(t)
	stack.set("cut-off", "refusal-late")
	stack.install(t)
	t.Setenv("TRAILMQ_VERIFY_RECORD_WAIT", "0")

	code, stdout, stderr := exercise(t, "verify")
	if code != exitOK {
		t.Fatalf("exit %d:\n%s%s", code, stdout, stderr)
	}
	if n := strings.Count(stderr, "TRAILMQ_VERIFY_RECORD_WAIT is not a whole number of seconds from 1 to 3600; using the default, 10."); n != 1 {
		t.Errorf("the note about the default was written %d times, want once:\n%s", n, stderr)
	}
}

// What the client observed and what the broker recorded are two facts, and
// any pair of them can occur. For each pair the proof prints both facts, a
// verdict sentence and result-file keys; none of these may say something the
// others contradict. .github/scripts/proof-controls.sh checks the shell proof
// the same way, and for its fourth client state.
func TestEveryPairOfObservationsGivesAVerdictThatAgreesWithIt(t *testing.T) {
	clients := map[string]string{ // deny_client -> the fault that produces it
		"acknowledged":   "acknowledged",
		"unacknowledged": "cut-off",
		"not_sent":       "unreachable",
	}
	brokers := map[string]string{ // deny_broker -> what is put on record
		"denied":       "refusal",
		"accepted":     "accepted",
		"none":         "none",
		"several":      "refusal-twice",
		"contradicted": "refusal-other-topic",
		"unreadable":   "refusal",
	}
	brokerSays := map[string]string{
		"denied":       "Broker decided:  denied — ",
		"accepted":     "Broker decided:  accepted — ",
		"none":         "Broker decided:  no decision is attributed to this attempt",
		"several":      "Broker decided:  not attributable — ",
		"contradicted": "Broker decided:  the records contradict the attempt",
		"unreadable":   "Broker decided:  unknown — ",
	}
	clientSays := map[string]string{
		"acknowledged":   "Client observed: the broker acknowledged the publish",
		"unacknowledged": "Client observed: no acknowledgement",
		"not_sent":       "Client observed: the publish was never sent",
	}

	for client, fault := range clients {
		for broker, record := range brokers {
			t.Run(client+"+"+broker, func(t *testing.T) {
				stack := newStagedStack(t)
				stack.set(fault, record)
				if broker == "unreadable" {
					stack.api = "garbage"
				}
				stack.install(t)

				resultPath := filepath.Join(t.TempDir(), "result.tsv")
				code, stdout, _ := exercise(t, "verify", "--result-file", resultPath)
				result := readResultFile(t, resultPath)

				if result["deny_client"] != client || result["deny_broker"] != broker {
					t.Fatalf("the proof reports another pair than the one staged: deny_client %q, deny_broker %q\n%s",
						result["deny_client"], result["deny_broker"], stdout)
				}

				// The one verdict: blocked and recorded only when the broker
				// recorded a refusal under this run's id and the client sent
				// the publish and was left without an acknowledgement.
				want := "fail"
				if client == "unacknowledged" && broker == "denied" {
					want = "pass"
				}
				if result["deny"] != want || result["deny_recorded"] != want {
					t.Fatalf("deny is %q and deny_recorded %q, want both %q\n%s",
						result["deny"], result["deny_recorded"], want, stdout)
				}
				if (code == exitOK) != (want == "pass") {
					t.Errorf("exit status %d does not go with the verdict %q", code, want)
				}
				if strings.Contains(stdout, proofClaim) != (want == "pass") {
					t.Errorf("the summary does not go with the verdict %q:\n%s", want, stdout)
				}

				// The two statements name the two facts.
				for _, statement := range []string{brokerSays[broker], clientSays[client]} {
					if !strings.Contains(stdout, statement) {
						t.Errorf("the output does not read %q:\n%s", statement, stdout)
					}
				}

				detail, recordedDetail := result["deny_detail"], result["deny_recorded_detail"]
				if want == "pass" {
					if detail != "" || recordedDetail != "" || result["deny_record"] == "" || result["deny_reason"] == "" {
						t.Errorf("passed, but the result file explains a failure or lacks the record: %v", result)
					}
					return
				}
				if detail == "" || recordedDetail == "" {
					t.Errorf("failed without saying why: %v", result)
				}
				if result["deny_record"] != "" || result["deny_reason"] != "" {
					t.Errorf("failed, but the result file still carries a record or a reason as this attempt's: %v", result)
				}

				// The verdict sentence against the two facts.
				says := func(text string) bool { return strings.Contains(detail, text) }
				undetermined := client != "not_sent" && broker != "denied" && broker != "accepted"
				if says("Not determined") != undetermined {
					t.Errorf("'Not determined' does not go with %s + %s: %s", client, broker, detail)
				}
				if says("no broker decision is attributed") && broker != "none" {
					t.Errorf("says no decision is attributed, beside a broker statement of %q: %s", broker, detail)
				}
				if says("was never sent") != (client == "not_sent") {
					t.Errorf("'never sent' does not go with a client statement of %q: %s", client, detail)
				}
				if (says("acknowledged the publish") || says("received an acknowledgement")) != (client == "acknowledged") {
					t.Errorf("an acknowledgement is stated or missing against a client statement of %q: %s", client, detail)
				}
				// "Accepted" is the broker's word: it is said on a record
				// that says so, and not on an acknowledgement alone.
				accepted := client != "not_sent" && broker == "accepted"
				if says("it was accepted") != accepted {
					t.Errorf("'accepted' does not go with %s + %s: %s", client, broker, detail)
				}
				contradiction := (client == "acknowledged" && broker == "denied") ||
					(client == "not_sent" && broker != "none" && broker != "unreadable")
				if says("contradict each other") != contradiction {
					t.Errorf("a contradiction is named or missing for %s + %s: %s", client, broker, detail)
				}
				if strings.Contains(recordedDetail, "No decision record carries") && broker != "none" {
					t.Errorf("deny_recorded says nothing is on record, beside a broker statement of %q", broker)
				}
				if strings.Contains(recordedDetail, "as accepted") && broker != "accepted" {
					t.Errorf("deny_recorded says 'accepted', beside a broker statement of %q", broker)
				}
			})
		}
	}
}

// A demonstration goes through the same probes as the proof, so it must not
// narrate a refusal that this run did not cause either.
func TestDemoShowsOnlyItsOwnRefusal(t *testing.T) {
	const topic = "restricted/line07/control/setpoint"

	t.Run("refused", func(t *testing.T) {
		stack := newStagedStack(t)
		stack.install(t)

		code, stdout, stderr := exercise(t, "demo", "unauthorized-machine-command", "--technical")
		if code != exitOK {
			t.Fatalf("the demonstration failed against a correct stack (exit %d):\n%s%s", code, stdout, stderr)
		}
		if !strings.Contains(stdout, "The refusal was recorded, with who and why") {
			t.Errorf("the demonstration does not show the decision record:\n%s", stdout)
		}
	})

	// The same panel was refused in an earlier demonstration; this time its
	// command is lost on the way and the broker decides nothing.
	t.Run("lost on the way after an earlier demonstration", func(t *testing.T) {
		stack := newStagedStack(t)
		stack.set("dropped", "none")
		stack.refusal("line07-hmi", "testuser", "publish", topic, time.Now())
		stack.install(t)

		code, stdout, _ := exercise(t, "demo", "unauthorized-machine-command", "--technical")
		if code == exitOK {
			t.Fatalf("the demonstration reported a refusal that this run did not cause:\n%s", stdout)
		}
		if strings.Contains(stdout, "That is the difference") {
			t.Errorf("the demonstration failed, but still draws its conclusion:\n%s", stdout)
		}
		// Whether the command was blocked is exactly what is not known, so
		// the step is not said to have "not happened", and no decision is
		// named for it.
		if !strings.Contains(stdout, "Not determined") {
			t.Errorf("the demonstration does not say that the outcome is not determined:\n%s", stdout)
		}
		for _, claim := range []string{"did not happen", "DENIED", "ALLOWED"} {
			if strings.Contains(stdout, claim) {
				t.Errorf("the demonstration says %q of a step whose outcome is not determined:\n%s", claim, stdout)
			}
		}
	})
}

// The checks beside the denial fail when they should: an audit chain that
// does not validate, and an allowed publish of which only another client's
// message arrives.
func TestTheOtherChecksFailWhenTheyShould(t *testing.T) {
	for name, c := range map[string]struct {
		stage func(*stagedStack)
		key   string
	}{
		"audit chain not valid":    {func(s *stagedStack) { s.chain = "invalid" }, "audit_chain"},
		"another client's message": {func(s *stagedStack) { s.allowed = "foreign" }, "allow"},
	} {
		t.Run(name, func(t *testing.T) {
			stack := newStagedStack(t)
			c.stage(stack)
			stack.install(t)

			resultPath := filepath.Join(t.TempDir(), "result.tsv")
			code, stdout, _ := exercise(t, "verify", "--result-file", resultPath)
			result := readResultFile(t, resultPath)
			if code == exitOK || result[c.key] != "fail" {
				t.Fatalf("exit %d, %s is %q; want a failed check:\n%s", code, c.key, result[c.key], stdout)
			}
			if strings.Contains(stdout, proofClaim) {
				t.Errorf("the run failed, but its summary still makes its claim:\n%s", stdout)
			}
			for key, value := range result {
				if key != c.key && value == "fail" {
					t.Errorf("%s failed as well; the case was meant to fail %s alone", key, c.key)
				}
			}
		})
	}
}
