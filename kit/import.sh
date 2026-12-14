#!/usr/bin/env bash
# Runs INSIDE the postgres container (started by import.cmd).
# Imports the dump found in /dump, creates missing roles, explains errors.
set -u

export PGUSER=postgres
export PGOPTIONS='-c client_min_messages=warning'
DB_NAME="${DB_NAME:-imported}"
NO_OWNER="${NO_OWNER:-0}"
PG_PORT="${PG_PORT:-5433}"
WORK=/tmp/work
LOG=/logs/import.log
SQL="$WORK/dump.sql"

say() { printf '\n=== %s\n' "$*"; }
die() { printf '\nSTOP: %s\n' "$*"; exit 1; }

mkdir -p "$WORK" /logs
rm -f "$WORK"/*.sql "$WORK"/roles.pl

# Prints only the SQL statements, skipping the rows inside COPY blocks
strip_data() {
  awk '
    incopy { if ($0 == "\\.") incopy = 0; next }
    /^COPY .* FROM stdin;/ { incopy = 1; next }
    { print }
  '
}

# Prints everything except owner and permission statements (data is kept as is)
drop_owners() {
  awk '
    incopy { print; if ($0 == "\\.") incopy = 0; next }
    /^COPY .* FROM stdin;/ { print; incopy = 1; next }
    /^ALTER .* OWNER TO / { next }
    /^(GRANT|REVOKE) / { next }
    /^ALTER DEFAULT PRIVILEGES / { next }
    { print }
  '
}

cat > "$WORK/roles.pl" <<'PERL'
# Reads SQL statements on stdin, prints every role name they mention (one per line)
my $id = qr/"(?:[^"]|"")+"|[A-Za-z_][A-Za-z0-9_\$]*/;
my %seen;
while (<STDIN>) {
  my @roles;
  if (/^ALTER .*? OWNER TO ($id);\s*$/) { push @roles, $1; }
  if (/^ALTER DEFAULT PRIVILEGES FOR (?:ROLE|USER) ($id)/) { push @roles, $1; }
  if (/^(?:GRANT|ALTER DEFAULT PRIVILEGES) .* TO (.+?)(?: WITH .*| GRANTED BY .*)?;\s*$/) {
    push @roles, split(/\s*,\s*/, $1);
  }
  if (/^(?:REVOKE|ALTER DEFAULT PRIVILEGES) .* FROM (.+?)(?: GRANTED BY .*| CASCADE| RESTRICT)*;\s*$/) {
    push @roles, split(/\s*,\s*/, $1);
  }
  for my $role (@roles) {
    $role =~ s/^\s+|\s+$//g;
    next if $role =~ /^(?:public|current_user|session_user|current_role|)$/i;
    $seen{$role} = 1;
  }
}
print "$_\n" for sort keys %seen;
PERL

db_total_size() {
  psql -X -Atq -d postgres <<'SQL'
select pg_size_pretty(sum(pg_database_size(pg_database.datname)))

from pg_database;
SQL
}

list_dbs() {
  psql -X -Atq -d postgres <<'SQL'
select pg_database.datname

from pg_database

where not pg_database.datistemplate

order by pg_database.datname;
SQL
}

############################################################
say "1/6 Looking for your dump in the dump folder"
shopt -s nullglob
files=(/dump/*.sql /dump/*.gz /dump/*.dump /dump/*.backup /dump/*.tar)
[ ${#files[@]} -eq 0 ] && die "No dump file found. Copy your .sql file into the 'dump' folder, then run import.cmd again."
if [ ${#files[@]} -gt 1 ]; then
  echo "Found several files:"
  printf '  %s\n' "${files[@]##*/}"
  die "Keep only one file in the 'dump' folder, then run import.cmd again."
fi
SRC="${files[0]}"
echo "Using: ${SRC##*/} ($(du -h "$SRC" | cut -f1))"

############################################################
say "2/6 Preparing the file"
hex=$(od -An -tx1 -N5 "$SRC" | tr -d ' \n')
tar_magic=$(dd if="$SRC" bs=1 skip=257 count=5 2>/dev/null)
if [ "$tar_magic" = "ustar" ]; then
  echo "tar format dump, converting to SQL"
  pg_restore -f "$SQL" "$SRC" || die "pg_restore could not read the file."
