# EAE Stack: What Moves Where

A plain-language look at the planned infrastructure for Energy Access
Explorer (EAE). For the engineering-level version of this plan, see
`supabase-migration.md`.

## Summary

Today, EAE runs on a mix of AWS services and a couple of hand-managed
servers. The plan replaces most of that with **Supabase**, a managed
platform that handles the database, sign-in, and file storage for us — so
we stop operating servers for things that don't need to be hand-run. Two
pieces genuinely can't move to a managed platform (they need a real,
always-on computer): those move to **a single VPS** (a cloud server we
rent and control — Linode is the example used here, any comparable
provider works the same way). Everything else — the public website, the
analysis tool, the admin panel — becomes a set of files served straight
out of Supabase's storage, fronted by our domain.

## The pieces

| Piece | What it does | Where it runs |
|---|---|---|
| Public website & analysis tool | What visitors use | Files served from Supabase Storage |
| Admin panel | Where staff manage datasets | Files served from Supabase Storage |
| Database | Users, datasets, permissions — powers all three apps | Supabase |
| File storage | Uploaded datasets, processed map layers, app files | Supabase Storage |
| Sign-in | Who can log in and see what | Supabase Auth |
| Geoprocessing engine | Crunches uploaded geographic data into map layers | Linode VPS |
| Offline package builder | Builds a downloadable, no-internet version of the tool | Linode VPS |
| Baseline map tiles | The map itself under the data layers | Mapbox (unchanged) |

The last two rows are the exception to "everything moves to Supabase":
they need to run real software (including some open-source geospatial
tools) for minutes at a time, which managed/serverless platforms aren't
built for. They keep running on one VPS, same as today — just with the
option to describe that server generically rather than as a specific AWS
box.

## Architecture

```mermaid
flowchart TD
    U["Visitors<br/>(website, tool, admin)"] --> CF["Cloudflare<br/>(our domain + free CDN caching)"]
    CF --> SB_SITES["Supabase Storage<br/>website / tool / admin files"]
    CF --> SB_AUTH["Supabase Auth<br/>sign-in"]
    SB_SITES --> SB_DB["Supabase Database<br/>users, datasets, permissions"]
    SB_AUTH --> SB_DB

    ADMIN["Admin uploads a dataset"] --> SB_FILES["Supabase Storage<br/>data files"]
    SB_FILES --> VPS["Linode VPS"]
    VPS --> P["Geoprocessing engine"]
    VPS --> B["Offline package builder"]
    P --> SB_FILES
    B --> SB_FILES
```

*Without Cloudflare*, the same picture holds minus that box — the domain
points straight at Supabase instead. Simpler, but visitors far from
Supabase's own servers (a meaningful share of ours, see below) get a
slower experience, and it costs more (see Costs).

## What changes vs. today

- **Hosting moves from one AWS server to Supabase-managed services** for
  the database, sign-in, file storage, and the three apps' static files.
- **One VPS remains**, for the geoprocessing engine and the offline
  builder — the two pieces that need a real, always-on computer.
- **Sign-in moves from our current external provider to Supabase's
  built-in one.** This is the one change visitors will notice: existing
  users will need to set a new password once, since the current provider
  doesn't hand over stored passwords.

## Rollout (in order, cautiously)

1. Stand up the new Supabase project — database and file storage — without
   moving any real traffic to it yet.
2. Move the least risky data first (public reference files), prove it
   works, before touching anything users actively upload or that
   geoprocessing depends on.
3. Move the geoprocessing/offline-builder pipeline's data connection over,
   once step 2 is proven.
4. Move the three apps' hosting over — starting with test/preview links,
   then a staging copy, production last.
5. Move sign-in last, once everything else is stable — this is the step
   with the password-reset step for existing users, so it gets the most
   runway.

## Open questions

- Does our current sign-in provider serve any other product besides EAE?
  If so, it can't simply be turned off once EAE moves — worth confirming
  before finalizing a timeline.
- Confirm this cost estimate against today's actual AWS bill for a direct
  before/after comparison (not available from this investigation).

## Costs

Sized to actual traffic, not sticker prices: **~1,100 visits/month**
(roughly 700–1,100 distinct visitors), heaviest on the analysis tool, ~92%
desktop, users concentrated in India, Kenya, Ethiopia, Germany, and the
US. This is comfortably within every service's entry paid tier below.

| Service | Covers | Cost |
|---|---|---|
| Supabase (Pro plan) | Database, sign-in, file storage | $25/mo |
| Linode VPS (2-core, recommended minimum) | Geoprocessing + offline builder | $36/mo |
| Linode VPS (4-core, more headroom) | Same, room for a build and a processing job at once | $72/mo |
| Domain, via Cloudflare (recommended) | Our own web address + free CDN | $0/mo |
| Domain, via Supabase directly | Our own web address, no CDN | $10/mo |
| Mapbox | Baseline map tiles | $0/mo (unchanged) |

**Recommended total: ~$61–97/month**, depending on VPS size, using
Cloudflare for the domain. Going through Supabase directly for the domain
instead adds $10/mo and gives up the free CDN's speed benefit for our
users in Africa and South Asia, who are the farthest from Supabase's own
servers. Mapbox stays free either way — current usage is well under 5% of
its free monthly allowance. The domain name itself is already owned; the
figures above are just the cost of connecting it.

Two smaller items worth knowing about, not included above since they're
close to negligible at this scale: sending password-reset emails during
the sign-in migration (a proper email provider, likely a few dollars/month
at most), and an optional automatic-backup add-on for the VPS (roughly
20% of its monthly price, if wanted).
