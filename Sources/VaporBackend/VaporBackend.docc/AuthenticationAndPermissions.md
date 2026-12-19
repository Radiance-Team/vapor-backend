# Authentication and permissions

Authenticate requests, check access, and invite collaborators to a collection.

## Overview

Public reads need no authentication. For authenticated routes, send a Clerk JWT
or an eligible API key in the bearer header:

```http
Authorization: Bearer <token>
```

Normal Clerk sign-in creates a backend profile if one is missing. Use
``HTTP-GET-_2Fv1_2Fme`` for the current profile and
``HTTP-GET-_2Fv1_2Fme_2Faccess`` for the backend user ID, effective access
role, and API-key eligibility. ``HTTP-POST-_2Fv1_2Fme`` is a legacy
registration route.

### Profile identity and roles

Use backend UUIDs for profile IDs, ownership, artist attribution, and
collaboration invitations. Clerk subjects identify sign-in accounts. An
imported artist profile can have no Clerk link and still appear in public
profiles and credits.

| Field | Meaning |
| --- | --- |
| `accessRole` | Authorization role: `member`, `moderator`, or `admin` |
| `roles`, `primaryRole`, `isTeamMember` | Public team information, with membership also controlling API-key eligibility |
| `isVerifiedArtist` | Enables automatic approval of eligible submissions |
| `authorizedPublishers` | Legacy metadata that grants no collaboration permissions |

Ownership and artist credit are separate. A team title or credit on artwork
does not grant permission to edit or delete it. Self-service profile updates
cannot change administrative access, team fields, or verification.

### API keys

Key authentication and management require a current Clerk link and team
membership, including for administrators. Removing membership disables existing
keys, and restoring membership makes them eligible again.

Create keys with ``HTTP-POST-_2Fv1_2Fme_2Faccess_2Dkeys``, list metadata with
``HTTP-GET-_2Fv1_2Fme_2Faccess_2Dkeys``, and revoke an owned key with
``HTTP-DELETE-_2Fv1_2Fme_2Faccess_2Dkeys_2F_3AaccessKeyID``.

### Collection invitations

An effective collaboration grant must be accepted, unrevoked, and issued by the
collection's current owner.

| Permission | Allows |
| --- | --- |
| `edit` | Collection metadata changes |
| `submit` | Resubmission of a draft or rejected collection |
| `credit` | Artist attribution in that collection |

These permissions do not allow membership changes, wallpaper editing, or
deletion.

Owners invite an existing profile with ``HTTP-POST-_2Fv1_2Fme_2Fcollaborations``,
and the invitee accepts with
``HTTP-POST-_2Fv1_2Fme_2Fcollaborations_2F_3AgrantID_2Faccept``. Use
``HTTP-GET-_2Fv1_2Fme_2Fcollaborations`` to list invitations,
``HTTP-PUT-_2Fv1_2Fme_2Fcollaborations_2F_3AgrantID`` to change permissions,
and ``HTTP-DELETE-_2Fv1_2Fme_2Fcollaborations_2F_3AgrantID`` to revoke an
invitation. Revocation blocks future consent checks while keeping existing
artist attribution. See <doc:PublicationAndConsent> for credit withdrawal.
