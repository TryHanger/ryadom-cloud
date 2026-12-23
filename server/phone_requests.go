package main

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
)

const noPhoneRequestBlock = `NOT EXISTS (SELECT 1 FROM blocks b
	WHERE (b.user_id = p.requester_id AND b.blocked_id = p.recipient_id)
	   OR (b.user_id = p.recipient_id AND b.blocked_id = p.requester_id))`

func requirePremium(ctx context.Context, tx pgx.Tx, id string) error {
	var premium bool
	if err := tx.QueryRow(ctx, `SELECT COALESCE(premium_until > now(), false) FROM users WHERE id = $1`, id).Scan(&premium); err != nil {
		return err
	}
	if !premium {
		return fail(402, "premium_required")
	}
	return nil
}

// found is what a search by number returns when the point may be shown at once.
type found struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	State    string `json:"state"` // live, stale
	Location point  `json:"location"`
}

// phoneSearch shows the last point of a person who allowed it, and otherwise passes them a request.
// The answer to a request is the same for a missing, blocked, own, repeated and delivered number.
func (s *Server) phoneSearch(r *http.Request) (any, error) {
	var in struct {
		Phone string `json:"phone"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	phone, err := normalizePhone(in.Phone)
	if err != nil {
		return nil, err
	}
	ctx, my := r.Context(), me(r).UserID
	var person *found
	var recipient string
	err = pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		if err := requirePremium(ctx, tx, my); err != nil {
			return err
		}
		if !s.limits.Allow("phone-search:"+my, 10, time.Hour) || !s.limits.Allow("phone-search-day:"+my, 30, 24*time.Hour) {
			return errRate
		}
		// in test mode the accounts made without SMS are found too
		err := tx.QueryRow(ctx, `SELECT user_id::text FROM identities WHERE provider = 'phone'
			AND (subject = $1 OR ($2 AND subject = 'dev:' || $1)) ORDER BY subject = $1 DESC LIMIT 1`, phone, s.cfg.Dev).Scan(&recipient)
		if errors.Is(err, pgx.ErrNoRows) || recipient == my {
			recipient = ""
			return nil
		}
		if err != nil {
			return err
		}
		if err := lockUsers(ctx, tx, my, recipient); err != nil {
			return err
		}
		var f found
		p := &f.Location
		err = tx.QueryRow(ctx, `SELECT u.id::text, u.name, v.lat, v.lon, v.accuracy, v.approximate, v.captured_at FROM searchable_locations v
			JOIN users u ON u.id = v.user_id WHERE v.viewer_id = $1 AND v.user_id = $2`, my, recipient).
			Scan(&f.ID, &f.Name, &p.Lat, &p.Lon, &p.Accuracy, &p.Approximate, &p.CapturedAt)
		if err == nil {
			p.CapturedAt, f.State = p.CapturedAt.UTC(), "live"
			if time.Since(p.CapturedAt) > time.Duration(s.settings().StaleAfterMinutes)*time.Minute {
				f.State = "stale"
			}
			person = &f
			// saved in the same transaction: nobody looks without leaving a trace for the owner
			_, err = tx.Exec(ctx, `INSERT INTO phone_views (viewer_id, owner_id) VALUES ($1, $2) ON CONFLICT (owner_id, viewer_id) DO UPDATE SET at = now()`, my, recipient)
			return err
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if !s.limits.Allow("phone-incoming:"+recipient, 20, time.Hour) {
			recipient = ""
			return nil
		}
		tag, err := tx.Exec(ctx, `INSERT INTO phone_requests AS p (requester_id, recipient_id)
			SELECT $1::uuid, $2::uuid WHERE NOT EXISTS (SELECT 1 FROM blocks b WHERE
			(b.user_id = $1 AND b.blocked_id = $2) OR (b.user_id = $2 AND b.blocked_id = $1))
			ON CONFLICT (requester_id, recipient_id) DO UPDATE SET id = gen_random_uuid(),
				expires_at = now() + interval '24 hours', resolved_at = NULL WHERE p.expires_at <= now()`, my, recipient)
		if err == nil && tag.RowsAffected() == 0 {
			recipient = ""
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	if person != nil {
		s.hub.Send(event{Type: "phone_views_changed"}, recipient)
	} else if recipient != "" {
		s.hub.Send(event{Type: "phone_requests_changed"}, recipient)
	}
	return map[string]any{"person": person}, nil
}

type phoneView struct {
	ID   string    `json:"id"`
	Name string    `json:"name"`
	At   time.Time `json:"at"`
}

func (s *Server) listPhoneViews(r *http.Request) (any, error) {
	rows, err := s.db.Query(r.Context(), `SELECT u.id::text, u.name, p.at FROM phone_views p JOIN users u ON u.id = p.viewer_id
		WHERE p.owner_id = $1 AND p.at > now() - interval '30 days'
		AND NOT EXISTS (SELECT 1 FROM blocks b WHERE b.user_id = $1 AND b.blocked_id = u.id) ORDER BY p.at DESC LIMIT 200`, me(r).UserID)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[phoneView])
	return map[string]any{"views": append([]phoneView{}, list...)}, err
}

// linkPhone adds a confirmed number to an account made with Apple or Google. The code comes from /v1/auth/phone/start.
func (s *Server) linkPhone(r *http.Request) (any, error) {
	phone, err := s.checkCode(r)
	if err != nil {
		return nil, err
	}
	ctx, my := r.Context(), me(r).UserID
	err = pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		if err := lockUsers(ctx, tx, my); err != nil {
			return err
		}
		var has bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM identities WHERE user_id = $1 AND provider = 'phone')`, my).Scan(&has); err != nil {
			return err
		}
		if has {
			return fail(409, "phone_exists")
		}
		tag, err := tx.Exec(ctx, `INSERT INTO identities (provider, subject, user_id) VALUES ('phone', $1, $2) ON CONFLICT DO NOTHING`, phone, my)
		if err == nil && tag.RowsAffected() == 0 {
			return fail(409, "phone_taken")
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	return s.getMe(r)
}

type phoneRequest struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	UserID string `json:"user_id"` // so that a pest can be blocked
}

