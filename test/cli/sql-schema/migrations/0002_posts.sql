CREATE TABLE posts (
    id bigserial PRIMARY KEY,
    user_id bigint NOT NULL REFERENCES users (id),
    title text NOT NULL,
    made_at timestamptz NOT NULL DEFAULT now()
);
-- what 0001 had is not what there is now
ALTER TABLE users ADD COLUMN admin boolean NOT NULL DEFAULT false;
ALTER TABLE users RENAME COLUMN name TO nick;
