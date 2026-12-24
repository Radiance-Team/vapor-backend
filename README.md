# Radiance backend

![Running Commit](https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fapi.radiancewallpapers.com%2Fversion.json&query=%24.commit_hash&label=Running%20Commit:)

The Radiance API uses Swift 6.4 and Vapor 4 to serve wallpaper collections, artist profiles, moderation, and image uploads. PostgreSQL stores the catalog, Clerk authenticates users, and Cloudflare Images stores uploads. Optional workers sync profile images to Clerk and replicate public catalog data to Firestore.

## Run locally

To run the backend locally, you need Swift 6.4 or newer and PostgreSQL. The included Compose database uses PostgreSQL 16, and image upload routes also need ImageMagick. Install `magick` in `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`, or `/bin`, or make it available on `PATH`.

For local overrides, copy [.env.example](.env.example) to `.env` and edit the values you need.

```sh
docker compose up -d db
LOG_LEVEL=info swift run VaporBackend serve --hostname 127.0.0.1 --port 8080
```

The server applies migrations automatically at startup. `GET /` redirects to the Radiance website, while `GET /version` returns the build SHA as plain text and `GET /version.json` returns it in the `commit_hash` JSON field. Local builds retain the placeholder until a Docker workflow stamps the build SHA.

## Configuration

For native runs, set `LOG_LEVEL` in the shell because logging starts before Vapor loads dotenv. Compose configures the app to use its `db` service and passes integration settings from the shell or `.env` to the app container.

| Variables | Behavior / default |
| --- | --- |
| `DATABASE_URL` | Overrides separate database settings |
| `DATABASE_HOST`, `DATABASE_PORT` | `localhost`, `5432` |
| `DATABASE_USERNAME`, `DATABASE_PASSWORD`, `DATABASE_NAME` | `vapor_username`, `vapor_password`, `vapor_database` |
| `LOG_LEVEL` | The logging level set in the process environment, using `info` in the example and defaulting to `debug` in Compose |
| `CLERK_ISSUER` | The exact JWT issuer, defaulting to `https://clerk.radiancewallpapers.com` |
| `CLERK_SECRET_KEY` | Needed for first-login provisioning, Clerk linking, and avatar sync |
| `CLERK_ADMIN_IDS` | Comma-separated Clerk subjects granted admin access |
| `CF_ACCOUNT_ID`, `CF_API_KEY` | Upload and cleanup credentials |
| `IMAGE_PROCESSING_DEFAULT_POLICY` | Chooses `standard` or `preserveColorSpace` for profile and wallpaper uploads, falling back to `standard` when unset or unrecognized |
| `OG_GEN_TOKEN`, `OG_ENGINE_URL` | The preview relay token and URL, with the URL defaulting to `https://app.radiancewallpapers.com/api/og` |
| `DISCORD_MODERATION_WEBHOOK_URL` | Enables submission notifications when set to a nonblank webhook URL |
| `DISCORD_PUBLICATION_WEBHOOK_URL` | Enables publication announcements when set to a nonblank webhook URL |
| `GEMINI_API_KEY` | Enables vision tagging through Gemini batches when set to a nonblank API key |
| `GEMINI_VISION_MODEL`, `VISION_TAGS_HOUR` | The Gemini model ID and nightly run's UTC hour, defaulting to `gemini-3.8-flash` and `3` |
| `FIREBASE_REPLICATION_ENABLED` | Exactly `true` enables capture and delivery |
| `FIREBASE_SERVICE_ACCOUNT_JSON` | Service-account JSON or base64-encoded JSON |
| `FIREBASE_PROJECT_ID`, `FIREBASE_DATABASE_ID` | Overrides the destination project and database, which default to the service-account project and `(default)` |
| `CATALOG_IMPORT_ENABLED` | Exactly `true` enables admin imports and pauses replication capture/delivery |

## API and operations

The [REST API documentation](https://api.radiancewallpapers.com/documentation) is available online.

API routes use `/v1`, while the root redirect and build version endpoints are unversioned. Public catalog reads expose approved collections and wallpapers in approved collections. Profile listings are public.

| Reference | Contents |
| --- | --- |
| [API](docs/api.md) | Routes and request formats |
| [Identity](docs/backend-identity.md) | Authentication, roles, profile names, collaboration, imported profiles |
| [Catalog operations](OPERATIONS.md) | Publication, attribution, deletion, caching, and delivery |
| [Collection wallpapers](docs/collection-wallpapers.md) | Membership, order, nested creation |
| [Catalog import](docs/catalog-import.md) | Historical data and replay rules |
| [Firestore replication](docs/firebase-replication.md) | Outbox delivery, mappings, repair |
| [Testing](docs/testing.md) | Disposable database setup and suite runner |

## Contributing

Bug reports, ideas, and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) before you start, and report security problems privately as described in [SECURITY.md](SECURITY.md).

## Building something with Radiance

You can use this code in your own project under the MIT License. The Radiance name, logo, wallpapers, and hosted catalog are not part of that license. To use them in a free project, apply to the [community project program](https://app.radiancewallpapers.com/community).

## License

The code is available under the [MIT License](LICENSE). Files in `Public` have [their own license](Public/LICENSE).
