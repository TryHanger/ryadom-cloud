-- Everything the admin page changes. Every save is a new row, so any older version can be brought back.
CREATE TABLE config_versions (
    version    int PRIMARY KEY GENERATED ALWAYS AS IDENTITY,
    data       jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

-- The limited offer is counted from the first look at the prices, on the server, so reinstalling does not restart it.
ALTER TABLE users ADD COLUMN offer_started_at timestamptz;

-- Steps of the funnel. Fixed columns on purpose: there is no place for coordinates, names or free text.
CREATE TABLE events (
    id         bigint PRIMARY KEY GENERATED ALWAYS AS IDENTITY,
    install_id uuid NOT NULL,                              -- random, made by the app; not a device id
    user_id    uuid REFERENCES users ON DELETE CASCADE,
    name       text NOT NULL,
    trigger    text NOT NULL DEFAULT '',
    plan       text NOT NULL DEFAULT '',
    variant    text NOT NULL DEFAULT '',
    at         timestamptz NOT NULL
);
CREATE INDEX ON events (install_id, at);
CREATE INDEX ON events (at);
CREATE INDEX ON events (user_id);
