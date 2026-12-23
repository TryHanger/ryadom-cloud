package main

import (
	"context"
	"crypto/rand"
	"errors"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
)

type friend struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	HasAvatar bool   `json:"has_avatar"`
	IShare    bool   `json:"i_share"`
	State     string `json:"state"` // live, stale, no_location
	Location  *point `json:"location"`
}

func (s *Server) listFriends(r *http.Request) (any, error) {
	rows, err := s.db.Query(r.Context(), `
		SELECT u.id::text, u.name, u.avatar IS NOT NULL, f.shares, v.lat, v.lon, v.accuracy, v.approximate, v.captured_at, v.battery, v.charging
		FROM friendships f JOIN users u ON u.id = f.friend_id
		LEFT JOIN visible_locations v ON v.user_id = f.friend_id AND v.viewer_id = f.user_id
		WHERE f.user_id = $1 ORDER BY f.created_at, u.id`, me(r).UserID)
	if err != nil {
		return nil, err
	}
	stale := time.Duration(s.settings().StaleAfterMinutes) * time.Minute
	list, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (friend, error) {
		var f friend
		var lat, lon *float64
		var acc *float32
		var approx *bool
		var at *time.Time
		var battery *int16
		var charging *bool
		err := row.Scan(&f.ID, &f.Name, &f.HasAvatar, &f.IShare, &lat, &lon, &acc, &approx, &at, &battery, &charging)
		f.State = "no_location"
		if err == nil && at != nil {
			f.State, f.Location = "live", &point{*lat, *lon, *acc, *approx, at.UTC(), battery, charging}
			if time.Since(*at) > stale {
				f.State = "stale"
			}
		}
		return f, err
	})
	if err != nil {
		return nil, err
	}
	return map[string]any{"friends": list}, nil
}

func (s *Server) patchFriend(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	var in struct {
		Share *bool `json:"share"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if in.Share == nil {
		return nil, errInput
	}
	tag, err := s.db.Exec(r.Context(), `UPDATE friendships SET shares = $3, shares_since = CASE WHEN $3 AND NOT shares THEN now() ELSE shares_since END WHERE user_id = $1 AND friend_id = $2`, me(r).UserID, id, *in.Share)
	if err != nil {
		return nil, err
	}
	if tag.RowsAffected() == 0 {
		return nil, errNotFound
	}
	s.hub.Send(event{Type: "friends_changed"}, id)
	return none{}, nil
}

const dropFriendship = `DELETE FROM friendships WHERE (user_id = $1 AND friend_id = $2) OR (user_id = $2 AND friend_id = $1)`

func (s *Server) removeFriend(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	tag, err := s.db.Exec(r.Context(), dropFriendship, me(r).UserID, id)
	if err != nil {
		return nil, err
	}
	if tag.RowsAffected() == 0 {
		return nil, errNotFound
	}
	s.hub.Send(event{Type: "friends_changed"}, id, me(r).UserID)
	return none{}, nil
}

func (s *Server) mustBeFriend(ctx context.Context, a, b string) error {
	var ok bool
	err := s.db.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM friendships WHERE user_id = $1 AND friend_id = $2)`, a, b).Scan(&ok)
	if err == nil && !ok {
		err = errNotFound
	}
	return err
}

func (s *Server) askLocation(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	if err := s.mustBeFriend(r.Context(), me(r).UserID, id); err != nil {
		return nil, err
	}
	if !s.limits.Allow("ask:"+me(r).UserID+id, 1, 10*time.Minute) {
		return nil, errRate
	}
	s.hub.Send(event{Type: "location_request", UserID: me(r).UserID}, id)
	return none{}, nil
}

