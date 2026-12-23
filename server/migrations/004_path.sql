-- Where a person has been during the last 24 hours. Kept only while they share; erased together with the latest point.
CREATE TABLE path_points (
    user_id uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    at      timestamptz NOT NULL,                  -- by the phone's clock
    saved_at timestamptz NOT NULL DEFAULT now(),   -- by ours: a wrong clock must not show what was before the consent
    lat     double precision NOT NULL,
    lon     double precision NOT NULL,
    PRIMARY KEY (user_id, at)
);
CREATE INDEX ON path_points (at);

-- Consent is not retroactive: a friend sees the path only from the moment they were allowed to see me.
ALTER TABLE friendships ADD COLUMN shares_since timestamptz NOT NULL DEFAULT now();

-- Built on visible_locations, so the consent conditions stay in one place.
CREATE VIEW visible_path AS
SELECT v.viewer_id, p.user_id, p.at, p.lat, p.lon
FROM visible_locations v
JOIN friendships f ON f.user_id = v.user_id AND f.friend_id = v.viewer_id
JOIN path_points p ON p.user_id = v.user_id
WHERE p.at >= f.shares_since - interval '1 minute' AND p.saved_at >= f.shares_since AND p.at > now() - interval '24 hours';
