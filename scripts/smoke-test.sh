#!/usr/bin/env bash
# Builds the image, starts it and checks what cert.fikua.com needs from it.
# CI runs it on every pull request, so an update that breaks the image does not
# merge on its own. Needs Docker.
#
#   scripts/smoke-test.sh
set -euo pipefail
cd "$(dirname "$0")/.."

image="fikua-lab-cert:smoke-$$"
container="fikua-lab-cert-smoke-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true; docker rmi -f "$image" >/dev/null 2>&1 || true' EXIT

fail() {
  echo "FAIL: $1" >&2
  docker logs "$container" >&2 2>&1 || true
  exit 1
}

docker build -q -t "$image" . >/dev/null
# Traces on, as in production: the image has to load the OpenTelemetry module.
docker run -d --name "$container" -p 127.0.0.1::8080 -e OTEL_TRACE=on "$image" >/dev/null
port=$(docker port "$container" 8080/tcp 2>/dev/null | head -n1 | sed 's/.*://') || true
[ -n "$port" ] || fail "the container does not start"
url="http://127.0.0.1:$port"

for _ in $(seq 20); do
  if [ "$(curl -s -m 2 "$url/healthz" || true)" = ok ]; then up=1; break; fi
  sleep 0.5
done
[ "${up:-}" = 1 ] || fail "/healthz does not answer ok"

# The image's own HEALTHCHECK: Traefik takes an unhealthy container out.
healthcheck=$(docker inspect -f '{{index .Config.Healthcheck.Test 1}}' "$container")
docker exec "$container" sh -c "$healthcheck" >/dev/null 2>&1 || fail "the HEALTHCHECK fails"
[ "$(docker exec "$container" id -u)" != 0 ] || fail "the container runs as root"

# The page and its own files, byte for byte as in the repository.
while read -r file type; do
  curl -sf -m 5 "$url/$file" | cmp -s - "public/$file" || fail "/$file is not public/$file"
  got=$(curl -s -m 5 -o /dev/null -w '%{content_type}' "$url/$file")
  [[ $got == "$type"* ]] || fail "/$file is served as '$got', not $type"
done <<'EOF'
index.html text/html
app.js application/javascript
style.css text/css
favicon.svg image/svg+xml
EOF
for path in / /any/unknown/path; do
  curl -sf -m 5 "$url$path" | cmp -s - public/index.html || fail "$path is not public/index.html"
done

# /cert-info: 204, and the certificate that Traefik puts in the request header.
cert_info() { curl -s -m 5 -D - -o /dev/null "$@" "$url/cert-info" | tr -d '\r'; }
has() { grep -qixF -- "$2" <<<"$1" || fail "$3"; }

none=$(cert_info)
grep -q '^HTTP/1.1 204' <<<"$none" || fail "/cert-info does not answer 204"
has "$none" 'X-Client-Verify: 0' "/cert-info without a certificate does not say so"
has "$none" 'Cache-Control: no-store' "/cert-info can be cached"

value='Subject%3D%22CN%3DTest%20Person%2CC%3DES%22%3BIssuer%3D%22CN%3DTest%20CA%22'
some=$(cert_info -H "X-Forwarded-Tls-Client-Cert-Info: $value")
has "$some" 'X-Client-Verify: 1' "/cert-info does not see the certificate"
has "$some" "X-Client-Cert-Info: $value" "/cert-info changes the certificate data"

# No access log: it would hold the visitor's IP.
! docker logs "$container" 2>&1 | grep -qE '"(GET|HEAD) /' || fail "the requests are logged"

echo "OK: the image builds, starts and answers"
