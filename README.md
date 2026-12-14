# pg-import-kit

Load a PostgreSQL dump (`pg_dump` or `pg_dumpall`) into a throwaway Postgres running in Docker, on Windows, with no Postgres knowledge needed.

It uses the official [postgres](https://hub.docker.com/_/postgres) image and takes care of the usual pain: roles that do not exist, encoding surprises, and unreadable error floods.

## What it handles

- **pg_dumpall** files: run as is, harmless "already exists" errors are ignored.
- **pg_dump** files (no roles inside): finds every role used by owners, `GRANT`, `REVOKE` and default privileges, creates them first. Any role still missing is read from the errors, created, and the import runs again (up to 3 times).
- UTF-16 and BOM files (typical of a PowerShell `>` redirect), gzip, Windows line endings, custom format (`-Fc`) and tar dumps.
- Truncated files (warns when the file does not end with `dump complete`).
- A plain-English report at the end: errors grouped and counted, with tips (missing extension, encoding, tablespace, locale...).

## Use it

1. Install [Docker Desktop](https://www.docker.com/products/docker-desktop/) and start it.
2. Get the kit: click the green **Code** button on this page, then **Download ZIP**, and unzip it anywhere (or `git clone` it).
3. Open the unzipped `pg-import-kit` folder. It looks like this:

   ```
   pg-import-kit/
     dump/          <- the folder for your file, it is already here
     import.cmd     <- the one you double-click
     psql.cmd
     reset.cmd
     ...
   ```

4. Copy your `.sql` file into that `dump` folder (only one file in it).
5. Double-click `import.cmd`.
6. Double-click `psql.cmd` for a SQL prompt, or connect from DBeaver or pgAdmin: host `localhost`, port `5433`, user `postgres`, password `postgres`.

`reset.cmd` deletes the database. Running `import.cmd` again always starts from an empty database.

## Settings

Edit `.env`:

| Variable | Default | Meaning |
| --- | --- | --- |
| `PG_VERSION` | `latest` | Image tag. Use 18 or higher. |
| `POSTGRES_PASSWORD` | `postgres` | Password of the `postgres` user (first start only) |
| `PG_PORT` | `5433` | Port on your PC |
| `DB_NAME` | `imported` | Database to import into (plain `pg_dump` only) |
| `NO_OWNER` | `0` | `1` ignores owners and permissions in the dump |

## Good to know

- Dumps often contain sensitive data. The `dump` folder is git-ignored on purpose.
- The official image only ships the standard contrib extensions. For PostGIS, pgvector and others, change `image:` in `docker-compose.yml`. See `TROUBLESHOOTING.txt`.
- The scripts run inside the container (`kit/`), so the only requirement on your PC is Docker.

## Troubleshooting

See [TROUBLESHOOTING.txt](TROUBLESHOOTING.txt).

## License

MIT
