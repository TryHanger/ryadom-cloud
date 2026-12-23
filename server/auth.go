package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

const (
	accessTTL    = time.Hour
	refreshTTL   = 90 * 24 * time.Hour
	refreshGrace = time.Minute // a phone may lose the reply and retry with the old token
	codeTTL      = 5 * time.Minute
	codeAttempts = 5
	codesPerHour = 5
)

type tokens struct {
	Access    string `json:"access_token"`
	Refresh   string `json:"refresh_token"`
	ExpiresIn int    `json:"expires_in"`
	New       bool   `json:"new_user"`
}

func randomToken() string {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(b)
}

func hashToken(t string) []byte { h := sha256.Sum256([]byte(t)); return h[:] }

// hashCode is keyed: short codes could be guessed from a plain hash.
func (s *Server) hashCode(kind, v string) []byte {
	m := hmac.New(sha256.New, s.cfg.Secret)
	m.Write([]byte(kind + "\x00" + v))
	return m.Sum(nil)
}

func bearer(r *http.Request) string {
	t, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok {
		return ""
	}
	return t
}

func (s *Server) authenticate(r *http.Request) (caller, error) {
	t := bearer(r)
	if t == "" {
		return caller{}, errAuth
	}
	var c caller
	err := s.db.QueryRow(r.Context(), `SELECT user_id::text, id::text FROM sessions WHERE access_hash = $1 AND access_expires > now()`, hashToken(t)).Scan(&c.UserID, &c.SessionID)
	if errors.Is(err, pgx.ErrNoRows) {
		return c, errAuth
	}
	return c, err
}

// login finds or creates the person behind an identity and opens a session.
func (s *Server) login(ctx context.Context, provider, subject, name string) (tokens, error) {
	var out tokens
	err := pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		// two first sign-ins at once must not create two people
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, provider+":"+subject); err != nil {
			return err
		}
		var id string
		err := tx.QueryRow(ctx, `SELECT user_id::text FROM identities WHERE provider = $1 AND subject = $2`, provider, subject).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			out.New = true
			if err := tx.QueryRow(ctx, `INSERT INTO users (name) VALUES ($1) RETURNING id::text`, cleanName(name)).Scan(&id); err != nil {
				return err
			}
			_, err = tx.Exec(ctx, `INSERT INTO identities (provider, subject, user_id) VALUES ($1, $2, $3)`, provider, subject, id)
		}
		if err != nil {
			return err
		}
		out.Access, out.Refresh, out.ExpiresIn = randomToken(), randomToken(), int(accessTTL.Seconds())
		if _, err := tx.Exec(ctx, `DELETE FROM sessions WHERE user_id = $1 AND refresh_expires < now()`, id); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO sessions (user_id, access_hash, access_expires, refresh_hash, refresh_expires) VALUES ($1, $2, now() + $3::interval, $4, now() + $5::interval)`,
			id, hashToken(out.Access), accessTTL, hashToken(out.Refresh), refreshTTL)
		return err
	})
	return out, err
}

func (s *Server) refresh(r *http.Request) (any, error) {
	var in struct {
		Refresh string `json:"refresh_token"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	ctx, h := r.Context(), hashToken(in.Refresh)
	out := tokens{Access: randomToken(), Refresh: randomToken(), ExpiresIn: int(accessTTL.Seconds())}
	stolen := ""
	err := pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		var id, user string
		var current, recent bool
		err := tx.QueryRow(ctx, `SELECT id::text, user_id::text, refresh_hash = $1, rotated_at > now() - $2::interval FROM sessions
			WHERE (refresh_hash = $1 OR prev_refresh = $1) AND refresh_expires > now() FOR UPDATE`, h, refreshGrace).Scan(&id, &user, &current, &recent)
		if errors.Is(err, pgx.ErrNoRows) {
			return errAuth
		}
		if err != nil {
			return err
		}
		if !current && !recent {
			// an old token came back later: someone copied it, so close the session
			stolen = user
			_, err := tx.Exec(ctx, `DELETE FROM sessions WHERE id = $1`, id)
			return err
		}
		// on a retry keep the token the phone holds as "previous" and do not extend the grace period
		_, err = tx.Exec(ctx, `UPDATE sessions SET access_hash = $2, access_expires = now() + $3::interval, refresh_hash = $4, refresh_expires = now() + $5::interval,
			prev_refresh = $6, rotated_at = CASE WHEN $7 THEN now() ELSE rotated_at END WHERE id = $1`,
			id, hashToken(out.Access), accessTTL, hashToken(out.Refresh), refreshTTL, h, current)
		return err
	})
	if err != nil {
		return nil, err
	}
	if stolen != "" {
		s.hub.Kick(stolen)
		return nil, errAuth
	}
	return out, nil
}

