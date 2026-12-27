# Flyboy database conversion

This tool converts the original Flyboy MariaDB backup into a new SQLite
file. It is an offline step for inspecting and checking the old data before
we add asteroid searches to Skynet. It does not need a MariaDB server or
a running Skynet server.

## Convert the backup

From the Skynet repository root, with the server's Perl dependencies
installed:

```sh
perl tools/flyboy-import/import-flyboy /path/to/flyboy_backup.sql flyboy-staging.sqlite3
```

Use the SQL backup from the original Flyboy repository. The output must be
a new file. The tool will not overwrite an existing file or modify the
backup. Do not use your live Skynet database as the output.

The tool reads the old asteroid records rather than running SQL from the
backup. It keeps the legacy `roids` table and column names, including
`Sammic` as text. NULL values stay NULL. It checks the column order,
asteroid keys, ore values, duplicate records, row count and SQLite
integrity. If conversion fails, it removes the incomplete output.

The original backup produced:

```text
Asteroids: 54508
Sectors: 1121
Asteroids without ore data: 1126
```

You can inspect the copy with the SQLite command-line tool:

```sh
sqlite3 -readonly flyboy-staging.sqlite3
```

For example:

```sql
SELECT sector, objectId, Xithricite
FROM roids
WHERE Xithricite >= 80
ORDER BY Xithricite DESC
LIMIT 20;
```

Keep the original backup. This copy is **not** a Skynet database and
cannot be opened directly by the Skynet server.

## Load the staging file into Skynet

Stop the server and back up your Skynet database first. From the repository
root:

```sh
perl bin/skynet-db-worker --database skynet.sqlite3 --import-flyboy flyboy-staging.sqlite3
```

Use the same database path you normally use for the server. This loads the
data into the ordinary public asteroid records and refuses to overwrite
any existing public records. If you already imported the backup in schema
version 5, just restart Skynet; the migration preserves it automatically.
Do not run the import again. Open the Asteroids tab to search. Keep both
the original SQL backup and staging copy.

## Tests

From the repository root:

```sh
prove -lv tools/flyboy-import/t
```

These tests use a small made-up backup with the same format. They do not
require the original data.
