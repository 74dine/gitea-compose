#!/usr/bin/env bash
set -euo pipefail

compose=(docker compose)
restore_services=()

restore() {
    local result=$?
    trap - EXIT

    if ((${#restore_services[@]})); then
        if ! "${compose[@]}" start "${restore_services[@]}"; then
            echo "Failed to restart services; check their status." >&2
            result=1
        fi
    fi

    exit "$result"
}

# Require both services to be running so metadata can be captured.
running=$("${compose[@]}" ps --status running --services)

for service in server db; do
    if ! grep -qx "$service" <<< "$running"; then
        echo "Required service is not running: $service" >&2
        exit 1
    fi
done

version_output=$("${compose[@]}" exec -T server gitea --version)
version=$(sed -nE 's/^[Gg]itea version ([^ ]+).*/\1/p' <<< "$version_output")

if [[ ! "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
    echo "Could not identify Gitea version: $version_output" >&2
    exit 1
fi

server_id=$("${compose[@]}" ps -q server)
db_id=$("${compose[@]}" ps -q db)

gitea_image=$(docker inspect \
    --format '{{.Config.Image}} ({{.Image}})' "$server_id")
mysql_image=$(docker inspect \
    --format '{{.Config.Image}} ({{.Image}})' "$db_id")

# Restore only services that were running before this backup.
for service in db server runner; do
    if grep -qx "$service" <<< "$running"; then
        restore_services+=("$service")
    fi
done

trap restore EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Stop writers first, then the database. Allow a clean shutdown.
if grep -qx runner <<< "$running"; then
    "${compose[@]}" stop --timeout 120 runner
fi
"${compose[@]}" stop --timeout 120 server
"${compose[@]}" stop --timeout 120 db

# Refuse to archive if the database did not shut down cleanly.
if [[ $(docker inspect --format '{{.State.ExitCode}}' "$db_id") != 0 ]]; then
    echo "MySQL did not stop cleanly; backup aborted." >&2
    exit 1
fi

archive_date=$(date -u +%Y-%m-%dT%H%M%SZ)

"${compose[@]}" --profile backup run --rm -T --no-deps \
    -e "BACKUP_VERSION=$version" \
    -e "BACKUP_DATE=$archive_date" \
    -e "GITEA_IMAGE=$gitea_image" \
    -e "MYSQL_IMAGE=$mysql_image" \
    backup
