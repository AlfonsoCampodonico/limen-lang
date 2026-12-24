CREATE TABLE users (
    name TEXT PRIMARY KEY,
    -- hashed, never the password itself
    password TEXT NOT NULL
);

-- How often a name was tried lately: may_try in accounts.lmn.
CREATE TABLE tries (
    name TEXT PRIMARY KEY,
    count INTEGER NOT NULL,
    until INTEGER NOT NULL
);