else
  case "$hex" in
    1f8b*)
      echo "gzip file, unpacking"
      gzip -dc "$SRC" > "$SQL" || die "Could not unpack the gzip file."
      ;;
    fffe*|feff*)
      echo "UTF-16 text (typical of a PowerShell redirect), converting to UTF-8"
      iconv -f UTF-16 -t UTF-8 "$SRC" > "$SQL" || die "Could not convert the UTF-16 file."
      ;;
    efbbbf*)
      echo "UTF-8 with a BOM, removing the BOM"
      tail -c +4 "$SRC" > "$SQL"
      ;;
    5047444d50)
      echo "custom format dump (pg_dump -Fc), converting to SQL"
      pg_restore -f "$SQL" "$SRC" || die "pg_restore could not read the file."
      ;;
    *)
      ln -s "$SRC" "$SQL"
      ;;
  esac
fi
[ -s "$SQL" ] || die "The dump file is empty."

if head -c 20000 "$SQL" | grep -q $'\r'; then
  echo "Windows line endings found, converting"
  tr -d '\r' < "$SQL" > "$WORK/lf.sql" && mv "$WORK/lf.sql" "$SQL"
fi

head -c 5000 "$SQL" | grep -E '^-- Dumped (from database|by pg_dump) version' | sed 's/^-- /Source: /'
if ! tail -c 3000 "$SQL" | grep -q 'dump complete'; then
  echo "WARNING: the file does not end with 'dump complete'. It may be cut short (interrupted export or partial copy)."
fi

if [ "$NO_OWNER" = 1 ]; then
  echo "NO_OWNER=1: removing OWNER TO, GRANT and REVOKE statements"
  drop_owners < "$SQL" > "$WORK/noowner.sql" && mv "$WORK/noowner.sql" "$SQL"
fi

############################################################
say "3/6 Checking what kind of dump this is"
if head -c 2000 "$SQL" | grep -q 'PostgreSQL database cluster dump'; then
  KIND=cluster
  echo "pg_dumpall dump: roles and databases are inside the file."
elif head -c 10000000 "$SQL" | grep -q '^CREATE DATABASE '; then
  KIND=self
  echo "pg_dump with -C: the file creates its own database, but roles are NOT inside."
else
  KIND=single
  echo "Plain pg_dump: roles are NOT inside the file. Importing into database '$DB_NAME'."
fi

############################################################
say "4/6 Creating the roles the dump refers to"
if [ "$KIND" = cluster ]; then
  echo "Not needed, the dump creates its own roles."
elif [ "$NO_OWNER" = 1 ]; then
  echo "Skipped, NO_OWNER=1."
else
  found=0
  while IFS= read -r role; do
    [ -z "$role" ] && continue
    found=1
    if psql -X -q -d postgres -c "create role $role login" 2>/dev/null; then
      echo "  created role $role"
    else
      echo "  role $role already exists"
    fi
  done < <(strip_data < "$SQL" | grep -E '^(ALTER|GRANT|REVOKE) ' | perl "$WORK/roles.pl")
  [ "$found" = 0 ] && echo "No roles referenced."
fi

############################################################
reset_targets() {
  case "$KIND" in
    single)
      psql -X -q -d postgres -c "drop database if exists \"$DB_NAME\" with (force)"
      psql -X -q -d postgres -c "create database \"$DB_NAME\"" || die "Could not create database $DB_NAME."
      ;;
    *)
      grep -E '^CREATE DATABASE ' "$SQL" | awk '{print $3}' | sed 's/;$//' | while IFS= read -r name; do
        case "$name" in postgres|template0|template1) continue ;; esac
        psql -X -q -d postgres -c "drop database if exists $name with (force)"
      done
      ;;
  esac
}

run_import() {
  local target=postgres start=$SECONDS last=$SECONDS pid
  [ "$KIND" = single ] && target="$DB_NAME"
  psql -X -q -d "$target" -v ON_ERROR_STOP=0 -f "$SQL" > "$LOG" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    if [ $((SECONDS - last)) -ge 10 ] && kill -0 "$pid" 2>/dev/null; then
      last=$SECONDS
      echo "  still working: $((SECONDS - start))s elapsed, databases total $(db_total_size)"
    fi
  done
  wait "$pid"
}

