#!/usr/bin/env bash
# Validates nomad-pocketbase.nomad.hcl offline. No Nomad agent is needed.
#
#   - nomad fmt -check
#   - nomad and wander job validate (NOMAD_ADDR points at a closed port, so
#     validation stays local)
#   - nomad job run -output renders the parsed job as JSON for each variant;
#     content assertions grep that JSON and the raw HCL.
#
# All failures are reported; the script exits non-zero if there were any.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JOB="$ROOT/nomad-pocketbase.nomad.hcl"
export NOMAD_ADDR="http://127.0.0.1:1"
export PATH="$HOME/go/bin:$PATH"

FAILS=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILS=$((FAILS + 1)); }

# check NAME COMMAND...  : passes when the command exits 0
check() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi
}

# has NAME FILE PATTERN : fixed-string grep must match
has() {
  if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1 (missing: $3)"; fi
}

# lacks NAME FILE PATTERN : fixed-string grep must not match
lacks() {
  if grep -qF -- "$3" "$2"; then fail "$1 (found: $3)"; else pass "$1"; fi
}

# hasre NAME FILE REGEX : extended regex must match
hasre() {
  if LC_ALL=C grep -qE -- "$3" "$2"; then pass "$1"; else fail "$1 (no match: $3)"; fi
}

# lacksre NAME FILE REGEX : extended regex must not match
lacksre() {
  if LC_ALL=C grep -qE -- "$3" "$2"; then fail "$1 (found: $3)"; else pass "$1"; fi
}

if [ ! -f "$JOB" ]; then
  fail "job file exists ($JOB)"
  printf '\n%d failure(s)\n' "$FAILS"
  exit 1
fi
pass "job file exists"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# render NAME [-var ...] : writes parsed job JSON to $TMP/NAME.json
render() {
  local name="$1"; shift
  nomad job run -output "$@" "$JOB" >"$TMP/$name.json" 2>"$TMP/$name.err" \
    || { fail "render $name ($(head -c 300 "$TMP/$name.err"))"; : >"$TMP/$name.json"; }
}

# --- formatting and validation ---------------------------------------------
check "nomad fmt -check" nomad fmt -check "$JOB"

TF_VARS=(-var traefik_host=pb.example.com)
HOST_VARS=(-var volume_type=host -var volume_source=pocketbase-data)
CSI_VARS=(-var volume_type=csi -var volume_source=pocketbase-data)
ARM_VARS=(-var arch=arm64)
ALL_VARS=("${TF_VARS[@]}" "${HOST_VARS[@]}" "${ARM_VARS[@]}")

for bin in nomad wander; do
  check "$bin validate default"            "$bin" job validate "$JOB"
  check "$bin validate traefik"            "$bin" job validate "${TF_VARS[@]}" "$JOB"
  check "$bin validate host volume"        "$bin" job validate "${HOST_VARS[@]}" "$JOB"
  check "$bin validate csi volume"         "$bin" job validate "${CSI_VARS[@]}" "$JOB"
  check "$bin validate arm64"              "$bin" job validate "${ARM_VARS[@]}" "$JOB"
  check "$bin validate traefik+host+arm64" "$bin" job validate "${ALL_VARS[@]}" "$JOB"
  check "$bin validate static port"        "$bin" job validate -var port=8090 "$JOB"
done

# Invalid input must be rejected by the variable validation blocks.
if nomad job validate -var volume_type=nfs "$JOB" >/dev/null 2>&1; then
  fail "rejects unknown volume_type"; else pass "rejects unknown volume_type"; fi
if nomad job validate -var arch=s390x "$JOB" >/dev/null 2>&1; then
  fail "rejects arch without a checksum"; else pass "rejects arch without a checksum"; fi

