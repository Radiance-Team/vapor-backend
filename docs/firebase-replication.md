# Firestore replication

PostgreSQL is the source of truth, and replication captures changes in the mutation's database transaction and delivers them through an optional worker. `FIREBASE_REPLICATION_ENABLED=true` enables capture/delivery unless import mode is enabled. Disabled capture does not backfill existing records or purge a backlog. If replication is enabled with invalid credentials, the API keeps running and events stay queued. Testing applications do not install the worker.

## Configuration and paths

`FIREBASE_SERVICE_ACCOUNT_JSON` accepts JSON or base64 JSON with `project_id`, `client_email`, and `private_key`. `FIREBASE_PROJECT_ID` and `FIREBASE_DATABASE_ID` override the project and default database `(default)`. Each delivery exchanges an OAuth token, and outbound Firestore requests time out after 20 seconds.

| Projection | Destination / behavior |
| --- | --- |
| Approved collection | `Collections/<id>` and `Collections/<id>/Wallpapers/<id>` |
| Pending/unapproved collection update | Makes no remote writes and never publishes to `QueuedCollections` |
| User | Writes to `Team/<mapped-id>` using an explicit mapping |
| Wallpaper | Projected through its collections |
| Explicit deletion | Captured known paths, including legacy queued paths |
| Publication withdrawal | Published root and known/previously managed wallpaper paths |

Collection/wallpaper destinations default to uppercase backend UUIDs unless explicitly mapped. Import receipts with differing external IDs block that fallback. New profiles receive a mapping during creation, while historical profile imports do not. Administrators assign unmapped user destinations through `PUT /v1/admin/users/:userID/legacy-id` with `{"legacyID":"document-id"}`. Repeating an identical assignment does nothing, while replacements or duplicate destinations return 409. The API performs no remote verification. There is no HTTP route for assigning collection or wallpaper mappings, so operators must insert a row into `firebase_document_mappings` with a fresh `id` UUID and verified `(kind, entity_id, document_id)`. This table uniquely constrains both entity and destination within each kind.

Projections contain managed public fields, including `vapor_replication:true`, stable artist-name ordering, and membership `order`. They exclude private access roles/keys. Managed-field masks preserve unknown fields, with leaf masks used for nested socials. Unset Advent metadata writes null, while absent collection size supplies no managed size field.

## Delivery and deletion

A transaction-scoped outbox table lock serializes workers across processes. Each delivery reads a repeatable-read canonical snapshot, obtains a sequence generation, and conditionally commits a permanent `BackendReplication/<root-hash>` marker with its writes. Managed-document fingerprints skip unchanged public writes. Successful delivery acknowledges the update invalidations visible in that snapshot while leaving later inserts queued.

Missing canonical data never implies deletion. REST deletes persist explicit paths before removing relationships. Withdrawal is delivered only while the collection exists and remains unapproved, with later approval canceling it. Recreation of the canonical UUID cancels old deletion intent. The transport never lists remote documents or sweeps unknown children. Root withdrawal/deletion also includes paths retained in its marker.

| Local delivery limit | Value |
| --- | --- |
| Changed publication documents per commit | 450, plus marker |
| Explicit deletion paths per batch | 450, plus marker |
| Encoded document JSON | At most 1,048,000 bytes |
| Encoded commit JSON | At most 10,000,000 bytes |

Oversized publications are blocked for repair, while deletion batches use incomplete markers for replay. These are implementation limits, not a promise that all remote requests below them succeed.

Transient failures retry from five seconds to one hour. Mapping/role/document-ID/publication-limit failures retain `blocked_reason` and stop timed retries. A new mutation reactivates blocked update events. Delivery holds one database connection during network calls. Logs use controlled categories, event IDs, and attempt counts.

## Inspection and repair

Inspect the durable queue:

```sql
SELECT kind, operation, blocked_reason, count(*), min(created_at), max(attempts)
FROM replication_outbox
GROUP BY kind, operation, blocked_reason;
```

After repairing the specific destination, role, or publication size, requeue a reviewed event. In psql, set `event_id` to its UUID:

```sql
UPDATE replication_outbox
SET blocked_reason = NULL, attempts = 0, next_attempt_at = now()
WHERE id = :'event_id'::uuid AND blocked_reason IS NOT NULL;
```

The worker selects unblocked due events. Keep generation markers intact: restoring an older database/sequence can produce generations the remote marker rejects. External writes to managed fields are not detected by stored fingerprints, and unknown remote children are outside deletion scope.

Tests use fake transports/Firestore to exercise rollback, fencing, retries, mappings, and unknown-document preservation. They do not validate live credentials, IAM, or remote service behavior.
