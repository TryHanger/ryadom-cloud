package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"hash/fnv"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// Remote is what the admin page changes without a new version of the app. Money is in hundredths.
type Remote struct {
	Limits struct {
		FreeInvites    int `json:"free_invites"`
		PremiumInvites int `json:"premium_invites"`
		MaxFriends     int `json:"max_friends"`
	} `json:"limits"`
	Plans           []string          `json:"plans"`
	DefaultPlan     string            `json:"default_plan"`
	OfferHours      int               `json:"offer_hours"` // 0 = no limited offer, the lifetime plan costs life_regular
	Regions         map[string]string `json:"regions"`     // country -> currency
	DefaultCurrency string            `json:"default_currency"`
	Prices          map[string]Price  `json:"prices"`
	Rules           Rules             `json:"rules"`
	Features        []Feature         `json:"features"`
	Screens         []Screen          `json:"screens"`
	Variants        []Variant         `json:"variants"`
}

type Price struct {
	WeekFirst   int64 `json:"week_first"`
	Week        int64 `json:"week"`
	Year        int64 `json:"year"`
	Life        int64 `json:"life"`
	LifeRegular int64 `json:"life_regular"` // after the limited offer
}

type Rules struct {
	PauseHours    int   `json:"pause_hours"`
	Refusals      int   `json:"refusals"`
	LongPauseDays int   `json:"long_pause_days"`
	Days          []int `json:"days"`
}

// Feature: "on" works, "soon" is shown as coming, "hidden" is nowhere in the app.
type Feature struct {
	Key    string `json:"key"`
	Status string `json:"status"`
	Listed bool   `json:"listed"`
	En     string `json:"en"`
	Ru     string `json:"ru"`
}

type Screen struct {
	Trigger string `json:"trigger"`
	On      bool   `json:"on"`
	Feature string `json:"feature"` // goes first in the list
	TitleEn string `json:"title_en"`
	TitleRu string `json:"title_ru"`
}

// Variant of an A/B test. Empty fields keep the common value; the title replaces the one of "onboarding" and "settings".
type Variant struct {
	Key         string `json:"key"`
	Weight      int    `json:"weight"`
	TitleEn     string `json:"title_en"`
	TitleRu     string `json:"title_ru"`
	DefaultPlan string `json:"default_plan"`
}

//go:embed remote.json
var firstRemote []byte

var (
	allPlans    = []string{"week", "year", "life"}
	allTriggers = []string{"onboarding", "onboarding_love", "onboarding_family", "onboarding_friends", "onboarding_far", "first_friend", "friend_limit", "search", "history", "places", "alerts", "groups", "regular", "settings", "expired"}
	allFeatures = []string{"live", "friends", "battery", "search", "history", "places", "alerts", "groups"}
	currencyRe  = regexp.MustCompile(`^[A-Z]{3}$`)
	regionRe    = regexp.MustCompile(`^[A-Z]{2}$`)
	variantRe   = regexp.MustCompile(`^[A-Za-z0-9]{1,8}$`)
)

