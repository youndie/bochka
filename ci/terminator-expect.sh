#!/usr/bin/env bash
# M-312: what forwarding `Expect` through `deploy/nginx/nginx.conf` costs, and what it buys.
#
# The shipped terminator passed `Expect: 100-continue` through to bochka so that bochka, not nginx,
# would answer it: a refusal decided from the head then costs the client no body (research §1.2).
# An outside consumer found the other side of that line: boto3 uploads hang behind it. So both
# configurations are put in front of the same store, and each is asked both questions:
#
#   1. a PUT with a well-formed, wrong signature and `Expect: 100-continue` — how many bytes of the
#      body did the client hand over before it was refused (the M-144 measurement, through this file
#      instead of ingress-nginx);
#   2. boto3 at its defaults, two uploads in a row on one client, single-part and multipart — do they
#      finish.
#
# The control is the store on its own port with no proxy at all, for question 1: anything different
# through nginx belongs to nginx.
#
#   ./ci/terminator-expect.sh           # needs docker; builds the distribution itself
#
# A measurement, not a gate job: what it measured is written down in docs/measurements.md with the
# versions. The gate half of M-312 lives in ci/consumers.sh, which puts boto3 through the shipped file.
set -uo pipefail

readonly MIB=${BOCHKA_EXPECT_MIB:-64}
# The shipped file names 127.0.0.1:9000, 443 and 80. On a stand where those are taken the copy is
# moved to other ports - the same rewrite in both variants, and never the line being measured.
readonly PORT=${BOCHKA_EXPECT_PORT:-19000}
readonly TLS_PORT=${BOCHKA_EXPECT_TLS_PORT:-19443}
readonly PLAIN_PORT=${BOCHKA_EXPECT_PLAIN_PORT:-19080}

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "$root/build/terminator-expect.XXXXXX" 2>/dev/null || mktemp -d)
server_pid=
cleanup() {
  local status=$?
  docker rm -f bochka-expect-nginx >/dev/null 2>&1
  [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null
  rm -rf "$work"
  [ "$status" = 0 ] || echo "this run ended without a summary, which is a failure rather than a pass"
  exit "$status"
}
trap cleanup EXIT

for tool in docker curl; do
  command -v "$tool" >/dev/null || { echo "$tool is not installed" >&2; exit 3; }
done
for port in $PORT $TLS_PORT $PLAIN_PORT; do
  if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
    echo "port $port is taken" >&2; exit 3
  fi
done

"$root/gradlew" -p "$root" -q :bochka-app:installDist || exit 3
BOCHKA_PORT=$PORT BOCHKA_BIND_ADDRESS=127.0.0.1 BOCHKA_LOG=1 BOCHKA_DATA_DIR="$work/data" \
  "$root/bochka-app/build/install/bochka-app/bin/bochka-app" >"$work/bochka.log" 2>&1 &
server_pid=$!
for _ in $(seq 1 50); do curl -sf -o /dev/null "http://127.0.0.1:$PORT/-/healthy" && break; sleep 0.2; done
curl -sf -o /dev/null "http://127.0.0.1:$PORT/-/healthy" || { echo "bochka did not come up" >&2; exit 3; }

mkdir -p "$work/tls"
docker run --rm -v "$work/tls:/tls" alpine/openssl:latest \
  req -x509 -newkey rsa:2048 -nodes -days 1 \
  -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
  -keyout /tls/key.pem -out /tls/cert.pem >/dev/null 2>&1 || { echo "no certificate" >&2; exit 3; }

sed -e "s/127.0.0.1:9000;/127.0.0.1:$PORT;/" -e "s/listen 443 ssl;/listen $TLS_PORT ssl;/" \
  -e "s/listen 80;/listen $PLAIN_PORT;/" "$root/deploy/nginx/nginx.conf" >"$work/shipped.conf"
grep -v 'proxy_set_header Expect' "$work/shipped.conf" >"$work/no-expect.conf"
# The variant must differ by exactly the one line, or the comparison says nothing about that line.
[ "$(diff "$work/shipped.conf" "$work/no-expect.conf" | grep -c '^[<>]')" = 1 ] ||
  echo "note: the two configurations differ by $(diff "$work/shipped.conf" "$work/no-expect.conf" | grep -c '^[<>]') lines"

head -c $((MIB * 1024 * 1024)) /dev/urandom >"$work/body.bin"
# The small body as well: on Traefik the refusal of a body under 256 KiB never reached the client at
# all (M-211), so a result on the large body says nothing about the small one.
head -c $((128 * 1024)) /dev/urandom >"$work/small.bin"
readonly FAKE_SIGNATURE=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

refusal() { # body, url, extra curl args...
  local body=$1 url=$2; shift 2
  curl -s -o /dev/null -k --max-time 60 \
    -X PUT --data-binary "@$work/$body" \
    -H 'Expect: 100-continue' \
    -H "Authorization: AWS4-HMAC-SHA256 Credential=bochkaadmin/$(date -u +%Y%m%d)/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=$FAKE_SIGNATURE" \
    -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' \
    -H "x-amz-date: $(date -u +%Y%m%dT%H%M%SZ)" \
    -w '%{http_code} %{size_upload} %{time_total}' \
    "$@" "$url" 2>/dev/null
}

cat >"$work/uploads.py" <<'PY'
import os, sys, time
import boto3, urllib3
from botocore.config import Config
from boto3.s3.transfer import TransferConfig

urllib3.disable_warnings()
s3 = boto3.client(
    "s3", endpoint_url=sys.argv[2], verify=False, region_name="us-east-1",
    aws_access_key_id="bochkaadmin", aws_secret_access_key="bochkasecret",
    # No retries and a short read timeout: a retry would hide the hang this asks about behind a
    # second attempt on a fresh connection, and the default 60 s timeout makes a run take minutes.
    config=Config(retries={"max_attempts": 1, "mode": "standard"}, read_timeout=15, connect_timeout=5),
)
bucket = sys.argv[1]
s3.create_bucket(Bucket=bucket)
small = "/w/boto-small.bin"; big = "/w/boto-big.bin"
with open(small, "wb") as f: f.write(os.urandom(2 * 1024 * 1024))
with open(big, "wb") as f: f.write(os.urandom(20 * 1024 * 1024))
cases = [("single-part 2 MiB", small), ("single-part 2 MiB", small),
         ("multipart 20 MiB", big), ("multipart 20 MiB", big)]
for n, (name, path) in enumerate(cases, 1):
    start = time.monotonic()
    try:
        s3.upload_file(path, bucket, f"k{n}", Config=TransferConfig(max_concurrency=1))
        verdict = "ok"
    except Exception as e:
        verdict = "FAILED " + type(e).__name__ + ": " + str(e).splitlines()[0][:120]
    print(f"upload {n} ({name}): {verdict} in {time.monotonic() - start:.1f}s", flush=True)

# And the refusal as boto3 sees it: the wrong secret, the multipart body. A refusal that arrives
# only after the whole body, or never, is what the forwarded `Expect` was there to prevent.
wrong = boto3.client(
    "s3", endpoint_url=sys.argv[2], verify=False, region_name="us-east-1",
    aws_access_key_id="bochkaadmin", aws_secret_access_key="not-the-secret",
    config=Config(retries={"max_attempts": 1, "mode": "standard"}, read_timeout=15, connect_timeout=5),
)
start = time.monotonic()
try:
    wrong.put_object(Bucket=bucket, Key="refused", Body=open(big, "rb"))
    verdict = "ACCEPTED"
except Exception as e:
    verdict = getattr(e, "response", {}).get("Error", {}).get("Code") or type(e).__name__
print(f"wrong secret, 20 MiB put_object: {verdict} in {time.monotonic() - start:.2f}s", flush=True)
PY

direct=$(refusal body.bin "http://127.0.0.1:$PORT/expect/big.bin")
direct_small=$(refusal small.bin "http://127.0.0.1:$PORT/expect/small.bin")
echo "nginx: $(docker run --rm nginx:alpine nginx -v 2>&1)"
echo "boto3: $(docker run --rm python:3.12-slim sh -c 'pip install -q boto3 2>/dev/null && python -c "import boto3, botocore; print(boto3.__version__, botocore.__version__)"')"
echo
echo "no proxy (control)"
echo "  refusal, $MIB MiB:  status/bytes-uploaded/seconds = $direct"
echo "  refusal, 128 KiB: status/bytes-uploaded/seconds = $direct_small"

for variant in shipped no-expect; do
  docker rm -f bochka-expect-nginx >/dev/null 2>&1
  docker run -d --name bochka-expect-nginx --network host \
    -v "$work/$variant.conf:/etc/nginx/nginx.conf:ro" \
    -v "$work/tls:/etc/nginx/tls:ro" nginx:alpine >/dev/null 2>&1
  for _ in $(seq 1 25); do (exec 3<>"/dev/tcp/127.0.0.1/$TLS_PORT") 2>/dev/null && break; sleep 0.2; done
  echo
  echo "nginx, $variant"
  # Five of each, because one sample of a race between two sockets is an anecdote: the first run of
  # this script read a single HTTP/1.1 number that was in fact HTTP/2 (curl negotiates h2 over TLS
  # unless told otherwise), and the next single sample disagreed with itself between variants.
  for row in "body.bin $MIB-MiB --http1.1" "body.bin $MIB-MiB --http2" "small.bin 128-KiB --http1.1" "small.bin 128-KiB --http2"; do
    set -- $row
    samples=
    for _ in 1 2 3 4 5; do
      r=$(refusal "$1" "https://127.0.0.1:$TLS_PORT/expect/$1" "$3")
      samples="$samples ${r% *}"
    done
    printf '  refusal, %-8s %-9s status/bytes x5:%s\n' "$2" "${3#--}" "$samples"
  done
  # One HTTP/1.1 exchange on the wire, as the client saw it: who said `100 Continue`, and when.
  curl -s -o /dev/null -k --http1.1 --trace-ascii "$work/trace-$variant.txt" -X PUT --data-binary "@$work/small.bin" \
    -H 'Expect: 100-continue' -H "Authorization: AWS4-HMAC-SHA256 Credential=bochkaadmin/$(date -u +%Y%m%d)/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=$FAKE_SIGNATURE" \
    -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' -H "x-amz-date: $(date -u +%Y%m%dT%H%M%SZ)" \
    "https://127.0.0.1:$TLS_PORT/expect/small.bin"
  echo "  wire, 128 KiB over HTTP/1.1:"
  grep -E '^(<= Recv header|=> Send data|== Info: (Done waiting|We are completely)).*' "$work/trace-$variant.txt" | head -12 | sed 's/^/    /'
  grep -A1 '^<= Recv header' "$work/trace-$variant.txt" | grep -E 'HTTP/1.1 [0-9]+' | sed 's/^/    /'
  echo "    bytes of body sent: $(grep -E '^=> Send data' "$work/trace-$variant.txt" | awk '{s+=$4} END {print s+0}')"
  docker run --rm --network host -v "$work:/w" python:3.12-slim \
    sh -c "pip install -q boto3 2>/dev/null && python /w/uploads.py $variant https://127.0.0.1:$TLS_PORT" 2>&1 | sed 's/^/  /'
  echo "  nginx access log, status column:"
  docker logs bochka-expect-nginx 2>/dev/null | awk '{print $9}' | sort | uniq -c | sed 's/^/    /'
done
echo
echo "done"