func (s *Server) listPhoneRequests(r *http.Request) (any, error) {
	rows, err := s.db.Query(r.Context(), `SELECT p.id::text, u.name, u.id::text FROM phone_requests p
		JOIN users u ON u.id = p.requester_id AND u.premium_until > now()
		WHERE p.recipient_id = $1 AND p.resolved_at IS NULL AND p.expires_at > now() AND `+noPhoneRequestBlock+`
		ORDER BY p.expires_at DESC`, me(r).UserID)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[phoneRequest])
	return map[string]any{"requests": append([]phoneRequest{}, list...)}, err
}

func (s *Server) answerPhoneRequest(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	var in struct {
		Approve *bool `json:"approve"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if in.Approve == nil {
		return nil, errInput
	}
	ctx, my := r.Context(), me(r).UserID
	var requester string
	err = pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		find := `SELECT p.requester_id::text FROM phone_requests p WHERE p.id = $1 AND p.recipient_id = $2
			AND p.resolved_at IS NULL AND p.expires_at > now() AND ` + noPhoneRequestBlock
		if err := tx.QueryRow(ctx, find, id, my).Scan(&requester); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return errNotFound
			}
			return err
		}
		if err := lockUsers(ctx, tx, my, requester); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, find+` FOR UPDATE OF p`, id, my).Scan(&requester); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return errNotFound
			}
			return err
		}
		if *in.Approve {
			if err := requirePremium(ctx, tx, requester); err != nil {
				return err
			}
			var already bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM friendships WHERE user_id = $1 AND friend_id = $2)`, my, requester).Scan(&already); err != nil {
				return err
			}
			if already {
				// Preserve the requester's own sharing choice and any earlier consent.
				if _, err := tx.Exec(ctx, `UPDATE friendships SET shares = true, shares_since = CASE WHEN shares THEN shares_since ELSE now() END WHERE user_id = $1 AND friend_id = $2`, my, requester); err != nil {
					return err
				}
			} else {
				left, theirs, err := s.room(ctx, tx, requester)
				if err != nil {
					return err
				}
				_, mine, err := s.room(ctx, tx, my)
				if err != nil {
					return err
				}
				if left <= 0 {
					return fail(409, "inviter_limit")
				}
				if theirs >= s.settings().MaxFriends || mine >= s.settings().MaxFriends {
					return fail(409, "too_many_friends")
				}
				if _, err := tx.Exec(ctx, `INSERT INTO friendships (user_id, friend_id, shares, invited) VALUES ($1, $2, false, true), ($2, $1, true, false)`, requester, my); err != nil {
					return err
				}
			}
		}
		_, err := tx.Exec(ctx, `UPDATE phone_requests SET resolved_at = now() WHERE id = $1`, id)
		return err
	})
	if err != nil {
		return nil, err
	}
	s.hub.Send(event{Type: "phone_requests_changed"}, my)
	if *in.Approve {
		s.hub.Send(event{Type: "friends_changed"}, requester, my)
		s.hub.Send(event{Type: "phone_request_approved", UserID: my}, requester)
	}
	return none{}, nil
}