# --- raw HCL assertions ----------------------------------------------------
has    "HCL: ui block present"                "$JOB" 'ui {'
has    "HCL: encryption key from nomadVar"    "$JOB" 'PB_ENCRYPTION_KEY={{ .encryption_key | toJSON }}'
has    "HCL: admin email guarded by printf"   "$JOB" '{{ with printf "%s" .admin_email }}PB_ADMIN_EMAIL={{ . | toJSON }}{{ end }}'
has    "HCL: admin password guarded by printf" "$JOB" '{{ with printf "%s" .admin_password }}PB_ADMIN_PASSWORD={{ . | toJSON }}{{ end }}'
hasre  "HCL: required secret fails when missing" "$JOB" 'error_on_missing_key[[:space:]]*=[[:space:]]*true'
has    "HCL: start script upserts superuser"  "$JOB" 'superuser upsert "$PB_ADMIN_EMAIL" "$PB_ADMIN_PASSWORD" ${local.pb_flags}'
has    "HCL: start script drops password"     "$JOB" 'unset PB_ADMIN_PASSWORD'
has    "HCL: start script execs serve"        "$JOB" 'exec /local/pocketbase serve ${local.pb_flags} ${local.serve_args}'
has    "HCL: shared flags set data dir and key" "$JOB" 'pb_flags   = "--dir=/pb/pb_data --encryptionEnv=PB_ENCRYPTION_KEY"'
has    "HCL: encryption flag"                 "$JOB" '--encryptionEnv=PB_ENCRYPTION_KEY'
lacksre "HCL: no bare with guards"            "$JOB" '\{\{ *with \.[a-z_]+'
lacksre "HCL: no bare secret references"      "$JOB" '\{\{ *\.[a-z_]+ *\}\}'
hasre  "HCL: auto_revert disabled"            "$JOB" 'auto_revert[[:space:]]*=[[:space:]]*false'
has    "HCL: bind_node constraint"            "$JOB" '$${node.unique.name}'
has    "HCL: cpu arch constraint"             "$JOB" '$${attr.cpu.arch}'
lacks  "HCL: no latest tag"                   "$JOB" ':latest'
lacksre "HCL: no hardcoded secret values"     "$JOB" '(ENCRYPTION_KEY|PASSWORD)[[:space:]]*=[[:space:]]*"[^"]+"'
lacksre "HCL: no non-ASCII characters"        "$JOB" '[^[:print:][:space:]]'

# --- rendered job: default (amd64, no Traefik, bind mount) ------------------
render default
D="$TMP/default.json"
has    "default: base image pinned"           "$D" '"image": "alpine:3.25.1"'
has    "default: release zip amd64"           "$D" 'releases/download/v0.40.6/pocketbase_0.40.6_linux_amd64.zip'
has    "default: amd64 checksum"              "$D" 'sha256:0e1f609158ed945f809f8a02ae012aa0427129c66ebb63c1aee76f2c0309373f'
has    "default: arch constraint value"       "$D" '"RTarget": "amd64"'
has    "default: bridge mode"                 "$D" '"Mode": "bridge"'
has    "default: http port label"             "$D" '"Label": "http"'
has    "default: container port 8090"         "$D" '"To": 8090'
has    "default: runs as uid 1000"            "$D" '"User": "1000:1000"'
has    "default: bind mount of pb dir"        "$D" '/opt/pocketbase:/pb'
has    "default: health check"                "$D" '"Path": "/api/health"'
has    "default: listens on all interfaces"   "$D" '--http=0.0.0.0:8090'
has    "default: data dir on volume"          "$D" '--dir=/pb/pb_data'
has    "default: migrations dir on volume"    "$D" '--migrationsDir=/pb/pb_migrations'
has    "default: hooks dir on volume"         "$D" '--hooksDir=/pb/pb_hooks'
has    "default: public dir on volume"        "$D" '--publicDir=/pb/pb_public'
lacks  "default: no traefik tags"             "$D" 'traefik.enable'
lacks  "default: no node constraint"          "$D" 'node.unique.name'
has    "default: job name"                    "$D" '"Name": "pocketbase"'

