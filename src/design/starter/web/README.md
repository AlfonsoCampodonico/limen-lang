# __NAME__

A small website with a login, in Limen, in the design of limen-lang.org.

```
limen run main.lmn      # serve it on http://127.0.0.1:8080
limen test main.lmn     # run its tests
limen build main.lmn    # build one binary that serves the whole site
```

- `main.lmn` has the routes and the tests. A new page is a file in `pages/`
  and a route in `routes`.
- `pages/` holds the pages, plain HTML. `layout.html` wraps each one:
  `pages.lmn` fills in its `$title`, `$content` and `$account` (the link in
  the corner: "Sign in", or the visitor's name).
- `accounts.lmn` is the login: making an account, signing in and out, and a
  page only for who is signed in. Passwords are kept hashed (`password`), and
  who is signed in is in the database (`session`). Another site's page cannot
  post these forms for a visitor.
- `assets/` is served under `/assets/`: `style.css` (the design's tokens and
  components; change it freely), `forms.css`, the logo, the fonts and the
  theme switch.
- `data/` has the database, `site.db`, made when the site first runs. It is
  SQLite; on Linux that needs the packages `libsqlite3-dev` and `libssl-dev`
  (Debian and Ubuntu's names).
- Pages and assets are read into the program when it is built, so the binary
  needs only `data/` beside it. Rebuild after changing them.
- A path with no route answers 404: browsers get an error page in the same
  design, other clients plain text.

## Before it goes on the internet

- Serve it over HTTPS, and change `https` in main.lmn to `true`: the login's
  cookie is then never sent without it.
- Anyone can make an account. Take the `/signup` routes out if the accounts
  are only yours.
- A name can be tried five times a minute (`may_try` in accounts.lmn). Nothing
  limits how many names one visitor tries, or how many accounts they make: a
  proxy in front of the site can.
- To serve on another address, change both `address` in main.lmn and `listen`
  in limen.toml.
