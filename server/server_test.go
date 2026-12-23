package main

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"image"
	"image/jpeg"
	"io"
	"log/slog"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Tests run against real PostgreSQL in a throwaway database: go run is not enough to check SQL access rules.
var pool *pgxpool.Pool

func TestMain(m *testing.M) {
	slog.SetDefault(slog.New(slog.NewTextHandler(io.Discard, nil)))
	os.Exit(func() int {
		ctx, url := context.Background(), os.Getenv("TEST_DATABASE_URL")
		if url == "" {
			fmt.Println("TEST_DATABASE_URL is not set, see README")
			return 1
		}
		admin, err := pgx.Connect(ctx, url)
		if err != nil {
			fmt.Println("cannot connect to the test database server")
			return 1
		}
		defer admin.Close(ctx)
		name := fmt.Sprintf("ryadom_test_%d", time.Now().UnixNano())
		if _, err := admin.Exec(ctx, "CREATE DATABASE "+name); err != nil {
			fmt.Println(err)
			return 1
		}
		defer admin.Exec(ctx, "DROP DATABASE "+name+" WITH (FORCE)")
		cfg, _ := pgxpool.ParseConfig(url)
		cfg.ConnConfig.Database, cfg.MaxConns = name, 20
		pool, err = pgxpool.NewWithConfig(ctx, cfg)
		if err != nil {
			return 1
		}
		defer pool.Close()
		for range 2 { // the second run must be a no-op
			if err := migrate(ctx, pool); err != nil {
				fmt.Println(err)
				return 1
			}
		}
		return m.Run()
	}())
}

type rig struct {
	t    *testing.T
	s    *Server
	http *httptest.Server
	code sync.Map // phone -> last SMS code
}

func setup(t *testing.T) *rig {
	t.Parallel()
	r := &rig{t: t}
	r.s = newServer(Config{Secret: bytes.Repeat([]byte("k"), 32), Dev: true, AdminPassword: adminPassword,
		Settings: Settings{FreeInvites: 1, PremiumInvites: 3, MaxFriends: 5, InviteTTLHours: 24, StaleAfterMinutes: 180}}, pool)
	r.s.sms = func(p, c string) error { r.code.Store(p, c); return nil }
	r.http = httptest.NewServer(r.s.routes())
	t.Cleanup(r.http.Close)
	return r
}

type user struct {
	r         *rig
	id, token string
	refresh   string
}

func (r *rig) user(name string) *user {
	r.t.Helper()
	tk, err := r.s.login(context.Background(), "apple", randomToken(), name)
	if err != nil {
		r.t.Fatal(err)
	}
	u := &user{r: r, token: tk.Access, refresh: tk.Refresh}
	u.id = u.ok("GET", "/v1/me", nil)["id"].(string)
	return u
}

