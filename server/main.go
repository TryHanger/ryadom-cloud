// Command server is the whole backend: sign-in, friends, consent, latest locations, realtime.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

func newServer(cfg Config, db *pgxpool.Pool) *Server {
	return &Server{
		cfg: cfg, db: db, hub: newHub(), limits: newLimiter(),
		apple: newApple(cfg.AppleAud), google: newGoogle(cfg.GoogleAud), roads: newRoads(cfg.RoadsURL),
		sms: func(phone, code string) error {
			if !cfg.Dev {
				return fail(501, "provider_not_configured") // a real SMS provider is chosen before launch (Q-021)
			}
			fmt.Printf("\n  SMS (test) %s: code %s\n\n", phone, code)
			return nil
		},
	}
}

func run() error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	cfg, err := loadConfig()
	if err != nil {
		return err
	}
	db, err := pgxpool.New(ctx, cfg.DatabaseURL)
	if err != nil {
		return errors.New("DATABASE_URL is invalid") // the original error may print the password
	}
	defer db.Close()
	if err := migrate(ctx, db); err != nil {
		return fmt.Errorf("migrations: %w", err)
	}
	s := newServer(cfg, db)
	if err := s.loadRemote(ctx); err != nil {
		return fmt.Errorf("remote settings: %w", err)
	}
	go s.cleanup(ctx)
	srv := &http.Server{Addr: cfg.Addr, Handler: s.routes(), ReadHeaderTimeout: 10 * time.Second, ReadTimeout: 30 * time.Second, WriteTimeout: 30 * time.Second, IdleTimeout: 2 * time.Minute}
	go func() {
		<-ctx.Done()
		c, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(c)
	}()
	slog.Info("listening", "addr", cfg.Addr, "dev", cfg.Dev)
	if err := srv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func (s *Server) cleanup(ctx context.Context) {
	for t := time.NewTicker(time.Hour); ; {
		for _, q := range []string{
			`DELETE FROM invites WHERE expires_at < now()`,
			`DELETE FROM phone_codes WHERE sent_at < now() - interval '1 day'`,
			`DELETE FROM phone_requests WHERE expires_at < now()`,
			`DELETE FROM phone_views WHERE at < now() - interval '30 days'`,
			`DELETE FROM sessions WHERE refresh_expires < now()`,
			`DELETE FROM path_points WHERE at < now() - interval '24 hours'`,
			`DELETE FROM events WHERE at < now() - interval '1 year'`,
		} {
			if _, err := s.db.Exec(ctx, q); err != nil && ctx.Err() == nil {
				slog.Error("cleanup", "err", err)
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// healthcheck lets the container ask itself: the image has no curl.
func healthcheck() int {
	c := http.Client{Timeout: 3 * time.Second}
	res, err := c.Get("http://127.0.0.1:8080/healthz")
	if err != nil || res.StatusCode != http.StatusNoContent {
		return 1
	}
	return 0
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "health" {
		os.Exit(healthcheck())
	}
	if err := run(); err != nil {
		slog.Error("stopped", "err", err)
		os.Exit(1)
	}
}
