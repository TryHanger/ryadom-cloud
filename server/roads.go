package main

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"math"
	"net/http"
	"sync"
	"sync/atomic"
	"time"
)

// The limits are guesses checked on invented walks (walks_test.go), not on real ones yet.
const (
	roadsTime  = 1500 * time.Millisecond // for the whole day; what is not ready stays a straight line
	roadsPause = time.Minute             // after several failures in a row do not make people wait
	roadsPart  = 1000                    // points in one request
	farApart   = 300                     // metres between points: too much could have happened in between
	offRoadMax = 60                      // metres from the street, however bad the measurement is
	smooth     = 2                       // metres: points that change the line less are not sent
)

// caution: how much must fit before a line is moved to a street. On foot people leave the paths, and the points are close together anyway,
// so there a wrong street spoils more than a straight line does. A car is always on a road.
type caution struct {
	off     float64 // metres from the street that are fine when the measurement is good
	share   float64 // of the error of the measurement
	detour  float64 // the street may be so many times longer than the straight line; a right angle is 1.41
	more    float64 // and so many metres longer: short steps wobble
	steps   int     // fewer in a row is a chance, not a street
	fastest float64 // km/h
}

var cautions = map[string]caution{
	"pedestrian": {off: 9, share: 1, detour: 1.4, more: 20, steps: 4, fastest: 20},
	"bicycle":    {off: 15, share: 1.5, detour: 1.6, more: 40, steps: 3, fastest: 60},
	"auto":       {off: 25, share: 1.5, detour: 1.6, more: 40, steps: 1, fastest: 200},
}

// Roads asks our own map service (Valhalla with OpenStreetMap data) which streets a line of points most likely followed.
// It gets places, times and errors of measurement, never who it is.
type Roads struct {
	url   string // empty: off, the path is drawn straight from point to point
	http  http.Client
	busy  chan struct{}
	fails atomic.Int32
	until atomic.Int64 // no questions before this moment
}

func newRoads(url string) *Roads { return &Roads{url: url, busy: make(chan struct{}, 4)} }

type spot struct{ Lat, Lon float64 }

func (s spot) to(q spot) float64 { return metres(s.Lat, s.Lon, q.Lat, q.Lon) }

// MarshalJSON: five digits are about a metre.
func (s spot) MarshalJSON() ([]byte, error) {
	return json.Marshal([2]float64{math.Round(s.Lat*1e5) / 1e5, math.Round(s.Lon*1e5) / 1e5})
}

// draw adds the line along the streets to the ways of the day. Where it is not sure, that part of the line stays straight.
func (r *Roads) draw(ctx context.Context, p []pathPoint, day []leg) {
	if r.url == "" || time.Now().UnixNano() < r.until.Load() {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, roadsTime)
	defer cancel()
	var all sync.WaitGroup
	for i := range day {
		if day[i].Kind != "way" {
			continue
		}
		all.Add(1)
		go func(l *leg) {
			defer all.Done()
			way := p[l.First : l.Last+1]
			if road := r.along(ctx, way, costing(l.Move, way)); road != nil {
				l.Road, l.Metres = road, int(length(road))
			}
		}(&day[i])
	}
	all.Wait()
	// a street is some metres away from the point: tie the line to what comes before and after it. A stay is tied in the app, to its mark
	for i := range day {
		l := &day[i]
		if l.Road == nil {
			continue
		}
		if i > 0 && day[i-1].Kind != "stay" {
			start := spot{p[l.First].Lat, p[l.First].Lon}
			if before := day[i-1].Road; before != nil {
				start = before[len(before)-1]
			}
			l.Road = append([]spot{start}, l.Road...)
		}
		if i+1 == len(day) || day[i+1].Kind == "gap" || day[i+1].Kind == "way" && day[i+1].Road == nil {
			if end := (spot{p[l.Last].Lat, p[l.Last].Lon}); end.to(l.Road[len(l.Road)-1]) > 1 {
				l.Road = append(l.Road, end)
			}
		}
	}
}

func costing(move *string, p []pathPoint) string {
	if move != nil {
		return map[string]string{"walk": "pedestrian", "bike": "bicycle", "car": "auto"}[*move]
	}
	fast := 0
	for i := range p[1:] {
		if v := speed(p[i], p[i+1]); v > 15/3.6 {
			fast++
		}
	}
	if fast >= 3 { // once or twice is a shaky measurement
		return "auto"
	}
	return "pedestrian"
}

func speed(a, b pathPoint) float64 { return a.to(b) / math.Max(1, b.At.Sub(a.At).Seconds()) }

