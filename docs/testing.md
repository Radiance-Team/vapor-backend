# Testing

Database suites apply and revert migrations. **Use a disposable database.** Individual suites are serialized, but different suites can share the schema and process environment. The runner builds once and invokes each discovered suite separately.

## Full suite

You need Swift 6.4, PostgreSQL, and ImageMagick to run the full suite. CI uses PostgreSQL 16 and builds ImageMagick 7.

```sh
docker run --rm -d --name radiance-tests \
  -p 127.0.0.1:55432:5432 \
  -e POSTGRES_USER=radiance_test \
  -e POSTGRES_PASSWORD=radiance_test_local \
  -e POSTGRES_DB=radiance_test postgres:16-alpine

# Wait until the disposable database is ready.
docker exec radiance-tests pg_isready -U radiance_test

env -u DATABASE_URL \
  DATABASE_HOST=127.0.0.1 DATABASE_PORT=55432 \
  DATABASE_USERNAME=radiance_test DATABASE_PASSWORD=radiance_test_local \
  DATABASE_NAME=radiance_test bash Scripts/test-backend.sh

docker stop radiance-tests
```

The runner requires explicit `DATABASE_NAME` and `DATABASE_HOST`, and rejects an inherited nonempty `DATABASE_URL`, then exports a percent-encoded disposable connection URL from the supplied settings. This prevents dotenv files loaded by Vapor from replacing the test target. Test connections use `sslmode=disable`. `SWIFT_JOBS` controls build jobs, defaulting to four. Do not run two runners against the same database.

## Targeted runs

Pass a suite name to the runner to use the same database isolation and build checks:

```sh
env -u DATABASE_URL \
  DATABASE_HOST=127.0.0.1 DATABASE_PORT=55432 \
  DATABASE_USERNAME=radiance_test DATABASE_PASSWORD=radiance_test_local \
  DATABASE_NAME=radiance_test bash Scripts/test-backend.sh V1CollectionMembershipTests
```

OG helper/batch tests need no database:

```sh
swift test --no-parallel --filter OGGenerationTests
```

## Coverage and test design

Tests assert the documented API behavior, persisted state, and external request contracts. Prefer a request through the registered routes for authentication and authorization. Database fixtures can seed prerequisites, and service-level tests are appropriate for workers, transport adapters, and historical migrations with no HTTP entry point.

| Contract | Suites |
| --- | --- |
| Versioned URLs and operational endpoints | `V1APIVersioningTests` |
| Clerk signatures, claims, provisioning, and avatar delivery | `ClerkTokenTests`, `ClerkProvisioningTests`, `ClerkProfileSyncTests` |
| Key issuance, one-time secrets, revocation, ownership, current team/identity eligibility | `V1APIKeyTests` |
| Imported profiles, identity links, legacy mappings, administrator acting identity | `V1ImportedUserCreationTests`, `V1UserClerkLinkTests`, `V1UserLegacyIDTests`, `V1AdminImpersonationTests`, `V1UserProfileMergeTests` |
| Ownership recovery, account deletion, scoped invitations, partial profile updates | `V1IdentityIntegrationTests` |
| Social/tip platform hosts, deceptive URLs, clearing links, atomic entry validation | `SocialLinkValidationTests`, `V1ProfileSocialLinkTests` |
| Public profiles, credited catalog pagination, and unpublished-content boundaries | `V1UserCatalogTests` |
| Collection filters, sort order, descriptions, image dimensions, Advent dates | `V1CollectionFilterTests`, `V1CollectionOrderingTests`, `V1CollectionDescriptionTests`, `V1CollectionWallpaperSizeTests`, `V1AdventOfWallpaperTests` |
| Independent membership, request boundaries, consent, order, and retry idempotence | `V1CollectionMembershipTests`, `V1CollectionWallpaperOrderingTests` |
| Discover sampling, deduplication, metadata, and publication boundaries | `V1WallpaperDiscoverTests` |
| Public read caching, expiry, shared reads, and write invalidation | `DatabaseReadCacheTests`, `V1PublicReadCacheTests` |
| Search matching, legacy metadata, visibility, stable pagination, bounded query growth | `V1WallpaperSearchTests` |
| Review, publication, shared credit, atomic creation/deletion, retained images | `V1CatalogOperationsTests`, `V1VerifiedArtistSubmissionTests`, `V1AdminArtistVerificationTests`, `V1CatalogCompatibilityTests` |
| Concurrent catalog mutations and stale edits | `V1CatalogConcurrencyTests` |
| Upload ownership, reference protection, provider failures, and cleanup retries | `ImageProcessingTests`, `UploadAssetTests`, `V1UploadAuthorizationTests`, `V1UploadIntegrationTests` |
| Historical import preservation, replay, provenance, and rollback | `V1CatalogImportTests` |
| Existing-data migration compatibility | `HistoricalBackfillTests`, `V1IdentityUpgradeTests` (also migration cases in the feature suites) |
| Durable replica delivery, recovery, mappings, fencing, and provider limits | `V1ReplicationTests` (including `ReplicationConfigurationTests.swift`) |
| Committed moderation notifications and nonblocking provider failure | `V1DiscordModerationNotificationTests` |
| Committed publication announcements, artist credit, and nonblocking provider failure | `V1DiscordPublicationNotificationTests` |
| Announcement preference defaults, moderator/editor authorization, saved preferences on submission, and published locks | `V1CollectionAnnouncementPreferenceTests` (also publication and concurrency suites) |
| Preview request validation, format defaults, batching, delivery, retry limits | `OGGenerationTests` |

`Support/BackendTestSupport.swift` owns ordinary application setup and teardown. Every test application rejects unexpected outbound HTTP calls, so provider tests must explicitly install a local fake. The runner pins feature flags and integration settings before Vapor loads dotenv, so local credentials cannot alter the test contracts. Test logging defaults to warnings, but you can set `TEST_LOG_LEVEL=debug` for diagnostics.

Database fixtures require the explicit connection settings exported by the runner. Historical migration and concurrency fixtures use that same connection URL without falling back to the developer database. Concurrency tests run competing real operations and verify their committed result. Avoid repeated timing trials, invented HTTP endpoints, exact SQL query counts, assertions about declaration names, and benchmarking retired implementations. The search regression compares query growth across page and collection sizes rather than fixing the implementation to a specific number of queries.

HTTP provider clients are replaced with local fakes. Passing the suite verifies backend behavior against those contracts, not live Clerk, Cloudflare, Discord, the preview engine, or Firestore operation.

## Published REST API documentation

The site publishes route documentation and caller guides from
`Sources/VaporBackend/VaporBackend.docc`.

To build the published site with the Swift toolchain:

```sh
swift package \
  --allow-writing-to-directory .build/api-docs \
  generate-vapor-documentation \
  --target VaporBackend \
  --vapor-routes https://api.radiancewallpapers.com \
  --vapor-endpoints-only \
  --output-path .build/api-docs \
  --transform-for-static-hosting
```

The plugin's `--vapor-endpoints-only` flag filters Swift symbols while
retaining the target's authored articles. Keep cross-route caller guides in the
target catalog, route-specific details in the controller doc comments, and
internal implementation notes in repo docs or inline comments.
