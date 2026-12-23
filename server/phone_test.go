package main

import (
	"context"
	"crypto/rand"
	"fmt"
	"math/big"
	"strings"
	"testing"
	"time"
)

// phoned makes a person whose number is confirmed.
func (r *rig) phoned(name string) (*user, string) {
	r.t.Helper()
	n, _ := rand.Int(rand.Reader, big.NewInt(1e9))
	phone := fmt.Sprintf("+79%09d", n)
	u := r.user(name)
	u.ok("PUT", "/v1/me/phone", m{"phone": phone, "code": r.sms(phone)})
	return u, phone
}

func (r *rig) sms(phone string) string {
	r.t.Helper()
	(&user{r: r}).ok("POST", "/v1/auth/phone/start", m{"phone": phone})
	v, _ := r.code.Load(phone)
	return v.(string)
}

func (u *user) premium() {
	u.r.t.Helper()
	u.ok("POST", "/dev/premium", m{"plan": "life"})
}

// search returns the point's owner, or nil when the person did not allow it.
func (u *user) search(phone string) m {
	u.r.t.Helper()
	p, _ := u.ok("POST", "/v1/phone-search", m{"phone": phone})["person"].(map[string]any)
	return p
}

func TestWhoSeesCoordinatesByNumber(t *testing.T) {
	r := setup(t)
	owner, phone := r.phoned("Owner")
	v := r.user("Viewer")
	v.want(400, "bad_phone", "POST", "/v1/phone-search", m{"phone": "12"})
	v.want(402, "premium_required", "POST", "/v1/phone-search", m{"phone": phone})
	v.premium()

	check := func(want bool, why string) {
		t.Helper()
		v.r.s.limits = newLimiter()
		owner.r.call(owner.token, "PUT", "/v1/me/location", m{"lat": secretLat, "lon": 37.6, "accuracy": 5, "captured_at": time.Now()})
		_, raw := r.call(v.token, "POST", "/v1/phone-search", m{"phone": phone})
		if got := strings.Contains(string(raw), "55.7312345"); got != want {
			t.Errorf("%s: visible=%v, want %v: %s", why, got, want, raw)
		}
		if !want && strings.TrimSpace(string(raw)) != `{"person":null}` {
			t.Errorf("%s: the answer gives something away: %s", why, raw)
		}
	}
	check(false, "not allowed by default")
	owner.ok("PATCH", "/v1/me", m{"phone_search": true})
	check(true, "allowed")
	owner.ok("PATCH", "/v1/me", m{"sharing": false})
	check(false, "sharing off")
	owner.ok("PATCH", "/v1/me", m{"sharing": true})
	check(true, "sharing on again")
	owner.ok("PATCH", "/v1/me", m{"phone_search": false})
	check(false, "permission withdrawn")
	owner.ok("PATCH", "/v1/me", m{"phone_search": true})
	owner.ok("PUT", "/v1/blocks/"+v.id, nil)
	check(false, "blocked by the owner")
	owner.ok("DELETE", "/v1/blocks/"+v.id, nil)
	check(true, "unblocked")

	if v.friend(owner.id) != nil {
		t.Error("a search must not make friends")
	}
	checkSees(t, v, owner, false, "a search is one look, not a live channel")
	v.want(404, "not_found", "GET", "/v1/friends/"+owner.id+"/path", nil)

	v.ok("POST", "/dev/premium", m{"plan": ""})
	v.want(402, "premium_required", "POST", "/v1/phone-search", m{"phone": phone})
}

func TestSearchAnswersAlike(t *testing.T) {
	r := setup(t)
	v, mine := r.phoned("V")
	v.premium()
	_, closed := r.phoned("Closed")
	for _, phone := range []string{"+79990000000", closed, closed, mine} {
		if _, raw := r.call(v.token, "POST", "/v1/phone-search", m{"phone": phone}); strings.TrimSpace(string(raw)) != `{"person":null}` {
			t.Errorf("the answer tells who is registered: %s", raw)
		}
	}
	for range 6 {
		v.search("+79990000000")
	}
	v.want(429, "too_many", "POST", "/v1/phone-search", m{"phone": closed})
}

