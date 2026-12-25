package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/coder/websocket"
	"github.com/eclipse/paho.golang/packets"
	"github.com/eclipse/paho.golang/paho"
)

var (
	// ErrBadLogin: the broker rejected the username or password.
	ErrBadLogin = errors.New("broker rejected the login")
	// ErrUnreachable: the command was definitely not sent.
	ErrUnreachable = errors.New("broker unreachable")
	// ErrGateOffline: the broker took the command but nothing was listening for it.
	ErrGateOffline = errors.New("gate offline")
	// ErrNoReply: the command may have been sent, but its outcome is unknown.
	ErrNoReply = errors.New("no reply from the gate")
)

const (
	connectTimeout  = 8 * time.Second
	replyTimeout    = 10 * time.Second
	presenceTimeout = 2 * time.Second

	// Same as GateHelpers.commandExpirySeconds in the iOS app: a command the gate
	// can't take now must be dropped, so the gate never moves long after a tap.
	// Counted from when the request reached the relay, so it includes the broker login.
	commandLifetime = 10 * time.Second
)

// Press is one button press.
type Press struct {
	Action string
	DryRun bool
	// ID comes from the watch, one per tap. gate-remote ignores a press whose ID it has
	// just seen, so a request that arrives twice moves the gate once. Empty: a random one.
	ID       string
	Received time.Time
}

// Broker opens a fresh, short-lived MQTT session for each operation.
type Broker struct {
	URL string

	// Overridable in tests; zero means the defaults above.
	CommandLifetime time.Duration
	ReplyTimeout    time.Duration
	PresenceTimeout time.Duration
}

type gateReply struct {
	Status string `json:"status"`
	Error  string `json:"error"`
}

func topicPrefix(dryRun bool) string {
	if dryRun {
		return "gate/test"
	}
	return "gate"
}

// Command publishes one gate command and waits for gate-remote to acknowledge it.
// It never retries: a second publish could move the gate twice.
func (b *Broker) Command(ctx context.Context, user, pass string, press Press) (gateReply, error) {
	prefix := topicPrefix(press.DryRun)
	id := press.ID
	if id == "" {
		id = randomHex(16)
	}
	correlation := []byte(id)
	replies := make(chan gateReply, 1)

	s, err := b.connect(ctx, user, pass, func(p *paho.Publish) {
		if p.Properties == nil || string(p.Properties.CorrelationData) != string(correlation) {
			return
		}
		var r gateReply
		if json.Unmarshal(p.Payload, &r) != nil {
			return
		}
		select {
		case replies <- r:
		default:
		}
	})
	if err != nil {
		return gateReply{}, err
	}
	defer s.close()

	// Subscribe before publishing so the reply can't be missed.
	// gate-remote recognises a repeat by reply topic and correlation data together, so
	// both must depend only on the press ID.
	replyTopic := prefix + "/responses/gate_watch_" + id
	if err := s.subscribe(ctx, replyTopic); err != nil {
		return gateReply{}, err
	}

	payload, _ := json.Marshal(map[string]string{"action": press.Action})
	wait, cancel := context.WithTimeout(ctx, orDefault(b.ReplyTimeout, replyTimeout))
	defer cancel()

	// The caller may have given up while we were connecting. Don't move the gate then.
	if ctx.Err() != nil {
		return gateReply{}, ErrUnreachable
	}
	// MQTT counts whole seconds; rounding down keeps the total within the limit.
	left := orDefault(b.CommandLifetime, commandLifetime) - time.Since(press.Received)
	if left < time.Second {
		return gateReply{}, fmt.Errorf("%w: too slow, command dropped", ErrUnreachable)
	}
	expiry := uint32(left / time.Second)
	ack, err := s.client.Publish(wait, &paho.Publish{
		Topic:   prefix + "/control",
		QoS:     1,
		Payload: payload,
		Properties: &paho.PublishProperties{
			MessageExpiry:   &expiry,
			ResponseTopic:   replyTopic,
			CorrelationData: correlation,
		},
	})
	if ack != nil {
		switch {
		case ack.ReasonCode == packets.PubackNoMatchingSubscribers:
			return gateReply{}, ErrGateOffline
		case ack.ReasonCode >= 0x80:
			return gateReply{}, fmt.Errorf("%w: publish refused (0x%02x)", ErrUnreachable, ack.ReasonCode)
		}
	}
	if err == nil {
		select {
		case r := <-replies:
			return r, nil
		case <-wait.Done():
		case <-s.client.Done():
		}
	}
	// No acknowledgement, no answer in time, or the connection dropped. The gate's
	// answer may still have made it here first.
	select {
	case r := <-replies:
		return r, nil
	default:
		return gateReply{}, ErrNoReply
	}
}