// step is what is known between two neighbouring points: the line along the streets, or nothing.
type step struct {
	a, b spot
	road []spot
}

// along returns nil if no part of the way could be put on streets.
func (r *Roads) along(ctx context.Context, p []pathPoint, costing string) []spot {
	steps := make([]step, len(p)-1)
	for i := range steps {
		steps[i] = step{a: spot{p[i].Lat, p[i].Lon}, b: spot{p[i+1].Lat, p[i+1].Lon}}
	}
	for from := 0; from < len(steps); {
		if p[from].to(p[from+1]) > farApart {
			from++
			continue
		}
		to := from + 1
		for to < len(steps) && to-from < roadsPart && p[to].to(p[to+1]) <= farApart {
			to++
		}
		copy(steps[from:to], r.match(ctx, p[from:to+1], steps[from:to], costing))
		from = to
	}
	return join(steps)
}

func join(steps []step) []spot {
	out, found := []spot{}, false
	add := func(s spot) {
		if len(out) == 0 || out[len(out)-1] != s {
			out = append(out, s)
		}
	}
	for i, s := range steps {
		if s.road != nil {
			found = true
			for _, q := range s.road {
				add(q)
			}
			continue
		}
		if i == 0 || steps[i-1].road == nil { // otherwise the line already stands on the street
			add(s.a)
		}
		if i+1 == len(steps) || steps[i+1].road == nil {
			add(s.b)
		}
	}
	if !found {
		return nil
	}
	return simplify(out)
}

type matched struct {
	Shape string `json:"shape"`
	Edges []struct {
		Begin int `json:"begin_shape_index"`
		End   int `json:"end_shape_index"`
	} `json:"edges"`
	Points []struct {
		Lat   float64 `json:"lat"`
		Lon   float64 `json:"lon"`
		Type  string  `json:"type"`
		Edge  *uint64 `json:"edge_index"`
		Off   float64 `json:"distance_from_trace_point"`
		Break bool    `json:"begin_route_discontinuity"`
	} `json:"matched_points"`
}

func (r *Roads) match(ctx context.Context, p []pathPoint, steps []step, costing string) []step {
	m := r.ask(ctx, p, costing)
	if m == nil || len(m.Points) != len(p) {
		return steps
	}
	c, shape := cautions[costing], decodeLine(m.Shape)
	at := make([]float64, len(shape)) // metres from the start
	for i := 1; i < len(shape); i++ {
		at[i] = at[i-1] + shape[i-1].to(shape[i])
	}
	on := make([]float64, len(p)) // where on the shape every point stands; negative: nowhere
	for i, q := range m.Points {
		on[i] = -1
		limit := math.Max(c.off, math.Min(offRoadMax, c.share*float64(p[i].accuracy())))
		if q.Type == "unmatched" || q.Edge == nil || *q.Edge >= uint64(len(m.Edges)) || q.Off > limit {
			continue
		}
		e, best := m.Edges[*q.Edge], math.Inf(1)
		for k := max(0, e.Begin); k < e.End && k+1 < len(shape); k++ {
			if t, d := onto(spot{q.Lat, q.Lon}, shape[k], shape[k+1]); d < best {
				best, on[i] = d, at[k]+t*(at[k+1]-at[k])
			}
		}
	}
	out := make([]step, len(steps))
	copy(out, steps)
	for i := range out {
		if on[i] < 0 || on[i+1] < 0 || m.Points[i].Break {
			continue
		}
		if back := on[i] - on[i+1]; back > 0 && back < c.more {
			on[i+1] = on[i] // a shaky measurement, nobody walked back
		}
		straight, way := p[i].to(p[i+1]), on[i+1]-on[i]
		if way < 0 || way > straight*c.detour+c.more || way > c.fastest/3.6*math.Max(1, p[i+1].At.Sub(p[i].At).Seconds())+c.more {
			continue
		}
		out[i].road = cut(shape, at, on[i], on[i+1])
	}
	for from := 0; from < len(out); {
		to := from
		for to < len(out) && out[to].road != nil {
			to++
		}
		if to-from < min(c.steps, len(out)) {
			for k := from; k < to; k++ {
				out[k].road = nil
			}
		}
		from = to + 1
	}
	return out
}

func (p pathPoint) accuracy() float32 {
	if p.Accuracy == nil {
		return pathAccuracy
	}
	return *p.Accuracy
}