func (r *rig) call(token, method, path string, body any) (int, []byte) {
	r.t.Helper()
	var rd io.Reader
	switch b := body.(type) {
	case nil:
	case []byte:
		rd = bytes.NewReader(b)
	default:
		raw, _ := json.Marshal(b)
		rd = bytes.NewReader(raw)
	}
	req, _ := http.NewRequest(method, r.http.URL+path, rd)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		r.t.Fatal(err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(res.Body)
	return res.StatusCode, raw
}

func (u *user) ok(method, path string, body any) map[string]any {
	u.r.t.Helper()
	st, raw := u.r.call(u.token, method, path, body)
	if st >= 300 {
		u.r.t.Fatalf("%s %s: %d %s", method, path, st, raw)
	}
	out := map[string]any{}
	_ = json.Unmarshal(raw, &out)
	return out
}

func (u *user) want(status int, code, method, path string, body any) {
	u.r.t.Helper()
	st, raw := u.r.call(u.token, method, path, body)
	if st != status || !strings.Contains(string(raw), code) {
		u.r.t.Fatalf("%s %s: got %d %s, want %d %s", method, path, st, raw, status, code)
	}
}

type m = map[string]any

const secretLat = 55.7312345

func (u *user) move() { u.moveAt(time.Now()) }
func (u *user) moveAt(at time.Time) {
	u.r.t.Helper()
	u.ok("PUT", "/v1/me/location", m{"lat": secretLat, "lon": 37.6, "accuracy": 12, "captured_at": at})
}

func befriend(a, b *user, aShares, bShares bool) {
	a.r.t.Helper()
	code := a.ok("POST", "/v1/invites", m{"share": aShares})["code"]
	b.ok("POST", "/v1/invites/accept", m{"code": code, "share": bShares})
}

func (u *user) friend(id string) m {
	for _, f := range u.ok("GET", "/v1/friends", nil)["friends"].([]any) {
		if f.(m)["id"] == id {
			return f.(m)
		}
	}
	return nil
}

type socket struct {
	c      *websocket.Conn
	events chan m
}

func (u *user) socket() *socket {
	u.r.t.Helper()
	c, _, err := websocket.Dial(context.Background(), u.r.http.URL+"/v1/ws", &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + u.token}}})
	if err != nil {
		u.r.t.Fatal(err)
	}
	u.r.t.Cleanup(func() { c.CloseNow() })
	s := &socket{c, make(chan m, 100)}
	go func() {
		defer close(s.events)
		for {
			_, raw, err := c.Read(context.Background())
			if err != nil {
				return
			}
			e := m{}
			_ = json.Unmarshal(raw, &e)
			s.events <- e
		}
	}()
	for i := 0; ; i++ { // wait until the hub knows us
		u.r.s.hub.mu.Lock()
		n := len(u.r.s.hub.m[u.id])
		u.r.s.hub.mu.Unlock()
		if n > 0 {
			return s
		}
		if i > 200 {
			u.r.t.Fatal("socket did not register")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func (s *socket) got(typ string, wait time.Duration) bool {
	for end := time.After(wait); ; {
		select {
		case e, ok := <-s.events:
			if !ok {
				return false
			}
			if e["type"] == typ {
				return true
			}
		case <-end:
			return false
		}
	}
}

// checkSees tries both ways coordinates leave the server: the list and the live channel.
func checkSees(t *testing.T, viewer, owner *user, want bool, why string) {
	t.Helper()
	ws := viewer.socket()
	defer ws.c.CloseNow()
	st, _ := owner.r.call(owner.token, "PUT", "/v1/me/location", m{"lat": secretLat, "lon": 37.6, "accuracy": 5, "captured_at": time.Now()})
	if want && st != 204 {
		t.Fatalf("%s: location not saved: %d", why, st)
	}
	wait := 300 * time.Millisecond
	if want {
		wait = 3 * time.Second
	}
	if live := ws.got("location", wait); live != want {
		t.Errorf("%s: live channel visible=%v, want %v", why, live, want)
	}
	_, raw := viewer.r.call(viewer.token, "GET", "/v1/friends", nil)
	if list := strings.Contains(string(raw), "55.7312345"); list != want {
		t.Errorf("%s: list visible=%v, want %v", why, list, want)
	}
}

func TestWhoSeesCoordinates(t *testing.T) {
	r := setup(t)
	a, b, stranger := r.user("A"), r.user("B"), r.user("S")
	checkSees(t, stranger, a, false, "stranger")

	befriend(a, b, true, false)
	checkSees(t, b, a, true, "friend with consent")
	checkSees(t, a, b, false, "friend who did not consent")
	checkSees(t, stranger, a, false, "stranger after friendship")

	b.ok("PATCH", "/v1/friends/"+a.id, m{"share": true})
	checkSees(t, a, b, true, "consent given later")

	a.ok("PATCH", "/v1/friends/"+b.id, m{"share": false})
	checkSees(t, b, a, false, "consent withdrawn")
	a.ok("PATCH", "/v1/friends/"+b.id, m{"share": true})

	a.ok("PATCH", "/v1/me", m{"sharing": false})
	checkSees(t, b, a, false, "sharing off")
	a.want(409, "sharing_off", "PUT", "/v1/me/location", m{"lat": 1, "lon": 1, "accuracy": 1, "captured_at": time.Now()})
	var n int
	_ = pool.QueryRow(context.Background(), `SELECT count(*) FROM locations WHERE user_id = $1`, a.id).Scan(&n)
	if n != 0 {
		t.Error("the point must be erased when sharing is turned off")
	}
	a.ok("PATCH", "/v1/me", m{"sharing": true})
	if a2 := b.friend(a.id); a2["location"] != nil {
		t.Error("an old point came back after turning sharing on")
	}
	checkSees(t, b, a, true, "sharing on again")

	b.ok("DELETE", "/v1/friends/"+a.id, nil)
	checkSees(t, b, a, false, "former friend")
	checkSees(t, a, b, false, "former friend, other side")
}

// The battery is seen by exactly those who see the point.
func TestWhoSeesBattery(t *testing.T) {
	r := setup(t)
	a, b := r.user("A"), r.user("B")
	befriend(a, b, true, true)
	put := func(battery any) m {
		return m{"lat": 1, "lon": 1, "accuracy": 1, "captured_at": time.Now(), "battery": battery, "charging": true}
	}
	a.ok("PUT", "/v1/me/location", put(42))
	seen := func() any {
		p, _ := b.friend(a.id)["location"].(map[string]any)
		return p["battery"]
	}
	if got := seen(); got != 42.0 {
		t.Errorf("a friend must see 42, got %v", got)
	}
	for _, bad := range []int{-1, 101} {
		a.want(400, "bad_input", "PUT", "/v1/me/location", put(bad))
	}
	a.ok("PUT", "/v1/me/location", put(nil)) // a phone that does not tell must not leave the old number
	if got := seen(); got != nil {
		t.Errorf("the old battery stayed: %v", got)
	}
	a.ok("PUT", "/v1/me/location", put(7))
	was, ws := b.friend(a.id)["location"].(map[string]any)["captured_at"], b.socket()
	a.ok("PUT", "/v1/me/battery", m{"battery": 55, "charging": false})
	if got := b.friend(a.id)["location"].(map[string]any); got["battery"] != 55.0 || got["charging"] != false || got["captured_at"] != was {
		t.Errorf("only the battery must change: %v", got)
	}
	if !ws.got("location", 3*time.Second) {
		t.Error("the friend was not told about the battery")
	}
	a.want(400, "bad_input", "PUT", "/v1/me/battery", m{"battery": 101})
	a.want(400, "bad_input", "PUT", "/v1/me/battery", m{"charging": true})
	a.ok("PATCH", "/v1/friends/"+b.id, m{"share": false})
	if got := seen(); got != nil {
		t.Errorf("the battery is visible without consent: %v", got)
	}
	a.ok("PUT", "/v1/me/battery", m{"battery": 56})
	if got := seen(); got != nil || ws.got("location", 300*time.Millisecond) {
		t.Errorf("the new battery reached a friend without consent: %v", got)
	}
	a.ok("PATCH", "/v1/friends/"+b.id, m{"share": true})
	a.ok("PATCH", "/v1/me", m{"sharing": false})
	a.ok("PUT", "/v1/me/battery", m{"battery": 57})
	var n int
	_ = pool.QueryRow(context.Background(), `SELECT count(*) FROM locations WHERE user_id = $1`, a.id).Scan(&n)
	if n != 0 || seen() != nil {
		t.Error("the battery must be erased together with the point")
	}
}

func TestBlock(t *testing.T) {
	r := setup(t)
	a, b := r.user("A"), r.user("B")
	befriend(a, b, true, true)
	a.ok("PUT", "/v1/blocks/"+b.id, nil)
	checkSees(t, b, a, false, "blocked")
	checkSees(t, a, b, false, "blocker")

	code := b.ok("POST", "/v1/invites", m{})["code"]
	a.want(404, "bad_code", "POST", "/v1/invites/accept", m{"code": code, "share": true})
	code = a.ok("POST", "/v1/invites", m{})["code"]
	b.want(404, "bad_code", "POST", "/v1/invites/preview", m{"code": code})
	b.want(404, "bad_code", "POST", "/v1/invites/accept", m{"code": code, "share": true})

	a.ok("DELETE", "/v1/blocks/"+b.id, nil)
	b.ok("POST", "/v1/invites/accept", m{"code": code, "share": true})
}

// Someone else's id in the address must give nothing (IDOR).
func TestStrangerCannotTouch(t *testing.T) {
	r := setup(t)
	a, b, s := r.user("A"), r.user("B"), r.user("S")
	befriend(a, b, true, true)
	var img bytes.Buffer
	_ = jpeg.Encode(&img, image.NewRGBA(image.Rect(0, 0, 8, 8)), nil)
	a.ok("PUT", "/v1/me/avatar", img.Bytes())
	_, _ = pool.Exec(context.Background(), `UPDATE users SET premium_until = 'infinity' WHERE id = $1`, a.id)
	inv := a.ok("POST", "/v1/invites", m{})["id"].(string)
	for _, c := range []struct {
		method, path string
		body         any
	}{
		{"GET", "/v1/users/" + a.id + "/avatar", nil},
		{"PATCH", "/v1/friends/" + a.id, m{"share": true}},
		{"DELETE", "/v1/friends/" + a.id, nil},
		{"POST", "/v1/friends/" + a.id + "/ask", nil},
		{"POST", "/v1/friends/" + a.id + "/report", m{"reason": "x"}},
		{"PUT", "/v1/blocks/" + a.id, nil},
		{"DELETE", "/v1/invites/" + inv, nil},
		{"GET", "/v1/users/not-an-id/avatar", nil},
	} {
		s.want(404, "not_found", c.method, c.path, c.body)
	}
	if st, _ := r.call(b.token, "GET", "/v1/users/"+a.id+"/avatar", nil); st != 200 {
		t.Error("a friend must see the avatar")
	}
	if b.friend(a.id) == nil {
		t.Error("the friendship was damaged")
	}
	for _, p := range []string{"/v1/me", "/v1/friends", "/v1/invites", "/v1/blocks", "/v1/ws"} {
		for _, tok := range []string{"", "wrong", a.refresh} {
			if st, _ := r.call(tok, "GET", p, nil); st != 401 {
				t.Errorf("%s without a valid token: %d", p, st)
			}
		}
	}
}

func TestLocationOrderAndState(t *testing.T) {
	r := setup(t)
	a, b := r.user("A"), r.user("B")
	befriend(a, b, true, true)
	if b.friend(a.id)["state"] != "no_location" {
		t.Error("want no_location")
	}
	a.moveAt(time.Now().Add(-4 * time.Hour))
	if b.friend(a.id)["state"] != "stale" {
		t.Error("want stale")
	}
	now := time.Now()
	a.moveAt(now)
	a.ok("PUT", "/v1/me/location", m{"lat": 1, "lon": 1, "accuracy": 1, "captured_at": now.Add(-time.Hour)})
	f := b.friend(a.id)
	if f["state"] != "live" || f["location"].(m)["lat"] != secretLat {
		t.Errorf("an older point replaced a newer one: %v", f)
	}
	a.moveAt(time.Now().Add(48 * time.Hour)) // wrong clock
	time.Sleep(5 * time.Millisecond)
	a.ok("PUT", "/v1/me/location", m{"lat": 2, "lon": 2, "accuracy": 1, "captured_at": time.Now()})
	if b.friend(a.id)["location"].(m)["lat"] != 2.0 {
		t.Error("a wrong clock froze the point")
	}
	for _, bad := range []m{{"lat": 91, "lon": 0, "accuracy": 1, "captured_at": now}, {"lon": 0, "accuracy": 1, "captured_at": now}, {"lat": 0, "lon": 0, "accuracy": -1, "captured_at": now}, {"lat": 0, "lon": 0, "accuracy": 1}} {
		a.want(400, "bad_input", "PUT", "/v1/me/location", bad)
	}
}

func TestInviteLimits(t *testing.T) {
	r := setup(t)
	a, b, c, d := r.user("A"), r.user("B"), r.user("C"), r.user("D")
	code := a.ok("POST", "/v1/invites", m{})["code"].(string)
	a.want(409, "invite_pending", "POST", "/v1/invites", m{})
	a.want(404, "bad_code", "POST", "/v1/invites/accept", m{"code": code, "share": true}) // own code
	b.want(400, "bad_input", "POST", "/v1/invites/accept", m{"code": code})               // no explicit consent
	// before sign-in the name is seen too, and nothing else about the person
	if st, raw := r.call("", "POST", "/v1/invites/preview", m{"code": code}); st != 200 || strings.TrimSpace(string(raw)) != `{"name":"A","avatar":null}` {
		t.Errorf("open preview: %d %s", st, raw)
	}
	if st, _ := r.call("", "POST", "/v1/invites/preview", m{"code": "ABCDEFGH"}); st != 404 {
		t.Errorf("wrong code: %d", st)
	}
	if n := b.ok("POST", "/v1/invites/preview", m{"code": strings.ToLower(code)})["name"]; n != "A" {
		t.Errorf("preview: %v", n)
	}
	b.ok("POST", "/v1/invites/accept", m{"code": strings.ReplaceAll(code, "-", ""), "share": true})
	c.want(404, "bad_code", "POST", "/v1/invites/accept", m{"code": code, "share": true}) // used once
	a.want(402, "premium_required", "POST", "/v1/invites", m{})
	befriend(b, c, true, true) // an accepted invitation does not use b's own limit
	if a.ok("POST", "/dev/premium", m{"plan": "life"})["premium"] != true {
		t.Error("the test purchase did not work")
	}
	befriend(a, d, true, true)
	code = d.ok("POST", "/v1/invites", m{})["code"].(string)
	a.want(409, "already_friends", "POST", "/v1/invites/accept", m{"code": code, "share": true})
	_, _ = pool.Exec(context.Background(), `UPDATE invites SET expires_at = now() WHERE inviter_id = $1`, d.id)
	c.want(404, "bad_code", "POST", "/v1/invites/accept", m{"code": code, "share": true})
}

func TestParallelAccept(t *testing.T) {
	r := setup(t)
	a := r.user("A")
	code := a.ok("POST", "/v1/invites", m{})["code"]
	var wg sync.WaitGroup
	var mu sync.Mutex
	wins := 0
	for range 8 {
		u := r.user("U")
		wg.Add(1)
		go func() {
			defer wg.Done()
			if st, _ := r.call(u.token, "POST", "/v1/invites/accept", m{"code": code, "share": true}); st == 200 {
				mu.Lock()
				wins++
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	if wins != 1 {
		t.Errorf("one code made %d friends", wins)
	}
}

func TestPhoneLogin(t *testing.T) {
	r := setup(t)
	digits, _ := rand.Int(rand.Reader, big.NewInt(1e9))
	phone := fmt.Sprintf("+79%09d", digits)
	anon := &user{r: r}
	anon.want(400, "bad_phone", "POST", "/v1/auth/phone/start", m{"phone": "123"})
	anon.ok("POST", "/v1/auth/phone/start", m{"phone": phone[:2] + " (" + phone[2:5] + ") " + phone[5:]})
	anon.want(429, "too_many", "POST", "/v1/auth/phone/start", m{"phone": phone})
	v, _ := r.code.Load(phone)
	code := v.(string)
	bad := "000000"
	if code == bad {
		bad = "111111"
	}
	anon.want(401, "wrong_code", "POST", "/v1/auth/phone/verify", m{"phone": phone, "code": bad})
	first := anon.ok("POST", "/v1/auth/phone/verify", m{"phone": phone, "code": code})
	if first["new_user"] != true {
		t.Error("want a new user")
	}
	anon.want(401, "wrong_code", "POST", "/v1/auth/phone/verify", m{"phone": phone, "code": code}) // once only

	again := func() string {
		_, _ = pool.Exec(context.Background(), `UPDATE phone_codes SET sent_at = now() - interval '2 minutes' WHERE phone = $1`, phone)
		anon.ok("POST", "/v1/auth/phone/start", m{"phone": phone})
		v, _ := r.code.Load(phone)
		return v.(string)
	}
	second := anon.ok("POST", "/v1/auth/phone/verify", m{"phone": phone, "code": again()})
	id := func(tok any) any { return (&user{r: r, token: tok.(string)}).ok("GET", "/v1/me", nil)["id"] }
	if second["new_user"] != false || id(first["access_token"]) != id(second["access_token"]) {
		t.Error("the same number must open the same account")
	}
	code = again()
	for range codeAttempts {
		anon.want(401, "wrong_code", "POST", "/v1/auth/phone/verify", m{"phone": phone, "code": "x"})
	}
	anon.want(401, "wrong_code", "POST", "/v1/auth/phone/verify", m{"phone": phone, "code": code}) // attempts are over
	again()
	again()
	_, _ = pool.Exec(context.Background(), `UPDATE phone_codes SET sent_at = now() - interval '2 minutes' WHERE phone = $1`, phone)
	anon.want(429, "too_many", "POST", "/v1/auth/phone/start", m{"phone": phone}) // sixth SMS in an hour
}

func TestSessions(t *testing.T) {
	r := setup(t)
	a := r.user("A")
	old := a.refresh
	anon := &user{r: r}
	n1 := anon.ok("POST", "/v1/auth/refresh", m{"refresh_token": old})
	if st, _ := r.call(a.token, "GET", "/v1/me", nil); st != 401 {
		t.Error("the previous access token still works")
	}
	n2 := anon.ok("POST", "/v1/auth/refresh", m{"refresh_token": old}) // reply was lost, retry
	if st, _ := r.call(n1["access_token"].(string), "GET", "/v1/me", nil); st != 401 {
		t.Error("two live tokens after a retry")
	}
	_, _ = pool.Exec(context.Background(), `UPDATE sessions SET rotated_at = now() - interval '1 hour' WHERE user_id = $1`, a.id)
	anon.want(401, "unauthorized", "POST", "/v1/auth/refresh", m{"refresh_token": old}) // stolen copy
	if st, _ := r.call(n2["access_token"].(string), "GET", "/v1/me", nil); st != 401 {
		t.Error("the session must be closed after reuse")
	}

	b := r.user("B")
	ws := b.socket()
	b.ok("POST", "/v1/auth/logout", nil)
	b.want(401, "unauthorized", "GET", "/v1/me", nil)
	anon.want(401, "unauthorized", "POST", "/v1/auth/refresh", m{"refresh_token": b.refresh})
	select {
	case _, open := <-ws.events:
		if open {
			t.Error("unexpected event")
		}
	case <-time.After(3 * time.Second):
		t.Error("the live channel stayed open after sign-out")
	}
}

func TestDeleteAccount(t *testing.T) {
	r := setup(t)
	a, b := r.user("A"), r.user("B")
	befriend(a, b, true, true)
	a.move()
	ws := b.socket()
	a.ok("DELETE", "/v1/me", nil)
	if !ws.got("friends_changed", 3*time.Second) {
		t.Error("the friend was not told")
	}
	a.want(401, "unauthorized", "GET", "/v1/me", nil)
	if b.friend(a.id) != nil {
		t.Error("still in the friend list")
	}
	var n int
	err := pool.QueryRow(context.Background(), `SELECT (SELECT count(*) FROM users WHERE id = $1) + (SELECT count(*) FROM identities WHERE user_id = $1) + (SELECT count(*) FROM sessions WHERE user_id = $1)
		+ (SELECT count(*) FROM locations WHERE user_id = $1) + (SELECT count(*) FROM friendships WHERE $1 IN (user_id, friend_id))`, a.id).Scan(&n)
	if err != nil || n != 0 {
		t.Errorf("rows left: %d %v", n, err)
	}
}

func TestProfile(t *testing.T) {
	r := setup(t)
	a := r.user("A")
	if p := a.ok("PATCH", "/v1/me", m{"name": "  Аня\n ", "email": "a@example.com"}); p["name"] != "Аня" || p["email"] != "a@example.com" {
		t.Errorf("%v", p)
	}
	if p := a.ok("PATCH", "/v1/me", m{"email": ""}); p["email"] != nil || p["name"] != "Аня" {
		t.Errorf("%v", p)
	}
	a.want(400, "bad_name", "PATCH", "/v1/me", m{"name": " "})
	a.want(400, "bad_input", "PATCH", "/v1/me", m{"premium_until": "2099-01-01T00:00:00Z"}) // cannot grant yourself Premium
	a.want(400, "bad_image", "PUT", "/v1/me/avatar", []byte("<svg/>"))
	var img bytes.Buffer
	_ = jpeg.Encode(&img, image.NewRGBA(image.Rect(0, 0, 8, 8)), nil)
	marker := []byte("GPS-SECRET")
	withExif := append([]byte{0xFF, 0xD8, 0xFF, 0xE1, 0, byte(len(marker) + 2)}, append(marker, img.Bytes()[2:]...)...)
	a.ok("PUT", "/v1/me/avatar", withExif)
	if st, raw := r.call(a.token, "GET", "/v1/users/"+a.id+"/avatar", nil); st != 200 || bytes.Contains(raw, marker) {
		t.Errorf("photo metadata survived (status %d)", st)
	}
}

func TestAppleAndGoogleTokens(t *testing.T) {
	r := setup(t)
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	b64 := base64.RawURLEncoding.EncodeToString
	keys := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(m{"keys": []m{{"kid": "k1", "kty": "RSA", "n": b64(key.N.Bytes()), "e": b64(big.NewInt(int64(key.E)).Bytes())}}})
	}))
	defer keys.Close()
	o := &OIDC{KeysURL: keys.URL, Issuers: []string{"https://appleid.apple.com"}, Audiences: []string{"app.test"}}
	sum := sha256.Sum256([]byte("nonce"))
	sign := func(k *rsa.PrivateKey, alg string, change m) string {
		c := m{"iss": "https://appleid.apple.com", "aud": "app.test", "sub": "user-1", "exp": time.Now().Add(time.Hour).Unix(), "nonce": hex.EncodeToString(sum[:])}
		for k, v := range change {
			c[k] = v
		}
		h, _ := json.Marshal(m{"alg": alg, "kid": "k1"})
		p, _ := json.Marshal(c)
		d := sha256.Sum256([]byte(b64(h) + "." + b64(p)))
		sig, _ := rsa.SignPKCS1v15(rand.Reader, k, crypto.SHA256, d[:])
		return b64(h) + "." + b64(p) + "." + b64(sig)
	}
	ctx := context.Background()
	if sub, err := o.Verify(ctx, sign(key, "RS256", nil), "nonce"); err != nil || sub != "user-1" {
		t.Fatalf("a good token was rejected: %v", err)
	}
	other, _ := rsa.GenerateKey(rand.Reader, 2048)
	for name, tok := range map[string]string{
		"other key": sign(other, "RS256", nil), "alg none": sign(key, "none", nil), "other app": sign(key, "RS256", m{"aud": "evil.app"}),
		"other issuer": sign(key, "RS256", m{"iss": "https://evil"}), "expired": sign(key, "RS256", m{"exp": time.Now().Add(-time.Minute).Unix()}),
		"other nonce": sign(key, "RS256", m{"nonce": "x"}), "no subject": sign(key, "RS256", m{"sub": ""}), "garbage": "a.b.c",
	} {
		if _, err := o.Verify(ctx, tok, "nonce"); err == nil {
			t.Errorf("accepted a token with %s", name)
		}
	}
	(&user{r: r}).want(501, "provider_not_configured", "POST", "/v1/auth/apple", m{"id_token": "x", "nonce": "y"})
}

func TestDevStandIns(t *testing.T) {
	r := setup(t)
	anon := &user{r: r}
	in := func(p, acc string) *user {
		return &user{r: r, token: anon.ok("POST", "/dev/login", m{"provider": p, "account": acc, "name": "T"})["access_token"].(string)}
	}
	acc := randomToken()
	id := func(u *user) any { return u.ok("GET", "/v1/me", nil)["id"] }
	g := in("google", acc)
	if id(g) != id(in("google", acc)) || id(g) == id(in("apple", acc)) {
		t.Error("the same test account must open the same person, another provider another one")
	}
	anon.want(400, "bad_input", "POST", "/dev/login", m{"provider": "evil", "account": acc})
	for plan, want := range map[string]bool{"week": true, "year": true, "life": true, "": false} {
		if g.ok("POST", "/dev/premium", m{"plan": plan})["premium"] != want {
			t.Errorf("plan %q", plan)
		}
	}
	dial := func(origin string) error {
		c, _, err := websocket.Dial(context.Background(), r.http.URL+"/v1/ws", &websocket.DialOptions{Subprotocols: []string{"ryadom", "auth." + g.token}, HTTPHeader: http.Header{"Origin": {origin}}})
		if err == nil {
			c.CloseNow()
		}
		return err
	}
	if err := dial(r.http.URL); err != nil {
		t.Errorf("the prototype cannot connect: %v", err)
	}
	if dial("http://evil.example") == nil {
		t.Error("another site opened the live channel")
	}
}

func TestProductionHidesDevRoutes(t *testing.T) {
	r := setup(t)
	s := newServer(Config{Secret: r.s.cfg.Secret}, pool)
	s.cfg.DevAppDir = "."
	for _, c := range [][2]string{{"POST", "/dev/premium"}, {"POST", "/dev/login"}, {"GET", "/app/"}, {"GET", "/"}} {
		w := httptest.NewRecorder()
		s.routes().ServeHTTP(w, httptest.NewRequest(c[0], c[1], nil))
		if w.Code != 404 {
			t.Errorf("%s in production: %d", c[1], w.Code)
		}
	}
	if s.sms("+70000000000", "1") == nil {
		t.Error("production must not pretend to send SMS")
	}
}

func TestLimiter(t *testing.T) {
	l := newLimiter()
	for i := range 4 {
		if got := l.Allow("k", 3, 50*time.Millisecond); got != (i < 3) {
			t.Errorf("call %d: %v", i, got)
		}
	}
	time.Sleep(60 * time.Millisecond)
	if !l.Allow("k", 3, time.Minute) {
		t.Error("the window did not reset")
	}
}