// Presence checks the login and reads the retained gate presence:
// "online", "offline", or "unknown" when there is none.
func (b *Broker) Presence(ctx context.Context, user, pass string, dryRun bool) (string, error) {
	states := make(chan string, 1)
	s, err := b.connect(ctx, user, pass, func(p *paho.Publish) {
		var m struct {
			State string `json:"state"`
		}
		if json.Unmarshal(p.Payload, &m) != nil || (m.State != "online" && m.State != "offline") {
			return
		}
		select {
		case states <- m.State:
		default:
		}
	})
	if err != nil {
		return "", err
	}
	defer s.close()

	if err := s.subscribe(ctx, topicPrefix(dryRun)+"/presence"); err != nil {
		return "", err
	}
	select {
	case st := <-states:
		return st, nil
	case <-time.After(orDefault(b.PresenceTimeout, presenceTimeout)):
		return "unknown", nil
	case <-s.client.Done():
		return "", ErrUnreachable
	case <-ctx.Done():
		return "", ErrUnreachable
	}
}

type session struct {
	client *paho.Client
	cancel context.CancelFunc
}

func (b *Broker) connect(ctx context.Context, user, pass string, onMessage func(*paho.Publish)) (*session, error) {
	dialCtx, dialDone := context.WithTimeout(ctx, connectTimeout)
	defer dialDone()

	ws, _, err := websocket.Dial(dialCtx, b.URL, &websocket.DialOptions{Subprotocols: []string{"mqtt"}})
	if err != nil {
		// The library's error can include the URL, never the MQTT login.
		return nil, fmt.Errorf("%w: %v", ErrUnreachable, err)
	}
	ws.SetReadLimit(64 << 10)

	// Outlives dialCtx; ends with the request or when the session is closed.
	connCtx, cancel := context.WithCancel(ctx)
	conn := websocket.NetConn(connCtx, ws, websocket.MessageBinary)

	id := "gate_watch_" + randomHex(8)
	client := paho.NewClient(paho.ClientConfig{
		ClientID: id,
		Conn:     packets.NewThreadSafeConn(conn),
		OnPublishReceived: []func(paho.PublishReceived) (bool, error){
			func(r paho.PublishReceived) (bool, error) {
				onMessage(r.Packet)
				return true, nil
			},
		},
	})

	var expiry uint32 // 0: the broker forgets the session on disconnect
	ack, err := client.Connect(dialCtx, &paho.Connect{
		ClientID:     id,
		KeepAlive:    30,
		CleanStart:   true,
		UsernameFlag: true,
		Username:     user,
		PasswordFlag: true,
		Password:     []byte(pass),
		Properties:   &paho.ConnectProperties{SessionExpiryInterval: &expiry},
	})
	if err != nil {
		cancel()
		_ = ws.CloseNow()
		if ack != nil && (ack.ReasonCode == packets.ConnackBadUsernameOrPassword || ack.ReasonCode == packets.ConnackNotAuthorized) {
			return nil, ErrBadLogin
		}
		return nil, fmt.Errorf("%w: connect refused", ErrUnreachable)
	}
	return &session{client: client, cancel: cancel}, nil
}

func (s *session) subscribe(ctx context.Context, topic string) error {
	ctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	_, err := s.client.Subscribe(ctx, &paho.Subscribe{
		Subscriptions: []paho.SubscribeOptions{{Topic: topic, QoS: 1}},
	})
	if err != nil {
		return fmt.Errorf("%w: subscribe to %s refused", ErrUnreachable, topic)
	}
	return nil
}

func (s *session) close() {
	_ = s.client.Disconnect(&paho.Disconnect{ReasonCode: 0})
	s.cancel()
}

func randomHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b) // never fails (crypto/rand aborts the program instead)
	return hex.EncodeToString(b)
}

func orDefault(d, fallback time.Duration) time.Duration {
	if d > 0 {
		return d
	}
	return fallback
}
