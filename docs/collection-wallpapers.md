# Collection wallpapers

Wallpaper membership and order are independent for each collection.

| Method | Path | Behavior |
| --- | --- | --- |
| PUT | `/v1/collections/:collectionID/wallpapers/:wallpaperID` | Links an existing wallpaper owned by the caller, with no request body, and returns 204 |
| DELETE | `/v1/collections/:collectionID/wallpapers/:wallpaperID` | Unlinks without deleting the wallpaper or image, takes no request body, and returns 204 |
| PUT | `/v1/collections/:collectionID/wallpapers/order` | Reorders current members using JSON `wallpaperIDs` and returns 204 |
| POST | `/v1/collections/:collectionID/wallpapers` | Uploads, creates, and links a wallpaper using a raw image body and query metadata |
| POST | `/v1/collections/:collectionID/wallpapers/url` | Creates and links a wallpaper using JSON image URLs and metadata |

## Link and unlink

Both require collection ownership. Linking also requires wallpaper ownership and artist consent for the target collection. Unlinking does not require wallpaper ownership. Changes invalidate only the target collection and record a membership event. Linking an existing member or unlinking a nonmember returns 204 and leaves publication and history as they were. A repeated link still checks resource existence and ownership.

Mutations lock the acting user, collection, and wallpaper in their transaction. Publication withdrawal is captured before changing links. Requests for separate memberships do not replace each other's arrays.

## Order

Creation preserves the order of the supplied wallpaper array, and linking or nested creation appends after the largest position. Unlinking leaves the remaining positions unchanged. Responses sort by position and then wallpaper UUID, including migrated memberships with position zero.

Reorder requires collection ownership and the complete current membership set:

```json
{"wallpaperIDs":["11111111-1111-1111-1111-111111111111","22222222-2222-2222-2222-222222222222"]}
```

Duplicate IDs return 400, while a different membership set returns 409. Repeating the current order returns 204 without a save, event, or publication change. A changed order invalidates publication and records an edit.

## Nested creation

URL creation requires:

```json
{
  "name":"Sunset",
  "imageURL":"https://example.com/sunset.png",
  "proxyImageURL":"https://example.com/sunset-thumbnail.png",
  "artistIDs":["33333333-3333-3333-3333-333333333333"]
}
```

The path supplies the consent scope. Creation and attachment commit in one database transaction after checking ownership, artists, and image references. Raw upload checks collection ownership and consent before provider I/O, then rechecks during creation. Provider upload itself is separate from the catalog transaction.

Standalone creation produces an uncollected wallpaper. Initial collection creation can reuse existing owned wallpaper IDs or create new records from wallpaper DTOs.

## Request boundaries

Wallpaper create/update rejects `collectionIDs` in query parameters or JSON, including null/empty JSON values. Collection metadata updates reject non-null `wallpapers`, including an empty array. Response graphs do not replace membership, and reorder cannot add or remove members.
