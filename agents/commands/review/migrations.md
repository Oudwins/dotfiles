## Errors

- **Expand, migrate, contract.** Ship a schema change over separate deploys: add the new shape and write to both old and new; make readers accept both; backfill; remove the old shape in a later PR.
- **Add constraints wherever you can.** Use `NOT NULL`, unique and foreign-key constraints instead of relying on application code to keep data valid.
- **Create indexes concurrently.** Indexes on existing tables use `CREATE INDEX CONCURRENTLY` outside a transaction; a plain `CREATE INDEX` blocks writes to the table until the build finishes.
- **Add constraints as `NOT VALID`, then validate.** Foreign keys and check constraints on existing tables are added `NOT VALID` and validated in a separate migration. `SET NOT NULL` goes through a validated `CHECK (col IS NOT NULL)` first. Otherwise every row is checked while writes are blocked.
- **Set a lock timeout on DDL.** Migrations set a short `lock_timeout` and retry, so a DDL statement waiting behind a long transaction can't queue every query on the table behind it.
- **Backfill in batches, outside the schema change.** Data backfills run in their own migration or job, in throttled batches, not in the transaction that alters the table.
