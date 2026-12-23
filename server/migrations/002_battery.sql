-- The battery travels with the point: same row, same consent, erased together.
ALTER TABLE locations
    ADD COLUMN battery  smallint CHECK (battery BETWEEN 0 AND 100),
    ADD COLUMN charging boolean;

-- `l.*` was expanded when the view was made, so it is made again; the conditions are the same.
CREATE OR REPLACE VIEW visible_locations AS
SELECT f.friend_id AS viewer_id, l.*
FROM friendships f
JOIN users u     ON u.id = f.user_id AND u.sharing
JOIN locations l ON l.user_id = f.user_id
WHERE f.shares
  AND NOT EXISTS (SELECT 1 FROM blocks b
                  WHERE (b.user_id = f.user_id AND b.blocked_id = f.friend_id)
                     OR (b.user_id = f.friend_id AND b.blocked_id = f.user_id));
