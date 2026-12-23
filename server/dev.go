package main

import (
	"net/http"
	"net/url"
	"strings"

	"github.com/coder/websocket"
)

// devRoutes are stand-ins for Google, Apple, SMS and App Store payments plus the clickable prototype.
// They are registered only with DEV_MODE=1.
func (s *Server) devRoutes(m *http.ServeMux) {
	m.HandleFunc("POST /dev/login", s.public(s.devLogin))
	m.HandleFunc("POST /dev/premium", s.private(s.devPremium))
	if s.cfg.DevAppDir != "" {
		files := http.StripPrefix("/app/", http.FileServer(http.Dir(s.cfg.DevAppDir)))
		m.HandleFunc("GET /app/", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-store")
			files.ServeHTTP(w, r)
		})
		m.Handle("GET /{$}", http.RedirectHandler("/app/", http.StatusFound))
	}
}

// devLogin lets anyone in. The "dev:" prefix keeps these accounts apart from real identities.
func (s *Server) devLogin(r *http.Request) (any, error) {
	var in struct {
		Provider string `json:"provider"`
		Account  string `json:"account"`
		Name     string `json:"name"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if in.Provider == "phone" {
		phone, err := normalizePhone(in.Account)
		if err != nil {
			return nil, err
		}
		in.Account = phone
	} else if in.Provider != "google" && in.Provider != "apple" {
		return nil, errInput
	}
	if len(in.Account) < 8 || len(in.Account) > 100 {
		return nil, errInput
	}
	return s.login(r.Context(), in.Provider, "dev:"+in.Account, in.Name)
}

// devPremium imitates a purchase; an empty plan imitates expiry.
func (s *Server) devPremium(r *http.Request) (any, error) {
	var in struct {
		Plan string `json:"plan"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	until, ok := map[string]string{"": "-infinity", "week": "7 days", "month": "1 month", "year": "1 year", "life": "infinity"}[in.Plan]
	if !ok {
		return nil, errInput
	}
	_, err := s.db.Exec(r.Context(), `UPDATE users SET premium_until = CASE WHEN $2 LIKE '%infinity' THEN $2::timestamptz ELSE now() + $2::interval END WHERE id = $1`, me(r).UserID, until)
	if err != nil {
		return nil, err
	}
	return s.getMe(r)
}

// devSocketAuth: browsers cannot send headers with a WebSocket, so the prototype passes the token as a subprotocol.
func (s *Server) devSocketAuth(r *http.Request) *websocket.AcceptOptions {
	if !s.cfg.Dev || bearer(r) != "" {
		return nil
	}
	// a page from another site must not use this path
	if o, err := url.Parse(r.Header.Get("Origin")); err != nil || o.Host != r.Host {
		return nil
	}
	for _, p := range strings.Split(r.Header.Get("Sec-WebSocket-Protocol"), ",") {
		if t, ok := strings.CutPrefix(strings.TrimSpace(p), "auth."); ok {
			r.Header.Set("Authorization", "Bearer "+t)
		}
	}
	return &websocket.AcceptOptions{Subprotocols: []string{"ryadom"}}
}
