# Identity and collaboration

Backend UUIDs identify profiles, ownership, and grants. Clerk subjects identify authenticated accounts. Firebase is not used for authentication. Imported profiles can have a null Clerk ID and still appear in public profiles and artist credits.

## Sign-in and keys

Clerk JWT verification fetches the configured issuer's JWKS on each verification, validates the signature and expiration, and requires an exact `iss` match and nonempty `sub`. `CLERK_ISSUER` must be an HTTPS URL and defaults to the Radiance tenant. Existing linked profiles need no Clerk Backend API lookup. A missing profile is provisioned from Clerk using `CLERK_SECRET_KEY`, with fallback name `Artist`, avatar `about:blank`, color `primary`, and member access. Provisioning retries a unique-constraint race in a fresh transaction.

API keys must start with `sk_`. The raw key is returned only on creation, with just a SHA-256 hash and display prefix stored in the database. Authentication and key management require a nonempty Clerk link and current team membership, even for admins. Removing team membership disables stored keys without deleting them, and restoring membership makes them eligible again.

| Field | Meaning |
| --- | --- |
| `accessRole` | Private authorization role: member, moderator, admin |
| `roles`, `primaryRole`, `isTeamMember` | Public team fields, with team membership also controlling API-key eligibility |
| `isVerifiedArtist` | Public verification flag enabling automatic approval of eligible submissions |
| `authorizedPublishers` | Legacy metadata retained without granting collaboration permission |

Stored moderator/admin permissions require a nonempty Clerk link. `CLERK_ADMIN_IDS` also grants admin access. Only administrators can set private access, team fields, and verification, while self-service profile edits reject team-role input. Access changes reject the administrator's own profile, unlinked profiles, and configured admin subjects.

During impersonation, `User` is the selected profile and `AdminImpersonation` retains the original administrator. Ownership and editorial checks use the selected user, while `Authorization.requireAdmin`, `requireModerator`, and audit actors use the original administrator.

## Profile names

Profile registration, `PUT /v1/me`, and `POST /v1/admin/users` check a supplied name before saving it and return HTTP 400 when the name is blank, reserved, or contains blocked language. A profile update that omits the name or passes an empty string keeps the current one. Accepted names keep their original spelling and formatting, and names already saved are not checked again. Clerk provisioning applies the same check to the account's first and last name, using `Artist` when that name is missing or rejected. The [catalog importer](catalog-import.md) does not apply this check.

Both checks ignore case, full-width forms, and invisible characters such as zero-width spaces. Reserved names match the whole name, with any run of whitespace read as one space:

`admin`, `administrator`, `artist`, `moderator`, `radiance`, `radiance support`, `radiance team`, `support`, `unknown artist`

A longer name such as `New Artist` is accepted. Blocked language uses the English terms rated 2 by [cuss](https://github.com/words/cuss) 2.2.0, without `dong`, `fu`, and `ho`, which are common personal names. The full list lives in `ProfileName.blocked`. The check also ignores accents and rejects the 🖕 emoji. In the examples below, `badword` stands for any blocked term. A blocked term matches when it appears in the name as:

- A word or phrase, with words separated by spaces, punctuation, or a capital letter starting a new word, as in `BadwordArt`. Surname prefixes such as `Mc`, `Van`, and `De` stay attached to the next word, so `VanDyke` is read as one word.
- A word broken up by punctuation, such as `b.a.d.w.o.r.d`, or a name made only of single letters, such as `b a d w o r d`.
- A spelling with digits or symbols for letters (`0 1 3 4 5 7 @ $ ! |` read as `o i e a s t a s i i`), letters repeated three or more times, or asterisks hiding single letters when at least three letters remain visible, as in `b*dw*rd`.
- A plural of a blocked word, for words of five letters or more, or a sound-alike that writes `ph` for `f` or `v` for `u`, for results of four letters or more.

A few of the strongest terms (`ProfileName.embeddedTerms`) also match inside longer words, except in the common words listed in `ProfileName.embeddedExceptions`.

## Scoped invitations

An owner invites another existing profile to one collection with permissions `edit`, `submit`, and/or `credit`. The invitee must accept. Effective grants require the recorded owner to remain the collection owner, acceptance, and no revocation. The `edit` permission allows collection metadata changes, `submit` allows resubmission, and `credit` allows attribution in that collection. Grants do not permit membership changes, wallpaper editing, or deletion.

Owners update permissions using `previousPermissions` as a stale-update check. Adding permissions clears acceptance, while reducing them preserves it. Either party may revoke. Revocation retains the grant and cannot be undone by acceptance. Existing artist credit remains until that artist withdraws it.

## Imported profiles and Clerk links

`POST /v1/admin/users` accepts a required nonblank `name`, optional stable `id`, and public profile/team fields. It creates an unlinked member with a UUID-based Firebase mapping, returning 409 for duplicate IDs. Missing fields default to `about:blank` avatar, `primary` color, empty roles, and no team membership. Historical imports use the [gated importer](catalog-import.md), which retains source receipts instead of generating destinations.

Administrators link with `PUT /v1/admin/users/:userID/clerk`:

```json
{"clerkID":"user_example","reason":"Verified this profile's account owner"}
```

The server verifies that the subject exists using the Clerk Backend API. The administrator must still establish ownership of the imported profile and provide a reason, as checking the subject does not establish ownership. Clerk IDs must be nonempty, at most 255 UTF-8 bytes, with no whitespace/control characters. Reasons must contain 1–4,000 characters after trimming. Repeating an identical link succeeds without verification or another audit, but replacing a link returns 409.

A first link revokes dormant keys. With no existing profile for the subject, stored access resets to member. If the subject already has a profile, whether from signup or an earlier administrative link, that profile merges into the unlinked target: the target keeps its UUID and public metadata, while ownership, credit, uploads, grants, active keys, and stored access move from the source. The source's earlier link audits remain under its old UUID, and the new audit records it as `mergedUserID`. In-flight uploads/cleanup block merging. The link, merge, and audit commit together.

Linking neither assigns ownerless work nor accepts invitations. Ownership recovery separately assigns only ownerless records and records `ownerID`, actor, and reason. Collections can use any existing profile as owner, while wallpaper owners require a nonempty Clerk link. Existing ownership returns 409.

## Avatar synchronization

Self-service profile-image uploads by linked users enqueue `clerk_profile_updates` in the saving transaction. The worker reads the current saved image, downloads only HTTPS `imagedelivery.net` URLs, and uploads to Clerk. Both HTTP requests have 15-second timeouts. Failures retry from five seconds up to one hour, while missing configuration leaves work queued. Workers are not installed in tests.

Delivery holds a database connection and user lock during network calls. There is no remote generation marker, so the implementation cannot fence a request that completes remotely after timing out. Deleting the backend profile removes pending sync through its foreign key without calling Clerk account deletion.
