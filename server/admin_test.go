package main

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

const adminPassword = "test-admin-password"

func first(t *testing.T) *Remote {
	t.Helper()
	var c Remote
	if err := json.Unmarshal(firstRemote, &c); err != nil {
		t.Fatal(err)
	}
	if err := c.check(); err != nil {
		t.Fatal(err)
	}
	return &c
}

func planOf(p m, id string) m {
	for _, x := range p["plans"].([]any) {
		if x.(m)["id"] == id {
			return x.(m)
		}
	}
	return m{}
}

func TestPaywallPricesFollowRegionAndTimer(t *testing.T) {
	r := setup(t)
	c := first(t)
	r.s.remote.Store(c)
	a := r.user("A")
	kzt := a.ok("GET", "/v1/paywall?region=KZ", nil)
	if l := planOf(kzt, "life"); l["price"] != 3499000.0 || l["instead"] != 4499000.0 || l["save_percent"] != 22.0 || kzt["offer_ends_at"] == nil {
		t.Fatalf("the special price has an end and a price after it: %v", l)
	}
	if l := planOf(a.ok("GET", "/v1/paywall?region=US", nil), "life"); l["price"] != 6999.0 || l["instead"] != nil || l["limited"] != false {
		t.Fatalf("dollars have no other price, so no offer: %v", l)
	}
	q := c.Prices["KZT"]
	q.LifeRegular = q.Life
	c.Prices["KZT"], c.OfferHours = q, 0
	r.s.remote.Store(c)
	if l := planOf(a.ok("GET", "/v1/paywall?region=KZ", nil), "life"); l["price"] != 3499000.0 || l["instead"] != nil || l["limited"] != false {
		t.Fatalf("no timer, no crossed-out price: %v", l)
	}
	p := c.Prices["KZT"]
	p.Life, p.LifeRegular = 2299000, 2999000
	c.Prices["KZT"], c.OfferHours = p, 48
	r.s.remote.Store(c)
	kz := a.ok("GET", "/v1/paywall?region=KZ&lang=ru", nil)
	year, life, week := planOf(kz, "year"), planOf(kz, "life"), planOf(kz, "week")
	if kz["currency"] != "KZT" || year["price"] != 1999000.0 || year["save_percent"] != 84.0 {
		t.Fatalf("year in tenge: %v", year)
	}
	if week["price"] != 49900.0 || week["then"] != 249000.0 {
		t.Fatalf("week must show both prices: %v", week)
	}
	if life["price"] != 2299000.0 || life["instead"] != 2999000.0 || life["save_percent"] != 23.0 || kz["offer_ends_at"] == nil {
		t.Fatalf("lifetime offer: %v", life)
	}
	if us := a.ok("GET", "/v1/paywall?region=US", nil); us["currency"] != "USD" || planOf(us, "week")["price"] != 99.0 || us["offer_ends_at"] != kz["offer_ends_at"] {
		t.Fatalf("dollars, same timer: %v", us)
	}
	if !strings.Contains(string(must(json.Marshal(kz["features"]))), "До 100 друзей") {
		t.Fatal("limits are not filled into the texts")
	}
	if _, err := pool.Exec(context.Background(), `UPDATE users SET offer_started_at = now() - interval '49 hours', premium_until = now() - interval '1 hour' WHERE id = $1`, a.id); err != nil {
		t.Fatal(err)
	}
	late := a.ok("GET", "/v1/paywall?region=KZ", nil)
	life = planOf(late, "life")
	if life["price"] != 2999000.0 || life["instead"] != nil || late["offer_ends_at"] != nil || late["expired"] != true {
		t.Fatalf("the offer must really end: %v %v", life, late["expired"])
	}
	// before sign-in: the same prices, no timer yet, no account data
	st, raw := r.call("", "GET", "/v1/paywall?region=KZ&lang=ru&install=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", nil)
	var open m
	if err := json.Unmarshal(raw, &open); err != nil || st != 200 || open["offer_ends_at"] != nil || open["expired"] != false || planOf(open, "life")["price"] != 2299000.0 || planOf(open, "life")["limited"] != false {
		t.Fatalf("before sign-in: %d %v", st, open)
	}
	if st, _ := r.call("wrong", "GET", "/v1/paywall", nil); st != 401 {
		t.Fatal("a wrong token must be refused:", st)
	}
}

func must(b []byte, err error) []byte {
	if err != nil {
		panic(err)
	}
	return b
}

