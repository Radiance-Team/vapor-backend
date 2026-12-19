# Uploads and deletion

Send images, replace references, and remove catalog content or an account.

## Overview

Wallpaper and profile image uploads accept raw image bytes, with a maximum
request body of 20 MB. Images are auto-oriented and stripped of metadata before
storage.

### Create and replace images

For raw image uploads, use ``HTTP-POST-_2Fv1_2Fwallpapers`` (or
``HTTP-POST-_2Fv1_2Fcollections_2F_3AcollectionID_2Fwallpapers`` for nested
creation) to create a wallpaper, ``HTTP-PUT-_2Fv1_2Fwallpapers_2F_3AwallpaperID``
to replace a wallpaper image, and ``HTTP-PUT-_2Fv1_2Fme`` to replace a profile
image.

For URL-based wallpaper operations, use ``HTTP-POST-_2Fv1_2Fwallpapers_2Furl``
(or ``HTTP-POST-_2Fv1_2Fcollections_2F_3AcollectionID_2Fwallpapers_2Furl``) to
create a wallpaper and ``HTTP-PUT-_2Fv1_2Fwallpapers_2Furl_2F_3AwallpaperID`` to
update one. See <doc:ManagingCollections> for collection membership and
ordering.

New Cloudflare image references must identify a ready upload owned by the
caller. Authorized updates can retain exact legacy URLs already saved on the
resource. Other HTTPS image hosts are accepted without upload ownership checks.

### Delete catalog content

Deleting a collection with ``HTTP-DELETE-_2Fv1_2Fcollections_2F_3AcollectionID``
removes only the collection and its links, keeping wallpapers and image bytes.
Deleting a wallpaper with ``HTTP-DELETE-_2Fv1_2Fwallpapers_2F_3AwallpaperID``
also retains image bytes. Unlinking a wallpaper with
``HTTP-DELETE-_2Fv1_2Fcollections_2F_3AcollectionID_2Fwallpapers_2F_3AwallpaperID``
keeps the wallpaper, its ownership, and its artist credits.

Account deletion through ``HTTP-DELETE-_2Fv1_2Fme`` requires removing owned
collections, owned wallpapers, and artist credits first, and cleans up owned
uploads. Check ``HTTP-DELETE-_2Fv1_2Fme`` for upload grace-period and retry
behavior when a provider failure interrupts cleanup.
