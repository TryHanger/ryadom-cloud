package main

import (
	"bytes"
	"context"
	"errors"
	"image"
	"image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
)

func cleanName(n string) string {
	n = strings.Map(func(c rune) rune {
		if unicode.IsControl(c) {
			return -1
		}
		return c
	}, strings.TrimSpace(n))
	if utf8.RuneCountInString(n) > 30 {
		n = string([]rune(n)[:30])
	}
	return n
}

type profile struct {
	ID           string     `json:"id"`
	Name         string     `json:"name"`
	Email        *string    `json:"email"`
	HasAvatar    bool       `json:"has_avatar"`
	Sharing      bool       `json:"sharing"`
	Premium      bool       `json:"premium"`
	PremiumUntil *time.Time `json:"premium_until"` // null without Premium and for the lifetime plan
	Phone        *string    `json:"phone"`         // shown only to the owner
	PhoneSearch  bool       `json:"phone_search"`  // anyone with Premium who knows the number sees my point
	LastSentAt   *time.Time `json:"location_at"`
	InvitesUsed  int        `json:"invites_used"`
	InvitesLimit int        `json:"invites_limit"`
}

func (s *Server) getMe(r *http.Request) (any, error) {
	var p profile
	err := s.db.QueryRow(r.Context(), `SELECT u.id::text, name, email, avatar IS NOT NULL, sharing, COALESCE(premium_until > now(), false), CASE WHEN premium_until > now() AND premium_until < 'infinity' THEN premium_until END, l.captured_at,
			(SELECT replace(subject, 'dev:', '') FROM identities WHERE user_id = u.id AND provider = 'phone' ORDER BY subject LIMIT 1), phone_search,
			(SELECT count(*) FROM friendships WHERE user_id = u.id AND invited)
		FROM users u LEFT JOIN locations l ON l.user_id = u.id WHERE u.id = $1`, me(r).UserID).
		Scan(&p.ID, &p.Name, &p.Email, &p.HasAvatar, &p.Sharing, &p.Premium, &p.PremiumUntil, &p.LastSentAt, &p.Phone, &p.PhoneSearch, &p.InvitesUsed)
	p.InvitesLimit = s.inviteLimit(p.Premium)
	return p, err
}

func (s *Server) patchMe(r *http.Request) (any, error) {
	var in struct {
		Name    *string `json:"name"`
		Email   *string `json:"email"` // "" removes it
		Sharing *bool   `json:"sharing"`
		Search  *bool   `json:"phone_search"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if in.Name != nil {
		if *in.Name = cleanName(*in.Name); *in.Name == "" {
			return nil, fail(400, "bad_name")
		}
	}
	if in.Email != nil && *in.Email != "" && (len(*in.Email) > 254 || !strings.Contains(*in.Email, "@")) {
		return nil, fail(400, "bad_email")
	}
	ctx, id := r.Context(), me(r).UserID
	err := pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		if in.Search != nil {
			tag, err := tx.Exec(ctx, `UPDATE users SET phone_search = $2 WHERE id = $1 AND (NOT $2 OR EXISTS (SELECT 1 FROM identities WHERE user_id = $1 AND provider = 'phone'))`, id, *in.Search)
			if err != nil {
				return err
			}
			if tag.RowsAffected() == 0 {
				return fail(409, "phone_required")
			}
		}
		if _, err := tx.Exec(ctx, `UPDATE users SET name = COALESCE($2, name), email = CASE WHEN $3::text IS NULL THEN email ELSE NULLIF($3, '') END, sharing = COALESCE($4, sharing), sharing_since = CASE WHEN $4 AND NOT sharing THEN now() ELSE sharing_since END WHERE id = $1`,
			id, in.Name, in.Email, in.Sharing); err != nil {
			return err
		}
		if in.Sharing != nil && !*in.Sharing {
			if _, err := tx.Exec(ctx, `DELETE FROM path_points WHERE user_id = $1`, id); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, `DELETE FROM locations WHERE user_id = $1`, id)
			return err
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	s.tellFriends(ctx, id)
	return s.getMe(r)
}

func (s *Server) deleteMe(r *http.Request) (any, error) {
	ctx, id := r.Context(), me(r).UserID
	friends, err := s.friendIDs(ctx, id)
	if err != nil {
		return nil, err
	}
	err = pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		// the SMS counter holds the phone number, so it goes too
		if _, err := tx.Exec(ctx, `DELETE FROM phone_codes WHERE phone IN (SELECT subject FROM identities WHERE user_id = $1 AND provider = 'phone')`, id); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM users WHERE id = $1`, id)
		return err
	})
	if err != nil {
		return nil, err
	}
	s.hub.Kick(id)
	s.hub.Send(event{Type: "friends_changed"}, friends...)
	return none{}, nil
}

func (s *Server) putAvatar(r *http.Request) (any, error) {
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		return nil, fail(413, "too_large")
	}
	c, _, err := image.DecodeConfig(bytes.NewReader(raw))
	if err != nil || c.Width > 1024 || c.Height > 1024 {
		return nil, fail(400, "bad_image")
	}
	img, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return nil, fail(400, "bad_image")
	}
	// re-encoding drops EXIF, which may contain the place the photo was taken
	var out bytes.Buffer
	if err := jpeg.Encode(&out, img, &jpeg.Options{Quality: 85}); err != nil {
		return nil, err
	}
	if _, err = s.db.Exec(r.Context(), `UPDATE users SET avatar = $2 WHERE id = $1`, me(r).UserID, out.Bytes()); err != nil {
		return nil, err
	}
	s.tellFriends(r.Context(), me(r).UserID)
	return none{}, nil
}

func (s *Server) deleteAvatar(r *http.Request) (any, error) {
	_, err := s.db.Exec(r.Context(), `UPDATE users SET avatar = NULL WHERE id = $1`, me(r).UserID)
	return none{}, err
}

func (s *Server) getAvatar(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	var img []byte
	err = s.db.QueryRow(r.Context(), `SELECT avatar FROM users u WHERE id = $2 AND avatar IS NOT NULL
		AND (id = $1 OR EXISTS (SELECT 1 FROM friendships WHERE user_id = $1 AND friend_id = u.id))`, me(r).UserID, id).Scan(&img)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errNotFound
	}
	return img, err
}

func (s *Server) friendIDs(ctx context.Context, id string) ([]string, error) {
	rows, err := s.db.Query(ctx, `SELECT friend_id::text FROM friendships WHERE user_id = $1`, id)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[string])
}

// tellFriends asks open apps to reload the list; it carries no data itself.
func (s *Server) tellFriends(ctx context.Context, id string) {
	if ids, err := s.friendIDs(ctx, id); err == nil {
		s.hub.Send(event{Type: "friends_changed"}, ids...)
	}
}
