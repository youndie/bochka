#!/usr/bin/env bash
# M-144: what happens to `Expect: 100-continue` when ingress-nginx is in front -- or Traefik, with
# BOCHKA_INGRESS_CONTROLLER=traefik (M-319), which is the same measurement M-213 took by hand.
#
# bochka refuses a bad signature from the head alone, before a byte of body is read (research
# §1.2.2) -- that is what makes a 403 cost nothing instead of costing five gigabytes. Whether that
# property survives a proxy is a question about the proxy, and reading its documentation is not an
# answer: this repository has already paid for the difference between "our response is correct" and
# "what the client received", when nginx replaced the ETag on five green tests.
#
# So both paths, same request, same body, and the number that decides is how many bytes the client
# managed to upload before it was refused.
#
#   ./ci/ingress-expect.sh          # builds the image if nothing has it, makes a cluster, tears it down
#   BOCHKA_INGRESS_CONTROLLER=traefik ./ci/ingress-expect.sh
#
# Not part of check.yml and not part of ci/helm-chart.sh: it installs an ingress controller and
# takes minutes. It is a measurement, and what it measured is written down in docs/measurements.md
# with the versions it was measured on.
set -uo pipefail

readonly IMAGE=${BOCHKA_IMAGE:-bochka:chart}
readonly CLUSTER=${BOCHKA_INGRESS_CLUSTER:-bochka-ingress}
readonly HOST=${BOCHKA_INGRESS_HOST:-s3.example.com}
readonly RELEASE=bochka
readonly MIB=${BOCHKA_INGRESS_MIB:-64}
# The port the cluster's ingress is published on. 8443 unless that is taken on the stand.
readonly PORT=${BOCHKA_INGRESS_PORT:-8443}
# Which controller stands in front: ingress-nginx, or Traefik at the version M-213 measured.
readonly CONTROLLER=${BOCHKA_INGRESS_CONTROLLER:-nginx}
readonly TRAEFIK_TAG=${BOCHKA_TRAEFIK_TAG:-v3.6.0}
# The last chart line that still accepts a v3.6 image: 40.x refuses anything below v3.7.0.
readonly TRAEFIK_CHART=${BOCHKA_TRAEFIK_CHART:-39.0.9}
case "$CONTROLLER" in
  nginx) readonly NAME=ingress-nginx ;;
  traefik) readonly NAME="Traefik $TRAEFIK_TAG" ;;
  *) echo "BOCHKA_INGRESS_CONTROLLER is nginx or traefik, not $CONTROLLER" >&2; exit 3 ;;
esac

root=$(cd "$(dirname "$0")/.." && pwd)
chart="$root/deploy/helm/bochka"
work=$(mktemp -d)
passed=0; failed=0
pass() { printf '  PASS    %s\n' "$1"; passed=$((passed+1)); }
fail() { printf '  FAIL    %s\n' "$1"; failed=$((failed+1)); }
note() { printf '  ----    %s\n' "$1"; }

cleanup() {
  local status=$?
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  rm -rf "$work"
  # A summary that is not printed is a run that proves nothing, and a script that stops early looks
  # exactly like a script that found nothing wrong. Same guard as ci/s3-tests.sh, same reason.
  [ "$status" = 0 ] || echo "this run ended without a summary, which is a failure rather than a pass"
  exit "$status"
}
trap cleanup EXIT

for tool in kind kubectl helm docker openssl curl; do
  command -v "$tool" >/dev/null || { echo "$tool is not installed" >&2; exit 3; }
done

docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  "$root/gradlew" -p "$root" -q :bochka-app:installDist || exit 3
  docker build -q -t "$IMAGE" "$root" >/dev/null || exit 3
}

cat >"$work/kind.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
    extraPortMappings:
      - containerPort: 443
        hostPort: $PORT
        protocol: TCP
YAML

echo "bringing up a cluster with $NAME"
kind create cluster --name "$CLUSTER" --config "$work/kind.yaml" --wait 120s >"$work/kind.out" 2>&1 || {
  echo "could not create the cluster" >&2; tail -5 "$work/kind.out" >&2; exit 3
}
# A single-platform archive, for the same reason ci/helm-chart.sh uses one: kind imports with
# `ctr --all-platforms` and docker's containerd store holds an index whose other platforms it never
# fetched.
docker image save --platform linux/amd64 "$IMAGE" -o "$work/image.tar" >>"$work/kind.out" 2>&1 &&
  kind load image-archive "$work/image.tar" --name "$CLUSTER" >>"$work/kind.out" 2>&1 || {
  echo "could not load $IMAGE into the cluster" >&2; tail -5 "$work/kind.out" >&2; exit 3
}

