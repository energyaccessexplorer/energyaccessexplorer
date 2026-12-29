# EAE login

The account pages every app sends people to, served at `/login/` by their own
Worker:

| Path | Page |
|---|---|
| `/login/` | sign in; also the sign-out target, since arriving ends the session |
| `/login/signup/` | create an account (`?select=account`, `mailing` or `both`) |
| `/login/password-reset/` | ask for a reset email, then set a new password |
| `/login/email-confirmation/` | where the sign-up email lands |

The router answers the pages' former website paths (`/login`, `/subscribe`,
`/password-reset`, `/email-confirmation`) with a 301 here that keeps the query,
and browsers keep the `#token_hash` fragment, so links in emails sent before the
move still work.

There is no build. `nix run .#deploy -- <env> login` copies this committed tree
and writes `config.js`, which sets `window.SUPABASE` (`url`, `key`, and `world`,
the REST API the sign-up form reads countries from) and `window.BASE = "/login"`.
The dev server serves the working copy and its own `config.js`.

`javascripts/supabase.js` is the Auth client: it signs in, signs up, recovers
and stores the session in the localStorage keys the tool and admin read. The
pages take their look, the locale picker and the sign-up form's country picker
from `/common/`.

The menu and footer are the website's (`templates/nav.mustache`,
`templates/footer.mustache`), copied into each page.

`checks.login` parses every module and fails when a page names a `/login/` or
`/common/assets/` path that does not exist, or when the pages' menus or footers
differ.