func TestRemoteRejectsNonsense(t *testing.T) {
	for name, spoil := range map[string]func(*Remote){
		"invented discount": func(c *Remote) { p := c.Prices["KZT"]; p.LifeRegular = p.Life - 1; c.Prices["KZT"] = p },
		"free price":        func(c *Remote) { p := c.Prices["USD"]; p.Year = 0; c.Prices["USD"] = p },
		"no plans":          func(c *Remote) { c.Plans = nil },
		"premium worse":     func(c *Remote) { c.Limits.PremiumInvites = 1 },
		"unknown currency":  func(c *Remote) { c.Regions["RU"] = "RUB" },
		"empty title":       func(c *Remote) { c.Screens[0].TitleRu = " " },
		"no shares":         func(c *Remote) { c.Variants[0].Weight = 0 },
	} {
		c := first(t)
		if spoil(c); c.check() == nil {
			t.Error(name, "was accepted")
		}
	}
}

func TestVariantsAreStableAndSplit(t *testing.T) {
	c := first(t)
	c.Variants = []Variant{{Key: "A", Weight: 50}, {Key: "B", Weight: 50}}
	n := map[string]int{}
	for range 2000 {
		id := randomToken()
		v := c.variant(id).Key
		if v != c.variant(id).Key {
			t.Fatal("changed for the same person")
		}
		n[v]++
	}
	if n["A"] < 850 || n["B"] < 850 {
		t.Fatal(n)
	}
}

func TestEventsAndStats(t *testing.T) {
	r := setup(t)
	r.s.remote.Store(first(t))
	const install = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
	send := func(token string, want int, events ...m) {
		t.Helper()
		if st, raw := r.call(token, "POST", "/v1/events", m{"install": install, "events": events}); st != want {
			t.Fatalf("%d %s", st, raw)
		}
	}
	at := time.Now()
	send("", 204, m{"name": "app_open", "at": at}, m{"name": "intro_done", "at": at})
	a := r.user("A")
	send(a.token, 204, m{"name": "signed_in", "at": at}, m{"name": "paywall_view", "at": at, "trigger": "onboarding"}, m{"name": "purchased", "at": at, "trigger": "onboarding", "plan": "year"})
	send("", 400, m{"name": "whatever", "at": at})
	send("", 400, m{"name": "app_open", "at": at, "trigger": "55.75,37.61"})
	send("", 400, m{"name": "app_open", "at": at, "lat": 55.7})

	if st, _ := r.call("wrong", "GET", "/admin/api/stats?days=30", nil); st != 401 {
		t.Fatal("statistics without the password:", st)
	}
	if st, _ := r.call(a.token, "GET", "/admin/api/config", nil); st != 401 {
		t.Fatal("a user's token opens the admin page:", st)
	}
	st, raw := r.call(adminPassword, "GET", "/admin/api/stats?days=30", nil)
	if st != 200 || !strings.Contains(string(raw), `"name":"purchased","people":1`) && !strings.Contains(string(raw), `"people":1,"name":"purchased"`) {
		t.Fatalf("%d %s", st, raw)
	}
	a.ok("DELETE", "/v1/me", nil)
	var left int
	if err := pool.QueryRow(context.Background(), `SELECT count(*) FROM events WHERE install_id = $1`, install).Scan(&left); err != nil || left != 0 {
		t.Fatal("events outlive the account:", left, err)
	}
}

func TestAdminSavesVersions(t *testing.T) {
	r := setup(t)
	ctx := context.Background()
	if err := r.s.loadRemote(ctx); err != nil {
		t.Fatal(err)
	}
	put := func(version int, c *Remote) (int, string) {
		st, raw := r.call(adminPassword, "PUT", "/admin/api/config", m{"version": version, "config": c})
		return st, string(raw)
	}
	c := first(t)
	p := c.Prices["KZT"]
	p.Year = 1000000
	c.Prices["KZT"], c.Limits.FreeInvites = p, 2
	if st, raw := put(0, c); st != 200 {
		t.Fatal(st, raw)
	}
	if st, _ := put(0, c); st != 409 {
		t.Fatal("an old tab overwrote newer settings:", st)
	}
	a := r.user("A")
	if y := planOf(a.ok("GET", "/v1/paywall?region=KZ", nil), "year"); y["price"] != 1000000.0 {
		t.Fatal(y)
	}
	if got := a.ok("GET", "/v1/me", nil)["invites_limit"]; got != 2.0 {
		t.Fatal("the limit is not applied:", got)
	}
	again := newServer(r.s.cfg, pool) // a restart reads the saved version
	if err := again.loadRemote(ctx); err != nil || again.settings().FreeInvites != 2 {
		t.Fatal(err, again.settings())
	}
	c.Plans = nil
	if st, _ := put(1, c); st != 400 {
		t.Fatal("bad settings were saved:", st)
	}
}
