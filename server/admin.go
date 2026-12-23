package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"embed"
	"net/http"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"
)

//go:embed admin.html
var adminPage []byte

//go:embed fonts
var adminFonts embed.FS

// adminRoutes exist only when ADMIN_PASSWORD is set. The page holds no data; everything behind /admin/api/ needs the password.
func (s *Server) adminRoutes(m *http.ServeMux) {
	if len(s.cfg.AdminPassword) < 16 {
		return
	}
	m.HandleFunc("GET /admin/{$}", func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Type", "text/html; charset=utf-8")
		h.Set("Cache-Control", "no-store")
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Frame-Options", "DENY")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; font-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'")
		_, _ = w.Write(adminPage)
	})
	m.Handle("GET /admin/fonts/", http.StripPrefix("/admin/", http.FileServerFS(adminFonts)))
	m.Handle("GET /admin", http.RedirectHandler("/admin/", http.StatusFound))
	m.HandleFunc("GET /admin/api/config", s.admin(s.adminConfig))
	m.HandleFunc("PUT /admin/api/config", s.admin(s.adminSave))
	m.HandleFunc("GET /admin/api/versions/{n}", s.admin(s.adminVersion))
	m.HandleFunc("GET /admin/api/stats", s.admin(func(r *http.Request) (any, error) {
		days, err := strconv.Atoi(r.URL.Query().Get("days"))
		if err != nil || days < 1 || days > 365 {
			return nil, errInput
		}
		return s.stats(r.Context(), days)
	}))
	if s.cfg.Dev {
		m.HandleFunc("GET /admin/api/testers", s.admin(s.testers))
		m.HandleFunc("POST /admin/api/testers/{id}", s.admin(s.changeTester))
	}
}

func (s *Server) admin(h handler) http.HandlerFunc {
	want := sha256.Sum256([]byte(s.cfg.AdminPassword))
	return s.public(func(r *http.Request) (any, error) {
		if got := sha256.Sum256([]byte(bearer(r))); subtle.ConstantTimeCompare(got[:], want[:]) != 1 {
			if !s.limits.Allow("admin:"+clientIP(r), 10, time.Minute) {
				return nil, errRate
			}
			return nil, errAuth
		}
		return h(r)
	})
}

type savedVersion struct {
	Version int       `json:"version"`
	At      time.Time `json:"at"`
}

func (s *Server) adminConfig(r *http.Request) (any, error) {
	rows, err := s.db.Query(r.Context(), `SELECT version, created_at FROM config_versions ORDER BY version DESC LIMIT 30`)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowToStructByPos[savedVersion])
	if err != nil {
		return nil, err
	}
	v := 0
	if len(list) > 0 {
		v = list[0].Version
	}
	return map[string]any{"version": v, "config": s.remote.Load(), "versions": list, "test": s.cfg.Dev}, nil
}

func (s *Server) adminVersion(r *http.Request) (any, error) {
	n, err := strconv.Atoi(r.PathValue("n"))
	if err != nil {
		return nil, errNotFound
	}
	var c Remote
	if err := s.db.QueryRow(r.Context(), `SELECT data FROM config_versions WHERE version = $1`, n).Scan(&c); err != nil {
		return nil, errNotFound
	}
	return c, nil
}

func (s *Server) adminSave(r *http.Request) (any, error) {
	var in struct {
		Version int    `json:"version"` // the one that was being edited
		Config  Remote `json:"config"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	if err := in.Config.check(); err != nil {
		return nil, fail(400, err.Error())
	}
	ctx := r.Context()
	err := pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `LOCK TABLE config_versions IN EXCLUSIVE MODE`); err != nil {
			return err
		}
		var last int
		if err := tx.QueryRow(ctx, `SELECT COALESCE(max(version), 0) FROM config_versions`).Scan(&last); err != nil {
			return err
		}
		if last != in.Version {
			return fail(409, "Настройки уже изменили в другой вкладке. Обновите страницу")
		}
		_, err := tx.Exec(ctx, `INSERT INTO config_versions (data) VALUES ($1)`, in.Config)
		return err
	})
	if err != nil {
		return nil, err
	}
	s.remote.Store(&in.Config)
	return s.adminConfig(r)
}

// testers: switches for checking the app by hand, test mode only.
func (s *Server) testers(r *http.Request) (any, error) {
	rows, err := s.db.Query(r.Context(), `SELECT id::text, name, COALESCE(premium_until > now(), false) AS premium, offer_started_at, created_at,
		(SELECT count(*) FROM friendships WHERE user_id = u.id) AS friends FROM users u ORDER BY created_at DESC LIMIT 50`)
	if err != nil {
		return nil, err
	}
	list, err := pgx.CollectRows(rows, pgx.RowToMap)
	return map[string]any{"users": list}, err
}

func (s *Server) changeTester(r *http.Request) (any, error) {
	id, err := pathID(r)
	if err != nil {
		return nil, err
	}
	var in struct {
		Do string `json:"do"`
	}
	if err := decode(r, &in); err != nil {
		return nil, err
	}
	sql, ok := map[string]string{
		"free":    `UPDATE users SET premium_until = NULL WHERE id = $1`,
		"premium": `UPDATE users SET premium_until = now() + interval '7 days' WHERE id = $1`,
		"expired": `UPDATE users SET premium_until = now() - interval '1 minute' WHERE id = $1`,
		"offer":   `UPDATE users SET offer_started_at = NULL WHERE id = $1`,
	}[in.Do]
	if !ok {
		return nil, errInput
	}
	if _, err := s.db.Exec(r.Context(), sql, id); err != nil {
		return nil, err
	}
	return s.testers(r)
}
