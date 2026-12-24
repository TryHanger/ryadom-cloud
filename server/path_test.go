package main

import (
	"context"
	"fmt"
	"math"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

func (u *user) at(lat float64, ago time.Duration) {
	u.r.t.Helper()
	u.ok("PUT", "/v1/me/location", m{"lat": lat, "lon": 37.6, "accuracy": 10, "captured_at": time.Now().Add(-ago)})
}

func (u *user) path(id string) []any {
	u.r.t.Helper()
	return u.ok("GET", "/v1/friends/"+id+"/path", nil)["points"].([]any)
}

func TestStops(t *testing.T) {
	day := time.Date(2026, 12, 23, 8, 0, 0, 0, time.UTC)
	at := func(metresNorth float64, minute int) pathPoint {
		return pathPoint{Lat: 43 + metresNorth/111195, Lon: 76, At: day.Add(time.Duration(minute) * time.Minute)}
	}
	for name, c := range map[string]struct {
		path []pathPoint
		want []string // "from-to" in minutes
	}{
		"nothing":             {nil, nil},
		"walking":             {[]pathPoint{at(0, 0), at(60, 1), at(120, 2), at(180, 3), at(240, 4)}, nil},
		"work, then a cafe":   {[]pathPoint{at(0, 0), at(500, 10), at(540, 11), at(700, 200), at(1500, 210), at(1560, 250), at(1700, 251)}, []string{"10-198", "210-250"}},
		"stays there now":     {[]pathPoint{at(0, 0), at(300, 5), at(360, 6)}, nil},
		"phone was off":       {[]pathPoint{at(0, 0), at(60, 1), at(9000, 300), at(9300, 301)}, nil},
		"restless satellites": {[]pathPoint{at(0, 0), at(60, 20), at(-10, 40), at(55, 60), at(400, 62)}, []string{"0-60"}},
	} {
		got := []string{}
		for _, s := range findStops(c.path) {
			got = append(got, fmt.Sprintf("%.0f-%.0f", s.From.Sub(day).Minutes(), s.To.Sub(day).Minutes()))
		}
		if strings.Join(got, " ") != strings.Join(c.want, " ") {
			t.Errorf("%s: %v, want %v", name, got, c.want)
		}
	}
	if s := findStops([]pathPoint{at(0, 0), at(60, 1), at(90, 30), at(400, 31)}); len(s) != 1 || s[0].Lat != at(60, 1).Lat {
		t.Errorf("the place is where most of the time went: %v", s)
	}
}

func TestDay(t *testing.T) {
	start := time.Date(2026, 12, 23, 8, 0, 0, 0, time.UTC)
	at := func(metresNorth, minute float64, move ...string) pathPoint {
		p := pathPoint{Lat: 43 + metresNorth/111195, Lon: 76, At: start.Add(time.Duration(minute * float64(time.Minute)))}
		if len(move) > 0 {
			p.Move = &move[0]
		}
		return p
	}
	for name, c := range map[string]struct {
		path []pathPoint
		now  float64
		want string
	}{
		"nothing":       {nil, 0, ""},
		"just appeared": {[]pathPoint{at(0, 0)}, 5, ""},
		"at home":       {[]pathPoint{at(0, 0), at(10, 60)}, 70, "stay 0-"},
		"on the way":    {[]pathPoint{at(0, 0), at(200, 2), at(400, 4)}, 5, "way 0-4 400m"},
		"home, work":    {[]pathPoint{at(0, 0), at(20, 40), at(70, 41), at(300, 43), at(600, 46), at(610, 80)}, 90, "stay 0-41, way 41-46 530m, stay 46-"},
		"no data":       {[]pathPoint{at(0, 0), at(200, 2), at(5000, 30), at(5200, 32)}, 33, "way 0-2 200m, gap 2-30, way 30-32 200m"},
		"a short pause": {[]pathPoint{at(0, 0), at(200, 2), at(260, 10), at(460, 12)}, 13, "way 0-12 460m"},
		"walk to a car": {[]pathPoint{at(0, 0, "walk"), at(300, 4, "walk"), at(500, 7), at(3000, 9, "car"), at(9000, 13, "car")}, 14, "way 0-7 500m walk, way 7-13 8500m car"},
		"a wrong guess": {[]pathPoint{at(0, 0, "car"), at(3000, 3, "car"), at(4000, 4, "walk"), at(9000, 8, "car")}, 9, "way 0-8 9000m car"},
		// the satellites shake: one stay, not two with a way of some metres between them
		"restless":      {[]pathPoint{at(0, 0), at(200, 2), at(290, 3), at(305, 13), at(270, 40), at(900, 50)}, 51, "way 0-2 200m, stay 2-41, gap 41-50"},
		"restless now":  {[]pathPoint{at(0, 0), at(200, 2), at(290, 3), at(305, 13), at(270, 40)}, 60, "way 0-3 290m, stay 3-"},
		"shakes back":   {[]pathPoint{at(0, 0), at(400, 5), at(340, 6), at(430, 30), at(445, 31)}, 60, "way 0-6 460m, stay 6-"},
		"two in a row":  {[]pathPoint{at(0, 0), at(300, 20), at(600, 40)}, 41, "stay 0-16, way 16-20 300m, stay 20-36, way 36-40 300m"},
	} {
		got := []string{}
		legs := tellDay(c.path, start.Add(time.Duration(c.now)*time.Minute))
		for i, l := range legs {
			s := fmt.Sprintf("%s %.0f-", l.Kind, l.From.Sub(start).Minutes())
			if l.To != nil {
				s += fmt.Sprintf("%.0f", l.To.Sub(start).Minutes())
			}
			if l.Kind == "way" {
				s += fmt.Sprintf(" %.0fm", math.Round(float64(l.Metres)/10)*10)
			}
			if l.Move != nil {
				s += " " + *l.Move
			}
			got = append(got, s)
			if i > 0 && (l.First != legs[i-1].Last || !l.From.Equal(*legs[i-1].To)) {
				t.Errorf("%s: a hole before %s", name, s)
			}
		}
		if s := strings.Join(got, ", "); s != c.want {
			t.Errorf("%s: %s, want %s", name, s, c.want)
		}
	}
}

func TestJumps(t *testing.T) {
	at := func(metresNorth float64, second int) pathPoint {
		return pathPoint{Lat: 43 + metresNorth/111195, Lon: 76, At: time.Unix(int64(second), 0)}
	}
	for name, c := range map[string]struct {
		path []pathPoint
		want int
	}{
		"one wrong point":     {[]pathPoint{at(0, 0), at(5000, 10), at(60, 20), at(120, 30)}, 3},
		"three wrong points":  {[]pathPoint{at(0, 0), at(5000, 10), at(5060, 20), at(5120, 30), at(60, 40)}, 2},
		"a plane":             {[]pathPoint{at(0, 0), at(2500, 10), at(5000, 20), at(7500, 30)}, 4},
		"there and back":      {[]pathPoint{at(0, 0), at(1000, 60), at(0, 120)}, 3},
		"the network is back": {[]pathPoint{at(0, 0), at(9000, 20), at(9060, 30)}, 3},
	} {
		if n := len(withoutJumps(c.path)); n != c.want {
			t.Errorf("%s: %d points, want %d", name, n, c.want)
		}
	}
}

func TestLatePoints(t *testing.T) {
	r := setup(t)
	ctx := context.Background()
	a, b := r.user("A"), r.user("B")
	befriend(a, b, true, true)
	a.at(20, 0)
	if _, err := pool.Exec(ctx, `UPDATE users SET premium_until = 'infinity' WHERE id = $1`, b.id); err != nil {
		t.Fatal(err)
	}
	ago := func(minutes float64) time.Time {
		return time.Now().Add(-time.Duration(minutes * float64(time.Minute))).Truncate(time.Millisecond)
	}
	since := func(friend, own float64) {
		t.Helper()
		if _, err := pool.Exec(ctx, `UPDATE friendships SET shares_since = $2 WHERE user_id = $1`, a.id, ago(friend)); err != nil {
			t.Fatal(err)
		}
		if _, err := pool.Exec(ctx, `UPDATE users SET sharing_since = $2 WHERE id = $1`, a.id, ago(own)); err != nil {
			t.Fatal(err)
		}
	}
	late := func(points ...m) m { return m{"sent_at": time.Now(), "points": points, "moves": []m{}} }
	p := func(lat, minutes float64) m { return m{"lat": lat, "lon": 37.6, "accuracy": 10, "at": ago(minutes)} }
	seen := func(want ...float64) {
		t.Helper()
		// not through the API: these places are too far apart, there they would be taken for jumps
		rows, err := pool.Query(ctx, `SELECT lat FROM visible_path WHERE viewer_id = $1 AND user_id = $2 ORDER BY at`, b.id, a.id)
		if err != nil {
			t.Fatal(err)
		}
		got, err := pgx.CollectRows(rows, pgx.RowTo[float64])
		if err != nil {
			t.Fatal(err)
		}
		if fmt.Sprint(got) != fmt.Sprint(want) {
			t.Fatalf("path: %v, want %v", got, want)
		}
	}
	const url = "/v1/me/path"
	since(60, 60)
	batch := late(p(20.02, 20), p(20.01, 30))
	a.ok("PUT", url, batch)
	a.ok("PUT", url, batch) // the answer was lost, the phone sends it again
	seen(20.01, 20.02, 20)
	if l := b.ok("GET", "/v1/friends", nil)["friends"].([]any)[0].(m)["location"].(m)["lat"]; l != 20.0 {
		t.Fatalf("a late point moved the friend on the map: %v", l)
	}
	bad := p(20.5, 25)
	bad["accuracy"] = 90
	a.ok("PUT", url, late(bad, p(20.6, -30), p(20.7, 25*60))) // rough, from the future, too old
	seen(20.01, 20.02, 20)

	// iPhone's guess about a stay counts only where nothing is known
	near, alone := p(20.8, 28), p(20.9, 45)
	near["visit"], alone["visit"] = true, true
	a.ok("PUT", url, late(near, alone))
	seen(20.9, 20.01, 20.02, 20)

	a.ok("PUT", url, m{"sent_at": time.Now(), "points": []m{}, "moves": []m{{"from": ago(31), "to": ago(1), "kind": "car"}}})
	var cars int
	if _ = pool.QueryRow(ctx, `SELECT count(*) FROM visible_path WHERE viewer_id = $1 AND user_id = $2 AND move = 'car'`, b.id, a.id).Scan(&cars); cars != 2 {
		t.Fatalf("%d points by car", cars)
	}

	// collected before the friend was allowed to see: saved, but not shown to them, not even for a minute
	since(10, 60)
	a.ok("PUT", url, late(p(21, 15), p(21.1, 10.5), p(21.2, 5)))
	seen(21.2, 20)
	// collected before sharing was last turned on: not taken at all
	since(60, 4)
	a.ok("PUT", url, late(p(22, 4.5), p(22.1, 3)))
	seen(20.9, 20.01, 20.02, 21, 21.1, 21.2, 22.1, 20)

	wrong := late(p(23, 2))
	wrong["sent_at"] = ago(3)
	a.want(400, "bad_clock", "PUT", url, wrong)
	a.want(400, "bad_input", "PUT", url, m{"sent_at": time.Now(), "points": []m{}, "moves": []m{{"from": ago(31), "to": ago(1), "kind": "teleport"}}})
	old := late(p(24, 2))
	a.ok("PATCH", "/v1/me", m{"sharing": false})
	a.want(409, "sharing_off", "PUT", url, old)
	a.ok("PATCH", "/v1/me", m{"sharing": true})
	a.ok("PUT", url, old)
	a.at(25, 0)
	seen(25)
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

	exec(`UPDATE path_points SET at = at - interval '30 minutes' WHERE user_id = $1 AND lat = 11`, a.id)
	stops := func() []any { return b.ok("GET", url, nil)["stops"].([]any) }
	exec(`UPDATE friendships SET shares_since = now() - interval '1 hour' WHERE user_id = $1`, a.id)
	exec(`DELETE FROM path_points WHERE user_id = $1 AND lat = 10`, a.id)
	exec(`UPDATE path_points SET lat = 11.005 WHERE user_id = $1 AND lat = 11.01`, a.id)
	if s := stops(); len(s) != 1 || s[0].(m)["lat"] != 11.0 {
		t.Fatalf("stops: %v", s)
	}
	a.ok("PATCH", "/v1/friends/"+b.id, m{"share": false})
	if len(b.path(a.id)) != 0 || len(stops()) != 0 {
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