if [ "$CONTROLLER" = nginx ]; then
  kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml \
    >"$work/ingress.out" 2>&1 || { echo "ingress-nginx did not apply" >&2; tail -5 "$work/ingress.out" >&2; exit 3; }
  kubectl wait --namespace ingress-nginx --for=condition=ready pod \
    --selector=app.kubernetes.io/component=controller --timeout=180s >>"$work/ingress.out" 2>&1 || {
    echo "the ingress controller never became ready" >&2; tail -10 "$work/ingress.out" >&2; exit 3
  }
  # A ready controller pod is not a ready admission webhook: the first `helm install` after it can
  # still time out calling `validate.nginx.ingress.kubernetes.io`, which ended a run before it had
  # measured anything (M-317). The question is asked of the webhook itself -- a server-side dry run of
  # an Ingress is exactly the call the install makes.
  webhook=0
  for _ in $(seq 1 60); do
    kubectl create ingress webhook-probe --class=nginx --rule="probe.invalid/=probe:80" \
      --dry-run=server >>"$work/ingress.out" 2>&1 && { webhook=1; break; }
    sleep 2
  done
  [ "$webhook" = 1 ] || { echo "the admission webhook never answered" >&2; tail -5 "$work/ingress.out" >&2; exit 3; }
  controller=$(kubectl -n ingress-nginx get deploy ingress-nginx-controller -o jsonpath='{.spec.template.spec.containers[0].image}')
