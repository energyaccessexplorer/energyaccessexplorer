# Auth email templates

The bodies of the emails Supabase Auth sends; `supabase-config` sets them on
the hosted projects and `run-supabase` serves them to the local Auth.

Links carry a `token_hash` to the page that asked for the email
(`{{ .RedirectTo }}`) instead of Auth's `{{ .ConfirmationURL }}`. That URL
spends its one-time token on the first request, and mail scanners such as
Outlook's Safe Links request it on delivery, before the user ever clicks. The
page spends the token with `POST /auth/v1/verify` only when the user presses
its Continue button (`website/assets/javascripts/password-form.js`).
