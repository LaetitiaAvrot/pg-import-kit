#!/usr/bin/env bash
# Runs INSIDE the container (started by psql.cmd). Opens a psql prompt.
# Optional argument: the database name.
export PGUSER=postgres
db="${1:-}"

if [ -z "$db" ]; then
  # Prefer the database configured in .env, else the first non-system database
  if psql -X -d postgres -Atq -c "select 1 from pg_database where datname = \$\$${DB_NAME:-imported}\$\$" | grep -q 1; then
    db="${DB_NAME:-imported}"
  else
    db=$(psql -X -d postgres -Atq <<'SQL'
select pg_database.datname

from pg_database

where not pg_database.datistemplate
  and pg_database.datname <> 'postgres'

order by pg_database.datname

limit 1;
SQL
)
  fi
  db="${db:-postgres}"
fi

echo "Connected to database: $db"
echo "Handy: \\dt lists tables, \\d tablename describes one, \\l lists databases, \\q quits."
exec psql -U postgres -d "$db"