func (s *Server) logout(r *http.Request) (any, error) {
	_, err := s.db.Exec(r.Context(), `DELETE FROM sessions WHERE id = $1`, me(r).SessionID)
	s.hub.Kick(me(r).UserID) // other devices of the same person simply reconnect
	return none{}, err
}

/* phone */

var phoneRe = regexp.MustCompile(`^\+[1-9]\d{9,14}$`)

func normalizePhone(p string) (string, error) {
	p = strings.Map(func(c rune) rune {
		if strings.ContainsRune(" -()", c) {
			return -1
		}
		return c
	}, p)
	if !phoneRe.MatchString(p) {
		return "", fail(400, "bad_phone")
	}
	return p, nil
}

func (s *Server) phoneStart(r *http.Request) (any, error) {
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
	if !s.limits.Allow("sms:"+clientIP(r), 20, time.Hour) {
		return nil, errRate
	}
	n, err := rand.Int(rand.Reader, big.NewInt(1_000_000))
	if err != nil {
		return nil, err
	}
	code := fmt.Sprintf("%06d", n)
	// one SMS a minute and codesPerHour an hour for a number, enforced in the same statement
	tag, err := s.db.Exec(r.Context(), `
		INSERT INTO phone_codes AS p (phone, code_hash, expires_at) VALUES ($1, $2, now() + $3::interval)
		ON CONFLICT (phone) DO UPDATE SET code_hash = $2, expires_at = now() + $3::interval, attempts = 0, sent_at = now(),
			window_start = CASE WHEN p.window_start < now() - interval '1 hour' THEN now() ELSE p.window_start END,
			sent_count   = CASE WHEN p.window_start < now() - interval '1 hour' THEN 1 ELSE p.sent_count + 1 END
		WHERE p.sent_at < now() - interval '1 minute' AND (p.sent_count < $4 OR p.window_start < now() - interval '1 hour')`,
		phone, s.hashCode("sms", phone+":"+code), codeTTL, codesPerHour)
	if err != nil {
		return nil, err
	}
	if tag.RowsAffected() == 0 {
		return nil, errRate
	}
	return none{}, s.sms(phone, code)
}

func (s *Server) phoneVerify(r *http.Request) (any, error) {
	phone, err := s.checkCode(r)
	if err != nil {
		return nil, err
	}
	return s.login(r.Context(), "phone", phone, "")
}

// checkCode reads {phone, code} and returns the number once the code from the SMS is right.
func (s *Server) checkCode(r *http.Request) (string, error) {
	var in struct {
		Phone string `json:"phone"`
		Code  string `json:"code"`
	}
	if err := decode(r, &in); err != nil {
		return "", err
	}
	phone, err := normalizePhone(in.Phone)
	if err != nil {
		return "", err
	}
	if !s.limits.Allow("verify:"+clientIP(r), 60, time.Hour) {
		return "", errRate
	}
	// the attempt is counted before the comparison, so parallel guesses are counted too
	var want []byte
	err = s.db.QueryRow(r.Context(), `UPDATE phone_codes SET attempts = attempts + 1 WHERE phone = $1 AND expires_at > now() AND attempts < $2 RETURNING code_hash`, phone, codeAttempts).Scan(&want)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && !hmac.Equal(want, s.hashCode("sms", phone+":"+in.Code))) {
		return "", fail(401, "wrong_code")
	}
	if err != nil {
		return "", err
	}
	// a code works once; the row stays to keep the hourly SMS counter
	tag, err := s.db.Exec(r.Context(), `UPDATE phone_codes SET expires_at = now() WHERE phone = $1 AND code_hash = $2 AND expires_at > now()`, phone, want)
	if err != nil {
		return "", err
	}
	if tag.RowsAffected() == 0 {
		return "", fail(401, "wrong_code")
	}
	return phone, nil
}
