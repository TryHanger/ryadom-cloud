CREATE TABLE users (
    id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name          text NOT NULL DEFAULT '' CHECK (char_length(name) <= 30),
    email         text CHECK (char_length(email) <= 254),
    avatar        bytea,
    sharing       boolean NOT NULL DEFAULT true,   -- master switch: "friends can see me"
    premium_until timestamptz,                     -- written only by the server; 'infinity' = lifetime
    created_at    timestamptz NOT NULL DEFAULT now()
);

-- one person may sign in several ways; subject = Apple/Google user id or E.164 phone
CREATE TABLE identities (
    provider text NOT NULL CHECK (provider IN ('apple', 'google', 'phone')),
    subject  text NOT NULL,
    user_id  uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    PRIMARY KEY (provider, subject)
);
CREATE INDEX ON identities (user_id);

-- only hashes of tokens are stored
CREATE TABLE sessions (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id         uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    access_hash     bytea NOT NULL UNIQUE,
    access_expires  timestamptz NOT NULL,
    refresh_hash    bytea NOT NULL UNIQUE,
    refresh_expires timestamptz NOT NULL,
    prev_refresh    bytea UNIQUE,
    rotated_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON sessions (user_id);

CREATE TABLE phone_codes (
    phone        text PRIMARY KEY,
    code_hash    bytea NOT NULL,
    expires_at   timestamptz NOT NULL,
    attempts     int NOT NULL DEFAULT 0,
    sent_at      timestamptz NOT NULL DEFAULT now(),
    window_start timestamptz NOT NULL DEFAULT now(),
    sent_count   int NOT NULL DEFAULT 1
);

-- the latest point only; there is no history anywhere
CREATE TABLE locations (
    user_id     uuid PRIMARY KEY REFERENCES users ON DELETE CASCADE,
    lat         double precision NOT NULL CHECK (lat BETWEEN -90 AND 90),
    lon         double precision NOT NULL CHECK (lon BETWEEN -180 AND 180),
    accuracy    real NOT NULL CHECK (accuracy >= 0),
    approximate boolean NOT NULL,
    captured_at timestamptz NOT NULL
);

-- two rows per friendship; `shares` = user_id lets friend_id see him
CREATE TABLE friendships (
    user_id    uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    friend_id  uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    shares     boolean NOT NULL,
    invited    boolean NOT NULL,                   -- user_id sent the invitation (counts in the limit)
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, friend_id),
    CHECK (user_id <> friend_id)
);
CREATE INDEX ON friendships (friend_id);

CREATE TABLE invites (
    id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    inviter_id uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    code_hash  bytea NOT NULL UNIQUE,
    shares     boolean NOT NULL,                   -- the inviter's own consent
    expires_at timestamptz NOT NULL
);
CREATE INDEX ON invites (inviter_id);

CREATE TABLE blocks (
    user_id    uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    blocked_id uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    PRIMARY KEY (user_id, blocked_id),
    CHECK (user_id <> blocked_id)
);
CREATE INDEX ON blocks (blocked_id);

CREATE TABLE reports (
    id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    reporter_id uuid REFERENCES users ON DELETE SET NULL,
    reported_id uuid REFERENCES users ON DELETE SET NULL,
    reason      text NOT NULL CHECK (char_length(reason) <= 1000),
    created_at  timestamptz NOT NULL DEFAULT now()
);

-- The ONLY way server code may read someone else's coordinates.
CREATE VIEW visible_locations AS
SELECT f.friend_id AS viewer_id, l.*
FROM friendships f
JOIN users u     ON u.id = f.user_id AND u.sharing
JOIN locations l ON l.user_id = f.user_id
WHERE f.shares
  AND NOT EXISTS (SELECT 1 FROM blocks b
                  WHERE (b.user_id = f.user_id AND b.blocked_id = f.friend_id)
                     OR (b.user_id = f.friend_id AND b.blocked_id = f.user_id));
