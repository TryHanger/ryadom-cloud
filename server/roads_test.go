package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// encodeLine is the opposite of decodeLine.
func encodeLine(line []spot) string {
	var out []byte
	last := [2]int{}
	for _, s := range line {
		for k, v := range []float64{s.Lat, s.Lon} {
			n := int(math.Round(v * 1e6))
			d := (n - last[k]) << 1
			last[k] = n
			if d < 0 {
				d = ^d
			}
			for ; d >= 32; d >>= 5 {
				out = append(out, byte(d&31|32)+63)
			}
			out = append(out, byte(d)+63)
		}
	}
	return string(out)
}

// fakeRoads is one street along the meridian 37.6001, about 6 metres from where the tests walk.
type fakeRoads struct {
	*httptest.Server
	asked atomic.Int32
	last  atomic.Value                      // the last question
	wrong atomic.Pointer[http.HandlerFunc]  // answers instead of the street
	off   float64                           // metres from the points to the street
	extra func(street []spot, i int) []spot // a detour before point i
}

func newFakeRoads(t *testing.T) *fakeRoads {
	f := &fakeRoads{off: 6}
	f.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.asked.Add(1)
		raw, _ := io.ReadAll(r.Body)
		f.last.Store(string(raw))
		if h := f.wrong.Load(); h != nil {
			(*h)(w, r)
			return
		}
		var in struct{ Shape []spot }
		_ = json.Unmarshal(raw, &in)
		street, points, edges := []spot{}, []m{}, []m{}
		for i, p := range in.Shape {
			begin := len(street) - 1
			if f.extra != nil && i > 0 {
				street = f.extra(street, i)
			}
			street = append(street, spot{p.Lat, 37.6001})
			if i > 0 {
				edges = append(edges, m{"begin_shape_index": begin, "end_shape_index": len(street) - 1})
			}
			points = append(points, m{"lat": p.Lat, "lon": 37.6001, "type": "matched", "edge_index": max(0, i-1), "distance_from_trace_point": f.off})
		}
		_ = json.NewEncoder(w).Encode(m{"shape": encodeLine(street), "edges": edges, "matched_points": points})
	}))
	t.Cleanup(f.Close)
	return f
}

func (f *fakeRoads) answer(h http.HandlerFunc) { f.wrong.Store(&h) }

// walk: points every 40 metres north, half a minute apart.
func walk(n int) []pathPoint {
	out := make([]pathPoint, n)
	for i := range out {
		out[i] = pathPoint{Lat: 11 + float64(i)*0.00036, Lon: 37.6, At: time.Date(2026, 12, 24, 8, 0, i*30, 0, time.UTC)}
	}
	return out
}

func TestRoads(t *testing.T) {
	ctx := context.Background()
	draw := func(f *fakeRoads, p []pathPoint) []spot {
		return newRoads(f.URL).along(ctx, p, "pedestrian")
	}
	onStreet := func(line []spot) (n int) {
		for _, s := range line {
			if math.Abs(s.Lon-37.6001) < 1e-6 {
				n++
			}
		}
		return
	}

	f := newFakeRoads(t)
	if line := draw(f, walk(20)); len(line) != 2 || onStreet(line) != 2 { // a straight street needs only its ends
		t.Fatalf("street: %v", line)
	}
	if q := f.last.Load().(string); strings.Contains(q, "user") || !strings.Contains(q, `"costing":"pedestrian"`) {
		t.Fatalf("question: %s", q)
	}

	f = newFakeRoads(t)
	f.off = 80
	if line := draw(f, walk(20)); line != nil {
		t.Fatalf("a street 80 metres away: %v", line)
	}

	f = newFakeRoads(t)
	f.extra = func(street []spot, i int) []spot { // between points 5 and 6 the street goes 300 metres aside and back
		if i != 6 {
			return street
		}
		last := street[len(street)-1]
		return append(street, spot{last.Lat, 37.6028}, spot{last.Lat + 0.0001, 37.6028}, spot{last.Lat + 0.0001, 37.6001})
	}
	p := walk(20)
	line := draw(f, p)
	for _, s := range line {
		if s.Lon > 37.601 {
			t.Fatalf("a detour nobody walked: %v", line)
		}
	}
	if len(line) == 0 || length(line) > 1.05*p[0].to(p[19]) {
		t.Fatalf("the rest must stay on the street: %v", line)
	}

	f = newFakeRoads(t)
	p = walk(20)
	for i := 10; i < 20; i++ { // 400 metres without a point
		p[i].Lat += 0.0036
	}
	draw(f, p)
	if n := f.asked.Load(); n != 2 {
		t.Fatalf("asked %d times, the long step must not be sent", n)
	}
	if line := draw(newFakeRoads(t), walk(2)); len(line) != 2 {
		t.Fatalf("two points: %v", line)
	}
}

func TestCosting(t *testing.T) {
	p := walk(10) // 40 metres in half a minute
	car := "car"
	if costing(nil, p) != "pedestrian" || costing(&car, p) != "auto" {
		t.Fatal("on foot, by car")
	}
	for i := range p {
		p[i].Lat = 11 + float64(i)*0.0027 // 300 metres
	}
	if costing(nil, p) != "auto" {
		t.Fatal("36 km/h is not a walk")
	}
}

