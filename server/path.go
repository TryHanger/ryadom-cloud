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

const (
	pathStep     = 25               // metres; the phone does not send smaller moves either
	pathAccuracy = 65               // metres; worse points would draw the line through houses
	stillHere    = 10 * time.Minute // a point at the same place is kept that often: it shows that the person has not left
	pathDay      = 24 * time.Hour
)

type pathPoint struct {
	Lat      float64   `json:"lat"`
	Lon      float64   `json:"lon"`
	At       time.Time `json:"at"`
	Move     *string   `json:"-"` // walk, bike, car; nil if the phone does not know
	Accuracy *float32  `json:"-"` // metres; nil for points saved before it was kept
}

// addToPath runs in the transaction that saved the point, after sharing was checked.
// late: the point waited on the phone. Its own time then also decides who may see it, see visible_path.
func addToPath(ctx context.Context, tx pgx.Tx, user string, p point, late bool) error {
	if p.Approximate || p.Accuracy > pathAccuracy || time.Since(p.CapturedAt) > pathDay {
		return nil
	}
	var lat, lon float64
	var at time.Time
	err := tx.QueryRow(ctx, `SELECT lat, lon, at FROM path_points WHERE user_id = $1 AND at <= $2 ORDER BY at DESC LIMIT 1`, user, p.CapturedAt).Scan(&lat, &lon, &at)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	if err == nil && metres(lat, lon, p.Lat, p.Lon) < pathStep && p.CapturedAt.Sub(at) < stillHere {
		return nil
	}
	_, err = tx.Exec(ctx, `INSERT INTO path_points (user_id, at, saved_at, lat, lon, accuracy) VALUES ($1, $2, CASE WHEN $5 THEN $2 ELSE now() END, $3, $4, $6) ON CONFLICT DO NOTHING`,
		user, p.CapturedAt, p.Lat, p.Lon, late, p.Accuracy)
	return err
}

// putPath takes what the phone collected without a network, and how the person was moving.
// The latest place on the friends' maps never changes here.
func (s *Server) putPath(r *http.Request) (any, error) {
	var in struct {
		SentAt time.Time `json:"sent_at"`
		Points []struct {
			Lat      float64   `json:"lat"`
			Lon      float64   `json:"lon"`
			Accuracy float32   `json:"accuracy"`
			At       time.Time `json:"at"`
			Visit    bool      `json:"visit"` // iPhone's own guess about a stay: needed only where nothing else is known
		} `json:"points"`
		Moves []struct {
			From time.Time `json:"from"`
			To   time.Time `json:"to"`
			Kind string    `json:"kind"`
		} `json:"moves"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if len(in.Points) > 200 || len(in.Moves) > 500 {
		return nil, errInput
	}
	for _, p := range in.Points {
		if p.Lat < -90 || p.Lat > 90 || p.Lon < -180 || p.Lon > 180 || p.Accuracy < 0 {
			return nil, errInput
		}
	}
	for _, m := range in.Moves {
		if m.Kind != "walk" && m.Kind != "bike" && m.Kind != "car" {
			return nil, errInput
		}
	}
	// the time of a late point decides who may see it, so the phone's clock must be right
	if d := time.Since(in.SentAt); d > time.Minute || d < -time.Minute {
		return nil, fail(400, "bad_clock")
	}
	ctx, id, now := r.Context(), me(r).UserID, time.Now()
	return none{}, pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		var sharing bool
		var since time.Time
		err := tx.QueryRow(ctx, `SELECT sharing, sharing_since FROM users WHERE id = $1 FOR SHARE`, id).Scan(&sharing, &since)
		if errors.Is(err, pgx.ErrNoRows) {
			return errAuth
		}
		if err != nil {
			return err
		}
		if !sharing {
			return fail(409, "sharing_off")
		}
		for _, visits := range []bool{false, true} { // visits last: they look at what is known
			for _, p := range in.Points {
				if p.Visit != visits || p.At.Before(since) || p.At.After(now) {
					continue
				}
				if visits {
					var known bool
					if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM path_points WHERE user_id = $1 AND at BETWEEN $2::timestamptz - interval '5 minutes' AND $2::timestamptz + interval '5 minutes')`, id, p.At).Scan(&known); err != nil {
						return err
					}
					if known {
						continue
					}
				}
				if err := addToPath(ctx, tx, id, point{Lat: p.Lat, Lon: p.Lon, Accuracy: p.Accuracy, CapturedAt: p.At.UTC()}, true); err != nil {
					return err
				}
			}
		}
		for _, m := range in.Moves {
			if _, err := tx.Exec(ctx, `UPDATE path_points SET move = $4 WHERE user_id = $1 AND at >= $2 AND at < $3`, id, m.From, m.To, m.Kind); err != nil {
				return err
			}
		}
		return nil
	})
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
	rows, err := s.db.Query(ctx, `SELECT lat, lon, at, move, accuracy FROM visible_path WHERE viewer_id = $1 AND user_id = $2 ORDER BY at DESC LIMIT 10000`, my, id)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[pathPoint])
	if err != nil {
		return nil, err
	}
	slices.Reverse(list)
	list = withoutJumps(list)
	day := tellDay(list, time.Now())
	if len(list) > 0 {
		s.roads.draw(ctx, list, day)
		// drawing takes time, and the owner may have hidden the path meanwhile
		var still bool
		if err := s.db.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM visible_path WHERE viewer_id = $1 AND user_id = $2 AND at = $3)`, my, id, list[len(list)-1].At).Scan(&still); err != nil {
			return nil, err
		}
		if !still {
			list, day = nil, []leg{}
		}
	}
	return map[string]any{"points": append([]pathPoint{}, list...), "stops": findStops(list), "day": day}, nil
}
