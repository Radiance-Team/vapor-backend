# Publication and artist consent

Submit collections, understand publication changes, and manage shared credit.

## Overview

Collection and wallpaper creation assign the authenticated caller as owner.
Attribution does not imply ownership. Approved historical records can remain
publicly visible without an owner, but owner-only actions require
administrative ownership recovery first.

### Submit and review

Empty collections remain drafts. Nonempty submissions become pending, or are
automatically approved when the submitter is a verified artist and publication
checks pass. Verification does not bypass artist consent.

Use ``HTTP-POST-_2Fv1_2Fcollections_2F_3AcollectionID_2Fsubmit`` to submit or
resubmit a draft or rejected collection. Moderators review pending work with
``HTTP-POST-_2Fv1_2Fcollections_2F_3AcollectionID_2Fapprove`` and
``HTTP-POST-_2Fv1_2Fcollections_2F_3AcollectionID_2Freject``. Use
``HTTP-GET-_2Fv1_2Fcollections_2F_3AcollectionID_2Fhistory`` to read moderation
history.

### Changes to published work

| Change | Publication effect |
| --- | --- |
| Collection metadata edit by an acting moderator | Preserves state unless `isApproved:false` withdraws publication. Passing `true` cannot approve |
| Other collection metadata edit | Withdraws approval. An accepted editor without submit permission leaves a draft |
| Wallpaper edit or artist credit withdrawal | Withdraws approval from every affected collection |
| Membership or order change | Withdraws approval from the target collection |
| Repeated current link, absent unlink, or unchanged order | Leaves publication unchanged |

### Artist consent and withdrawal

Other credited artists need accepted `credit` permission for every target
collection. `edit` or `submit` permission alone does not supply consent.
Standalone wallpaper creation can credit only the caller.

For shared work:

1. Create an empty collection with ``HTTP-POST-_2Fv1_2Fcollections``.
2. Invite artists with `credit` permission using
   ``HTTP-POST-_2Fv1_2Fme_2Fcollaborations``.
3. Wait for each artist to accept via
   ``HTTP-POST-_2Fv1_2Fme_2Fcollaborations_2F_3AgrantID_2Faccept``.
4. Create or link their artwork inside that collection.

See <doc:AuthenticationAndPermissions> for collaboration details.

Owners can add consented artists but cannot remove existing credits through
wallpaper updates. An artist withdraws their own attribution with
``HTTP-DELETE-_2Fv1_2Fwallpapers_2F_3AwallpaperID_2Fcredit``, which also
removes accepted `credit` permission for the affected collections while keeping
`edit` and `submit` permissions. Revoking an invitation alone retains existing
attribution.

### Publication announcements

Collection announcement preferences are controlled through
`shouldSendPublicationNotification` on ``HTTP-POST-_2Fv1_2Fcollections`` and
``HTTP-PUT-_2Fv1_2Fcollections_2F_3AcollectionID``, and moderators can also
control the role mention on
``HTTP-POST-_2Fv1_2Fcollections_2F_3AcollectionID_2Fapprove``.

The saved flag is cleared before a delivery attempt, so a cleared flag does not
confirm that an announcement was delivered successfully.
