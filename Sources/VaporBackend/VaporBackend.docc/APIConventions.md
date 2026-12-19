# API conventions

Use versioned paths, paginate public results, and validate profile fields
consistently.

## Overview

Use `https://api.radiancewallpapers.com/v1` for catalog and profile requests.
Authenticated routes use the bearer header described in
<doc:AuthenticationAndPermissions>. JSON requests use
`Content-Type: application/json`, while image uploads send raw bytes.

### Public visibility, pagination, and caching

Public collections must be approved, and public wallpapers must belong to an
approved collection. Public profile listings can include artists with no linked
sign-in account. Authenticated personal and management routes expose
unpublished work according to their access rules.

Paginated routes accept `page` and `per`. See each route's reference for its
defaults, sorting, and filters, including ``HTTP-GET-_2Fv1_2Fcollections``,
``HTTP-GET-_2Fv1_2Fwallpapers``, and ``HTTP-GET-_2Fv1_2Fwallpapers_2Fsearch``.
Public catalog reads can remain cached for up to five minutes, including the
unpaginated sample returned by ``HTTP-GET-_2Fv1_2Fwallpapers_2Fdiscover``.

### Updates and clearing fields

Update semantics vary by route. Omission, `null`, and empty strings can
preserve or clear fields depending on the endpoint. Check
``HTTP-PUT-_2Fv1_2Fcollections_2F_3AcollectionID``, ``HTTP-PUT-_2Fv1_2Fme``,
and the wallpaper update routes for their exact field rules.

### Profile names

``HTTP-POST-_2Fv1_2Fme``, ``HTTP-PUT-_2Fv1_2Fme``, and `POST /v1/admin/users`
check a supplied name before saving it and return 400 when it is blank,
reserved, or contains blocked language. Accepted names keep their original
spelling and formatting, and names already saved are not checked again until
changed. During Clerk sign-in provisioning, a missing or rejected account name
falls back to `Artist`.

Both checks ignore case, full-width characters, and invisible characters such
as zero-width spaces. Reserved names match the whole name with runs of
whitespace collapsed to one space: `admin`, `administrator`, `artist`,
`moderator`, `radiance`, `radiance support`, `radiance team`, `support`, and
`unknown artist`. Longer names such as `New Artist` are allowed.

Blocked language rejects profanity, including accented forms, the `🖕` emoji,
and disguised spellings that substitute digits or symbols for letters, repeat
letters three or more times, separate letters with spaces or punctuation, mask
single letters with asterisks, or use plurals and common sound-alikes.

### Profile links

Nonempty social and tip links must be absolute HTTP or HTTPS URLs. Invalid
links return 400 with a field-specific `reason`. Hosts are case-insensitive,
and named services accept their exact hosts and `www.` variants:

| Field | Hosts |
| --- | --- |
| `facebook` | `facebook.com` |
| `twitter` | `twitter.com`, `x.com` |
| `linkedin` | `linkedin.com` |
| `instagram` | `instagram.com` |
| `bluesky` | `bsky.app` |
| `github` | `github.com` |
| `youtube` | `youtube.com` |
| `kofi` | `ko-fi.com` |
| `patreon` | `patreon.com` |
| `buymeacoffee` | `buymeacoffee.com` |
| `paypal` | `paypal.com`, `paypal.me` |
| `venmo` | `venmo.com` |
| `cashapp` | `cash.app` |
| `mastodon`, `website` | Any valid web host, including international domains |

Named services reject shorteners, arbitrary subdomains, lookalike or suffix
domains, trailing hostname dots, and Unicode hostname normalization.
Credentials, whitespace, control characters, backslashes, and encoded hostnames
are rejected. Paths, queries, and fragments are allowed, and explicit ports
must be the scheme's default.

### Conflicting changes

A 409 can indicate stale membership, a publication restriction, or another
conflicting change. Refresh the affected resource and check the route's
requirements before retrying. See <doc:ManagingCollections> and
<doc:PublicationAndConsent> for common conflict cases.
