package main

import (
	"context"
	"errors"
	"math"
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
)

const pathStep = 50 // metres; smaller moves are GPS noise

type pathPoint struct {
	Lat float64   `json:"lat"`
	Lon float64   `json:"lon"`
	At  time.Time `json:"at"`
}

// addToPath runs in the transaction that saved the point, after sharing was checked.
func addToPath(ctx context.Context, tx pgx.Tx, user string, p point) error {
	if p.Approximate || p.Accuracy > 200 || time.Since(p.CapturedAt) > 24*time.Hour {
		return nil
	}
	var lat, lon float64
	err := tx.QueryRow(ctx, `SELECT lat, lon FROM path_points WHERE user_id = $1 ORDER BY at DESC LIMIT 1`, user).Scan(&lat, &lon)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	if err == nil && metres(lat, lon, p.Lat, p.Lon) < pathStep {
		return nil
	}
	_, err = tx.Exec(ctx, `INSERT INTO path_points (user_id, at, lat, lon) VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING`, user, p.CapturedAt, p.Lat, p.Lon)
	return err
}

func metres(lat1, lon1, lat2, lon2 float64) float64 {
	const rad = math.Pi / 180
	a := math.Pow(math.Sin((lat2-lat1)*rad/2), 2) + math.Cos(lat1*rad)*math.Cos(lat2*rad)*math.Pow(math.Sin((lon2-lon1)*rad/2), 2)
	return 2 * 6371000 * math.Asin(math.Min(1, math.Sqrt(a)))
}

// friendPath: the viewer needs Premium, the owner's consent is checked by visible_path.
func (s *Server) friendPath(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	ctx, my := r.Context(), me(r).UserID
	if err := s.mustBeFriend(ctx, my, id); err != nil {
		return nil, err
	}
	var premium bool
	if err := s.db.QueryRow(ctx, `SELECT COALESCE(premium_until > now(), false) FROM users WHERE id = $1`, my).Scan(&premium); err != nil {
		return nil, err
	}
	if !premium {
		return nil, fail(402, "premium_required")
	}
	rows, err := s.db.Query(ctx, `SELECT lat, lon, at FROM visible_path WHERE viewer_id = $1 AND user_id = $2 ORDER BY at DESC LIMIT 3000`, my, id)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[pathPoint])
	if err != nil {
		return nil, err
	}
	slices.Reverse(list)
	return map[string]any{"points": append([]pathPoint{}, list...), "stops": findStops(list)}, nil
}

const (
	stopRadius = 100              // metres: around a building
	stopTime   = 10 * time.Minute // shorter is a traffic light or a shop on the way
	leftNear   = 1000             // metres: the next point is that close, so the person was here until about then
)

type stop struct {
	Lat  float64   `json:"lat"`
	Lon  float64   `json:"lon"`
	From time.Time `json:"from"`
	To   time.Time `json:"to"`
}

// findStops: the phone is silent while nobody moves, so a stay is a long pause before a point nearby.
// After a pause that ends far away nobody knows when the person left, and no time is invented.
// The last place is not a stop: the person may still be there.
func findStops(p []pathPoint) []stop {
	out := []stop{}
	for i := 0; i < len(p); {
		j, at, longest := i+1, i, time.Duration(0)
		for ; j < len(p) && metres(p[i].Lat, p[i].Lon, p[j].Lat, p[j].Lon) <= stopRadius; j++ {
			if d := p[j].At.Sub(p[j-1].At); d > longest {
				at, longest = j-1, d
			}
		}
		if j == len(p) {
			break
		}
		left := p[j-1].At
		if way := metres(p[j-1].Lat, p[j-1].Lon, p[j].Lat, p[j].Lon); way <= leftNear {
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
		out = append(out, stop{p[at].Lat, p[at].Lon, p[i].At, left})
		i = j
	}
	return out
}
