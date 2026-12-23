package main

import (
	"context"
	"encoding/json"
	"net/http"
	"sync"
	"time"

	"github.com/coder/websocket"
)

type event struct {
	Type     string `json:"type"` // location, friends_changed, invite_accepted, location_request, phone_requests_changed, phone_request_approved, phone_views_changed
	UserID   string `json:"user_id,omitempty"`
	Location *point `json:"location,omitempty"`
}

const maxConns = 5 // per person

type client struct {
	out  chan []byte
	stop context.CancelFunc
}

// Hub knows who has the map open right now. It never decides who may see what.
type Hub struct {
	mu sync.Mutex
	m  map[string]map[*client]struct{}
}

func newHub() *Hub { return &Hub{m: map[string]map[*client]struct{}{}} }

func (h *Hub) add(user string, c *client) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(h.m[user]) >= maxConns {
		return false
	}
	if h.m[user] == nil {
		h.m[user] = map[*client]struct{}{}
	}
	h.m[user][c] = struct{}{}
	return true
}

func (h *Hub) remove(user string, c *client) {
	h.mu.Lock()
	defer h.mu.Unlock()
	delete(h.m[user], c)
	if len(h.m[user]) == 0 {
		delete(h.m, user)
	}
}

func (h *Hub) Send(e event, users ...string) {
	raw, err := json.Marshal(e)
	if err != nil {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, u := range users {
		for c := range h.m[u] {
			select {
			case c.out <- raw:
			default:
				c.stop() // too slow: it reconnects and reloads the list
			}
		}
	}
}

func (h *Hub) Kick(user string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for c := range h.m[user] {
		c.stop()
	}
}

func (s *Server) websocket(w http.ResponseWriter, r *http.Request) {
	if !s.limits.Allow("ws:"+clientIP(r), 120, time.Minute) {
		http.Error(w, "too many requests", 429)
		return
	}
	opts := s.devSocketAuth(r)
	who, err := s.authenticate(r)
	if err != nil {
		http.Error(w, "unauthorized", 401)
		return
	}
	conn, err := websocket.Accept(w, r, opts)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	ctx, stop := context.WithCancel(conn.CloseRead(context.Background()))
	defer stop()
	c := &client{out: make(chan []byte, 32), stop: stop}
	if !s.hub.add(who.UserID, c) {
		_ = conn.Close(websocket.StatusPolicyViolation, "too many connections")
		return
	}
	defer s.hub.remove(who.UserID, c)
	// the session could have been closed between the check and joining the hub
	if _, err := s.authenticate(r); err != nil {
		return
	}
	tick := time.NewTicker(30 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			_ = conn.Close(websocket.StatusGoingAway, "")
			return
		case raw := <-c.out:
			wctx, cancel := context.WithTimeout(ctx, 10*time.Second)
			err := conn.Write(wctx, websocket.MessageText, raw)
			cancel()
			if err != nil {
				return
			}
		case <-tick.C:
			// an expired token closes the socket; the app refreshes and comes back
			if _, err := s.authenticate(r.WithContext(ctx)); err != nil {
				_ = conn.Close(websocket.StatusPolicyViolation, "unauthorized")
				return
			}
			pctx, cancel := context.WithTimeout(ctx, 10*time.Second)
			err := conn.Ping(pctx)
			cancel()
			if err != nil {
				return
			}
		}
	}
}
