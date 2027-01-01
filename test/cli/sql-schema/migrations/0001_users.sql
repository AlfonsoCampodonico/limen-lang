CREATE TABLE users (
    id bigserial PRIMARY KEY,
    email text NOT NULL UNIQUE,
    name text,
    balance numeric(12, 2) NOT NULL DEFAULT 0
);
