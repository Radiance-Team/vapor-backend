# API reference

Paths below include `/v1`. Authentication uses `Authorization: Bearer <Clerk JWT or API key>`. See [identity rules](backend-identity.md).

## Public reads

| Method | Path | Result |
| --- | --- | --- |
| GET | `/v1/users`, `/v1/users/team` | Paginated public profiles |
| GET | `/v1/users/:userID` | Public profile |
| GET | `/v1/users/:userID/wallpapers` | Paginated approved wallpaper summaries credited to that user |
| GET | `/v1/users/:userID/collections` | Paginated approved collections containing that user's credited work |
| GET | `/v1/wallpapers`, `/v1/wallpapers/:wallpaperID` | Visible wallpapers with approved collection associations |
| GET | `/v1/wallpapers/discover` | Random sample of up to 20 distinct visible wallpapers |
| GET | `/v1/wallpapers/search?q=...` | Visible wallpapers matching tags, keywords, vision tags, artist or collection names |
| GET | `/v1/collections`, `/v1/collections/:collectionID` | Approved collections |

Paginated handlers use `page` and `per`. Collection listings accept `sort=createdAt` (default) or `lastUpdateDate`, both descending with UUID tie-breaking. The `tag` and `artistName` filters match case-insensitively, and `adventYear` must be positive. Filters combine with AND. Search splits `q` into lowercase letter/number tokens of at least two characters, returning 400 if no tokens remain.

## Current user

| Method | Path | Behavior |
| --- | --- | --- |
| GET | `/v1/me` | Profile, including legacy authorized-publisher metadata |
| PUT | `/v1/me` | Updates the profile through query parameters, with a raw image body when `replaceImage=true` |
| POST | `/v1/me` | Handles legacy registration, but normal Clerk authentication provisions the profile first and existing profiles return 409 |
| DELETE | `/v1/me` | Delete after owned work, credit, and upload cleanup checks |
| GET | `/v1/me/access` | Effective role and API-key eligibility |
| GET | `/v1/me/wallpapers`, `/v1/me/collections` | Paginated credited work, including unpublished content |
| GET / POST | `/v1/me/access-keys` | Lets linked team members list keys or create one with JSON `{"name":"..."}` |
| DELETE | `/v1/me/access-keys/:accessKeyID` | Lets linked team members revoke a key they own |

