#!/usr/bin/env bash
# The production container in its real shape (docker-compose.yml and the Dockerfile, as the box runs them): the page is
# served by nginx as uid 101 on a read-only filesystem, on 3040 (the published host port). A directory URL without its
# trailing slash redirects with a relative Location (no host, no ":3040"), no process in the container runs as root,
# all capabilities are dropped, and the image cannot be written.
# Needs Docker with compose v2 and curl, as on CI's runner:
#   bash tests/container-smoke.sh
set -euo pipefail
cd "$(dirname "$0")/.."
PORT=3040
C="docker compose -p martin-portfolio-smoke"
fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'rc=$?; [ "$rc" -eq 0 ] || $C logs --tail 80 >&2 || true; $C down -v >/dev/null 2>&1 || true' EXIT

$C up -d --build
base="http://127.0.0.1:$PORT"
curl -s -o /dev/null --retry 30 --retry-delay 1 --retry-all-errors "$base/" || fail "nothing answers on $base"

status() { curl -s -o /dev/null -w '%{http_code}' "$base$1"; }
location() { curl -s -o /dev/null -D - "$base$1" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p'; }
redirects_to() { # path expected-Location
  [ "$(status "$1")" = 301 ] || fail "$base$1 does not answer 301"
  loc="$(location "$1")"
  [ "$loc" = "$2" ] || fail "$base$1 redirects to '$loc', not '$2' (a Location with a host or ':$PORT' breaks behind the proxy)"
}

for path in / /privacy.html /styles.css /script.js /robots.txt /sitemap.xml /llms.txt /.well-known/security.txt /favicon.svg /fonts/inter-latin-var.woff2; do
  s="$(status "$path")"
  [ "$s" = 200 ] || fail "$base$path answers $s, not 200"
done

# An address with no file answers 404 with the site's own not-found page, never the front page with a 200. That holds
# for a page path, a missing picture, a hidden file and the not-found page's own address.
for path in /some/deep/route /nope.html /images/nope.webp /.git/config /404.html; do
  s="$(status "$path")"
  [ "$s" = 404 ] || fail "$base$path answers $s, not 404"
  body="$(curl -s "$base$path")"
  printf '%s\n' "$body" | grep -q '<title>Page not found' || fail "$base$path does not show the not-found page"
done
h="$(curl -s -o /dev/null -D - "$base/some/deep/route" | tr -d '\r')"
if printf '%s\n' "$h" | grep -qi '^cache-control:.*immutable'; then fail "the not-found page is served immutable"; fi
for want in 'x-content-type-options: nosniff' 'x-frame-options: sameorigin' 'referrer-policy: strict-origin-when-cross-origin'; do
  printf '%s\n' "$h" | grep -qi "^$want\$" || fail "the not-found answer lacks '$want'"
done

# The sitemap is XML that lists the front page, and robots.txt points at it.
h="$(curl -s -o /dev/null -D - "$base/sitemap.xml" | tr -d '\r')"
printf '%s\n' "$h" | grep -qi '^content-type: text/xml' || fail "$base/sitemap.xml is not served as XML"
body="$(curl -s "$base/sitemap.xml")"
printf '%s\n' "$body" | grep -q '<loc>https://martindavidsen.cc/</loc>' || fail "the sitemap does not list the front page"
body="$(curl -s "$base/robots.txt")"
printf '%s\n' "$body" | grep -q '^Sitemap: https://martindavidsen.cc/sitemap.xml' || fail "robots.txt has no Sitemap line"

# llms.txt is plain text and says it is UTF-8 (it holds Norwegian letters), not the front page's HTML.
h="$(curl -s -o /dev/null -D - "$base/llms.txt" | tr -d '\r')"
printf '%s\n' "$h" | grep -qi '^content-type: text/plain; charset=utf-8$' || fail "$base/llms.txt is not served as UTF-8 plain text"
body="$(curl -s "$base/llms.txt")"
printf '%s\n' "$body" | grep -q '^# Martin Davidsen' || fail "$base/llms.txt does not start with its heading"

# Versioned assets, webp pictures included, get the long immutable cache; the HTML does not.
# The headers are read whole first: with pipefail, grep -q quitting early can break tr's pipe and fail the check.
for path in /styles.css /images/aurly-1.webp; do
  h="$(curl -s -o /dev/null -D - "$base$path" | tr -d '\r')"
  printf '%s\n' "$h" | grep -qi '^cache-control:.*immutable' || fail "$base$path is not served immutable"
done
h="$(curl -s -o /dev/null -D - "$base/" | tr -d '\r')"
if printf '%s\n' "$h" | grep -qi '^cache-control:.*immutable'; then fail "$base/ is served immutable"; fi

# The security headers reach the assets too, not only the HTML (an add_header in a location drops the server's).
for path in / /privacy.html /styles.css /script.js /images/aurly-1.webp /fonts/inter-latin-var.woff2; do
  h="$(curl -s -o /dev/null -D - "$base$path" | tr -d '\r')"
  for want in 'x-content-type-options: nosniff' 'x-frame-options: sameorigin' 'referrer-policy: strict-origin-when-cross-origin'; do
    printf '%s\n' "$h" | grep -qi "^$want\$" || fail "$base$path lacks '$want'"
  done
done

# The privacy page says the visitor's address is in no log: the container keeps no access log, so an address NPM forwards
# in X-Forwarded-For never reaches docker logs.
curl -s -o /dev/null -H "X-Forwarded-For: 203.0.113.77" "$base/privacy.html"
if $C logs 2>&1 | grep -q 203.0.113.77; then fail "the container log holds a forwarded visitor address"; fi

# Directory URLs without the slash: relative Location, never the host or the port.
redirects_to /fonts /fonts/
redirects_to /images /images/

uids="$(docker top martin-portfolio -o pid,uid | awk 'NR>1{print $2}' | sort -u | tr '\n' ' ')"
[ "$uids" = "101 " ] || fail "the container's processes run as uid(s) $uids, not 101 alone"
$C exec -T martin-portfolio grep -q '^CapBnd:[[:space:]]*0000000000000000$' /proc/1/status || fail "capabilities are not all dropped"
$C exec -T martin-portfolio grep -q '^NoNewPrivs:[[:space:]]*1$' /proc/1/status || fail "no-new-privileges is not set"
if $C exec -T martin-portfolio sh -c 'touch /usr/share/nginx/html/written' 2>/dev/null; then fail "the files in the image are writable"; fi
$C exec -T martin-portfolio sh -c 'touch /tmp/ok' || fail "/tmp is not writable"
echo "container smoke: PASS (uid 101, read-only, caps dropped, page served, unknown addresses 404, redirects stay relative)"
