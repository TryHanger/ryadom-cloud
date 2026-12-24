package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"regexp"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

type Server struct {
	cfg    Config
	db     *pgxpool.Pool
	hub    *Hub
	limits *Limiter
	apple  *OIDC
	google *OIDC
	roads  *Roads
	sms    func(phone, code string) error
	remote atomic.Pointer[Remote] // edited on the admin page
}

// apiError is shown to the client; every other error becomes a plain 500.
type apiError struct {
	Status int    `json:"-"`
	Code   string `json:"error"`
}

func (e apiError) Error() string { return e.Code }

func fail(status int, code string) error { return apiError{status, code} }

var (
	errNotFound = fail(404, "not_found")
	errAuth     = fail(401, "unauthorized")
	errInput    = fail(400, "bad_input")
	errRate     = fail(429, "too_many_requests")
)

type none struct{}

type handler func(r *http.Request) (any, error)

// public wraps a handler: size limit, per-address rate limit, JSON, errors.
func (s *Server) public(h handler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		r.Body = http.MaxBytesReader(w, r.Body, 1<<20)
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		var out any
		err := errRate
		if s.limits.Allow("ip:"+clientIP(r), 600, time.Minute) {
			out, err = h(r)
		}
		status := 200
		switch out.(type) {
		case none:
			status = 204
		case []byte:
			w.Header().Set("Content-Type", "image/jpeg")
		}
		if err != nil {
			var ae apiError
			if !errors.As(err, &ae) {
				// no request data here: it may hold coordinates, phones or codes
				slog.Error("request failed", "route", r.Pattern, "err", err)
				ae = apiError{500, "internal"}
			}
			status, out = ae.Status, ae
		}
		if raw, ok := out.([]byte); ok {
			w.WriteHeader(status)
			_, _ = w.Write(raw)
		} else if status == 204 {
			w.WriteHeader(status)
		} else {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(status)
			_ = json.NewEncoder(w).Encode(out)
		}
		slog.Info("http", "route", r.Pattern, "status", status, "ms", time.Since(start).Milliseconds())
	}
}

type ctxKey struct{}

type caller struct{ UserID, SessionID string }

func me(r *http.Request) caller { return r.Context().Value(ctxKey{}).(caller) }

// private also requires a valid access token.
func (s *Server) private(h handler) http.HandlerFunc {
	return s.public(func(r *http.Request) (any, error) {
		c, err := s.authenticate(r)
		if err != nil {
			return nil, err
		}
		if !s.limits.Allow("user:"+c.UserID, 240, time.Minute) {
			return nil, errRate
		}
		return h(r.WithContext(context.WithValue(r.Context(), ctxKey{}, c)))
	})
}

// open works before sign-in; me(r).UserID is empty then. A wrong token is still refused.
func (s *Server) open(h handler) http.HandlerFunc {
	signedIn := s.private(h)
	anyone := s.public(func(r *http.Request) (any, error) {
		return h(r.WithContext(context.WithValue(r.Context(), ctxKey{}, caller{})))
	})
	return func(w http.ResponseWriter, r *http.Request) {
		if bearer(r) != "" {
			signedIn(w, r)
		} else {
			anyone(w, r)
		}
	}
}

