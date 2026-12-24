package main

import (
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
)

type point struct {
	Lat         float64   `json:"lat"`
	Lon         float64   `json:"lon"`
	Accuracy    float32   `json:"accuracy"`
	Approximate bool      `json:"approximate"`
	CapturedAt  time.Time `json:"captured_at"`
	Battery     *int16    `json:"battery,omitempty"` // percent; nil if the phone did not say
	Charging    *bool     `json:"charging,omitempty"`
}

func (s *Server) putLocation(r *http.Request) (any, error) {
	var in struct {
		Lat         *float64   `json:"lat"`
		Lon         *float64   `json:"lon"`
		Accuracy    *float32   `json:"accuracy"`
		Approximate bool       `json:"approximate"`
		CapturedAt  *time.Time `json:"captured_at"`
		Battery     *int16     `json:"battery"`
		Charging    *bool      `json:"charging"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if in.Lat == nil || in.Lon == nil || in.Accuracy == nil || in.CapturedAt == nil ||
		*in.Lat < -90 || *in.Lat > 90 || *in.Lon < -180 || *in.Lon > 180 || *in.Accuracy < 0 ||
		in.Battery != nil && (*in.Battery < 0 || *in.Battery > 100) {
		return nil, errInput
	}
	p := point{*in.Lat, *in.Lon, *in.Accuracy, in.Approximate, in.CapturedAt.UTC(), in.Battery, in.Charging}
	if now := time.Now().UTC(); p.CapturedAt.After(now) { // a phone with a wrong clock must not freeze its own point
		p.CapturedAt = now
	}
	ctx, id := r.Context(), me(r).UserID
	saved := false
	err := pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		// the row lock keeps this from slipping in while sharing is being turned off
		var sharing bool
		err := tx.QueryRow(ctx, `SELECT sharing FROM users WHERE id = $1 FOR SHARE`, id).Scan(&sharing)
		if errors.Is(err, pgx.ErrNoRows) {
			return errAuth
		}
		if err != nil {
			return err
		}
		if !sharing {
			return fail(409, "sharing_off")
		}
		tag, err := tx.Exec(ctx, `INSERT INTO locations AS l (user_id, lat, lon, accuracy, approximate, captured_at, battery, charging) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
			ON CONFLICT (user_id) DO UPDATE SET lat = $2, lon = $3, accuracy = $4, approximate = $5, captured_at = $6, battery = $7, charging = $8 WHERE l.captured_at < $6`,
			id, p.Lat, p.Lon, p.Accuracy, p.Approximate, p.CapturedAt, p.Battery, p.Charging)
		if err != nil {
			return err
		}
		if saved = tag.RowsAffected() == 1; saved {
			return addToPath(ctx, tx, id, p, false)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if saved {
		// who may see it is asked from the database every time, never remembered
		rows, err := s.db.Query(ctx, `SELECT viewer_id::text FROM visible_locations WHERE user_id = $1`, id)
		if err != nil {
			return nil, err
		}
		viewers, err := pgx.CollectRows(rows, pgx.RowTo[string])
		if err != nil {
			return nil, err
		}
		s.hub.Send(event{Type: "location", UserID: id, Location: &p}, viewers...)
	}
	return none{}, nil
}

// putBattery changes only the battery: the point and its time stay, so an old place never looks fresh.
// Without a point there is nothing to change: sharing is off or the phone has not sent any place yet.
func (s *Server) putBattery(r *http.Request) (any, error) {
	var in struct {
		Battery  *int16 `json:"battery"`
		Charging bool   `json:"charging"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if in.Battery == nil || *in.Battery < 0 || *in.Battery > 100 {
		return nil, errInput
	}
	ctx, id := r.Context(), me(r).UserID
	if _, err := s.db.Exec(ctx, `UPDATE locations SET battery = $2, charging = $3 WHERE user_id = $1`, id, *in.Battery, in.Charging); err != nil {
		return nil, err
	}
	// read back through the view: only those who may see the point hear about it
	rows, err := s.db.Query(ctx, `SELECT viewer_id::text, lat, lon, accuracy, approximate, captured_at, battery, charging FROM visible_locations WHERE user_id = $1`, id)
	if err != nil {
		return nil, err
	}
	var viewer string
	var p point
	_, err = pgx.ForEachRow(rows, []any{&viewer, &p.Lat, &p.Lon, &p.Accuracy, &p.Approximate, &p.CapturedAt, &p.Battery, &p.Charging}, func() error {
		out := p
		out.CapturedAt = p.CapturedAt.UTC()
		s.hub.Send(event{Type: "location", UserID: id, Location: &out}, viewer)
		return nil
	})
	return none{}, err
}