# --- rendered job: arm64 ----------------------------------------------------
render arm "${ARM_VARS[@]}"
has    "arm64: release zip"                   "$TMP/arm.json" 'pocketbase_0.40.6_linux_arm64.zip'
has    "arm64: checksum"                      "$TMP/arm.json" 'sha256:d22c66ceb67ca92b7d767f36d826e848a276bcfa3c197ead20bf87c42208984f'
has    "arm64: arch constraint value"         "$TMP/arm.json" '"RTarget": "arm64"'

# --- rendered job: static port ----------------------------------------------
render static -var port=8090
has    "static: host port 8090"               "$TMP/static.json" '"Value": 8090'
has    "static: container port 8090"          "$TMP/static.json" '"To": 8090'

# --- rendered job: traefik -------------------------------------------------
render traefik "${TF_VARS[@]}"
T="$TMP/traefik.json"
has    "traefik: enable tag"                  "$T" 'traefik.enable=true'
has    "traefik: host rule"                   "$T" 'Host(`pb.example.com`)'
has    "traefik: entrypoint"                  "$T" 'traefik.http.routers.pocketbase.entrypoints=https'
has    "traefik: tls"                         "$T" 'traefik.http.routers.pocketbase.tls=true'

# --- rendered job: extra_args -----------------------------------------------
render extra -var 'extra_args=["--origins=https://app.example.com"]'
has    "extra_args: appended to serve"        "$TMP/extra.json" '--origins=https://app.example.com'

# --- rendered job: bind_node ------------------------------------------------
render pinned -var bind_node=client-1
has    "bind_node: constraint value"          "$TMP/pinned.json" '"RTarget": "client-1"'
render pinnedhost -var bind_node=client-1 "${HOST_VARS[@]}"
lacks  "bind_node: ignored for host volumes"  "$TMP/pinnedhost.json" 'node.unique.name'

# --- rendered job: host and csi volumes ------------------------------------
render host "${HOST_VARS[@]}"
H="$TMP/host.json"
has    "host: group volume"                   "$H" '"Type": "host"'
has    "host: volume source"                  "$H" '"Source": "pocketbase-data"'
has    "host: volume_mount destination"       "$H" '"Destination": "/pb"'
lacks  "host: no docker bind"                 "$H" ':/pb"'

render csi "${CSI_VARS[@]}"
C="$TMP/csi.json"
has    "csi: group volume"                    "$C" '"Type": "csi"'
has    "csi: access mode"                     "$C" '"AccessMode": "single-node-writer"'
has    "csi: volume_mount destination"        "$C" '"Destination": "/pb"'

# --- repo-wide hygiene -----------------------------------------------------
FILES=$(cd "$ROOT" && find . -type f -not -path './.git/*' -not -path './prds/*' -not -path './.claude/*' -not -name LICENSE -not -path './tests/validate.sh')
hyg() { (cd "$ROOT" && printf '%s\n' "$FILES" | xargs grep -lE "$1" 2>/dev/null); }
if [ -n "$(hyg 'unpkg\.com|cdnjs|jsdelivr')" ]; then fail "no CDN links in repo"; else pass "no CDN links in repo"; fi
if [ -n "$(cd "$ROOT" && printf '%s\n' "$FILES" | LC_ALL=C xargs grep -lE '[^[:print:][:space:]]' 2>/dev/null)" ]; then
  fail "no non-ASCII (emoji) in repo files"; else pass "no non-ASCII (emoji) in repo files"; fi
if [ -n "$(hyg ':latest')" ]; then fail "no :latest tags in repo"; else pass "no :latest tags in repo"; fi
has    "README: documents nomad var put"      "$ROOT/README.md" 'nomad var put'
has    "README: documents uid 1000"           "$ROOT/README.md" 'chown 1000:1000'
has    "README: documents checksum update"    "$ROOT/README.md" 'checksums.txt'

printf '\n'
if [ "$FAILS" -gt 0 ]; then
  printf '%d failure(s)\n' "$FAILS"
  exit 1
fi
printf 'all checks passed\n'
