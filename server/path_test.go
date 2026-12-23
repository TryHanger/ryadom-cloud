package main

import (
	"context"
	"testing"
	"time"
)

func (u *user) at(lat float64, ago time.Duration) {
	u.r.t.Helper()
	u.ok("PUT", "/v1/me/location", m{"lat": lat, "lon": 37.6, "accuracy": 10, "captured_at": time.Now().Add(-ago)})
}

func (u *user) path(id string) []any {
	u.r.t.Helper()
	return u.ok("GET", "/v1/friends/"+id+"/path", nil)["points"].([]any)
}

func TestWhoSeesPath(t *testing.T) {
	r := setup(t)
	ctx := context.Background()
	a, b, s := r.user("A"), r.user("B"), r.user("S")
	exec := func(sql string, args ...any) {
		t.Helper()
		if _, err := pool.Exec(ctx, sql, args...); err != nil {
			t.Fatal(err)
		}
	}
	saved := func() (n int) {
		_ = pool.QueryRow(ctx, `SELECT count(*) FROM path_points WHERE user_id = $1`, a.id).Scan(&n)
		return
	}
	url := "/v1/friends/" + a.id + "/path"
	a.at(10, 0) // before the friendship: must never be shown
	befriend(a, b, true, true)
	b.want(402, "premium_required", "GET", url, nil)
	exec(`UPDATE users SET premium_until = 'infinity' WHERE id = ANY($1::uuid[])`, []string{b.id, s.id})
	s.want(404, "not_found", "GET", url, nil)
	if n := len(b.path(a.id)); n != 0 {
		t.Fatalf("%d points from before the consent", n)
	}
	a.at(11, 0)
	a.at(11.0001, 0) // 11 metres: noise
	a.at(11.01, 0)
	if p := b.path(a.id); len(p) != 2 || p[0].(m)["lat"] != 11.0 || p[1].(m)["lat"] != 11.01 {
		t.Fatalf("path: %v", p)
	}

	a.ok("PATCH", "/v1/friends/"+b.id, m{"share": false})
	if len(b.path(a.id)) != 0 {
		t.Fatal("visible after consent was withdrawn")
	}
	a.at(12, 0)
	a.ok("PATCH", "/v1/friends/"+b.id, m{"share": true})
	if len(b.path(a.id)) != 0 {
		t.Fatal("what happened without consent became visible later")
	}
	a.at(13, 0)
	a.ok("PATCH", "/v1/friends/"+b.id, m{"share": true}) // already on: the start must not move
	if len(b.path(a.id)) != 1 {
		t.Fatal("repeating the consent hid the path")
	}

	exec(`UPDATE friendships SET shares_since = now() - interval '3 days' WHERE user_id = $1`, a.id)
	exec(`UPDATE path_points SET at = now() - interval '25 hours' WHERE user_id = $1 AND lat = 13`, a.id)
	for _, p := range b.path(a.id) {
		if p.(m)["lat"] == 13.0 {
			t.Fatal("older than 24 hours")
		}
	}

	a.ok("PATCH", "/v1/me", m{"sharing": false})
	if saved() != 0 || len(b.path(a.id)) != 0 {
		t.Fatal("the path must be erased when sharing is turned off")
	}
	a.ok("PATCH", "/v1/me", m{"sharing": true})
	a.at(14, 0)
	b.ok("PUT", "/v1/blocks/"+a.id, nil)
	b.want(404, "not_found", "GET", url, nil)
}
