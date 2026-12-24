package main

import "time"

// How a list of points becomes a day in words: stays, ways and pauses without data. The limits are guesses until they are tried on real walks.
const (
	stopRadius = 100              // metres: around a building
	stopTime   = 10 * time.Minute // shorter is a traffic light or a shop on the way
	leftNear   = 1000             // metres: the next point is that close, so the person was here until about then
	gapTime    = 5 * time.Minute  // a longer silence
	gapWay     = 300              // over more metres than this: nobody knows which way the person went
	jumpSpeed  = 70               // metres a second, about 250 km/h
	jumpWay    = 200              // metres: a shorter jump cannot be told from noise
	jumpPoints = 3                // at most that many wrong points in a row
	shortMove  = 3 * time.Minute  // a shorter change of walk, bike or car is a mistake of the sensor
)

type stop struct {
	Lat         float64   `json:"lat"`
	Lon         float64   `json:"lon"`
	From        time.Time `json:"from"`
	To          time.Time `json:"to"`
	first, last int
}

// leg is one line of the day. first and last are places in the list of points.
type leg struct {
	Kind   string     `json:"kind"` // stay, way, gap
	From   time.Time  `json:"from"`
	To     *time.Time `json:"to"` // nil: still there
	Lat    float64    `json:"lat"`
	Lon    float64    `json:"lon"`
	Metres int        `json:"metres"`
	Move   *string    `json:"move"`
	First  int        `json:"first"`
	Last   int        `json:"last"`
	Road   []spot     `json:"road,omitempty"` // the line along the streets; without it the points are joined
}

func (p pathPoint) to(q pathPoint) float64 { return metres(p.Lat, p.Lon, q.Lat, q.Lon) }

// withoutJumps drops points where nobody could get so fast, if the next ones are back. A train or a plane does not come back.
func withoutJumps(p []pathPoint) []pathPoint {
	out := []pathPoint{}
next:
	for i := 0; i < len(p); i++ {
		if len(out) > 0 {
			last := out[len(out)-1]
			if way := last.to(p[i]); way > jumpWay && way > jumpSpeed*p[i].At.Sub(last.At).Seconds() {
				for back := i + 1; back < len(p) && back <= i+jumpPoints; back++ {
					if last.to(p[back]) < way/2 {
						i = back - 1
						continue next
					}
				}
			}
		}
		out = append(out, p[i])
	}
	return out
}

// findStops: the phone is silent while nobody moves, so a stay is a long pause before a point nearby.
// After a pause that ends far away nobody knows when the person left, and no time is invented.
// The last place is not a stop: the person may still be there.
func findStops(p []pathPoint) []stop {
	out := []stop{}
	for i := 0; i < len(p); {
		j, at, longest := i+1, i, time.Duration(0)
		for ; j < len(p) && p[i].to(p[j]) <= stopRadius; j++ {
			if d := p[j].At.Sub(p[j-1].At); d > longest {
				at, longest = j-1, d
			}
		}
		if j == len(p) {
			break
		}
		left := p[j-1].At
		if way := p[j-1].to(p[j]); way <= leftNear {
			// the way to the next point took time too, count it as a walk
			if t := p[j].At.Add(-time.Duration(way / 1.2 * float64(time.Second))); t.After(left) {
				left = t
			}
			if left.Sub(p[j-1].At) > longest {
				at = j - 1
			}
		}
		if left.Sub(p[i].At) < stopTime {
			i++
			continue
		}
		// i may be up to a hundred metres before the place itself, so a shaking point could cut the stay in two: look again from the place
		if k := j; k < len(p) && still(p, at, k) {
			for k < len(p) && still(p, at, k) {
				k++
			}
			if j = k; j == len(p) {
				break
			}
			left = p[j-1].At
			if way := p[j-1].to(p[j]); way <= leftNear {
				if t := p[j].At.Add(-time.Duration(way / 1.2 * float64(time.Second))); t.After(left) {
					left = t
				}
			}
		}
		out = append(out, stop{p[at].Lat, p[at].Lon, p[i].At, left, i, j - 1})
		i = j
	}
	return out
}

// still: after a pause the phone was at the place again. Steps of a walk nearby are not a stay.
func still(p []pathPoint, place, i int) bool {
	return p[i].At.Sub(p[i-1].At) > gapTime && p[place].to(p[i]) <= stopRadius
}