// TestRoadsNeverSpoilThePath: whatever happens to the map service, the day itself is the same.
func TestRoadsNeverSpoilThePath(t *testing.T) {
	day := func(url string) ([]leg, *Roads) {
		p := walk(20)
		d := tellDay(p, p[19].At.Add(time.Minute))
		r := newRoads(url)
		r.draw(context.Background(), p, d)
		return d, r
	}
	want, _ := day("")
	for name, h := range map[string]http.HandlerFunc{
		"error":   func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(500) },
		"no road": func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(400) },
		"garbage": func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("<html>")) },
		"empty":   func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("{}")) },
		"broken": func(w http.ResponseWriter, _ *http.Request) { // indexes outside the line
			points := []m{}
			for range 20 {
				points = append(points, m{"lat": 11, "lon": 37.6, "type": "matched", "edge_index": 7, "distance_from_trace_point": 1})
			}
			_ = json.NewEncoder(w).Encode(m{"shape": "??", "edges": []m{{"begin_shape_index": -5, "end_shape_index": 900}}, "matched_points": points})
		},
		"slow": func(_ http.ResponseWriter, r *http.Request) { <-r.Context().Done() },
	} {
		f := newFakeRoads(t)
		f.answer(h)
		start := time.Now()
		got, _ := day(f.URL)
		if len(got) != len(want) || got[0].Road != nil || got[0].Metres != want[0].Metres || time.Since(start) > 2*roadsTime {
			t.Fatalf("%s: %+v", name, got)
		}
	}

	f := newFakeRoads(t)
	f.answer(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(500) })
	r := newRoads(f.URL)
	for range 6 {
		p := walk(20)
		r.draw(context.Background(), p, tellDay(p, p[19].At.Add(time.Minute)))
	}
	if n := f.asked.Load(); n != 3 {
		t.Fatalf("asked %d times, after three failures it must rest", n)
	}
}

// TestRoadsKeepConsent: the map service hears only about paths that the viewer may see now.
func TestRoadsKeepConsent(t *testing.T) {
	r := setup(t)
	f := newFakeRoads(t)
	r.s.roads = newRoads(f.URL)
	ctx := context.Background()
	a, b, s := r.user("A"), r.user("B"), r.user("S")
	url := "/v1/friends/" + a.id + "/path"
	a.at(10, 55*time.Second) // before the friendship
	befriend(a, b, true, true)
	premium := func(id string) {
		if _, err := pool.Exec(ctx, `UPDATE users SET premium_until = 'infinity' WHERE id = $1`, id); err != nil {
			t.Fatal(err)
		}
	}
	for i := range 6 {
		a.at(11+float64(i)*0.0005, time.Duration(50-i)*time.Second)
	}
	premium(s.id)
	s.want(404, "not_found", "GET", url, nil)
	b.want(402, "premium_required", "GET", url, nil)
	if f.asked.Load() != 0 {
		t.Fatal("asked for somebody who may not see the path")
	}
	premium(b.id)
	road := func() bool {
		for _, l := range b.ok("GET", url, nil)["day"].([]any) {
			if l.(m)["road"] != nil {
				return true
			}
		}
		return false
	}
	if !road() || f.asked.Load() != 1 {
		t.Fatal("no road for the friend")
	}
	if q := f.last.Load().(string); strings.Contains(q, `"lat":10`) || strings.Contains(q, a.id) || strings.Contains(q, b.id) {
		t.Fatalf("too much was sent: %s", q)
	}

	// the owner hides while the road is being found
	f.answer(func(w http.ResponseWriter, _ *http.Request) {
		a.ok("PATCH", "/v1/friends/"+b.id, m{"share": false})
		w.WriteHeader(500)
	})
	if got := b.ok("GET", url, nil); len(got["points"].([]any)) != 0 || len(got["day"].([]any)) != 0 || len(got["stops"].([]any)) != 0 {
		t.Fatalf("shown after it was hidden: %v", got)
	}
	n := f.asked.Load()
	if road() || f.asked.Load() != n {
		t.Fatal("asked about a hidden path")
	}
	b.ok("PUT", "/v1/blocks/"+a.id, nil)
	b.want(404, "not_found", "GET", url, nil)
	if f.asked.Load() != n {
		t.Fatal("asked after a block")
	}
}

func TestRoadsLogNoPlaces(t *testing.T) {
	var log bytes.Buffer
	old := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&log, nil)))
	defer slog.SetDefault(old)
	r := newRoads("http://127.0.0.1:1") // nobody is there
	p := walk(5)
	for range 4 {
		r.draw(context.Background(), p, tellDay(p, p[4].At.Add(time.Minute)))
	}
	if s := log.String(); !strings.Contains(s, "roads do not answer") || strings.Contains(s, "37.6") || strings.Contains(s, "11.0") {
		t.Fatalf("log: %s", s)
	}
}