func (s *Server) report(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	var in struct {
		Reason string `json:"reason"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if utf8.RuneCountInString(in.Reason) > 1000 {
		return nil, errInput
	}
	if err := s.mustBeFriend(r.Context(), me(r).UserID, id); err != nil {
		return nil, err
	}
	if !s.limits.Allow("report:"+me(r).UserID, 10, time.Hour) {
		return nil, errRate
	}
	_, err = s.db.Exec(r.Context(), `INSERT INTO reports (reporter_id, reported_id, reason) VALUES ($1, $2, $3)`, me(r).UserID, id, in.Reason)
	return none{}, err
}

/* blocks */

func (s *Server) listBlocks(r *http.Request) (any, error) {
	rows, err := s.db.Query(r.Context(), `SELECT u.id::text, u.name FROM blocks b JOIN users u ON u.id = b.blocked_id WHERE b.user_id = $1 ORDER BY u.name`, me(r).UserID)
	if err != nil {
		return nil, err
	}
	type person struct {
		ID   string `json:"id"`
		Name string `json:"name"`
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[person])
	return map[string]any{"blocks": list}, err
}

// block works for friends and for those who searched for me by number: there is no other way to know someone's id.
func (s *Server) block(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	ctx, my := r.Context(), me(r).UserID
	err = pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		if err := lockUsers(ctx, tx, my, id); err != nil {
			return err
		}
		var known bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM friendships WHERE user_id = $1 AND friend_id = $2)
			OR EXISTS (SELECT 1 FROM phone_views WHERE owner_id = $1 AND viewer_id = $2)
			OR EXISTS (SELECT 1 FROM phone_requests WHERE recipient_id = $1 AND requester_id = $2)`, my, id).Scan(&known); err != nil {
			return err
		}
		if !known {
			return errNotFound
		}
		if _, err := tx.Exec(ctx, dropFriendship, my, id); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO blocks (user_id, blocked_id) VALUES ($1, $2) ON CONFLICT DO NOTHING`, my, id)
		return err
	})
	if err != nil {
		return nil, err
	}
	s.hub.Send(event{Type: "friends_changed"}, id, my)
	return none{}, nil
}

func (s *Server) unblock(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	_, err = s.db.Exec(r.Context(), `DELETE FROM blocks WHERE user_id = $1 AND blocked_id = $2`, me(r).UserID, id)
	return none{}, err
}

/* invites */

// no 0/O, 1/I/L: codes are read aloud and typed by hand
const codeAlphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"

func newInviteCode() string {
	out := make([]byte, 0, 8)
	for b := make([]byte, 1); len(out) < 8; {
		if _, err := rand.Read(b); err != nil {
			panic(err)
		}
		if int(b[0]) < 256/len(codeAlphabet)*len(codeAlphabet) { // keep every letter equally likely
			out = append(out, codeAlphabet[int(b[0])%len(codeAlphabet)])
		}
	}
	return string(out)
}

func (s *Server) hashInvite(code string) []byte {
	return s.hashCode("invite", strings.ToUpper(strings.NewReplacer("-", "", " ", "").Replace(code)))
}

func (s *Server) inviteLimit(premium bool) int {
	if premium {
		return s.settings().PremiumInvites
	}
	return s.settings().FreeInvites
}

// lockUsers takes the rows in one order everywhere, so two requests cannot deadlock.
func lockUsers(ctx context.Context, tx pgx.Tx, ids ...string) error {
	_, err := tx.Exec(ctx, `SELECT 1 FROM users WHERE id = ANY($1::uuid[]) ORDER BY id FOR UPDATE`, ids)
	return err
}

// room says how many more invitations this person may turn into friends.
func (s *Server) room(ctx context.Context, tx pgx.Tx, user string) (left, total int, err error) {
	var premium bool
	var invited int
	err = tx.QueryRow(ctx, `SELECT COALESCE(premium_until > now(), false), (SELECT count(*) FROM friendships WHERE user_id = u.id AND invited),
		(SELECT count(*) FROM friendships WHERE user_id = u.id) FROM users u WHERE id = $1`, user).Scan(&premium, &invited, &total)
	return s.inviteLimit(premium) - invited, total, err
}

type invite struct {
	ID        string    `json:"id"`
	Code      string    `json:"code,omitempty"` // shown once, only a hash is stored
	ExpiresAt time.Time `json:"expires_at"`
}

func (s *Server) createInvite(r *http.Request) (any, error) {
	var in struct {
		Share *bool `json:"share"` // the inviter's own choice, on by default
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if !s.limits.Allow("invite:"+me(r).UserID, 30, time.Hour) {
		return nil, errRate
	}
	ctx, my := r.Context(), me(r).UserID
	code := newInviteCode()
	out := invite{Code: code}
	err := pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		if err := lockUsers(ctx, tx, my); err != nil {
			return err
		}
		left, total, err := s.room(ctx, tx, my)
		if err != nil {
			return err
		}
		if left <= 0 {
			return fail(402, "premium_required")
		}
		if total >= s.settings().MaxFriends {
			return fail(409, "too_many_friends")
		}
		var pending int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM invites WHERE inviter_id = $1 AND expires_at > now()`, my).Scan(&pending); err != nil {
			return err
		}
		if pending >= left {
			return fail(409, "invite_pending")
		}
		return tx.QueryRow(ctx, `INSERT INTO invites (inviter_id, code_hash, shares, expires_at) VALUES ($1, $2, $3, now() + $4::interval) RETURNING id::text, expires_at`,
			my, s.hashInvite(code), in.Share == nil || *in.Share, time.Duration(s.settings().InviteTTLHours)*time.Hour).Scan(&out.ID, &out.ExpiresAt)
	})
	return out, err
}

