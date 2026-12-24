-- Metres. Unknown for points saved before this change.
ALTER TABLE path_points ADD COLUMN accuracy real;

CREATE OR REPLACE VIEW visible_path AS
SELECT v.viewer_id, p.user_id, p.at, p.lat, p.lon, p.move, p.accuracy
FROM visible_locations v
JOIN friendships f ON f.user_id = v.user_id AND f.friend_id = v.viewer_id
JOIN path_points p ON p.user_id = v.user_id
WHERE p.at >= f.shares_since - interval '1 minute' AND p.saved_at >= f.shares_since AND p.at > now() - interval '24 hours';
