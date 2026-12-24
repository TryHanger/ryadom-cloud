-- Points may arrive late, collected while there was no network. Nothing from before the last time sharing was turned on is taken.
ALTER TABLE users ADD COLUMN sharing_since timestamptz NOT NULL DEFAULT now();
-- How the person was moving, if the phone knows.
ALTER TABLE path_points ADD COLUMN move text CHECK (move IN ('walk', 'bike', 'car'));

CREATE OR REPLACE VIEW visible_path AS
SELECT v.viewer_id, p.user_id, p.at, p.lat, p.lon, p.move
FROM visible_locations v
JOIN friendships f ON f.user_id = v.user_id AND f.friend_id = v.viewer_id
JOIN path_points p ON p.user_id = v.user_id
WHERE p.at >= f.shares_since - interval '1 minute' AND p.saved_at >= f.shares_since AND p.at > now() - interval '24 hours';