say "5/6 Importing (a big file can take many minutes, this is normal)"
for round in 1 2 3; do
  reset_targets
  run_import
  [ "$KIND" = cluster ] && break
  missing=$(grep -oE 'role "[^"]+" does not exist' "$LOG" | sed -E 's/^role "(.*)" does not exist$/\1/' | sort -u)
  [ -z "$missing" ] && break
  [ "$round" -eq 3 ] && break
  echo "Some roles did not exist yet. Creating them and starting over (attempt $((round + 1)) of 3)"
  while IFS= read -r role; do
    psql -X -q -d postgres -c "create role \"$role\" login" 2>/dev/null && echo "  created role $role"
  done <<< "$missing"
done

############################################################
say "6/6 Report"
HARMLESS='role "postgres" already exists|database "(postgres|template0|template1)" already exists|schema "public" already exists|extension "plpgsql" already exists'
ALL=$(grep -E 'ERROR:|FATAL:' "$LOG" | sed -E 's/^psql:[^ ]*:[0-9]+: //')
REAL=$(printf '%s\n' "$ALL" | grep -vE "$HARMLESS" | grep -v '^$')
n_all=$(printf '%s\n' "$ALL" | grep -c .)
n_real=$(printf '%s\n' "$REAL" | grep -c .)

if [ "$n_real" -eq 0 ]; then
  echo "No errors ($((n_all - n_real)) harmless ones ignored). Clean import."
else
  echo "$n_real error(s), $((n_all - n_real)) harmless ones ignored. Most frequent first:"
  echo
  printf '%s\n' "$REAL" | sort | uniq -c | sort -rn | head -20
  echo
  echo "Full log: logs\\import.log (next to import.cmd)"

  tip() {
    if printf '%s\n' "$REAL" | grep -qE "$1"; then
      printf '\n  TIP: %s\n' "$2"
    fi
  }
  tip 'is not available|extension control file|type "(geometry|geography|vector|hstore|ltree|citext)" does not exist' \
      "The dump needs an extension that the plain postgres image does not ship (postgis, pgvector, pg_cron, timescaledb...). Names: $(grep -oE 'extension "[^"]+"' "$LOG" | sort -u | tr '\n' ' '). See TROUBLESHOOTING.txt, section 'Missing extension'."
  tip 'unrecognized configuration parameter' \
      "A SET line is unknown to this Postgres. Usually harmless."
  tip 'invalid byte sequence|invalid command|encoding' \
      "Encoding problem. See TROUBLESHOOTING.txt, section 'Encoding'."
  tip 'tablespace' \
      "The dump uses a tablespace folder that does not exist here. See TROUBLESHOOTING.txt, section 'Tablespaces'."
  tip 'invalid locale name|collation .* does not exist|locale provider' \
      "The dump asks for a locale this image does not have. See TROUBLESHOOTING.txt, section 'Locale'."
  tip 'language "[^"]+" does not exist|could not access file' \
      "A procedural language or library is missing (plpython3u, plperl...). Functions using it were not created."
  tip 'already exists' \
      "Duplicate objects come from the file itself, import.cmd always starts from an empty database."
  tip 'permission denied|must be superuser' \
      "Unexpected, the import runs as superuser. Send me logs\\import.log."
  tip 'syntax error' \
      "Part of the file could not be parsed. Check it was not cut short or edited by hand."
fi

echo
echo "Databases and their biggest tables:"
while IFS= read -r -u 3 db; do
  vacuumdb --analyze-only -q -d "$db" 2>/dev/null
  echo
  echo "--- database: $db"
  psql -X -q -d "$db" <<'SQL'
select
  pg_stat_user_tables.schemaname as schema_name,
  pg_stat_user_tables.relname as table_name,
  pg_stat_user_tables.n_live_tup as approx_rows,
  pg_size_pretty(pg_total_relation_size(pg_stat_user_tables.relid)) as total_size

from pg_stat_user_tables

order by pg_total_relation_size(pg_stat_user_tables.relid) desc

limit 10;
SQL
done 3< <(list_dbs)

echo
echo "DONE."
echo "  Open a SQL prompt:        double-click psql.cmd"
echo "  From DBeaver, pgAdmin...: host localhost, port $PG_PORT, user postgres, password ${POSTGRES_PASSWORD:-postgres}"
if [ "$KIND" = cluster ]; then
  echo "  Note: a pg_dumpall file can carry the password of the source server for the postgres user."
  echo "  If the password above is refused, see TROUBLESHOOTING.txt, section 'Password'."
fi
