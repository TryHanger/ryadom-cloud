package main

import (
	"context"
	"crypto"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"
)

// OIDC checks identity tokens issued by Apple and Google (RS256).
type OIDC struct {
	KeysURL   string
	Issuers   []string
	Audiences []string

	mu      sync.Mutex
	keys    map[string]*rsa.PublicKey
	fetched time.Time
}

func newApple(aud []string) *OIDC {
	return &OIDC{KeysURL: "https://appleid.apple.com/auth/keys", Issuers: []string{"https://appleid.apple.com"}, Audiences: aud}
}

func newGoogle(aud []string) *OIDC {
	return &OIDC{KeysURL: "https://www.googleapis.com/oauth2/v3/certs", Issuers: []string{"https://accounts.google.com", "accounts.google.com"}, Audiences: aud}
}

func (o *OIDC) key(ctx context.Context, kid string) (*rsa.PublicKey, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if k := o.keys[kid]; k != nil && time.Since(o.fetched) < 24*time.Hour {
		return k, nil
	}
	if time.Since(o.fetched) < time.Minute { // unknown kid must not make us hammer the provider
		return nil, errAuth
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, o.KeysURL, nil)
	if err != nil {
		return nil, err
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	var set struct {
		Keys []struct{ Kid, Kty, N, E string }
	}
	if res.StatusCode != 200 {
		return nil, fmt.Errorf("keys endpoint returned %d", res.StatusCode)
	}
	if err := json.NewDecoder(res.Body).Decode(&set); err != nil {
		return nil, err
	}
	keys := map[string]*rsa.PublicKey{}
	for _, k := range set.Keys {
		n, err1 := base64.RawURLEncoding.DecodeString(k.N)
		e, err2 := base64.RawURLEncoding.DecodeString(k.E)
		if k.Kty != "RSA" || err1 != nil || err2 != nil || len(e) > 4 {
			continue
		}
		keys[k.Kid] = &rsa.PublicKey{N: new(big.Int).SetBytes(n), E: int(new(big.Int).SetBytes(e).Int64())}
	}
	o.keys, o.fetched = keys, time.Now()
	if k := keys[kid]; k != nil {
		return k, nil
	}
	return nil, errAuth
}

// Verify returns the provider's user id. The token must carry SHA-256 of the nonce the app generated.
func (o *OIDC) Verify(ctx context.Context, token, nonce string) (string, error) {
	p := strings.Split(token, ".")
	if len(p) != 3 || nonce == "" {
		return "", errAuth
	}
	var head struct{ Alg, Kid string }
	var claims struct {
		Iss, Sub, Aud, Nonce string
		Exp                  int64
	}
	sig, err := base64.RawURLEncoding.DecodeString(p[2])
	if err != nil || !part(p[0], &head) || !part(p[1], &claims) || head.Alg != "RS256" {
		return "", errAuth
	}
	key, err := o.key(ctx, head.Kid)
	if err != nil {
		return "", err
	}
	digest := sha256.Sum256([]byte(p[0] + "." + p[1]))
	if rsa.VerifyPKCS1v15(key, crypto.SHA256, digest[:], sig) != nil {
		return "", errAuth
	}
	want := sha256.Sum256([]byte(nonce))
	if !slices.Contains(o.Issuers, claims.Iss) || !slices.Contains(o.Audiences, claims.Aud) || claims.Sub == "" ||
		time.Now().Unix() >= claims.Exp || claims.Nonce != hex.EncodeToString(want[:]) {
		return "", errAuth
	}
	return claims.Sub, nil
}

func part(s string, dst any) bool {
	b, err := base64.RawURLEncoding.DecodeString(s)
	return err == nil && json.Unmarshal(b, dst) == nil
}

func (s *Server) oidcLogin(provider string, o *OIDC) handler {
	return func(r *http.Request) (any, error) {
		if len(o.Audiences) == 0 {
			return nil, fail(501, "provider_not_configured")
		}
		var in struct {
			Token string `json:"id_token"`
			Nonce string `json:"nonce"`
			Name  string `json:"name"` // Apple gives the name to the app only once
		}
		if err := decode(r, &in); err != nil {
			return nil, err
		}
		sub, err := o.Verify(r.Context(), in.Token, in.Nonce)
		if err != nil {
			return nil, err
		}
		return s.login(r.Context(), provider, sub, in.Name)
	}
}
