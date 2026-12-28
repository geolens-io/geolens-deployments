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
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) tile=$2; shift ;;
    */api/auth/login)
      cmp -s - <(printf '%s' "$expected")
      echo '{"access_token":"fixture"}'; exit 0 ;;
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
chmod +x "$work/curl"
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
echo 'PASS: catalog rows alone cannot hide a missing original feature or raster tile'
