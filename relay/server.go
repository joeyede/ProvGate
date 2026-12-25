package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"regexp"
	"strconv"
	"time"
)

const maxSessions = 10 // concurrent broker logins

// Gate is what the HTTP layer needs from the broker.
type Gate interface {
	Command(ctx context.Context, user, pass string, press Press) (gateReply, error)
	Presence(ctx context.Context, user, pass string, dryRun bool) (string, error)
}

type Server struct {
	gate       Gate
	log        *slog.Logger
	limiter    *Limiter
	slots      chan struct{}
	dryRunOnly bool
}

func NewServer(g Gate, log *slog.Logger, dryRunOnly bool) *Server {
	return &Server{gate: g, log: log, limiter: NewLimiter(), slots: make(chan struct{}, maxSessions), dryRunOnly: dryRunOnly}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	// Not /healthz: Cloud Run reserves some paths ending in "z".
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})
	mux.HandleFunc("GET /v1/status", s.status)
	mux.HandleFunc("POST /v1/command", s.command)
	return mux
}

type apiError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (s *Server) status(w http.ResponseWriter, r *http.Request) {
	dryRun, err := strconv.ParseBool(r.URL.Query().Get("dryRun"))
	if err != nil {
		writeError(w, http.StatusBadRequest, "bad_request", "dryRun must be true or false")
		return
	}
	s.withLogin(w, r, func(ctx context.Context, user, pass string) error {
		state, err := s.gate.Presence(ctx, user, pass, dryRun)
		if err != nil {
			return err
		}
		writeJSON(w, http.StatusOK, map[string]any{"gate": state, "dryRunOnly": s.dryRunOnly})
		return nil
	})
}

// A press ID ends up in an MQTT topic, so it must not contain "/", "+" or "#".
var pressID = regexp.MustCompile(`^[A-Za-z0-9-]{16,64}$`)

func (s *Server) command(w http.ResponseWriter, r *http.Request) {
	received := time.Now()
	var body struct {
		Action string `json:"action"`
		// A pointer so that leaving it out is an error, never a real command.
		DryRun *bool `json:"dryRun"`
		// Optional: the first watch version (1.3.1) doesn't send one.
		ID string `json:"id"`
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<10))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&body); err != nil || body.DryRun == nil {
		writeError(w, http.StatusBadRequest, "bad_request", "expected action and dryRun")
		return
	}
	switch body.Action {
	case "pedestrian", "full", "left", "right":
	default:
		writeError(w, http.StatusBadRequest, "bad_request", "unknown action")
		return
	}
	if body.ID != "" && !pressID.MatchString(body.ID) {
		writeError(w, http.StatusBadRequest, "bad_request", "invalid id")
		return
	}
	if s.dryRunOnly && !*body.DryRun {
		writeError(w, http.StatusForbidden, "dry_run_only", "this relay only accepts dry-run commands")
		return
	}

	s.withLogin(w, r, func(ctx context.Context, user, pass string) error {
		reply, err := s.gate.Command(ctx, user, pass, Press{Action: body.Action, DryRun: *body.DryRun, ID: body.ID, Received: received})
		if err != nil {
			return err
		}
		if reply.Status != "success" {
			s.log.Warn("gate reported failure", "action", body.Action, "dryRun", *body.DryRun)
			writeError(w, http.StatusBadGateway, "gate_failed", "the gate reported a failure")
			return nil
		}
		s.log.Info("command done", "action", body.Action, "dryRun", *body.DryRun)
		writeJSON(w, http.StatusOK, map[string]string{"status": "success", "action": body.Action})
		return nil
	})
}

// withLogin applies the checks every broker request needs, then maps errors to
// responses. It never logs the username or password.
func (s *Server) withLogin(w http.ResponseWriter, r *http.Request, do func(ctx context.Context, user, pass string) error) {
	addr := clientAddr(r)
	if left, blocked := s.limiter.Blocked(addr); blocked {
		w.Header().Set("Retry-After", strconv.Itoa(int(left/time.Second)+1))
		writeError(w, http.StatusTooManyRequests, "rate_limited", "too many failed logins, try again later")
		return
	}
	user, pass, ok := r.BasicAuth()
	if !ok || user == "" || pass == "" || len(user) > 256 || len(pass) > 256 {
		writeError(w, http.StatusUnauthorized, "bad_login", "username and password required")
		return
	}
	select {
	case s.slots <- struct{}{}:
		defer func() { <-s.slots }()
	default:
		writeError(w, http.StatusServiceUnavailable, "busy", "relay is busy")
		return
	}

	err := do(r.Context(), user, pass)
	switch {
	case err == nil, errors.Is(err, ErrGateOffline), errors.Is(err, ErrNoReply):
		s.limiter.Succeed(addr) // all three mean the login was accepted
	}
	switch {
	case err == nil:
	case errors.Is(err, ErrBadLogin):
		s.limiter.Fail(addr)
		s.log.Warn("login rejected", "addr", addr)
		writeError(w, http.StatusUnauthorized, "bad_login", "invalid username or password")
	case errors.Is(err, ErrGateOffline):
		writeError(w, http.StatusServiceUnavailable, "gate_offline", "the gate is offline, nothing was sent to it")
	case errors.Is(err, ErrNoReply):
		s.log.Warn("no reply from gate")
		writeError(w, http.StatusGatewayTimeout, "no_reply", "no reply, the gate may or may not have moved")
	default:
		s.log.Error("broker error", "error", err)
		writeError(w, http.StatusBadGateway, "broker_unreachable", "could not reach the gate service")
	}
}

func writeError(w http.ResponseWriter, code int, name, msg string) {
	writeJSON(w, code, apiError{Code: name, Message: msg})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
