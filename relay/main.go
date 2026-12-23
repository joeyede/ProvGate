// Command relay lets the ProvGate Apple Watch app open the gate over HTTPS.
//
// watchOS blocks WebSocket and other low-level networking for ordinary apps
// (Apple TN3135), so the watch cannot speak MQTT itself. For each request the
// relay logs in to the MQTT broker with the caller's own username and password,
// does one thing, and disconnects. It stores no credentials and never logs them.
package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"
)

const defaultBrokerURL = "wss://k6106699.aka.eu-central-1.emqxsl.com:8084/mqtt"

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))

	dryRunOnly := false
	if v := os.Getenv("DRY_RUN_ONLY"); v != "" {
		b, err := strconv.ParseBool(v)
		if err != nil {
			// Fail closed: a typo here must not silently allow real gate commands.
			log.Error("DRY_RUN_ONLY must be true or false")
			os.Exit(1)
		}
		dryRunOnly = b
	}

	broker := &Broker{URL: envOr("BROKER_URL", defaultBrokerURL)}
	handler := NewServer(broker, log, dryRunOnly).Handler()

	srv := &http.Server{
		Addr:              ":" + envOr("PORT", "8080"),
		Handler:           handler,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      40 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    8 << 10,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go func() {
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 9*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdown)
	}()

	log.Info("relay listening", "addr", srv.Addr, "dryRunOnly", dryRunOnly)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Error("server stopped", "error", err)
		os.Exit(1)
	}
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