func (s *Server) routes() http.Handler {
	m := http.NewServeMux()
	m.HandleFunc("GET /healthz", s.public(func(r *http.Request) (any, error) { return none{}, s.db.Ping(r.Context()) }))
	m.HandleFunc("GET /v1/config", s.public(func(*http.Request) (any, error) { return s.settings(), nil }))

	m.HandleFunc("POST /v1/auth/phone/start", s.public(s.phoneStart))
	m.HandleFunc("POST /v1/auth/phone/verify", s.public(s.phoneVerify))
	m.HandleFunc("POST /v1/auth/apple", s.public(s.oidcLogin("apple", s.apple)))
	m.HandleFunc("POST /v1/auth/google", s.public(s.oidcLogin("google", s.google)))
	m.HandleFunc("POST /v1/auth/refresh", s.public(s.refresh))
	m.HandleFunc("POST /v1/auth/logout", s.private(s.logout))

	m.HandleFunc("GET /v1/me", s.private(s.getMe))
	m.HandleFunc("PATCH /v1/me", s.private(s.patchMe))
	m.HandleFunc("DELETE /v1/me", s.private(s.deleteMe))
	m.HandleFunc("PUT /v1/me/avatar", s.private(s.putAvatar))
	m.HandleFunc("DELETE /v1/me/avatar", s.private(s.deleteAvatar))
	m.HandleFunc("PUT /v1/me/location", s.private(s.putLocation))
	m.HandleFunc("PUT /v1/me/path", s.private(s.putPath))
	m.HandleFunc("PUT /v1/me/battery", s.private(s.putBattery))
	m.HandleFunc("GET /v1/users/{id}/avatar", s.private(s.getAvatar))

	m.HandleFunc("GET /v1/friends", s.private(s.listFriends))
	m.HandleFunc("PATCH /v1/friends/{id}", s.private(s.patchFriend))
	m.HandleFunc("DELETE /v1/friends/{id}", s.private(s.removeFriend))
	m.HandleFunc("GET /v1/friends/{id}/path", s.private(s.friendPath))
	m.HandleFunc("POST /v1/friends/{id}/ask", s.private(s.askLocation))
	m.HandleFunc("POST /v1/friends/{id}/report", s.private(s.report))
	m.HandleFunc("GET /v1/blocks", s.private(s.listBlocks))
	m.HandleFunc("PUT /v1/blocks/{id}", s.private(s.block))
	m.HandleFunc("DELETE /v1/blocks/{id}", s.private(s.unblock))

	m.HandleFunc("GET /v1/invites", s.private(s.listInvites))
	m.HandleFunc("POST /v1/invites", s.private(s.createInvite))
	m.HandleFunc("DELETE /v1/invites/{id}", s.private(s.deleteInvite))
	m.HandleFunc("POST /v1/invites/preview", s.open(s.previewInvite))
	m.HandleFunc("POST /v1/invites/accept", s.private(s.acceptInvite))
	m.HandleFunc("POST /v1/phone-search", s.private(s.phoneSearch))
	m.HandleFunc("GET /v1/phone-requests", s.private(s.listPhoneRequests))
	m.HandleFunc("PATCH /v1/phone-requests/{id}", s.private(s.answerPhoneRequest))

	m.HandleFunc("GET /v1/phone-views", s.private(s.listPhoneViews))
	m.HandleFunc("PUT /v1/me/phone", s.private(s.linkPhone))

	m.HandleFunc("GET /v1/ws", s.websocket)

	m.HandleFunc("GET /v1/paywall", s.open(s.paywall))
	m.HandleFunc("POST /v1/events", s.public(s.postEvents))
	s.adminRoutes(m)

	if s.cfg.Dev {
		s.devRoutes(m)
	}
	return m
}

func decode(r *http.Request, dst any) error {
	d := json.NewDecoder(r.Body)
	d.DisallowUnknownFields()
	if err := d.Decode(dst); err != nil {
		return errInput
	}
	if _, err := d.Token(); err != io.EOF {
		return errInput
	}
	return nil
}

var uuidRe = regexp.MustCompile(`^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`)

func pathID(r *http.Request) (string, error) {
	id := r.PathValue("id")
	if !uuidRe.MatchString(id) {
		return "", errNotFound
	}
	return id, nil
}

func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// Limiter counts calls per key in fixed windows, in memory: the server is a single process.
type Limiter struct {
	mu    sync.Mutex
	m     map[string]window
	sweep time.Time
}

type window struct {
	n     int
	until time.Time
}

func newLimiter() *Limiter { return &Limiter{m: map[string]window{}} }

func (l *Limiter) Allow(key string, max int, per time.Duration) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	if now.After(l.sweep) {
		for k, w := range l.m {
			if now.After(w.until) {
				delete(l.m, k)
			}
		}
		l.sweep = now.Add(time.Minute)
	}
	w := l.m[key]
	if now.After(w.until) {
		w = window{until: now.Add(per)}
	}
	w.n++
	l.m[key] = w
	return w.n <= max
}