else
  # Traefik's own chart with its defaults, as M-213 had them -- buffering off both ways, no body
  # limit, a 60 s read timeout that this measurement never reaches. The image is pinned to the
  # version measured there, the chart to a line that accepts it.
  # websecure listens on 8443 in the pod and is published on the node's 443, which kind maps out;
  # no Service, because nothing reaches it through one and a LoadBalancer would hold `--wait`.
  { helm repo add traefik https://traefik.github.io/charts --force-update &&
    helm install traefik traefik/traefik --version "$TRAEFIK_CHART" --namespace traefik --create-namespace \
      --set image.tag="$TRAEFIK_TAG" --set ports.websecure.hostPort=443 --set service.enabled=false \
      --wait --timeout 5m; } >"$work/ingress.out" 2>&1 || {
    echo "Traefik did not install" >&2; tail -10 "$work/ingress.out" >&2; exit 3
  }
  controller="$(kubectl -n traefik get deploy traefik -o jsonpath='{.spec.template.spec.containers[0].image}'), chart $(helm -n traefik list -o json | sed -n 's/.*"chart":"\([^"]*\)".*/\1/p')"
fi
note "controller $controller"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$work/tls.key" -out "$work/tls.crt" -subj "/CN=$HOST" \
  -addext "subjectAltName=DNS:$HOST" >/dev/null 2>&1
kubectl create secret tls "$HOST-tls" --cert="$work/tls.crt" --key="$work/tls.key" >/dev/null

helm install "$RELEASE" "$chart" \
  --set image.repository="${IMAGE%:*}" --set image.tag="${IMAGE##*:}" \
  --set auth.keys[0].id=ingresskey --set auth.keys[0].secret=ingresssecret \
  --set persistence.size=1Gi \
  --set ingress.enabled=true --set ingress.className="$CONTROLLER" \
  --set ingress.requirementsExpressedFor="$CONTROLLER" \
  --set "ingress.hosts[0].host=$HOST" \
  --set "ingress.hosts[0].paths[0].path=/" --set "ingress.hosts[0].paths[0].pathType=Prefix" \
  --set "ingress.tls[0].secretName=$HOST-tls" --set "ingress.tls[0].hosts[0]=$HOST" \
  --wait --timeout 5m >"$work/install.out" 2>&1 || {
  echo "the release never became ready" >&2; tail -20 "$work/install.out" >&2; exit 3
}
pass "the release is up with an Ingress for $HOST"

head -c $((MIB * 1024 * 1024)) /dev/zero >"$work/body.bin"
# The small body as well: on Traefik a refusal of a body under 256 KiB never reached the client
# (M-211), so the large body's answer says nothing about the small one.
head -c $((128 * 1024)) /dev/zero >"$work/small.bin"

# Well-formed and wrong, which is the whole point: a signature of the right shape gets as far as
# being compared, and the refusal is the 403 this measurement is about. `deadbeef` is eight hex
# characters and never reaches the comparison -- the server answers 400 for a malformed header,
# which is correct of it and measures something else. Cost one run.
readonly FAKE_SIGNATURE=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

measure() { # body, url, extra curl args...
  local body=$1 url=$2; shift 2
  curl -s -o /dev/null -k --max-time 120 \
    -X PUT --data-binary "@$work/$body" \
    -H 'Expect: 100-continue' \
    -H "Authorization: AWS4-HMAC-SHA256 Credential=ingresskey/$(date -u +%Y%m%d)/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=$FAKE_SIGNATURE" \
    -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' \
    -H "x-amz-date: $(date -u +%Y%m%dT%H%M%SZ)" \
    -w '%{http_code} %{size_upload} %{http_version}' \
    "$@" "$url" 2>/dev/null
}

# Five samples a row, and the protocol named on every one (M-317). This harness used to call curl
# over `https://` with no protocol flag, and curl then negotiates HTTP/2, which ingress-nginx speaks:
# the "0 bytes" it recorded was an HTTP/2 result, while boto3 and aws-cli speak HTTP/1.1. Through the
# shipped nginx, HTTP/1.1 sent megabytes before the refusal (M-312) -- nginx answers `Expect` itself
# once it starts reading the body. The row prints `%{http_version}` too, so a flag that did not take
# shows rather than hides.
row() { # label, body, url, extra curl args...
  local label=$1 body=$2 url=$3; shift 3
  local samples="" codes="" protocols="" r
  for _ in 1 2 3 4 5; do
    r=$(measure "$body" "$url" "$@")
    codes="$codes ${r%% *}"
    samples="$samples $(echo "$r" | cut -d' ' -f2)"
    protocols="$protocols ${r##* }"
  done
  note "$label: status$codes; bytes sent$samples; protocol$(echo "$protocols" | tr ' ' '\n' | sort -u | tr '\n' ' ')"
  # One line per row for the caller: the largest number of bytes any sample sent, and every status.
  printf '%s|%s\n' "$(echo "$samples" | tr ' ' '\n' | sort -n | tail -1)" "$(echo "$codes" | tr ' ' '\n' | sort -u | tr '\n' ' ')" >"$work/row"
}

# The control, and it is the point of having one: the same refusal straight at the Service says what
# this server does on its own, so anything different through the Ingress belongs to the Ingress.
kubectl port-forward "svc/$RELEASE" 19100:9000 >"$work/pf.out" 2>&1 &
pf=$!
for _ in $(seq 1 40); do curl -sf -o /dev/null "http://127.0.0.1:19100/-/healthy" && break; sleep 0.5; done

body_bytes=$((MIB * 1024 * 1024))
check() { # label, body size: reads $work/row
  local label=$1 size=$2 most codes
  IFS='|' read -r most codes <"$work/row"
  if [ "$(echo "$codes" | tr -d ' ')" != 403 ]; then
    fail "$label: answered$codes, not 403 every time"
  elif [ "$most" -lt $((size / 2)) ]; then
    pass "$label: refused after at most $most of $size bytes"
  else
    note "$label: the client sent up to $most of $size bytes before the 403 -- the refusal does not reach it early"
  fi
}

row "straight at the Service, $MIB MiB, HTTP/1.1" body.bin "http://127.0.0.1:19100/photos/big.bin"
check "straight at the Service, $MIB MiB" "$body_bytes"
row "straight at the Service, 128 KiB, HTTP/1.1" small.bin "http://127.0.0.1:19100/photos/small.bin"
check "straight at the Service, 128 KiB" $((128 * 1024))
kill "$pf" 2>/dev/null; wait "$pf" 2>/dev/null

# The Ingress existing is not the controller routing it: until the controller has synced the
# Service's endpoints it answers 503 itself, and a run that measured that recorded "0 bytes sent"
# beside a status no client of bochka ever gets (M-317). Wait on the path the measurement takes.
routed=0
for _ in $(seq 1 60); do
  code=$(curl -s -o /dev/null -k --max-time 5 -w '%{http_code}' --resolve "$HOST:$PORT:127.0.0.1" \
    "https://$HOST:$PORT/-/healthy")
  [ "$code" = 200 ] && { routed=1; break; }
  sleep 2
done
if [ "$routed" = 0 ]; then
  fail "the Ingress never routed /-/healthy to bochka (last answer $code)"
  kubectl describe ingress >&2
  kubectl get endpointslices -o wide >&2
  if [ "$CONTROLLER" = nginx ]; then
    kubectl -n ingress-nginx logs deploy/ingress-nginx-controller --tail=30 >&2
  else
    kubectl -n traefik logs deploy/traefik --tail=30 >&2
  fi
fi

through() { row "through $NAME, $1" "$2" "https://$HOST:$PORT/photos/$2" --resolve "$HOST:$PORT:127.0.0.1" "$3"; }
through "$MIB MiB, HTTP/1.1" body.bin --http1.1;  check "through $NAME, $MIB MiB, HTTP/1.1" "$body_bytes"
through "$MIB MiB, HTTP/2" body.bin --http2;      check "through $NAME, $MIB MiB, HTTP/2" "$body_bytes"
through "128 KiB, HTTP/1.1" small.bin --http1.1;  check "through $NAME, 128 KiB, HTTP/1.1" $((128 * 1024))
through "128 KiB, HTTP/2" small.bin --http2;      check "through $NAME, 128 KiB, HTTP/2" $((128 * 1024))

echo
printf 'passed %d, failed %d\n' "$passed" "$failed"
[ "$failed" = 0 ]
