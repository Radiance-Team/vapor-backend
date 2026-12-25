# Catalog operations

## Ownership and publication

Collection and wallpaper creation assign the acting user's backend UUID as owner. Attribution and public team titles do not imply ownership. Ownerless historical records retain their public visibility when approved, but owner-only actions reject them until explicit recovery.

| Action | Publication behavior |
| --- | --- |
| Create collection | Empty collections remain drafts, while nonempty submissions become pending or are automatically approved for verified artists after consent checks |
| Resubmit draft/rejected collection | Empty collections remain drafts, while nonempty submissions become pending or are automatically approved when the current submitter is verified and publication checks pass |
| Moderator approval | Requires a nonempty collection, assigned owner, and valid artist consent |
| Rejection | Requires a nonblank reason and removes approval while keeping the content |
| Collection metadata edit by acting moderator | Preserves state unless `isApproved:false` explicitly withdraws publication, and passing `true` cannot approve it |
| Other collection metadata edit | Withdraws approval, leaving a draft when the accepted editor lacks submit permission |
| Wallpaper edit / credit withdrawal | Withdraws approval from every affected collection |
| Membership or order change | Withdraws approval from the target collection unless the request repeats the current link or order |

Collection history records moderation events. Only the collection owner or acting moderator can read it. Actions taken during impersonation are attributed to the original administrator.

## Artist consent

Other credited artists need accepted `credit` permission for every target collection. Standalone creation can credit only the caller. A practical collaboration flow is to create an empty collection, invite artists, wait for acceptance, then create/link work inside that collection. Edit/submit permission alone supplies no credit consent.

Owners may add consented artists but cannot remove existing credit through wallpaper updates. Artists can withdraw their own credit with `DELETE /v1/wallpapers/:wallpaperID/credit`, which also removes accepted credit permission for the affected collections while retaining edit and submit permissions. Revoking an invitation blocks future consent checks while retaining existing attribution.

## Deletion and images

Collection deletion removes the collection and links, retaining wallpaper/image records. To delete a wallpaper, the caller must own it and every linked collection, and there must be no other credited artists. Deleting it retains the image bytes. Before deleting an account, remove its collection and wallpaper ownership and artist credits, then clean up its owned uploads. Account deletion rechecks those conditions in the final transaction.

Uploads register a provider ID before contacting storage. States are `uploading`, `ready`, `deleting`, and `deleted`. New Cloudflare image references must belong to a ready asset owned by the acting user. Authorized updates can retain exact legacy URLs absent from the registry. Other HTTPS image hosts are accepted without upload-registry ownership checks.

Deletion checks profile and wallpaper references by provider ID across delivery variants. Recent in-flight uploads return 409, while unresolved uploads become eligible for cleanup after one hour. If provider deletion fails, the asset stays in `deleting` so cleanup can be retried through the upload or account routes. There is no automatic cleanup worker. Late upload completion cannot restore an asset whose cleanup already began.

Account cleanup clears the avatar and marks assets before calling the provider outside that database transaction. If the provider call fails, the account and cleanup state remain so the operation can be retried.

## Optional outbound work

