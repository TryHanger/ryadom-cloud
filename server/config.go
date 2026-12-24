package main

import (
	"encoding/json"
	"errors"
	"os"
	"strings"
)

// Settings are product rules tuned without rebuilding the app (settings.json).
type Settings struct {
	FreeInvites       int      `json:"free_invites"`
	PremiumInvites    int      `json:"premium_invites"`
	MaxFriends        int      `json:"max_friends"`
	InviteTTLHours    int      `json:"invite_ttl_hours"`
	StaleAfterMinutes int      `json:"stale_after_minutes"`
	Plans             []string `json:"plans"`
	DefaultPlan       string   `json:"default_plan"`
}

type Config struct {
	Addr          string
	DatabaseURL   string
	Secret        []byte // key for hashing short codes
	AdminPassword string // no password, no admin page
	RoadsURL      string // our own map service; empty = the path is straight from point to point
	DevAppDir     string // folder with the clickable prototype, test mode only
	Dev           bool   // SMS codes go to the console, /dev routes are on
	AppleAud      []string
	GoogleAud     []string
	Settings      Settings
}

func loadConfig() (Config, error) {
	c := Config{
		Addr:          env("ADDR", "127.0.0.1:8080"),
		DatabaseURL:   os.Getenv("DATABASE_URL"),
		Secret:        []byte(os.Getenv("CODE_SECRET")),
		AdminPassword: os.Getenv("ADMIN_PASSWORD"),
		RoadsURL:      os.Getenv("ROADS_URL"),
		DevAppDir:     os.Getenv("DEV_APP_DIR"),
		Dev:           os.Getenv("DEV_MODE") == "1",
		AppleAud:      list(os.Getenv("APPLE_CLIENT_IDS")),
		GoogleAud:     list(os.Getenv("GOOGLE_CLIENT_IDS")),
	}
	if c.DatabaseURL == "" {
		return c, errors.New("DATABASE_URL is not set")
	}
	if len(c.Secret) < 32 {
		return c, errors.New("CODE_SECRET must be at least 32 characters")
	}
	raw, err := os.ReadFile(env("SETTINGS_FILE", "settings.json"))
	if err != nil {
		return c, err
	}
	if err := json.Unmarshal(raw, &c.Settings); err != nil {
		return c, err
	}
	s := c.Settings
	if s.FreeInvites < 0 || s.PremiumInvites < s.FreeInvites || s.MaxFriends < 1 || s.InviteTTLHours < 1 || s.StaleAfterMinutes < 1 {
		return c, errors.New("settings.json: limits are out of range")
	}
	return c, nil
}

func env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func list(s string) []string {
	var out []string
	for _, v := range strings.Split(s, ",") {
		if v = strings.TrimSpace(v); v != "" {
			out = append(out, v)
		}
	}
	return out
}
