# Managing collections and wallpapers

Update collection metadata, attach artwork, and change its display order.

## Overview

Collection metadata and wallpaper membership use separate routes. Use
``HTTP-GET-_2Fv1_2Fcollections_2F_3AcollectionID_2Fmanage`` for the editable
collection view.

### Metadata updates

Update collection metadata through
``HTTP-PUT-_2Fv1_2Fcollections_2F_3AcollectionID``. Metadata updates and
wallpaper create/update routes reject membership fields (`wallpapers` and
`collectionIDs`) so membership changes always go through the dedicated
collection routes below.

### Link and unlink

Wallpaper membership is independent for each collection. Attach an existing
owned wallpaper with
``HTTP-PUT-_2Fv1_2Fcollections_2F_3AcollectionID_2Fwallpapers_2F_3AwallpaperID``,
or remove a collection's link with
``HTTP-DELETE-_2Fv1_2Fcollections_2F_3AcollectionID_2Fwallpapers_2F_3AwallpaperID``.

### Display order

Initial creation with ``HTTP-POST-_2Fv1_2Fcollections`` preserves the supplied
wallpaper array order. Linking or nested creation appends artwork, and
unlinking preserves the relative order of the remaining wallpapers. To change
order without adding or removing members, use
``HTTP-PUT-_2Fv1_2Fcollections_2F_3AcollectionID_2Fwallpapers_2Forder``.

### Create artwork in a collection

Standalone creation produces an uncollected wallpaper. To create and attach
artwork in one request, use
``HTTP-POST-_2Fv1_2Fcollections_2F_3AcollectionID_2Fwallpapers_2Furl`` for JSON
image URLs or
``HTTP-POST-_2Fv1_2Fcollections_2F_3AcollectionID_2Fwallpapers`` for raw image
uploads. Initial collection creation with ``HTTP-POST-_2Fv1_2Fcollections`` can
also reuse existing owned wallpaper IDs or create new records from wallpaper
DTOs. See <doc:UploadsAndDeletion> for image upload and reference rules.

> Important: Changing membership or order withdraws approval from the target
> collection. Metadata and wallpaper edits also affect publication. See
> <doc:PublicationAndConsent> before updating published work.
