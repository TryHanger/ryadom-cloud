package main

import (
	"context"
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
)

// funnel is the way from the first launch to a purchase, in order.
var funnel = []string{"app_open", "intro_done", "signed_in", "location_allowed", "invite_shared", "friend_added", "paywall_view", "paywall_buy", "purchased"}

var eventNames = append([]string{"location_denied", "paywall_close"}, funnel...)

// postEvents also works before sign-in: the first steps of the funnel happen there.
func (s *Server) postEvents(r *http.Request) (any, error) {
	var in struct {
		Install string `json:"install"`
		Events  []struct {
			Name    string    `json:"name"`
			At      time.Time `json:"at"`
			Trigger string    `json:"trigger"`
			Plan    string    `json:"plan"`
		} `json:"events"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if !uuidRe.MatchString(in.Install) || len(in.Events) > 100 {
		return nil, errInput
	}
	if !s.limits.Allow("events:"+in.Install, 60, time.Minute) {
		return nil, errRate
	}
	var user *string
	variant := ""
	if bearer(r) != "" {
		who, err := s.authenticate(r)
		if err != nil {
			return nil, err
		}
		user = &who.UserID
		if c := s.remote.Load(); c != nil {
			variant = c.variant(who.UserID).Key
		}
	}
	now := time.Now().UTC()
	rows := [][]any{}
	for _, e := range in.Events {
		if !slices.Contains(eventNames, e.Name) || e.Trigger != "" && !slices.Contains(allTriggers, e.Trigger) || e.Plan != "" && !slices.Contains(allPlans, e.Plan) {
			return nil, errInput
		}
		if e.At.After(now) || e.At.Before(now.AddDate(0, 0, -7)) {
			e.At = now
		}
		rows = append(rows, []any{in.Install, user, e.Name, e.Trigger, e.Plan, variant, e.At})
	}
	return none{}, pgx.BeginFunc(r.Context(), s.db, func(tx pgx.Tx) error {
		if user != nil { // the steps before sign-in belong to the same person and go away with the account
			if _, err := tx.Exec(r.Context(), `UPDATE events SET user_id = $2, variant = $3 WHERE install_id = $1 AND user_id IS NULL`, in.Install, user, variant); err != nil {
				return err
			}
		}
		_, err := tx.CopyFrom(r.Context(), pgx.Identifier{"events"}, []string{"install_id", "user_id", "name", "trigger", "plan", "variant", "at"}, pgx.CopyFromRows(rows))
		return err
	})
}

func (s *Server) stats(ctx context.Context, days int) (any, error) {
	list := func(sql string, args ...any) ([]map[string]any, error) {
		rows, err := s.db.Query(ctx, sql, args...)
		if err != nil {
			return nil, err
		}
		out, err := pgx.CollectRows(rows, pgx.RowToMap)
		if out == nil {
			out = []map[string]any{}
		}
		return out, err
	}
	out := map[string]any{"days": days}
	// people whose first launch was inside the period; each is counted once per step
	steps, err := list(`WITH first AS (SELECT install_id FROM events GROUP BY install_id HAVING min(at) > now() - make_interval(days => $1))
		SELECT n.name, count(DISTINCT e.install_id) AS people FROM unnest($2::text[]) WITH ORDINALITY n(name, pos)
		LEFT JOIN events e ON e.name = n.name AND e.install_id IN (SELECT install_id FROM first) GROUP BY n.name, n.pos ORDER BY n.pos`, days, funnel)
	if err != nil {
		return nil, err
	}
	out["funnel"] = steps
	for _, by := range []string{"trigger", "variant"} { // fixed column names, nothing from the request
		if out["by_"+by], err = list(`SELECT `+by+` AS key, count(*) FILTER (WHERE name = 'paywall_view') AS views, count(DISTINCT install_id) FILTER (WHERE name = 'paywall_view') AS people,
			count(*) FILTER (WHERE name = 'paywall_close') AS closes, count(DISTINCT install_id) FILTER (WHERE name = 'paywall_buy') AS taps, count(DISTINCT install_id) FILTER (WHERE name = 'purchased') AS purchases
			FROM events WHERE at > now() - make_interval(days => $1) AND name IN ('paywall_view', 'paywall_close', 'paywall_buy', 'purchased') GROUP BY 1 ORDER BY views DESC`, days); err != nil {
			return nil, err
		}
	}
	if out["by_plan"], err = list(`SELECT plan AS key, count(DISTINCT install_id) AS purchases FROM events WHERE name = 'purchased' AND at > now() - make_interval(days => $1) GROUP BY 1 ORDER BY 2 DESC`, days); err != nil {
		return nil, err
	}
	// day N: who opened the app on that very day after the first launch, among those for whom the day has passed
	if out["retention"], err = list(`WITH first AS (SELECT install_id, min(at) AS at FROM events GROUP BY 1)
		SELECT d.day, count(DISTINCT f.install_id) AS people, count(DISTINCT e.install_id) AS returned FROM unnest(ARRAY[1, 3, 7, 14, 28]) d(day)
		LEFT JOIN first f ON f.at < now() - make_interval(days => d.day + 1) AND f.at > now() - make_interval(days => $1 + d.day + 1)
		LEFT JOIN events e ON e.install_id = f.install_id AND e.name = 'app_open' AND e.at >= f.at + make_interval(days => d.day) AND e.at < f.at + make_interval(days => d.day + 1)
		GROUP BY d.day ORDER BY d.day`, days); err != nil {
		return nil, err
	}
	if out["daily"], err = list(`WITH first AS (SELECT install_id, min(at)::date AS day FROM events GROUP BY 1)
		SELECT to_char(d, 'YYYY-MM-DD') AS day, (SELECT count(*) FROM first WHERE first.day = d::date) AS new,
			(SELECT count(DISTINCT install_id) FROM events WHERE name = 'app_open' AND at >= d AND at < d + interval '1 day') AS active
		FROM generate_series(current_date - ($1 - 1), current_date, interval '1 day') d ORDER BY d`, min(days, 60)); err != nil {
		return nil, err
	}
	totals, err := list(`SELECT count(*) AS users, count(*) FILTER (WHERE premium_until > now()) AS premium, count(*) FILTER (WHERE EXISTS (SELECT 1 FROM friendships f WHERE f.user_id = u.id)) AS with_friends FROM users u`)
	if err != nil {
		return nil, err
	}
	out["totals"] = totals[0]
	return out, nil
}
