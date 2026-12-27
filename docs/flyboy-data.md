# Historical Flyboy data

The original `flyboy_backup.sql` is a MariaDB dump completed on
October 24, 2021. It holds a single table named `roids`. The original
backup is kept outside this repository.

## What is in the backup?

| Measurement | Count |
| --- | ---: |
| Asteroids | 54,508 |
| Sectors | 1,121 |
| Asteroids with recorded ore | 53,382 |
| Asteroids without recorded ore | 1,126 |
| Duplicate asteroid keys | 0 |
| Ore types | 14 |

The primary key is the pair `sector` and `objectId`. Object IDs are not
unique across sectors. The backup has no scan timestamps or contributor
names. Do not invent these values or assume the old object IDs still match
the current game.

| Ore | Asteroids with a recorded percentage |
| --- | ---: |
| Aquean | 15,262 |
| Silicate | 16,107 |
| Carbonic | 19,916 |
| Ferric | 23,217 |
| Ishik | 4,420 |
| VanAzek | 5,751 |
| Xithricite | 494 |
| Lanthanic | 695 |
| Denic | 657 |
| Pyronic | 75 |
| Apicene | 228 |
| Pentric | 78 |
| Heliocene | 168 |
| Sammic | 2 |

A record may contain more than one ore. All recorded percentages fit
within 0 to 100. Many records do not add up to 100 percent, and some
contain no percentages at all. The cause is not known. Missing data
must remain missing rather than being changed to zero. Do not scale
the percentages to total 100 or discard incomplete records.

## Conversion result

The offline tool in `tools/flyboy-import/` converts the backup to a
separate SQLite file, retaining its table layout. The copy passed
SQLite's integrity check. Every field of every row was compared with
the original dump; all 54,508 rows matched. The copy is about 2.7 MiB.

The staging copy is for inspection and offline import, not direct use by
the server. Loading the staging file into a test Skynet database produced
54,508 asteroid records and 87,070 recorded ore values. Historical data
is credited to ITO and the original contributors. Version 6 treats the
imported data as ordinary public records, not a separate historical dataset.
The game-session scan RPC can update those records as asteroid contents change. The
database worker and desktop client search the public records without
regard to their source.
