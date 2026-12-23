CREATE TABLE phone_requests (
    id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    requester_id uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    recipient_id uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    expires_at   timestamptz NOT NULL DEFAULT now() + interval '24 hours',
    resolved_at  timestamptz,
    UNIQUE (requester_id, recipient_id),
    CHECK (requester_id <> recipient_id)
);
CREATE INDEX ON phone_requests (recipient_id, expires_at);

-- "People can find me by my number": off until the owner turns it on, and only with a confirmed number.
ALTER TABLE users ADD COLUMN phone_search boolean NOT NULL DEFAULT false;

-- Who looked at my point by number, for the owner. One row per pair, the latest look.
CREATE TABLE phone_views (
    viewer_id uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    owner_id  uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    at        timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (owner_id, viewer_id)
);

-- The second and last way to read someone else's coordinates: by number, with the owner's standing consent.
-- Every condition is here: Premium of the viewer, both switches of the owner, no block either way.
CREATE VIEW searchable_locations AS
SELECT v.id AS viewer_id, l.*
FROM users v
JOIN users u     ON u.id <> v.id AND u.sharing AND u.phone_search
JOIN locations l ON l.user_id = u.id
WHERE v.premium_until > now()
  AND EXISTS (SELECT 1 FROM identities i WHERE i.user_id = u.id AND i.provider = 'phone')
  AND NOT EXISTS (SELECT 1 FROM blocks b
                  WHERE (b.user_id = u.id AND b.blocked_id = v.id)
                     OR (b.user_id = v.id AND b.blocked_id = u.id));
