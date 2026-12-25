package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	mqtt "github.com/mochi-mqtt/server/v2"
	"github.com/mochi-mqtt/server/v2/listeners"
	"github.com/mochi-mqtt/server/v2/packets"
)

// These tests run the relay against a real MQTT 5 broker over WebSocket, with a
// fake gate-remote attached. Nothing here touches the live broker or gate.

type rig struct {
	http   *httptest.Server
	broker *mqtt.Server
	relay  *Broker
	logs   *bytes.Buffer

	mu       sync.Mutex
	received []packets.Packet
}

type lockedWriter struct {
	mu *sync.Mutex
	b  *bytes.Buffer
}

func (l lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

// loginHook accepts one login and lets it use every topic.
type loginHook struct{ mqtt.HookBase }

func (*loginHook) ID() string { return "login" }

func (*loginHook) Provides(b byte) bool {
	return b == mqtt.OnConnectAuthenticate || b == mqtt.OnACLCheck
}

func (*loginHook) OnConnectAuthenticate(_ *mqtt.Client, pk packets.Packet) bool {
	return string(pk.Connect.Username) == "joey" && string(pk.Connect.Password) == "right-horse"
}

func (*loginHook) OnACLCheck(*mqtt.Client, string, bool) bool { return true }

func newRig(t *testing.T, dryRunOnly bool) *rig {
	t.Helper()
	b := mqtt.New(&mqtt.Options{InlineClient: true, Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	err := b.AddHook(new(loginHook), nil)
	if err != nil {
		t.Fatal(err)
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := l.Addr().String()
	l.Close()
	if err := b.AddListener(listeners.NewWebsocket(listeners.Config{ID: "ws", Address: addr})); err != nil {
		t.Fatal(err)
	}
	go func() { _ = b.Serve() }()
	t.Cleanup(func() { b.Close() })
	for i := 0; i < 100; i++ {
		if c, err := net.Dial("tcp", addr); err == nil {
			c.Close()
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	r := &rig{broker: b, logs: &bytes.Buffer{}}
	log := slog.New(slog.NewJSONHandler(lockedWriter{&r.mu, r.logs}, nil))
	br := &Broker{URL: "ws://" + addr + "/mqtt", ReplyTimeout: 700 * time.Millisecond, PresenceTimeout: 300 * time.Millisecond}
	r.relay = br
	r.http = httptest.NewServer(NewServer(br, log, dryRunOnly).Handler())
	t.Cleanup(r.http.Close)
	return r
}

// attachGate acts as gate-remote. status "" records the command but never answers.
func (r *rig) attachGate(t *testing.T, prefix, status string) {
	t.Helper()
	err := r.broker.Subscribe(prefix+"/control", 1, func(_ *mqtt.Client, _ packets.Subscription, pk packets.Packet) {
		r.mu.Lock()
		r.received = append(r.received, pk)
		r.mu.Unlock()
		if status == "" {
			return
		}
		body, _ := json.Marshal(map[string]string{"status": status})
		out := packets.Packet{
			FixedHeader: packets.FixedHeader{Type: packets.Publish, Qos: 1},
			TopicName:   pk.Properties.ResponseTopic,
			Payload:     body,
			PacketID:    1,
			Properties:  packets.Properties{CorrelationData: pk.Properties.CorrelationData},
		}
		go func() {
			cl := r.broker.NewClient(nil, "local", "fake-gate", true)
			_ = r.broker.InjectPacket(cl, out)
		}()
	})
	if err != nil {
		t.Fatal(err)
	}
}

func (r *rig) commands() []packets.Packet {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]packets.Packet(nil), r.received...)
}

func (r *rig) do(t *testing.T, method, path, body, pass string, hdr ...string) (int, map[string]any, http.Header) {
	t.Helper()
	req, _ := http.NewRequest(method, r.http.URL+path, strings.NewReader(body))
	if pass != "" {
		req.SetBasicAuth("joey", pass)
	}
	for i := 0; i+1 < len(hdr); i += 2 {
		req.Header.Add(hdr[i], hdr[i+1])
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out, resp.Header
}

func expect(t *testing.T, gotCode int, got map[string]any, wantCode int, key, want string) {
	t.Helper()
	if gotCode != wantCode || got[key] != want {
		t.Fatalf("got %d %v, want %d %s=%s", gotCode, got, wantCode, key, want)
	}
}

const pw = "right-horse"

func TestCommandReachesGateAndReturnsItsReply(t *testing.T) {
	r := newRig(t, false)
	r.attachGate(t, "gate", "success")
	for _, a := range []string{"pedestrian", "full", "left", "right"} {
		code, body, _ := r.do(t, "POST", "/v1/command", `{"action":"`+a+`","dryRun":false}`, pw)
		expect(t, code, body, 200, "status", "success")
	}
	got := r.commands()
	if len(got) != 4 {
		t.Fatalf("gate saw %d commands, want exactly 4", len(got))
	}
	if string(got[0].Payload) != `{"action":"pedestrian"}` {
		t.Fatalf("payload %s", got[0].Payload)
	}
	if e := got[0].Properties.MessageExpiryInterval; e == 0 || e > 10 {
		t.Fatalf("message expiry %d, want 1..10", e)
	}
	if !strings.HasPrefix(got[0].Properties.ResponseTopic, "gate/responses/gate_watch_") {
		t.Fatalf("response topic %q", got[0].Properties.ResponseTopic)
	}
}

func TestDryRunNeverTouchesRealTopic(t *testing.T) {
	r := newRig(t, false)
	r.attachGate(t, "gate", "success") // the "real" gate
	code, body, _ := r.do(t, "POST", "/v1/command", `{"action":"full","dryRun":true}`, pw)
	if code == 200 {
		t.Fatalf("nothing listens on dry-run topics, got %v", body)
	}
	if n := len(r.commands()); n != 0 {
		t.Fatalf("dry run reached the real gate %d times", n)
	}
	r2 := newRig(t, false)
	r2.attachGate(t, "gate/test", "success")
	code, body, _ = r2.do(t, "POST", "/v1/command", `{"action":"full","dryRun":true}`, pw)
	expect(t, code, body, 200, "status", "success")
}

func TestDryRunOnlyRelayRefusesRealCommands(t *testing.T) {
	r := newRig(t, true)
	r.attachGate(t, "gate", "success")
	code, body, _ := r.do(t, "POST", "/v1/command", `{"action":"full","dryRun":false}`, pw)
	expect(t, code, body, 403, "code", "dry_run_only")
	if len(r.commands()) != 0 {
		t.Fatal("real gate received a command")
	}
}

func TestGateFailureIsNotReportedAsSuccess(t *testing.T) {
	r := newRig(t, false)
	r.attachGate(t, "gate", "failed")
	code, body, _ := r.do(t, "POST", "/v1/command", `{"action":"left","dryRun":false}`, pw)
	expect(t, code, body, 502, "code", "gate_failed")
}

func TestSilentGateTimesOutWithoutRetrying(t *testing.T) {
	r := newRig(t, false)
	r.attachGate(t, "gate", "")
	code, body, _ := r.do(t, "POST", "/v1/command", `{"action":"left","dryRun":false}`, pw)
	expect(t, code, body, 504, "code", "no_reply")
	if n := len(r.commands()); n != 1 {
		t.Fatalf("command sent %d times, want 1", n)
	}
}

func TestPressIDReachesTheGateUnchanged(t *testing.T) {
	r := newRig(t, false)
	r.attachGate(t, "gate", "success")
	const id = "0B9E6C1A-53C4-4E0B-9F6B-2C1D3E4F5A6B"
	for i := 0; i < 2; i++ { // the same request twice
		r.do(t, "POST", "/v1/command", `{"action":"left","dryRun":false,"id":"`+id+`"}`, pw)
	}
	got := r.commands()
	if len(got) != 2 {
		t.Fatalf("got %d commands", len(got))
	}
	// gate-remote drops the second only if both of these match.
	for _, c := range got {
		if string(c.Properties.CorrelationData) != id || c.Properties.ResponseTopic != "gate/responses/gate_watch_"+id {
			t.Fatalf("correlation %q, reply topic %q", c.Properties.CorrelationData, c.Properties.ResponseTopic)
		}
	}
}

func TestPressesWithoutAnIDAreAllDifferent(t *testing.T) {
	r := newRig(t, false)
	r.attachGate(t, "gate", "success")
	for i := 0; i < 2; i++ {
		code, body, _ := r.do(t, "POST", "/v1/command", `{"action":"left","dryRun":false}`, pw)
		expect(t, code, body, 200, "status", "success")
	}
	got := r.commands()
	if len(got) != 2 || bytes.Equal(got[0].Properties.CorrelationData, got[1].Properties.CorrelationData) {
		t.Fatal("two presses must have two IDs")
	}
}

func TestSlowRequestIsDroppedNotSentLate(t *testing.T) {
	r := newRig(t, false)
	r.attachGate(t, "gate", "success")
	send := func(age time.Duration) error {
		_, err := r.relay.Command(context.Background(), "joey", pw, Press{Action: "full", Received: time.Now().Add(-age)})
		return err
	}
	if err := send(commandLifetime); !errors.Is(err, ErrUnreachable) {
		t.Fatalf("got %v, want ErrUnreachable", err)
	}
	if n := len(r.commands()); n != 0 {
		t.Fatalf("a late command was sent %d times", n)
	}
	// Time already spent comes off the expiry.
	if err := send(6 * time.Second); err != nil {
		t.Fatal(err)
	}
	if e := r.commands()[0].Properties.MessageExpiryInterval; e == 0 || e > 4 {
		t.Fatalf("expiry %d, want 1..4", e)
	}
}

func TestShutdownWaitsForTheAnswer(t *testing.T) {
	started := make(chan struct{})
	addr := freeAddr(t)
	srv := &http.Server{Addr: addr, Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		close(started)
		time.Sleep(500 * time.Millisecond)
		_, _ = io.WriteString(w, "done")
	})}
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	var answered atomic.Bool
	client := make(chan error, 1)
	go func() {
		var resp *http.Response
		var err error
		for i := 0; i < 100; i++ {
			if resp, err = http.Get("http://" + addr); err == nil {
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
		if err == nil {
			var b []byte
			b, err = io.ReadAll(resp.Body)
			resp.Body.Close()
			answered.Store(string(b) == "done")
		}
		client <- err
	}()
	go func() { <-started; stop() }()
	begun := time.Now()
	if err := run(ctx, srv, slog.New(slog.NewTextHandler(io.Discard, nil)), true); err != nil {
		t.Fatal(err)
	}
	if time.Since(begun) < 500*time.Millisecond {
		t.Fatal("run returned before the active request finished")
	}
	if err := <-client; err != nil || !answered.Load() {
		t.Fatalf("the caller lost its answer: %v", err)
	}
}

func freeAddr(t *testing.T) string {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	return l.Addr().String()
}

func TestNobodyListening(t *testing.T) {
	r := newRig(t, false)
	code, body, _ := r.do(t, "POST", "/v1/command", `{"action":"left","dryRun":false}`, pw)
	// Brokers may, but need not, report "no matching subscribers".
	if !(code == 503 && body["code"] == "gate_offline") && !(code == 504 && body["code"] == "no_reply") {
		t.Fatalf("got %d %v", code, body)
	}
	t.Logf("broker answered: %v", body["code"])
}

func TestMalformedRequestsAreRejectedBeforeTheBroker(t *testing.T) {
	r := newRig(t, false)
	r.attachGate(t, "gate", "success")
	for _, b := range []string{``, `{}`, `{"action":"full"}`, `{"action":"explode","dryRun":false}`,
		`{"action":"full","dryRun":false,"x":1}`, `{"action":"full","dryRun":false,"id":"short"}`,
		`{"action":"full","dryRun":false,"id":"0123456789abcdef/#"}`, `{"action":"` + strings.Repeat("a", 5000) + `","dryRun":true}`} {
		code, body, _ := r.do(t, "POST", "/v1/command", b, pw)
		expect(t, code, body, 400, "code", "bad_request")
	}
	if len(r.commands()) != 0 {
		t.Fatal("a malformed request reached the gate")
	}
}

func TestPresence(t *testing.T) {
	r := newRig(t, false)
	code, body, _ := r.do(t, "GET", "/v1/status?dryRun=false", "", pw)
	expect(t, code, body, 200, "gate", "unknown")
	for _, st := range []string{"online", "offline"} {
		if err := r.broker.Publish("gate/presence", []byte(`{"state":"`+st+`"}`), true, 1); err != nil {
			t.Fatal(err)
		}
		code, body, _ = r.do(t, "GET", "/v1/status?dryRun=false", "", pw)
		expect(t, code, body, 200, "gate", st)
	}
	code, body, _ = r.do(t, "GET", "/v1/status", "", pw)
	expect(t, code, body, 400, "code", "bad_request")
}

func TestLockoutAfterRepeatedBadLogins(t *testing.T) {
	r := newRig(t, false)
	attacker := []string{"X-Forwarded-For", "203.0.113.9"}
	for i := 0; i < maxFailures; i++ {
		code, body, _ := r.do(t, "GET", "/v1/status?dryRun=false", "", "wrong", attacker...)
		expect(t, code, body, 401, "code", "bad_login")
	}
	// Locked out now, even with the right password or a forged earlier hop.
	code, body, h := r.do(t, "GET", "/v1/status?dryRun=false", "", pw, "X-Forwarded-For", "1.2.3.4, 203.0.113.9")
	expect(t, code, body, 429, "code", "rate_limited")
	if h.Get("Retry-After") == "" {
		t.Fatal("no Retry-After")
	}
	// Somebody else is unaffected.
	code, body, _ = r.do(t, "GET", "/v1/status?dryRun=false", "", pw, "X-Forwarded-For", "198.51.100.7")
	expect(t, code, body, 200, "gate", "unknown")
}

func TestLimiterExpiresAndGroupsIPv6(t *testing.T) {
	l := NewLimiter()
	now := time.Now()
	l.now = func() time.Time { return now }
	for i := 0; i < maxFailures; i++ {
		l.Fail("a")
	}
	if _, b := l.Blocked("a"); !b {
		t.Fatal("should be blocked")
	}
	now = now.Add(failureWindow + time.Second)
	if _, b := l.Blocked("a"); b {
		t.Fatal("should have expired")
	}
	req := func(x string) string {
		r := httptest.NewRequest("GET", "/", nil)
		r.Header.Set("X-Forwarded-For", x)
		return clientAddr(r)
	}
	if req("2001:db8:1:2::1") != req("2001:db8:1:2:ffff::9") {
		t.Fatal("same /64 should share a limit")
	}
}

func TestLoginIsNeverLogged(t *testing.T) {
	r := newRig(t, false)
	r.do(t, "GET", "/v1/status?dryRun=false", "", "wrong-secret-pw")
	r.do(t, "GET", "/v1/status?dryRun=false", "", pw)
	r.do(t, "POST", "/v1/command", `{"action":"left","dryRun":true}`, pw)
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, s := range []string{"wrong-secret-pw", pw, "joey"} {
		if strings.Contains(r.logs.String(), s) {
			t.Fatalf("log contains %q", s)
		}
	}
	if !strings.Contains(r.logs.String(), "login rejected") {
		t.Fatal("expected the rejection itself to be logged")
	}
}

func TestBrokerDown(t *testing.T) {
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	s := httptest.NewServer(NewServer(&Broker{URL: "ws://127.0.0.1:1/mqtt"}, log, false).Handler())
	defer s.Close()
	r := &rig{http: s}
	code, body, _ := r.do(t, "GET", "/v1/status?dryRun=false", "", pw)
	expect(t, code, body, 502, "code", "broker_unreachable")
}