// check returns a reason in Russian: it is shown on the admin page.
func (c *Remote) check() error {
	l := c.Limits
	switch {
	case l.FreeInvites < 0 || l.PremiumInvites < l.FreeInvites || l.MaxFriends < 1 || l.MaxFriends > 1000:
		return errors.New("Лимиты: у Premium приглашений не меньше, чем бесплатно; друзей от 1 до 1000")
	case len(c.Plans) == 0 || !subset(c.Plans, allPlans) || !slices.Contains(c.Plans, c.DefaultPlan):
		return errors.New("Тарифы: нужен хотя бы один, и выбранный по умолчанию должен быть включён")
	case c.OfferHours < 0 || c.OfferHours > 24*30:
		return errors.New("Таймер: от 0 до 720 часов")
	case c.Rules.PauseHours < 0 || c.Rules.Refusals < 1 || c.Rules.LongPauseDays < 0 || len(c.Rules.Days) > 20:
		return errors.New("Правила показа: числа вне допустимых границ")
	}
	if _, ok := c.Prices[c.DefaultCurrency]; !ok {
		return errors.New("Нет цен для валюты по умолчанию")
	}
	for r, cur := range c.Regions {
		if _, ok := c.Prices[cur]; !ok || !regionRe.MatchString(r) {
			return errors.New("Страна " + r + ": нужен код из двух букв и валюта, для которой есть цены")
		}
	}
	for cur, p := range c.Prices {
		if !currencyRe.MatchString(cur) || p.WeekFirst <= 0 || p.Week < p.WeekFirst || p.Year <= 0 || p.Life <= 0 {
			return errors.New(cur + ": цены должны быть больше нуля, а первая неделя не дороже обычной")
		}
		// otherwise the crossed-out price and the discount would be invented
		if p.LifeRegular < p.Life {
			return errors.New(cur + ": цена «навсегда» после таймера не может быть ниже цены со скидкой")
		}
	}
	seen := map[string]bool{}
	for _, f := range c.Features {
		if seen["f"+f.Key] || !slices.Contains(allFeatures, f.Key) || !slices.Contains([]string{"on", "soon", "hidden"}, f.Status) || bad(f.En, 60) || bad(f.Ru, 60) {
			return errors.New("Возможность " + f.Key + ": проверьте название (до 60 знаков, на двух языках) и статус")
		}
		seen["f"+f.Key] = true
	}
	for _, s := range c.Screens {
		if seen["s"+s.Trigger] || !slices.Contains(allTriggers, s.Trigger) || !seen["f"+s.Feature] || bad(s.TitleEn, 80) || bad(s.TitleRu, 80) {
			return errors.New("Экран " + s.Trigger + ": заголовок до 80 знаков, на двух языках")
		}
		seen["s"+s.Trigger] = true
	}
	if !seen["ssettings"] {
		return errors.New("Нет экрана settings, он запасной для всех остальных")
	}
	total := 0
	for _, v := range c.Variants {
		if seen["v"+v.Key] || !variantRe.MatchString(v.Key) || v.Weight < 0 || v.Weight > 1000 || len([]rune(v.TitleEn)) > 80 || len([]rune(v.TitleRu)) > 80 || v.DefaultPlan != "" && !slices.Contains(c.Plans, v.DefaultPlan) {
			return errors.New("Вариант " + v.Key + ": проверьте название, долю и тариф")
		}
		seen["v"+v.Key] = true
		total += v.Weight
	}
	if total == 0 {
		return errors.New("Варианты: сумма долей должна быть больше нуля")
	}
	return nil
}

func bad(s string, max int) bool { n := len([]rune(strings.TrimSpace(s))); return n == 0 || n > max }

func subset(a, b []string) bool {
	return !slices.ContainsFunc(a, func(x string) bool { return !slices.Contains(b, x) })
}

// variant is the same every time for one installation: the screen is first shown before there is an account.
func (c *Remote) variant(who string) Variant {
	total := 0
	for _, v := range c.Variants {
		total += v.Weight
	}
	h := fnv.New32a()
	_, _ = h.Write([]byte("paywall:" + who))
	n := int(h.Sum32() % uint32(total))
	for _, v := range c.Variants {
		if n -= v.Weight; n < 0 {
			return v
		}
	}
	return c.Variants[0]
}

// saving in whole percent, rounded down so that it is never promised more than there is.
func saving(price, instead int64) int {
	if instead <= price {
		return 0
	}
	return int((instead - price) * 100 / instead)
}

func (s *Server) loadRemote(ctx context.Context) error {
	raw := firstRemote
	err := s.db.QueryRow(ctx, `SELECT data FROM config_versions ORDER BY version DESC LIMIT 1`).Scan(&raw)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	var c Remote
	if err := json.Unmarshal(raw, &c); err != nil {
		return err
	}
	if err := c.check(); err != nil {
		return err
	}
	s.remote.Store(&c)
	return nil
}

// settings are the values of settings.json with the admin's limits on top.
func (s *Server) settings() Settings {
	out := s.cfg.Settings
	if c := s.remote.Load(); c != nil {
		out.FreeInvites, out.PremiumInvites, out.MaxFriends = c.Limits.FreeInvites, c.Limits.PremiumInvites, c.Limits.MaxFriends
		out.Plans, out.DefaultPlan = c.Plans, c.DefaultPlan
	}
	return out
}

type planOut struct {
	ID       string `json:"id"`
	Price    int64  `json:"price"`             // charged now
	Then     int64  `json:"then,omitempty"`    // week: every following week
	Instead  int64  `json:"instead,omitempty"` // life: the price after the timer
	Save     int    `json:"save_percent"`
	EndsHere bool   `json:"limited"`
}

