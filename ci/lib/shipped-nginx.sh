# shellcheck shell=bash
# Sourced, not run: deploy/nginx/nginx.conf for a harness that puts it in front of bochka (M-320).
#
# The harnesses mount the deployment's own configuration rather than one written for the test -- a
# proxy written here would prove that some proxy works. They used to mount it verbatim, which means
# nginx binding the runner's own 443 and 80 with host networking, and twice in two days a fresh
# ubuntu-26.04 runner already had 443 taken: `smuggling` on 12.12, `consumers` on 13.12, each red
# with `bind() to 0.0.0.0:443 failed (98: Address in use)` and nothing measured. So the listen
# ports are moved and nothing else is, and that is checked rather than assumed: a copy that differs
# from the shipped file anywhere but in those two lines is refused, because then the harness would
# be testing a file nobody deploys. The upstream, 127.0.0.1:9000, is left as shipped.

# shipped_nginx_conf <out> <tls port> <plain port>
shipped_nginx_conf() {
  local out=$1 tls=$2 plain=$3 shipped changed
  shipped="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/deploy/nginx/nginx.conf"
  sed -e "s/^\( *\)listen 443 ssl;/\1listen $tls ssl;/" -e "s/^\( *\)listen 80;/\1listen $plain;/" \
    "$shipped" >"$out" || return 1
  changed=$(diff "$shipped" "$out" | grep -c '^>')
  if [ "$changed" != 2 ]; then
    echo "moving nginx's ports changed $changed lines of deploy/nginx/nginx.conf, not its two listen lines" >&2
    return 1
  fi
}

# who_holds <port>: what is listening there, for the log of a run that could not bind it. Process
# names need root, which a hosted runner grants without a password; elsewhere the socket alone.
who_holds() {
  sudo -n ss -ltnp "sport = :$1" 2>/dev/null || ss -ltn "sport = :$1"
}
