package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"math"
	"math/rand"
	"net/http"
	"os"
	"slices"
	"sync"
	"testing"
	"time"
)

// TestWalks sends a little person along invented routes and checks how the friend sees the day. It needs the real map service:
//
//	docker run -d --name roads-try -p 127.0.0.1:8003:8002 -e build_admins=False -e build_time_zones=False -v ryadom-roads:/custom_files ghcr.io/valhalla/valhalla-scripted:3.9.3
//	WALKS_ROADS=http://127.0.0.1:8003 WALKS_OUT=walks/walks.json powershell -File test.ps1 -run TestWalks -v
//
// WALKS_OTHER=1 takes other routes. The page: preview "walks" in .claude/launch.json.
// The routes are known exactly, so the drawn line can be measured. Nobody's real way is here.
func TestWalks(t *testing.T) {
	url := os.Getenv("WALKS_ROADS")
	if url == "" {
		t.Skip("no map service")
	}
	type scene struct {
		Name, Costing, Move string
		Speed, Error        float64 // metres a second, metres
		Via                 []spot
		Straight            bool // exactly along Via, streets or not
		Silent              bool // eight minutes without a signal in the middle
		Stay                time.Duration
		Then                []scene // the same person goes on after the stay
	}
	scenes := []scene{
		{"Пешком по центру Алматы", "pedestrian", "walk", 1.4, 8, []spot{{43.2567, 76.9286}, {43.2450, 76.9455}, {43.2385, 76.9450}}, false, false, 0, nil},
		{"Пешком, сигнал плохой", "pedestrian", "", 1.4, 25, []spot{{43.2420, 76.9130}, {43.2350, 76.9000}}, false, false, 0, nil},
		{"Через парк без дорожек", "pedestrian", "walk", 1.3, 8, []spot{{43.2630, 76.9665}, {43.2602, 76.9712}, {43.2636, 76.9730}}, true, false, 0, nil},
		{"На машине через город", "auto", "car", 11, 8, []spot{{43.2220, 76.8512}, {43.2400, 76.9100}, {43.2630, 76.9450}}, false, false, 0, nil},
		{"На машине, телефон не знает", "auto", "", 11, 12, []spot{{43.2380, 76.8800}, {43.2050, 76.8930}}, false, false, 0, nil},
		{"На машине, сигнал плохой", "auto", "car", 11, 25, []spot{{43.2380, 76.8800}, {43.2560, 76.9300}}, false, false, 0, nil},
		{"По трассе", "auto", "car", 28, 8, []spot{{43.3700, 76.9800}, {43.6500, 77.0700}}, false, false, 0, nil},
		{"На машине, связь пропала", "auto", "car", 11, 8, []spot{{43.2220, 76.8512}, {43.2630, 76.9450}}, false, true, 0, nil},
		{"На велосипеде", "bicycle", "bike", 4.5, 8, []spot{{43.2300, 76.9500}, {43.2500, 76.9200}}, false, false, 0, nil},
		{"Пешком по Астане", "pedestrian", "walk", 1.4, 8, []spot{{51.1280, 71.4305}, {51.1330, 71.4110}}, false, false, 0, nil},
		{"Целый день", "pedestrian", "walk", 1.4, 9, []spot{{43.2330, 76.9560}, {43.2400, 76.9450}}, false, false, 40 * time.Minute, []scene{
			{"", "auto", "car", 10, 9, []spot{{43.2400, 76.9450}, {43.2180, 76.9270}}, false, false, 90 * time.Minute, nil},
			{"", "pedestrian", "walk", 1.4, 9, []spot{{43.2180, 76.9270}, {43.2120, 76.9180}}, false, false, 0, nil}}},
	}
	if os.Getenv("WALKS_OTHER") != "" { // the limits were chosen on the routes above, here they must work too
		scenes = []scene{
			{"Другой пеший, центр", "pedestrian", "walk", 1.4, 8, []spot{{43.2620, 76.9400}, {43.2520, 76.9560}}, false, false, 0, nil},
			{"Другой пеший, сигнал плохой", "pedestrian", "walk", 1.4, 25, []spot{{43.2250, 76.9300}, {43.2330, 76.9480}}, false, false, 0, nil},
			{"Микрорайон, дворы", "pedestrian", "", 1.3, 15, []spot{{43.2260, 76.8560}, {43.2200, 76.8660}}, false, false, 0, nil},
			{"Напрямик через кварталы", "pedestrian", "walk", 1.3, 8, []spot{{43.2290, 76.8600}, {43.2250, 76.8690}}, true, false, 0, nil},
			{"Другая машина, сигнал плохой", "auto", "car", 11, 25, []spot{{43.2100, 76.8700}, {43.2350, 76.9200}}, false, false, 0, nil},
			{"Машина, Астана", "auto", "car", 12, 10, []spot{{51.1600, 71.4300}, {51.0900, 71.4100}}, false, false, 0, nil},
			{"Машина, Шымкент", "auto", "", 10, 12, []spot{{42.3170, 69.5900}, {42.3500, 69.6300}}, false, false, 0, nil},
		}
	}
	type result struct {
		Name                string
		Truth, Points, Line []spot
		Pieces              []m // the lines as the app draws them
		Seeds               []m
	}
	r := setup(t)
	r.s.roads = newRoads(url)
	out := make([]result, len(scenes))
	var all sync.WaitGroup
	for i, sc := range scenes {
		parts, ways, truth := append([]scene{sc}, sc.Then...), [][]spot{}, []spot{}
		for _, part := range parts {
			way := part.Via
			if !part.Straight {
				way = realWay(t, url, part.Costing, part.Via)
			}
			ways, truth = append(ways, way), append(truth, way...)
		}
		out[i] = result{Name: sc.Name, Truth: truth}
		for seed := range 6 {
			out[i].Seeds = append(out[i].Seeds, nil)
			all.Add(1)
			go func() {
				defer all.Done()
				a, b := r.user("A"), r.user("B")
				befriend(a, b, true, true)
				for _, q := range []string{`UPDATE users SET premium_until = 'infinity', sharing_since = now() - interval '1 day' WHERE id = ANY($1::uuid[])`,
					`UPDATE friendships SET shares_since = now() - interval '1 day' WHERE user_id = ANY($1::uuid[])`} {
					if _, err := pool.Exec(context.Background(), q, []string{a.id, b.id}); err != nil {
						t.Error(err)
						return
					}
				}
				rnd, end, sent, moves := rand.New(rand.NewSource(int64(seed+1))), time.Now().Add(-time.Minute), []m{}, []m{}
				for k := len(parts) - 1; k >= 0; k-- {
					end = end.Add(-parts[k].Stay)
					points, began := phone(ways[k], parts[k].Speed, parts[k].Error, parts[k].Silent, rnd, end)
					if parts[k].Move != "" {
						moves = append(moves, m{"from": began, "to": end.Add(time.Second), "kind": parts[k].Move})
					}
					sent, end = append(points, sent...), began
				}
				for part := range slices.Chunk(sent, 200) {
					body := m{"sent_at": time.Now(), "points": part, "moves": moves}
					a.ok("PUT", "/v1/me/path", body)
				}
				last := truth[len(truth)-1]
				a.ok("PUT", "/v1/me/location", m{"lat": last.Lat, "lon": last.Lon, "accuracy": 8, "captured_at": time.Now()})
				start := time.Now()
				got := b.ok("GET", "/v1/friends/"+a.id+"/path", nil)
				took := time.Since(start)
				points := []spot{}
				for _, p := range got["points"].([]any) {
					points = append(points, spot{p.(m)["lat"].(float64), p.(m)["lon"].(float64)})
				}
				var drawn, straight measure
				line, pieces, onRoad := []spot{}, []m{}, 0
				for _, l := range got["day"].([]any) {
					l := l.(m)
					raw := points[int(l["first"].(float64)) : int(l["last"].(float64))+1]
					piece := raw
					if road, ok := l["road"].([]any); ok {
						piece, onRoad = []spot{}, onRoad+1
						for _, q := range road {
							piece = append(piece, spot{q.([]any)[0].(float64), q.([]any)[1].(float64)})
						}
					}
					pieces = append(pieces, m{"kind": l["kind"], "move": l["move"], "from": l["from"], "to": l["to"], "road": l["road"] != nil, "line": piece})
					if l["kind"] == "stay" { // the same is done in the app, DayPath.line
						pieces[len(pieces)-1]["line"] = []spot{{l["lat"].(float64), l["lon"].(float64)}}
					}
					if l["kind"] == "way" {
						line = append(line, piece...)
						drawn.add(piece, truth)
						straight.add(raw, truth)
					}
				}
				out[i].Seeds[seed] = m{"straight": straight.share(), "road": drawn.share(), "straight8": 100 * straight.near / math.Max(1, straight.all), "road8": 100 * drawn.near / math.Max(1, drawn.all), "worst_straight": straight.worst, "worst_road": drawn.worst,
					"length": length(line) / math.Max(1, length(truth)), "on_road": onRoad, "points": len(points), "ms": took.Milliseconds()}
				if seed == 0 {
					out[i].Points, out[i].Line, out[i].Pieces = points, line, pieces
				}
			}()
		}
		all.Wait() // one scene at a time: the answer time must not suffer from the crowd of other scenes
	}
	for _, o := range out {
		avg := func(k string) (sum float64) {
			for _, s := range o.Seeds {
				switch v := s[k].(type) {
				case float64:
					sum += v
				case int:
					sum += float64(v)
				case int64:
					sum += float64(v)
				}
			}
			return sum / float64(len(o.Seeds))
		}
		t.Logf("%-30s way %6.0f m, points %4.0f | off by >15 m: straight %5.1f%% road %5.1f%% | >8 m: %5.1f%% / %5.1f%% | worst: %4.0f / %4.0f m | length %.2f | %4.0f ms", o.Name, length(o.Truth), avg("points"),
			avg("straight"), avg("road"), avg("straight8"), avg("road8"), avg("worst_straight"), avg("worst_road"), avg("length"), avg("ms"))
	}
	if f := os.Getenv("WALKS_OUT"); f != "" {
		raw, _ := json.Marshal(out)
		if err := os.WriteFile(f, raw, 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

// phone does what the app does: a point every 25 metres and not more often than every five seconds.
// The error of the measurement drifts slowly, as in a real phone, it does not jump around the person.
func phone(truth []spot, speed, sigma float64, silent bool, rnd *rand.Rand, end time.Time) ([]m, time.Time) {
	total, at := length(truth), make([]float64, len(truth))
	for i := 1; i < len(truth); i++ {
		at[i] = at[i-1] + truth[i-1].to(truth[i])
	}
	place := func(d float64) spot { return cut(truth, at, d, d)[0] }
	seconds := 0
	type fix struct {
		s   spot
		sec int
		err float64
	}
	var fixes []fix
	n, e := rnd.NormFloat64()*sigma/2, rnd.NormFloat64()*sigma/2
	hidden, pause := 0, 0
	for d := 0.0; d < total; seconds++ {
		n, e = n*0.97+rnd.NormFloat64()*sigma/2*0.243, e*0.97+rnd.NormFloat64()*sigma/2*0.243
		if silent && hidden == 0 && d > total/2 { // drives on without a signal
			hidden = 480
			d = math.Min(total*0.8, d+speed*480)
			seconds += 480
		}
		if pause > 0 { // a traffic light
			pause--
			continue
		}
		if rnd.Float64() < 0.006 && speed < 20 {
			pause = 20 + rnd.Intn(30)
		}
		d += speed * (0.8 + 0.4*rnd.Float64())
		s := place(d)
		s.Lat += n / 111320
		s.Lon += e / (111320 * math.Cos(s.Lat*math.Pi/180))
		if len(fixes) == 0 || fixes[len(fixes)-1].s.to(s) >= 25 && seconds-fixes[len(fixes)-1].sec >= 5 {
			fixes = append(fixes, fix{s, seconds, sigma * (0.8 + 0.5*rnd.Float64())})
		}
	}
	out := []m{}
	for _, f := range fixes {
		out = append(out, m{"lat": f.s.Lat, "lon": f.s.Lon, "accuracy": f.err, "at": end.Add(time.Duration(f.sec-seconds) * time.Second)})
	}
	return out, end.Add(-time.Duration(seconds) * time.Second)
}

// realWay asks the same map for a route, so it says nothing about mistakes of the map itself.
func realWay(t *testing.T, url, costing string, via []spot) []spot {
	t.Helper()
	places := []m{}
	for _, s := range via {
		places = append(places, m{"lat": s.Lat, "lon": s.Lon, "type": "through"})
	}
	places[0]["type"], places[len(places)-1]["type"] = "break", "break"
	raw, _ := json.Marshal(m{"locations": places, "costing": costing})
	res, err := http.Post(url+"/route", "application/json", bytes.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	var in struct {
		Trip struct {
			Legs []struct{ Shape string }
		}
	}
	if err := json.NewDecoder(res.Body).Decode(&in); err != nil || len(in.Trip.Legs) == 0 {
		t.Fatal(fmt.Sprint("no route: ", res.Status, err))
	}
	out := []spot{}
	for _, l := range in.Trip.Legs {
		out = append(out, decodeLine(l.Shape)...)
	}
	return out
}

type measure struct{ all, off, near, worst float64 } // off: more than 15 metres aside, near: more than 8

func (x *measure) add(line, truth []spot) {
	for i := 1; i < len(line); i++ {
		way := line[i-1].to(line[i])
		n := max(1, int(way/5))
		for k := range n {
			s, d := between(line[i-1], line[i], (float64(k)+0.5)/float64(n)), math.Inf(1)
			for j := 1; j < len(truth); j++ {
				if _, q := onto(s, truth[j-1], truth[j]); q < d {
					d = q
				}
			}
			x.all += way / float64(n)
			if d > 15 {
				x.off += way / float64(n)
			}
			if d > 8 {
				x.near += way / float64(n)
			}
			x.worst = math.Max(x.worst, d)
		}
	}
}

func (x measure) share() float64 { return 100 * x.off / math.Max(1, x.all) }