func (s *Server) listInvites(r *http.Request) (any, error) {
	rows, err := s.db.Query(r.Context(), `SELECT id::text, '', expires_at FROM invites WHERE inviter_id = $1 AND expires_at > now() ORDER BY expires_at`, me(r).UserID)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[invite])
	return map[string]any{"invites": list}, err
}

func (s *Server) deleteInvite(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	tag, err := s.db.Exec(r.Context(), `DELETE FROM invites WHERE id = $1 AND inviter_id = $2`, id, me(r).UserID)
	if err == nil && tag.RowsAffected() == 0 {
		err = errNotFound
	}
	return none{}, err
}

func (s *Server) allowGuess(r *http.Request) bool {
	my := me(r).UserID // empty before sign-in: then only the address counts
	return (my == "" || s.limits.Allow("code:"+my, 20, time.Hour)) && s.limits.Allow("code-ip:"+clientIP(r), 100, time.Hour)
}

// findInvite treats wrong, expired, own and blocked codes alike, so nothing can be learned from the answer.
const findInvite = `SELECT i.id::text, i.inviter_id::text, i.shares FROM invites i WHERE i.code_hash = $1 AND i.expires_at > now() AND i.inviter_id <> $2
	AND NOT EXISTS (SELECT 1 FROM blocks b WHERE (b.user_id = i.inviter_id AND b.blocked_id = $2) OR (b.user_id = $2 AND b.blocked_id = i.inviter_id))`

const nobody = "00000000-0000-0000-0000-000000000000"

// previewInvite also answers before sign-in: "Kate invites you to the map" is the first thing an invited person sees.
func (s *Server) previewInvite(r *http.Request) (any, error) {
	var in struct {
		Code string `json:"code"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if !s.allowGuess(r) {
		return nil, errRate
	}
	my := me(r).UserID
	if my == "" {
		my = nobody
	}
	var out struct {
		Name   string `json:"name"`
		Avatar []byte `json:"avatar"` // base64 JPEG or null
	}
	err := s.db.QueryRow(r.Context(), `SELECT u.name, u.avatar FROM (`+findInvite+`) i JOIN users u ON u.id = i.inviter_id::uuid`, s.hashInvite(in.Code), my).Scan(&out.Name, &out.Avatar)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, fail(404, "bad_code")
	}
	return out, err
}

func (s *Server) acceptInvite(r *http.Request) (any, error) {
	var in struct {
		Code  string `json:"code"`
		Share *bool  `json:"share"` // must be an explicit choice
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if in.Share == nil {
		return nil, errInput
	}
	if !s.allowGuess(r) {
		return nil, errRate
	}
	ctx, my := r.Context(), me(r).UserID
	var id, inviter string
	err := pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		var shares bool
		find := func(lock string) error {
			err := tx.QueryRow(ctx, findInvite+lock, s.hashInvite(in.Code), my).Scan(&id, &inviter, &shares)
			if errors.Is(err, pgx.ErrNoRows) {
				return fail(404, "bad_code")
			}
			return err
		}
		if err := find(""); err != nil {
			return err
		}
		// people first, then look again: a block or a parallel accept may have happened meanwhile
		if err := lockUsers(ctx, tx, my, inviter); err != nil {
			return err
		}
		if err := find(" FOR UPDATE OF i"); err != nil {
			return err
		}
		var already bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM friendships WHERE user_id = $1 AND friend_id = $2)`, my, inviter).Scan(&already); err != nil {
			return err
		}
		if already {
			return fail(409, "already_friends")
		}
		left, theirs, err := s.room(ctx, tx, inviter)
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
		if _, err := tx.Exec(ctx, `INSERT INTO friendships (user_id, friend_id, shares, invited) VALUES ($1, $2, $3, true), ($2, $1, $4, false)`, inviter, my, shares, *in.Share); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `DELETE FROM invites WHERE id = $1`, id)
		return err
	})
	if err != nil {
		return nil, err
	}
	s.hub.Send(event{Type: "invite_accepted", UserID: my}, inviter)
	s.hub.Send(event{Type: "friends_changed"}, inviter, my)
	return map[string]string{"friend_id": inviter}, nil
}
