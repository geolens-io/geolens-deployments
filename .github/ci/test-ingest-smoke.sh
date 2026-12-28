#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/before.log" <<'EOF'
vector dataset original-vector ingested
raster dataset original-raster ingested
EOF

# Losing a feature or tile must fail even when the catalog still lists
# both datasets.
cat > "$work/curl" <<'EOF'
#!/usr/bin/env bash
set -eu
step() {
  printf '%s\n' "$1" >> "$calls"
  if [ "$broken" = "$1" ]; then exit 22; fi
}
args=" $* "
[[ $args =~ [[:space:]]--max-time[[:space:]][1-9][0-9]*[[:space:]] ]] || {
  echo 'FAIL: request lacks a timeout' >&2
  exit 1
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) tile=$2; shift ;;
    */api/auth/login)
      cmp -s - <(printf '%s' "$expected")
      echo '{"access_token":"fixture"}'; exit 0 ;;
    */api/ingest/upload)
      step upload
      if [ "$broken" = missing-job ]; then echo '{}'
      elif [ "$broken" = invalid-job ]; then echo '{"job_id":true}'
      elif [[ $args == *smoke.geojson* ]]; then echo '{"job_id":"vector"}'
      else echo '{"job_id":"raster"}'; fi
      exit 0 ;;
    */api/ingest/preview/*) step preview; exit 0 ;;
    */api/ingest/commit/*) step commit; exit 0 ;;
    */api/jobs/*)
      step poll
      marker="$calls.pending-${1##*/}"
      if [ "$broken" = pending ] && [ ! -e "$marker" ]; then
        : > "$marker"
        echo '{"status":"running"}'
        exit 0
      fi
      case "$broken" in
        missing-status) echo '{}' ;;
        invalid-status) echo '{"status":"complete stray"}' ;;
        missing-dataset) echo '{"status":"complete"}' ;;
        invalid-dataset) echo '{"status":"complete","dataset_id":true}' ;;
        *) printf '{"status":"complete","dataset_id":"original-%s"}\n' "${1##*/}" ;;
      esac
      exit 0 ;;
    */api/datasets/)
      if [ "$broken" = catalog ]; then
        echo '{"datasets":[{"id":"original-vector"}]}'
      else
        echo '{"datasets":[{"id":"original-vector"},{"id":"original-raster"}]}'
      fi
      exit 0 ;;
    */api/collections/original-vector/items\?limit=2)
      if [ "$broken" = vector ]; then
        echo '{"features":[]}'
      else
        echo '{"features":[{"properties":{"name":"b"}},{"properties":{"name":"a"}}]}'
      fi
      exit 0 ;;
    */raster-tiles/original-raster/tiles/12/1205/1539.png)
      if [ "$broken" = raster ]; then echo missing > "$tile"; else printf '\211PNG' > "$tile"; fi
      echo 200; exit 0 ;;
  esac
  shift
done
exit 1
EOF
cat > "$work/sleep" <<'EOF'
#!/usr/bin/env bash
echo sleep >> "$calls"
EOF
chmod +x "$work/curl" "$work/sleep"
export calls="$work/calls"
export PATH="$work:$PATH"
export broken=none expected='  fixture\value  '
smoke=(bash "$here/ingest-smoke.sh" https://example.com operator)
printf '%s' "$expected" | "${smoke[@]}" - "$work/before.log" >/dev/null
"${smoke[@]}" "$expected" "$work/before.log" </dev/null >/dev/null
if "${smoke[@]}" - "$work/before.log" </dev/null >"$work/result" 2>&1; then
  echo 'empty stdin accepted' >&2
  exit 1
fi
grep -q 'password required on stdin' "$work/result"
echo 'PASS: password preserved without a trailing newline and as an argument'

for broken in none vector raster catalog duplicate; do
  export broken
  if [ "$broken" = duplicate ]; then echo 'vector dataset original-vector ingested' >>"$work/before.log"; fi
  code=0
  "${smoke[@]}" - "$work/before.log" <<<"$expected" >"$work/result" 2>&1 || code=$?
  case "$broken" in
    none) [ "$code" = 0 ]; grep -q 'vector features served' "$work/result"; grep -q 'raster tile served' "$work/result" ;;
    vector) [ "$code" != 0 ]; grep -q 'did not serve both smoke features' "$work/result" ;;
    raster) [ "$code" != 0 ]; grep -q 'not a PNG' "$work/result" ;;
    catalog) [ "$code" != 0 ]; grep -q 'missing or ambiguous original raster' "$work/result" ;;
    duplicate) [ "$code" != 0 ]; grep -q 'missing or ambiguous original vector' "$work/result" ;;
  esac
done
if [ -s "$calls" ]; then
  echo 'FAIL: a prior-log check attempted an ingest request' >&2
  exit 1
fi
echo 'PASS: catalog rows alone cannot hide a missing original feature or raster tile'

for broken in none pending upload missing-job invalid-job preview commit poll missing-status invalid-status missing-dataset invalid-dataset; do
  export broken
  : > "$calls"
  code=0
  printf '%s' "$expected" | "${smoke[@]}" - > "$work/result" 2>&1 || code=$?
  case "$broken" in
    none|pending)
      [ "$code" = 0 ]
      if [ "$broken" = pending ]; then
        grep -q sleep "$calls"
        waits='upload preview commit poll sleep poll'
        [ "$(paste -sd ' ' "$calls")" = "$waits $waits" ] || {
          echo 'FAIL: both jobs must wait for completion' >&2
          exit 1
        }
      fi
      grep -q 'vector dataset original-vector ingested' "$work/result"
      grep -q 'raster dataset original-raster ingested' "$work/result"
      continue ;;
    upload|missing-job|invalid-job) want=upload ;;
    preview) want='upload preview' ;;
    commit) want='upload preview commit' ;;
    poll|missing-status|invalid-status|missing-dataset|invalid-dataset) want='upload preview commit poll' ;;
  esac
  if [ "$code" = 0 ] || grep -q 'dataset .* ingested' "$work/result" ||
      [ "$(paste -sd ' ' "$calls")" != "$want" ]; then
    echo "FAIL: continued after $broken or skipped an earlier request" >&2
    exit 1
  fi
done
echo 'PASS: an unsuccessful ingest request stops before the next step'
