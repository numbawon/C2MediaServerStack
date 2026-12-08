#!/usr/bin/env bash
# The way back. Puts one app's data, or one database, back from a backup.
#
#   ./scripts/restore.sh list                      # local backups, newest last
#   ./scripts/restore.sh list <backup>             # what one backup holds
#   ./scripts/restore.sh app <name>                # show the plan
#   ./scripts/restore.sh app <name> --apply        # restore it in place
#   ./scripts/restore.sh app <name> --to <dir>     # unpack elsewhere to look
#   ./scripts/restore.sh db <name> [--apply]       # load a database dump
#   ./scripts/restore.sh offsite list              # off-site snapshots
#   ./scripts/restore.sh offsite fetch <path> <dir>
#
# Add --from <backup> to use something other than the newest local backup
# (a folder name under COMMON_BACKUP_LOCAL, or any folder path).
#
# Nothing is changed without --apply, which also asks you to type the name.
# Whatever is about to be replaced is saved first under .pre-restore/, so a
# wrong restore can itself be undone. Stop the app before restoring it:
# unpacking under a running app corrupts what you just restored.
set -euo pipefail

# Relative paths on the command line are relative to where you ran this.
CALLER="$(pwd)"
from_caller() { (cd "$CALLER" && realpath -m -- "$1"); }

cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="$(pwd)"
if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi
BACKUPS="${COMMON_BACKUP_LOCAL:-/mnt/Storage/.backups/local}"
STAMP="$(date +%Y-%m-%d_%H%M%S)"

die() { echo "$*" >&2; exit 1; }
usage() { sed -n '4,13p' "$REPO/scripts/restore.sh" | sed 's/^# \{0,1\}//'; exit 64; }

FROM="" TO="" APPLY=false
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --from) FROM="${2:?--from needs a value}"; shift 2 ;;
    --to) TO="${2:?--to needs a folder}"; shift 2 ;;
    --apply) APPLY=true; shift ;;
    -h|--help) usage ;;
    -*) usage ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"

[ -z "$TO" ] || TO=$(from_caller "$TO")
# --from is a folder only if one is there; otherwise it names a backup or snapshot.
if [ -n "$FROM" ] && [ -d "$(from_caller "$FROM")" ]; then FROM=$(from_caller "$FROM"); fi

backup_dir() {
  local d="$FROM"
  if [ -z "$d" ]; then
    d=$(find "$BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort | tail -1)
  elif [ ! -d "$d" ]; then
    d="$BACKUPS/$d"
  fi
  [ -n "$d" ] && [ -d "$d" ] || die "No such backup: ${FROM:-nothing in $BACKUPS}"
  (cd "$d" && pwd)
}

confirm() {
  local word="$1" answer
  read -rp "Type '$word' to restore: " answer
  [ "$answer" = "$word" ] || die "Aborted, nothing changed."
}

# Running containers that can WRITE to this volume or folder, or below it.
# Read-only mounts cannot corrupt a restore, so they do not block one.
users_of() {
  local kind="$1" target="$2" ids
  ids=$(docker ps -q)
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086
  docker inspect $ids --format '{{$n := .Name}}{{range .Mounts}}{{$n}}|{{.Type}}|{{.Name}}|{{.Source}}|{{.RW}}{{println}}{{end}}' |
    awk -F'|' -v kind="$kind" -v t="$target" '
      $5 == "true" && ((kind == "volume" && $2 == "volume" && $3 == t) ||
      (kind == "dir" && $2 == "bind" && ($4 == t || index($4, t "/") == 1))) { sub("^/", "", $1); print $1 }' |
    sort -u
}

restore_app() {
  local name="$1" dir archive kind target users aside
  dir=$(backup_dir)
  archive="$dir/$name.tar.gz"
  [ -f "$archive" ] || die "No $name.tar.gz in $dir (try: $0 list $(basename "$dir"))"

  case "$name" in
    media-appdata-*) kind=dir; target="${COMMON_APPDATA:?COMMON_APPDATA not set}/${name#media-appdata-}" ;;
    *)
      if [ -d "$REPO/.appdata/$name" ]; then
        kind=dir; target="$REPO/.appdata/$name"
      elif docker volume inspect "$name" >/dev/null 2>&1; then
        kind=volume; target="$name"
      elif [[ "$name" == *_data || "$name" == *_acme ]]; then
        kind=volume; target="$name"
      else
        kind=dir; target="$REPO/.appdata/$name"
      fi ;;
  esac

  gzip -t "$archive" || die "$archive is damaged, pick another backup with --from"

  if [ -n "$TO" ]; then
    mkdir -p "$TO"
    [ -z "$(ls -A "$TO")" ] || die "$TO is not empty"
    TO=$(cd "$TO" && pwd)
    docker run --rm -v "$archive:/in.tar.gz:ro" -v "$TO:/out" alpine \
      sh -c 'apk add --no-cache tar >/dev/null && tar -xzpf /in.tar.gz -C /out'
    echo "Unpacked $name into $TO (files keep their original owners)."
    return
  fi

  users=$(users_of "$kind" "$target")
  echo "backup : $archive"
  echo "target : $kind $target"
  echo "in use : ${users:-nothing}" | tr '\n' ' '
  echo
  if ! $APPLY; then
    echo "Plan only. Add --apply to restore. Caches the backup leaves out are rebuilt by the app."
    return
  fi
  if [ -n "$users" ]; then
    echo "Stop these first:" >&2
    echo "  swarm service:  docker service scale <service>=0   (and back to 1 after)" >&2
    echo "  standalone:     docker stop <container>" >&2
    exit 1
  fi
  confirm "$name"

  case "$kind" in
    dir)
      # Saved on the same filesystem as the original, so this is a rename.
      if [[ "$name" == media-appdata-* ]]; then
        aside="$(dirname "$COMMON_APPDATA")/.pre-restore"
      else
        aside="$REPO/.pre-restore"
      fi
      mkdir -p "$aside" "$(dirname "$target")"
      if [ -e "$target" ]; then
        mv "$target" "$aside/$name-$STAMP"
        echo "previous copy saved: $aside/$name-$STAMP"
      fi
      mkdir "$target"
      docker run --rm -v "$archive:/in.tar.gz:ro" -v "$target:/out" alpine \
        sh -c 'apk add --no-cache tar >/dev/null && tar -xzpf /in.tar.gz -C /out'
      ;;
    volume)
      mkdir -p "$REPO/.pre-restore"
      if docker volume inspect "$target" >/dev/null 2>&1; then
        docker run --rm -v "$target:/v:ro" -v "$REPO/.pre-restore:/save" alpine \
          sh -c "apk add --no-cache tar >/dev/null && tar -czpf /save/$name-$STAMP.tar.gz -C /v ."
        echo "previous copy saved: $REPO/.pre-restore/$name-$STAMP.tar.gz"
      fi
      docker run --rm -v "$archive:/in.tar.gz:ro" -v "$target:/v" alpine \
        sh -c 'apk add --no-cache tar >/dev/null && find /v -mindepth 1 -delete && tar -xzpf /in.tar.gz -C /v'
      ;;
  esac
  echo "Restored $name. Start the app again and check it."
}

