# Auth email templates

The subjects and bodies of the emails Supabase Auth sends: `<email>.html`, with
`[[key]]` marking a string, and `strings.csv`, one column per locale, the first
being the fallback. `nix build .#mail-templates` renders every email in every
locale into one template per email, which picks its language from the user's
`user_metadata.locale`. `nix run .#deploy -- <environment> auth` pushes them,
and `nix run .#deploy -- --check <environment> auth` compares them, on the
project named by `environments/<environment>.json`; `run-supabase` serves them
to the local Auth. Both commands need `SUPABASE_ACCESS_TOKEN`.

Links carry a `token_hash` to the page that asked for the email
(`{{ .RedirectTo }}`) instead of Auth's `{{ .ConfirmationURL }}`. That URL
spends its one-time token on the first request, and mail scanners such as
Outlook's Safe Links request it on delivery, before the user ever clicks. The
page spends the token with `POST /auth/v1/verify` only when the user presses
its Continue button (`website/assets/javascripts/password-form.js`).

`.github/workflows/auth-emails.yml` renders and diffs pull requests. Pushes to
`staging` deploy to staging; pushes to `production` deploy through the
`production` GitHub Environment, where required reviewers can gate the deploy.
Each environment supplies its `SUPABASE_ACCESS_TOKEN` secret. Fork pull
requests only render, since GitHub does not give them secrets.