type featureOut struct {
	Key    string `json:"key"`
	Title  string `json:"title"`
	Soon   bool   `json:"soon"`
	Listed bool   `json:"listed"`
}

type screenOut struct {
	Trigger string `json:"trigger"`
	Feature string `json:"feature"`
	Title   string `json:"title"`
	Text    string `json:"text"` // always empty: installed older versions of the app do not open without it
}

// paywall gives the app everything the purchase screen shows: `?region=KZ&lang=ru&install=…`. Works before sign-in too.
func (s *Server) paywall(r *http.Request) (any, error) {
	c := s.remote.Load()
	if c == nil {
		return nil, fail(503, "not_ready")
	}
	q, my := r.URL.Query(), me(r).UserID
	cur, ok := c.Regions[strings.ToUpper(q.Get("region"))]
	if !ok {
		cur = c.DefaultCurrency
	}
	who := q.Get("install")
	if !uuidRe.MatchString(who) {
		who = my
	}
	v := view{who: who, currency: cur, ru: q.Get("lang") == "ru", limited: c.OfferHours > 0}
	if my == "" {
		return c.show(v), nil // the timer belongs to the account: here the same price without it
	}
	var started time.Time
	err := s.db.QueryRow(r.Context(), `UPDATE users SET offer_started_at = COALESCE(offer_started_at, now()) WHERE id = $1
		RETURNING offer_started_at, COALESCE(premium_until <= now() AND premium_until > '-infinity', false)`, my).Scan(&started, &v.expired)
	if err != nil {
		return nil, err
	}
	v.ends = started.Add(time.Duration(c.OfferHours) * time.Hour).UTC()
	v.limited = time.Now().Before(v.ends)
	return c.show(v), nil
}

type view struct {
	who, currency        string
	ru, limited, expired bool
	ends                 time.Time // zero before sign-in
}

func (c *Remote) show(to view) map[string]any {
	p, v := c.Prices[to.currency], c.variant(to.who)
	pick := func(en, rus string) string {
		if to.ru {
			en = rus
		}
		return strings.NewReplacer("{free}", strconv.Itoa(c.Limits.FreeInvites), "{premium}", strconv.Itoa(c.Limits.PremiumInvites)).Replace(en)
	}
	plans := []planOut{}
	for _, id := range c.Plans {
		switch id {
		case "week":
			plans = append(plans, planOut{ID: id, Price: p.WeekFirst, Then: p.Week})
		case "year":
			plans = append(plans, planOut{ID: id, Price: p.Year, Save: saving(p.Year, p.Week*52)})
		case "life":
			o := planOut{ID: id, Price: p.LifeRegular}
			if to.limited && to.ends.IsZero() {
				o.Price = p.Life
			} else if to.limited && p.Life < p.LifeRegular {
				o = planOut{ID: id, Price: p.Life, Instead: p.LifeRegular, Save: saving(p.Life, p.LifeRegular), EndsHere: true}
			}
			plans = append(plans, o)
		}
	}
	features := []featureOut{}
	hidden := map[string]bool{}
	for _, f := range c.Features {
		if hidden[f.Key] = f.Status == "hidden"; !hidden[f.Key] {
			features = append(features, featureOut{f.Key, pick(f.En, f.Ru), f.Status == "soon", f.Listed})
		}
	}
	screens := []screenOut{}
	for _, w := range c.Screens {
		if !w.On || hidden[w.Feature] && w.Trigger != "settings" {
			continue
		}
		title := pick(w.TitleEn, w.TitleRu)
		if t := pick(v.TitleEn, v.TitleRu); t != "" && (strings.HasPrefix(w.Trigger, "onboarding") || w.Trigger == "settings") {
			title = t
		}
		screens = append(screens, screenOut{w.Trigger, w.Feature, title, ""})
	}
	plan := c.DefaultPlan
	if v.DefaultPlan != "" {
		plan = v.DefaultPlan
	}
	out := map[string]any{"currency": to.currency, "plans": plans, "default_plan": plan, "features": features, "screens": screens, "rules": c.Rules, "expired": to.expired, "offer_ends_at": nil}
	if to.limited && !to.ends.IsZero() {
		out["offer_ends_at"] = to.ends.Truncate(time.Second)
	}
	return out
}