restore_db() {
  local name="$1" dir dump filter container user db others save
  dir=$(backup_dir)
  dump="$dir/$name.sql.gz"
  [ -f "$dump" ] || die "No $name.sql.gz in $dir"
  case "$name" in
    authentik) filter=mediastack_postgres. ;;
    audiomuse) filter=audiomuse-postgres ;;
    *) filter="mediastack_${name}-postgres." ;;
  esac
  # RESTORE_DB_CONTAINER points this at a different server, e.g. a scratch one.
  container="${RESTORE_DB_CONTAINER:-$(docker ps --filter "name=$filter" --format '{{.Names}}' | head -1)}"
  [ -n "$container" ] || die "Database container for $name is not running on this node"
  gzip -t "$dump" || die "$dump is damaged, pick another backup with --from"
  user=$(docker exec "$container" printenv POSTGRES_USER)
  db=$(docker exec "$container" printenv POSTGRES_DB)
  others=$(docker exec "$container" psql -U "$user" -d "$db" -tAc \
    "select count(*) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and backend_type = 'client backend'")

  echo "dump     : $dump"
  echo "database : $db on $container"
  echo "sessions : $others app connection(s) open"
  if ! $APPLY; then
    echo "Plan only. Stop the app (not its database), then add --apply."
    return
  fi
  [ "$others" = 0 ] || die "Stop the app that uses this database first (docker service scale <service>=0)."
  confirm "$name"

  mkdir -p .pre-restore
  save=".pre-restore/$name-$STAMP.sql.gz"
  docker exec "$container" pg_dump -U "$user" -d "$db" --clean --if-exists | gzip -c > "$save"
  gzip -t "$save"
  echo "previous database saved: $REPO/$save"

  # The dump drops what it recreates, so some DROPs fail harmlessly on the
  # way. Errors are shown rather than fatal.
  gzip -dc "$dump" | docker exec -i "$container" psql -q -U "$user" -d "$db" >/dev/null
  echo "Loaded. Read any ERROR lines above, then start the app and check it."
}

offsite() {
  [ -f secrets/restic.env ] || die "Missing secrets/restic.env"
  set -a
  . secrets/restic.env
  set +a
  local run=(docker run --rm -e RESTIC_REPOSITORY -e RESTIC_PASSWORD -e B2_ACCOUNT_ID -e B2_ACCOUNT_KEY)
  case "${1:-}" in
    list) "${run[@]}" restic/restic snapshots --compact ;;
    fetch)
      [ $# -eq 3 ] || usage
      set -- "$1" "$2" "$(from_caller "$3")"
      mkdir -p "$3"
      [ -z "$(ls -A "$3")" ] || die "$3 is not empty"
      "${run[@]}" -v "$(cd "$3" && pwd):/out" restic/restic restore "${FROM:-latest}" --include "$2" --target /out
      echo "Fetched into $3. Nothing live was touched."
      ;;
    *) usage ;;
  esac
}

case "${1:-}" in
  list)
    if [ -n "${2:-}" ]; then
      FROM="$2"
      find "$(backup_dir)" -maxdepth 1 -type f -printf '%f\n' | sed 's/\.tar\.gz$//' | sort
    else
      find "$BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '20*' -printf '%f\n' | sort
    fi ;;
  app) [ $# -eq 2 ] || usage; restore_app "$2" ;;
  db) [ $# -eq 2 ] || usage; restore_db "$2" ;;
  offsite) shift; offsite "$@" ;;
  *) usage ;;
esac
