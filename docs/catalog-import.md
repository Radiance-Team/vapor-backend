# Historical catalog import

The API accepts normalized profiles and ownerless catalog records. It does not read a source service, match emails, download images, or infer ownership. Set `CATALOG_IMPORT_ENABLED=true` and authenticate as an administrator. Import mode pauses replication capture/delivery.

## Requests

| Method | Path | Body / response |
| --- | --- | --- |
| GET | `/v1/admin/import` | Capability response `{"version":2}` |
| GET | `/v1/admin/import/identities/:clerkID` | Existing linked public profile, if found |
| POST | `/v1/admin/import/users` | `namespace`, `externalID`, `profile`, `isVerifiedArtist`, optional `clerkID` |
| POST | `/v1/admin/import/collections` | `namespace`, `externalID`, `collection`, `wallpapers:[{externalID,wallpaper}]`, optional `recoveryNotes` |

Import artist profiles first. Profiles require a stable UUID and nonblank name, with public profile and team fields optional. A supplied Clerk subject must start with `user_`, exist in the configured tenant, and agree with any existing backend link. The importer reuses an existing linked profile without rewriting its metadata or access, but cannot link an existing unlinked profile. Use [audited linking](backend-identity.md) separately.

Collections require stable IDs, `lastUpdateDate`, explicit `isApproved`, nonblank `name`, and no owner or embedded `collection.wallpapers`. The outer wallpaper list supplies membership. Wallpapers require unique stable IDs within that list, `lastUpdateDate`, nonempty artist UUIDs, no owner/collections, and HTTPS image/proxy URLs.

Collection request/response dates use numeric Unix seconds. Imports preserve supplied update dates, optional creation dates, tag and keyword spelling and order, artist credit, publication state, and initial wallpaper order. Omitted creation dates use insertion time. Import does not establish consent, ownership, upload rights, or replication mappings.

## Replay and limits

`catalog_import_records` maps `(namespace, kind, externalID)` to a backend UUID. Receipts survive deletion, so replay cannot restore a deleted entity. Existing ownerless records must match the metadata, artist sets, and membership sets being compared, or the request returns 409. A replay does not rewrite wallpaper order. A collection conflict rolls back its wallpapers, membership, audit event, and receipts.

| Input | Limit |
| --- | --- |
| Namespace | 1–128 ASCII letters/digits or `_ - : .` |
| External ID | 1–1,024 UTF-8 bytes with no control characters |
| Recovery notes | At most 20 notes, each up to 255 UTF-8 bytes with no control characters |
| Profile request body | 2 MB |
| Collection request body | 20 MB |

Imported destination IDs are a separate replication concern. A receipt whose external ID differs from the uppercase backend UUID requires an explicit verified mapping before publication delivery and before deletion/withdrawal capture. Import namespaces are not interpreted as destination projects.
