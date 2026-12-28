#!/usr/bin/env bash
# Pushes a vector and a raster dataset through a running install and fetches a
# raster tile, all through the frontend edge. The kind install test runs
# it; it also works against any install reachable at $1.
#
#   ingest-smoke.sh http://127.0.0.1:8080 <admin-user> <admin-password> [prior-log]
#
# Use - to read the password on stdin. A prior log selects a read-only check
# of the original files after an upgrade or restore, without uploading copies.
#
# Exercises what a render cannot: the api and worker handing an upload over
# through /app/staging, the worker writing under a read-only root, and titiler
# reading the result through the api's tile proxy.
set -euo pipefail

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
  echo "usage: ingest-smoke.sh <url> <user> <password|-> [prior-log]" >&2
  exit 2
fi
base=$1
user=$2
password=$3
if [ "$password" = - ]; then
  # read returns failure at EOF even when it captured an unterminated line.
  if ! IFS= read -r password && [ -z "$password" ]; then
    echo "password required on stdin" >&2
    exit 2
  fi
fi
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A stalled HTTP request must not wait for the entire CI job to time out.
request() { curl --max-time 30 "$@"; }

token=$(printf '%s' "$password" | request -sSf -X POST "$base/api/auth/login" \
  --data-urlencode "username=$user" --data-urlencode password@- | jq -er .access_token)
printf 'Authorization: Bearer %s\n' "$token" > "$work/auth"
auth="@$work/auth"

# Prints the dataset id once the worker has ingested the file.
ingest() {
  local file=$1 job status dataset result
  # Bash clears errexit inside command substitutions. Check each request
  # here so a failed upload or preview never starts a later step.
  if ! job=$(request -sSf -X POST "$base/api/ingest/upload" -H "$auth" -F "file=@$file" | jq -er '.job_id | strings') ||
      [[ ! $job =~ ^[a-zA-Z0-9_-]+$ ]]; then
    echo "upload of $file did not return a job id" >&2
    return 1
  fi
  request -sSf -X POST "$base/api/ingest/preview/$job" -H "$auth" > /dev/null || return 1
  request -sSf -X POST "$base/api/ingest/commit/$job" -H "$auth" \
    -H 'Content-Type: application/json' -d "{\"title\": \"smoke $(basename "$file")\"}" > /dev/null || return 1
  for _ in $(seq 1 60); do
    if ! result=$(request -sSf "$base/api/jobs/$job" -H "$auth") ||
        ! status=$(jq -er '.status | strings' <<< "$result") ||
        [[ ! $status =~ ^[a-zA-Z0-9_-]+$ ]]; then
      echo "could not read the status of ingest job $job" >&2
      return 1
    fi
    case "$status" in
      complete)
        if ! dataset=$(jq -er '.dataset_id | strings' <<< "$result") ||
            [[ ! $dataset =~ ^[a-zA-Z0-9_-]+$ ]]; then
          echo "completed ingest job $job did not return a dataset id" >&2
          return 1
        fi
        echo "$dataset"; return 0 ;;
      failed)
        echo "ingest of $file failed:" >&2
        printf '%s\n' "$result" >&2
        return 1
        ;;
    esac
    sleep 3
  done
  echo "ingest of $file did not finish after 60 polls (last status: $status)" >&2
  return 1
}

if [ "$#" -eq 4 ]; then
  prior_log=$4
  listed=$(request -sSf -H "$auth" "$base/api/datasets/" | jq -r '.datasets[].id')
  prior_id() {
    local id
    id=$(sed -n "s/^$1 dataset \([a-zA-Z0-9_-]*\) ingested$/\1/p" "$prior_log")
    if [[ ! $id =~ ^[a-zA-Z0-9_-]+$ ]] || ! grep -Fxq -- "$id" <<<"$listed"; then
      echo "missing or ambiguous original $1 dataset in the log or catalog" >&2
      return 1
    fi
    echo "$id"
  }
  vector_id=$(prior_id vector)
  raster_id=$(prior_id raster)
  echo "datasets ingested before the upgrade still list after it"
else
  vector="$work/smoke.geojson"
  cat > "$vector" <<'EOF'
{"type": "FeatureCollection", "features": [
  {"type": "Feature", "properties": {"name": "a"}, "geometry": {"type": "Point", "coordinates": [-74.0, 40.72]}},
  {"type": "Feature", "properties": {"name": "b"}, "geometry": {"type": "Point", "coordinates": [-73.98, 40.74]}}
]}
EOF

  vector_id=$(ingest "$vector")
  echo "vector dataset $vector_id ingested"

  raster_id=$(ingest "$here/smoke.tif")
  echo "raster dataset $raster_id ingested"
fi

if ! request -sSf -H "$auth" "$base/api/collections/$vector_id/items?limit=2" |
  jq -e '([.features[].properties.name] | sort) == ["a","b"]' >/dev/null; then
  echo "vector dataset $vector_id did not serve both smoke features" >&2
  exit 1
fi
echo "vector features served through the edge"

# smoke.tif covers lower Manhattan; tile 12/1205/1539 lies inside it.
tile="$work/tile"
code=$(request -sS -o "$tile" -w '%{http_code}' -H "$auth" \
  "$base/raster-tiles/$raster_id/tiles/12/1205/1539.png")
if [ "$code" != 200 ] || [ "$(head -c 4 "$tile" | tail -c 3)" != PNG ]; then
  echo "raster tile returned HTTP $code, not a PNG" >&2
  exit 1
fi
echo "raster tile served through the edge ($(wc -c < "$tile") bytes)"