func TestOwnerSeesWhoLooked(t *testing.T) {
	r := setup(t)
	owner, phone := r.phoned("Owner")
	v, s := r.user("Viewer"), r.user("Stranger")
	v.premium()
	owner.move()
	owner.ok("PATCH", "/v1/me", m{"phone_search": true})
	owner.want(404, "not_found", "PUT", "/v1/blocks/"+s.id, nil)
	ws := owner.socket()
	if p := v.search(phone); p == nil || p["name"] != "Owner" || p["state"] != "live" {
		t.Fatalf("not found: %v", p)
	}
	if !ws.got("phone_views_changed", 3*time.Second) {
		t.Error("the owner was not told")
	}
	v.search(phone)
	views := owner.ok("GET", "/v1/phone-views", nil)["views"].([]any)
	if len(views) != 1 || views[0].(m)["name"] != "Viewer" {
		t.Errorf("wrong list: %v", views)
	}
	if n := len(v.ok("GET", "/v1/phone-views", nil)["views"].([]any)); n != 0 {
		t.Error("someone else's list is visible")
	}
	_, _ = pool.Exec(context.Background(), `UPDATE locations SET captured_at = now() - interval '5 hours' WHERE user_id = $1`, owner.id)
	if p := v.search(phone); p["state"] != "stale" {
		t.Errorf("an old point must be marked: %v", p)
	}
}

func TestPhoneRequest(t *testing.T) {
	r := setup(t)
	owner, phone := r.phoned("Owner")
	v, s := r.user("Viewer"), r.user("Stranger")
	v.premium()
	owner.move()
	list := func() []any { return owner.ok("GET", "/v1/phone-requests", nil)["requests"].([]any) }
	v.search(phone)
	v.search(phone)
	if len(list()) != 1 {
		t.Fatalf("want one request, got %v", list())
	}
	url := "/v1/phone-requests/" + list()[0].(m)["id"].(string)
	s.want(404, "not_found", "PATCH", url, m{"approve": true})
	v.want(404, "not_found", "PATCH", url, m{"approve": true}) // nobody approves for the owner
	owner.want(400, "bad_input", "PATCH", url, m{})
	owner.ok("PATCH", url, m{"approve": false})
	checkSees(t, v, owner, false, "declined")
	v.search(phone)
	if len(list()) != 0 {
		t.Error("a declined request came back the same day")
	}
	_, _ = pool.Exec(context.Background(), `UPDATE phone_requests SET expires_at = now() - interval '1 minute' WHERE requester_id = $1`, v.id)
	v.search(phone)
	owner.ok("PATCH", "/v1/phone-requests/"+list()[0].(m)["id"].(string), m{"approve": true})
	checkSees(t, v, owner, true, "approved")
	checkSees(t, owner, v, false, "approving shows only the owner")
	owner.ok("PATCH", "/v1/friends/"+v.id, m{"share": false})
	checkSees(t, v, owner, false, "approval withdrawn")
}

func TestLinkPhone(t *testing.T) {
	r := setup(t)
	a, phone := r.phoned("A")
	if got := a.ok("GET", "/v1/me", nil); got["phone"] != phone || got["phone_search"] != false {
		t.Errorf("wrong profile: %v", got)
	}
	b := r.user("B")
	b.want(409, "phone_required", "PATCH", "/v1/me", m{"phone_search": true})
	b.want(401, "wrong_code", "PUT", "/v1/me/phone", m{"phone": phone, "code": "x"})
	_, _ = pool.Exec(context.Background(), `UPDATE phone_codes SET sent_at = now() - interval '2 minutes' WHERE phone = $1`, phone)
	b.want(409, "phone_taken", "PUT", "/v1/me/phone", m{"phone": phone, "code": r.sms(phone)})
	other := "+7" + phone[2:11] + "0"
	if other == phone {
		other = other[:11] + "1"
	}
	a.want(409, "phone_exists", "PUT", "/v1/me/phone", m{"phone": other, "code": r.sms(other)})
}