| Integration | Behavior |
| --- | --- |
| [Firestore](docs/firebase-replication.md) | Uses a transactional outbox to deliver current catalog snapshots and explicit deletion or withdrawal intents |
| Clerk avatar sync | Uses a durable queue for each user and reads their current image on retry |
| Discord | Notifies on nonempty pending submissions and resubmissions, with empty drafts waiting until artwork is attached and submitted. The task starts after commit, times out after five seconds, and does not retry |
| Discord publications | Durable preview generation and optional announcements for approved collections. See [publication jobs](#publication-jobs). |
| OG previews | A relay for signed-in users that runs in memory, sending sequential chunks of six per request with up to five attempts per chunk. Publication previews are skipped when `OG_GEN_TOKEN` is empty |
| Vision tags (Gemini) | Gemini Batch API, scheduled by `serve` only. At `VISION_TAGS_HOUR` UTC every day, wallpapers still untagged and not already in a batch are sent in batches of up to 500 images or 10 MB. If a batch is refused, that night's run stops and its wallpapers wait for the next night. Every hour at minute 30, finished batches are collected: tags are stored only on wallpapers still untagged with the same thumbnail. Thumbnail downloads stop for the night after 20 failures in a row. Batch rows stay in `vision_tag_batches` until collected, but failed or expired batches and batches that still cannot be read after 3 days are dropped, leaving their wallpapers waiting. A batch reported as succeeded without one readable answer per image is kept and read again the next hour. Vision tags match searches at word starts |

Moderation previews and the review button link to the collection anchor in the
[review queue](https://upload.radiancewallpapers.com/admin/queue). The anchor is
`#collection-<lowercase collection UUID>`.

OG batches send `X-OG-Token`. HTTP 200, redirects, 400, and 401 end the batch.
Other statuses and network failures use an exponential delay unless the engine
provides a finite numeric `Retry-After`, which is clamped to 0–60 seconds.
Each `/v1/generate-og` request runs its own sequence in memory, with no shared
rate limit or durable completion record.

### Publication jobs

When preview rendering or Discord delivery is configured, a nonempty approved
collection queues a `PublicationAnnouncementJob` in `_jobs_meta` in the publication
transaction. With a preview token configured, the job gives the first wallpaper's
landscape preview up to ten minutes. It then attempts the announcement and
renders the remaining previews, including the cover if the first pass failed.

Before sending to Discord, the job locks the collection and clears
`shouldSendPublicationNotification` if the collection is still approved and the
flag is true. This gives one worker a delivery attempt. Webhook failures and
shutdown after the claim can lose that announcement because the claim is already
committed.

The server runs up to two workers. Running jobs renew their lease every 30 seconds.
At startup and each minute, the server requeues jobs with leases older than two
minutes if they have retries left. Lease recovery and execution errors share
three retries. Execution retries wait 30 seconds multiplied by the attempt
number. On shutdown, a job that reaches the pre-delivery check exits before
claiming the notification. The next server can recover an expired lease if the
job remains in progress.

## Public database read cache

Each server process caches public database records for five minutes from
insertion. Handlers build responses for each request. Private and authentication
queries read the database directly.

Discovery caches one ordered random sample of up to 20 wallpapers. Wallpaper
listing and search cache complete pages with totals. Those three queries load
their public relationships in the same read-only repeatable-read transaction
and use no database connection on cache hits. Other endpoints can load
relationships separately, so their cached primary rows and relationship reads
can reflect different snapshots. Wallpaper listing and search sort by most
recent update, then by UUID in ascending order.

Keys use validated query inputs such as normalized pagination and search
tokens. Discovery holds one sample. Each other store holds up to 40 results of
up to 256 KiB in estimated size and evicts the least recently used entry.
Concurrent single-record or page misses for the same key can share a load.
Each store also bounds the number of in-flight loads it tracks. Batch misses
load independently. Stores count hits, loads, and shared reads.
Failed loads and oversized results are discarded.

POST, PUT, PATCH, and DELETE requests bypass and invalidate the local cache
through completion, including failed writes. Fluent middleware also invalidates
cached records on typed model writes. Generation checks keep reads started
before a write from repopulating the cache. Replicas and writes outside these
paths can stay stale until expiry. Wrap background catalog transactions in
`publicDatabaseReadCache.withWrite` so cache invalidation covers the commit.

## Deployment constraints

Startup runs migrations before registering routes. CORS origins are hardcoded, including Radiance origins and local development ports. Adapt the Radiance destinations used by Docker publishing and server deployment before enabling workflows in a fork.

Middleware translates database deadlocks (`40P01`) to HTTP 409, while other database errors are handled only where a route explicitly translates them. Refresh and retry conflicting catalog changes.