func (r *Roads) ask(ctx context.Context, p []pathPoint, costing string) *matched {
	type place struct {
		Lat  float64 `json:"lat"`
		Lon  float64 `json:"lon"`
		Time int64   `json:"time"`
	}
	shape, worst := make([]place, len(p)), float32(5)
	for i, q := range p {
		shape[i] = place{q.Lat, q.Lon, q.At.Unix()}
		if q.Accuracy != nil {
			worst = max(worst, *q.Accuracy)
		}
	}
	// turns cost, otherwise a shaky measurement jumps between the two sides of a street
	body, _ := json.Marshal(map[string]any{
		"shape": shape, "costing": costing, "shape_match": "map_snap",
		"trace_options": map[string]any{"search_radius": min(offRoadMax, max(25, 1.5*worst)), "gps_accuracy": min(20, worst), "turn_penalty_factor": 500},
		"filters": map[string]any{"action": "include", "attributes": []string{"shape", "edge.begin_shape_index", "edge.end_shape_index",
			"matched.point", "matched.type", "matched.edge_index", "matched.distance_from_trace_point", "matched.begin_route_discontinuity"}},
	})
	select {
	case r.busy <- struct{}{}:
		defer func() { <-r.busy }()
	case <-ctx.Done():
		return nil
	}
	req, err := http.NewRequestWithContext(ctx, "POST", r.url+"/trace_attributes", bytes.NewReader(body))
	if err != nil {
		return nil
	}
	res, err := r.http.Do(req)
	if err == nil {
		defer res.Body.Close()
		if res.StatusCode == 400 { // it works, but there are no streets here
			r.fails.Store(0)
			return nil
		}
		var m matched
		if res.StatusCode == 200 && json.NewDecoder(http.MaxBytesReader(nil, res.Body, 8<<20)).Decode(&m) == nil {
			r.fails.Store(0)
			return &m
		}
	}
	if r.fails.Add(1) >= 3 {
		r.fails.Store(0)
		r.until.Store(time.Now().Add(roadsPause).UnixNano())
		slog.Warn("roads do not answer") // no details: they could hold places
	}
	return nil
}

// onto: how far along the piece a-b (0…1) is the nearest place to q, and how many metres away it is.
func onto(q, a, b spot) (float64, float64) {
	k := math.Cos(a.Lat * math.Pi / 180)
	dx, dy := (b.Lon-a.Lon)*k, b.Lat-a.Lat
	t := 0.0
	if l := dx*dx + dy*dy; l > 0 {
		t = math.Max(0, math.Min(1, ((q.Lon-a.Lon)*k*dx+(q.Lat-a.Lat)*dy)/l))
	}
	return t, q.to(between(a, b, t))
}

func between(a, b spot, t float64) spot {
	return spot{a.Lat + (b.Lat-a.Lat)*t, a.Lon + (b.Lon-a.Lon)*t}
}

// cut takes the part of the shape between two distances from its start.
func cut(shape []spot, at []float64, from, to float64) []spot {
	place := func(d float64) spot {
		for k := 1; k < len(at); k++ {
			if at[k] >= d && at[k] > at[k-1] {
				return between(shape[k-1], shape[k], (d-at[k-1])/(at[k]-at[k-1]))
			}
		}
		return shape[len(shape)-1]
	}
	out := []spot{place(from)}
	for k := range shape {
		if at[k] > from && at[k] < to {
			out = append(out, shape[k])
		}
	}
	return append(out, place(to))
}

func length(line []spot) (sum float64) {
	for i := 1; i < len(line); i++ {
		sum += line[i-1].to(line[i])
	}
	return
}

// simplify drops points that lie on the line anyway.
func simplify(line []spot) []spot {
	if len(line) < 3 {
		return line
	}
	a, b, far, at := line[0], line[len(line)-1], 0.0, 0
	for i := 1; i < len(line)-1; i++ {
		if _, d := onto(line[i], a, b); d > far {
			far, at = d, i
		}
	}
	if far <= smooth {
		return []spot{a, b}
	}
	return append(simplify(line[:at+1:at+1]), simplify(line[at:])[1:]...)
}

// decodeLine reads Valhalla's compressed line: six digits after the point, not five.
func decodeLine(s string) []spot {
	out := []spot{}
	lat, lon := 0, 0
	for i := 0; i < len(s); {
		for _, v := range []*int{&lat, &lon} {
			n, shift := 0, 0
			for i < len(s) {
				c := int(s[i]) - 63
				i++
				n |= (c & 31) << shift
				shift += 5
				if c < 32 {
					break
				}
			}
			if n&1 == 1 {
				n = ^n
			}
			*v += n >> 1
		}
		out = append(out, spot{float64(lat) / 1e6, float64(lon) / 1e6})
	}
	return out
}