Profile names follow the [profile name rules](backend-identity.md#profile-names).

Omitting social or tip fields during a profile update preserves them, while passing an explicitly empty field clears only that link.

Supplied nonempty social/tip values must be absolute `http://` or `https://` URLs.
Profile registration, `PUT /v1/me`, and new profiles created by `POST /v1/admin/users`
return HTTP 400 with a field-specific `reason` for invalid URLs before saving or uploading images.
Host matching is case-insensitive and accepts only the listed exact hosts and their
`www.` variants. Credentials, whitespace/control characters, backslashes, and encoded hostnames
are rejected. Named services reject Unicode hostname normalization, lookalike domains, trailing
hostname dots, arbitrary subdomains, and suffix hosts such as `instagram.com.example.org`.
Paths, queries, and fragments are allowed.
Explicit ports must be the scheme's default (HTTP 80 or HTTPS 443).

| Field | Hosts |
| --- | --- |
| `facebook` | `facebook.com` |
| `twitter` (Twitter/X) | `twitter.com`, `x.com` |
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
| `mastodon`, `website` | Any valid web host, including international domains (Mastodon uses independent servers) |

Platform shorteners and redirect domains (including `t.co`, `youtu.be`, `fb.me`,
`fb.watch`, `lnkd.in`, `git.io`, `l.instagram.com`, and `l.facebook.com`) are excluded
from every named platform's allowlist, including their `www.` variants. Use the
full platform URL. These domains are not resolved or followed during validation.

Clients should send only changed links. Unchanged legacy values can remain in storage,
but resubmitting them validates them under these rules. The gated historical catalog
importer retains legacy data without applying entry validation.

`GET /v1/wallpapers/discover` is public and returns a JSON array of wallpaper DTOs,
with credited artists and approved collection summaries. It samples the whole
published catalog, includes each wallpaper at most once even when it belongs to
multiple collections, and returns fewer than 20 entries when fewer are available.
The sample can be reused for up to five minutes, in random display order without pagination.

## Catalog writes

| Method | Path | Body / access |
| --- | --- | --- |
| POST | `/v1/collections` | Creates a collection from a collection DTO, with the authenticated caller as owner |
| GET | `/v1/collections/mine` | Owned collections, including unpublished content |
| GET | `/v1/collections/queue` | Moderator review queue |
| GET | `/v1/collections/:collectionID/manage` | Owner, acting moderator, or accepted editor/submitter |
| GET | `/v1/collections/:collectionID/history` | Owner or acting moderator |
| PUT | `/v1/collections/:collectionID` | Accepts a collection DTO from the owner, an acting moderator, or an accepted editor |
| DELETE | `/v1/collections/:collectionID` | Owner only |
| POST | `/v1/collections/:collectionID/submit` | Lets the owner or an accepted submitter submit a draft or rejected collection |
| POST | `/v1/collections/:collectionID/approve` | Moderator approval accepts optional JSON `{"ping":false}` to omit the Discord role mention line. Ping defaults to true. |
| POST | `/v1/collections/:collectionID/reject` | Lets a moderator reject with JSON `{"reason":"..."}` |
| POST | `/v1/wallpapers` | Accepts a raw image body and query metadata from an authenticated caller |
| POST | `/v1/wallpapers/url` | Accepts JSON image URLs and metadata from an authenticated caller |
| PUT | `/v1/wallpapers/:wallpaperID` | Accepts query metadata and an optional replacement image from the owner or an acting moderator |
| PUT | `/v1/wallpapers/url/:wallpaperID` | Accepts JSON metadata and URLs from the owner or an acting moderator |
| DELETE | `/v1/wallpapers/:wallpaperID` | Lets the owner delete after shared credit and collection ownership checks |
| DELETE | `/v1/wallpapers/:wallpaperID/credit` | Credited caller withdraws their attribution |

For nested creation and link/order routes, see [collection wallpapers](collection-wallpapers.md).

Collection creation and updates require JSON with `name`, `isExclusive`, and `artists`, so updates cannot be used as a general partial PATCH. The name must contain non-whitespace text. `artists` is required by the DTO but actual collection attribution comes from its wallpapers. Non-null `wallpapers` is allowed at creation and rejected on metadata updates.

Create, owned-list, review-queue, manage, update, and submit responses include
`shouldSendPublicationNotification`. Create and metadata update requests accept the flag.
Omitting it or passing null defaults to true on creation and preserves the saved value
on update. The migration initialized existing collections to false.

Owners, acting moderators, and accepted editors can change the preference on
unpublished collections. Changing it on a published collection returns 409, even
when the same request would unpublish it. Resending the saved value is allowed.
The publication worker checks the saved preference and clears it atomically before
attempting delivery. See [publication jobs](../OPERATIONS.md#publication-jobs).

URL wallpaper creation requires `name`, `imageURL`, `proxyImageURL`, and `artistIDs`. Raw uploads require query `name` and comma-separated `artistIDs`, with `aiUse`, `tags`, and `keywords` optional. Non-owner moderators must omit `artistIDs` entirely, including unchanged IDs. URL update fields are optional, but replacing images requires both image URLs together. Raw updates use `replaceImage=true` to replace an image. Upload bodies are capped at 20 MB.

Wallpaper names must contain non-whitespace text on creation and whenever supplied on update. Omitting the name on update, or passing null in a URL update, preserves the current name. Empty or whitespace-only collection and wallpaper names return HTTP 400. Valid names retain their supplied formatting.

## Previews

| Method | Path | Behavior |
| --- | --- | --- |
| POST | `/v1/generate-og` | Accepts signed-in requests with JSON `collectionId`, `wallpaperIds`, and optional `formats`, returning 202 and `{"queued":N}` |

Previews support `landscape`, `portrait`, and `story`, defaulting to `landscape`. Unsupported formats are filtered, and a nonempty list with no supported formats returns 400. At most 500 nonempty wallpaper IDs are accepted. Repeated formats and wallpaper IDs are rendered once. Requests return 503 if the token is missing. OG jobs run in memory, with no ownership check or persistent queue.

## Administration and collaboration

| Method | Path | Body / result |
| --- | --- | --- |
| POST | `/v1/admin/users` | Creates an unlinked member from public profile fields and returns 201 |
| PUT | `/v1/admin/users/:userID/access` | `accessRole`: `member`, `moderator`, `admin` |
| PUT | `/v1/admin/users/:userID/team` | `isTeamMember`, `roles`, optional `primaryRole`, `order` |
| PUT | `/v1/admin/users/:userID/verified` | `isVerifiedArtist` |
| GET / PUT | `/v1/admin/users/:userID/clerk` | Inspect / link with `clerkID` and `reason` |
| GET | `/v1/admin/users/:userID/clerk/history` | Paginated link audit |
| GET / PUT | `/v1/admin/users/:userID/legacy-id` | Inspect / assign `legacyID` |
| GET | `/v1/admin/ownership`, `/v1/admin/ownership/options` | Recovery audit / choices |
| POST | `/v1/admin/ownership/:kind/:resourceID` | Accepts `ownerID` and `reason` for kind `collection` or `wallpaper` |
| GET / POST | `/v1/me/collaborations` | List / invite with `inviteeID`, `collectionID`, `permissions` |
| POST | `/v1/me/collaborations/:grantID/accept` | Invitee accepts |
| PUT | `/v1/me/collaborations/:grantID` | Owner sends `permissions` and `previousPermissions` |
| DELETE | `/v1/me/collaborations/:grantID` | Either party revokes |

Administrative handlers require an administrator. The separately gated import routes are documented in [catalog import](catalog-import.md).

Administrators can run the registered user routes through `/v1/admin/:clerkID/<route>` or `/v1/admin/by-id/:backendID/<route>`. Ownership and editorial checks use the acting user, while administrative checks use the original administrator. Import routes are registered only at their normal paths.
