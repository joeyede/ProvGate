package main

import (
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

const (
	maxFailures   = 5
	failureWindow = 15 * time.Minute
	maxTracked    = 10_000
)

// Limiter blocks an address after repeated failed logins. State is in memory, so
// deploy with a single instance (see README).
type Limiter struct {
	mu   sync.Mutex
	seen map[string]*failures
	now  func() time.Time
}

type failures struct {
	count int
	until time.Time
}

func NewLimiter() *Limiter {
	return &Limiter{seen: map[string]*failures{}, now: time.Now}
}

// Blocked reports whether addr is locked out, and for how much longer.
func (l *Limiter) Blocked(addr string) (time.Duration, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	f := l.seen[addr]
	if f == nil {
		return 0, false
	}
	left := f.until.Sub(l.now())
	if left <= 0 {
		delete(l.seen, addr)
		return 0, false
	}
	return left, f.count >= maxFailures
}

func (l *Limiter) Fail(addr string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	f := l.seen[addr]
	if f == nil || !f.until.After(now) {
		if len(l.seen) >= maxTracked {
			l.prune(now)
		}
		f = &failures{}
		l.seen[addr] = f
	}
	f.count++
	f.until = now.Add(failureWindow)
}

func (l *Limiter) Succeed(addr string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	delete(l.seen, addr)
}

func (l *Limiter) prune(now time.Time) {
	for k, f := range l.seen {
		if !f.until.After(now) {
			delete(l.seen, k)
		}
	}
	for k := range l.seen { // still full: drop arbitrary entries to bound memory
		if len(l.seen) < maxTracked {
			return
		}
		delete(l.seen, k)
	}
}

// clientAddr returns the caller's address. Cloud Run (like a normal reverse proxy)
// appends the real address to X-Forwarded-For, so only the LAST entry is trusted;
// earlier ones are whatever the caller chose to send. IPv6 is grouped by /64
// because one user controls a whole /64.
func clientAddr(r *http.Request) string {
	raw := ""
	if xff := r.Header.Values("X-Forwarded-For"); len(xff) > 0 {
		parts := strings.Split(xff[len(xff)-1], ",")
		raw = strings.TrimSpace(parts[len(parts)-1])
	}
	ip, err := netip.ParseAddr(raw)
	if err != nil {
		host, _, splitErr := net.SplitHostPort(r.RemoteAddr)
		if splitErr != nil {
			return "unknown"
		}
		if ip, err = netip.ParseAddr(host); err != nil {
			return "unknown"
		}
	}
	ip = ip.Unmap().WithZone("")
	if ip.Is6() {
		if p, err := ip.Prefix(64); err == nil {
			return p.String()
		}
	}
	return ip.String()
}