func tellDay(p []pathPoint, now time.Time) []leg {
	out, from := []leg{}, 0
	if len(p) == 0 {
		return out
	}
	left := p[0].At
	for _, s := range findStops(p) {
		out = append(out, ways(p, from, s.first, left)...)
		out = append(out, leg{Kind: "stay", From: s.From, To: &s.To, Lat: s.Lat, Lon: s.Lon, First: s.first, Last: s.last})
		from, left = s.last, s.To
	}
	// the last place: the first point from which everything after it is near
	here, first := len(p)-1, from
	if len(out) > 0 {
		first++ // that point belongs to the stay before
	}
	for here > first && near(p, here-1) {
		here--
	}
	stay := here >= first && now.Sub(p[here].At) >= stopTime
	for place := here; stay && here > first && p[here].At.Sub(p[here-1].At) > gapTime && p[place].to(p[here-1]) <= stopRadius; {
		here-- // the same place, see findStops
	}
	if !stay {
		here = len(p) - 1
	}
	out = append(out, ways(p, from, here, left)...)
	if stay {
		out = append(out, leg{Kind: "stay", From: p[here].At, Lat: p[here].Lat, Lon: p[here].Lon, First: here, Last: len(p) - 1})
	}
	return out
}

func near(p []pathPoint, i int) bool {
	for _, q := range p[i+1:] {
		if p[i].to(q) > stopRadius {
			return false
		}
	}
	return true
}

// ways tells what was between two places. left: when the person went away from the first one.
func ways(p []pathPoint, a, b int, left time.Time) []leg {
	out := []leg{}
	for start := a; start < b; {
		if quiet(p, start, a, left) {
			out = append(out, leg{Kind: "gap", From: leaving(p, start, a, left), To: &p[start+1].At, First: start, Last: start + 1})
			start++
			continue
		}
		end := start + 1
		for end < b && !quiet(p, end, a, left) {
			end++
		}
		out = append(out, byMove(p, start, end, leaving(p, start, a, left))...)
		start = end
	}
	return out
}

func leaving(p []pathPoint, i, a int, left time.Time) time.Time {
	if i == a {
		return left
	}
	return p[i].At
}

func quiet(p []pathPoint, i, a int, left time.Time) bool {
	return p[i+1].At.Sub(leaving(p, i, a, left)) > gapTime && p[i].to(p[i+1]) > gapWay
}

// byMove splits a way where the person got into a car or out of it.
func byMove(p []pathPoint, a, b int, from time.Time) []leg {
	out := []leg{}
	for i := a; i < b; i++ {
		move := p[i+1].Move
		if move == nil {
			move = p[i].Move
		}
		start := p[i].At
		if i == a {
			start = from
		}
		next := leg{Kind: "way", From: start, To: &p[i+1].At, Move: move, First: i, Last: i + 1}
		if n := len(out); n > 0 && (move == nil || out[n-1].Move == nil || *move == *out[n-1].Move) {
			if out[n-1].Move == nil {
				out[n-1].Move = move
			}
			out[n-1].To, out[n-1].Last = next.To, next.Last
		} else {
			out = append(out, next)
		}
	}
	for len(out) > 1 { // the shortest piece joins the longer of its neighbours
		k := 0
		for i := range out {
			if out[i].time() < out[k].time() {
				k = i
			}
		}
		if out[k].time() >= shortMove {
			break
		}
		into := k - 1
		if k == 0 || k+1 < len(out) && out[k+1].time() > out[k-1].time() {
			into = k + 1
		}
		first, second := out[min(k, into)], out[max(k, into)]
		first.Move, first.To, first.Last = out[into].Move, second.To, second.Last
		out = append(append(out[:min(k, into)], first), out[max(k, into)+1:]...)
		for i := 1; i < len(out); i++ { // the neighbours may be alike now
			if *out[i].Move == *out[i-1].Move {
				out[i-1].To, out[i-1].Last = out[i].To, out[i].Last
				out = append(out[:i], out[i+1:]...)
				i--
			}
		}
	}
	for i := range out {
		way := 0.0
		for k := out[i].First; k < out[i].Last; k++ {
			way += p[k].to(p[k+1])
		}
		out[i].Metres = int(way)
	}
	return out
}

func (l leg) time() time.Duration { return l.To.Sub(l.From) }
