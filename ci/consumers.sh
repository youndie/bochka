#!/usr/bin/env bash
# Runs bochka and points other people's *data* systems at it (M41).
#
# `ci/live-clients.sh` asks whether an S3 client can talk to this server. This asks a harder
# question: whether a table format built on top of S3 works, which is a different set of promises —
# conditional writes that decide who wins a commit, listings that a reader walks to find a snapshot,
# and ranged reads of somebody else's file layout. A client that round-trips an object says nothing
# about any of them.
#
#   ./ci/consumers.sh
#
# Consumers run as containers, so the only thing that has to be installed is Docker. A consumer
# whose image cannot be pulled is SKIPPED rather than passed, and a run in which nothing executed
# is a failure: a skipped check reads exactly like a passing one.
set -uo pipefail

readonly KEY=bochkaadmin
readonly SECRET=bochkasecret
readonly PORT=${BOCHKA_PORT:-19200}
readonly ENDPOINT="http://127.0.0.1:${PORT}"
# DuckDB is pinned, and the pin is what Renovate moves - the regex manager in `renovate.json` reads
# the comment above the line. Unpinned, whatever pip resolved on the day was the client under test:
# 2.0.0 came out on 21.10, changed how its uploader cuts a file into parts, and the "duckdb parts"
# section went red on pull requests that had nothing to do with it (see M-297 below). A bump now
# arrives as its own pull request, and a red `consumers` on it names the client that moved.
# renovate: datasource=pypi depName=duckdb
readonly DUCKDB_VERSION=2.0.1
# Where the deployment's nginx listens for the TLS section: not 443, which a fresh runner has
# already had taken (M-320, ci/lib/shipped-nginx.sh). The plain port is moved with it.
readonly TLS_PORT=${BOCHKA_CONSUMERS_TLS_PORT:-18443}
readonly PLAIN_PORT=${BOCHKA_CONSUMERS_PLAIN_PORT:-18080}

root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=ci/lib/shipped-nginx.sh
. "$root/ci/lib/shipped-nginx.sh"
work=$(mktemp -d)
log="$work/bochka.log"
passed=0; failed=0; skipped=0

pass()  { printf '  PASS    %s\n' "$1"; passed=$((passed+1)); }
fail()  { printf '  FAIL    %s\n' "$1"; failed=$((failed+1)); }
skip()  { printf '  SKIPPED %s (%s)\n' "$1" "$2"; skipped=$((skipped+1)); }

cleanup() {
  # First line, and that is the whole point of it: `$?` here is the run's own status, and any
  # command put above this one - a `kill`, a `docker rm` - overwrites it with its own.
  local status=$?
  [ -n "${server_pid:-}" ] && kill "$server_pid" 2>/dev/null
  [ -n "${tls_server_pid:-}" ] && kill "$tls_server_pid" 2>/dev/null
  docker rm -f bochka-consumers-tls >/dev/null 2>&1
  chmod -R u+w "$work" 2>/dev/null
  rm -rf "$work" 2>/dev/null
  # In the trap, where it cannot be stepped over by an edit above it: a run that reached no
  # consumer at all exits 0 on its own and reads as a pass.
  if [ $((passed + failed)) -eq 0 ]; then
    echo "no consumer ran: that is a failure, not an empty result" >&2
    [ "$status" -eq 0 ] && status=1
  fi
  exit "$status"
}
trap cleanup EXIT

command -v docker >/dev/null || { echo "docker is not installed; every consumer would be skipped" >&2; exit 3; }
# `ss` is not a convenience here: the duckdb section's whole point is that the server did not end
# the connection after each read, and that is counted from sockets in TIME_WAIT whose source port
# is this server's. Without the tool the count comes out zero, the section passes, and it passes
# by printing the exact sentence M-272 exists to prove -- "not one connection closed from this
# end" -- about a measurement that never happened. Measured: with the call renamed to something
# absent, the run was 6 passed, 0 failed.
command -v ss >/dev/null || { echo "ss (iproute2) is not installed; the keep-alive count would silently be zero" >&2; exit 3; }

echo "building the distribution"
"$root/gradlew" -p "$root" -q :bochka-app:installDist || { echo "build failed" >&2; exit 3; }

BOCHKA_PORT=$PORT BOCHKA_BIND_ADDRESS=0.0.0.0 BOCHKA_LOG=1 BOCHKA_DATA_DIR="$work/data" \
  "$root/bochka-app/build/install/bochka-app/bin/bochka-app" >"$log" 2>&1 &
server_pid=$!

for _ in $(seq 1 50); do
  (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && break
  sleep 0.2
done
if ! (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null; then
  echo "bochka did not come up; log follows" >&2; cat "$log" >&2; exit 3
fi
echo "bochka is up on $ENDPOINT"
echo

have_image() { docker image inspect "$1" >/dev/null 2>&1 || docker pull -q "$1" >/dev/null 2>&1; }

# --- delta-rs: a table format whose commits are conditional writes (M-270) ---------------------
#
# The commit protocol is the point. Every writer tries to `PUT _delta_log/<n>.json` with
# `If-None-Match: *`, so the loser is told `412` and has to read what won, rebase and try again.
# A store that answers `200` to both writes loses a commit silently — the table still opens, and
# one writer's rows are simply not there.
if have_image python:3.12-slim; then
  cat > "$work/delta.py" <<'PY'
import concurrent.futures as cf
import boto3
import pyarrow as pa
from deltalake import CommitProperties, DeltaTable, write_deltalake

OPTIONS = {
    "AWS_ENDPOINT_URL": "http://127.0.0.1:19200",
    "AWS_ACCESS_KEY_ID": "bochkaadmin",
    "AWS_SECRET_ACCESS_KEY": "bochkasecret",
    "AWS_REGION": "us-east-1",
    "AWS_ALLOW_HTTP": "true",
    # What makes a commit a conditional write rather than a plain overwrite. Without it delta-rs
    # wants a lock table it cannot have here, and with an unsafe rename instead the losing writer
    # would win too - which is the failure this test is about.
    "conditional_put": "etag",
}
URI = "s3://consumers/race"
BUCKET = "consumers"
WRITERS, EACH = 6, 3

# Raised well above the default of 15, because the default measures how patient delta-rs is under
# contention rather than whether this store serialises commits. Six writers on one table is more
# contention than a real workload has; the budget is what keeps the subject of the test the store.
RETRIES = CommitProperties(max_commit_retries=128)


def append(writer: int) -> None:
    for round_ in range(EACH):
        write_deltalake(
            URI,
            pa.table({"n": [writer * 100 + round_], "who": [f"w{writer}"]}),
            storage_options=OPTIONS,
            mode="append",
            commit_properties=RETRIES,
        )


# The bucket is nobody's job in a table format: delta-rs writes into one and never makes one.
boto3.client(
    "s3",
    endpoint_url=OPTIONS["AWS_ENDPOINT_URL"],
    aws_access_key_id=OPTIONS["AWS_ACCESS_KEY_ID"],
    aws_secret_access_key=OPTIONS["AWS_SECRET_ACCESS_KEY"],
    region_name=OPTIONS["AWS_REGION"],
).create_bucket(Bucket=BUCKET)

write_deltalake(URI, pa.table({"n": [0], "who": ["seed"]}), storage_options=OPTIONS, mode="overwrite")
with cf.ThreadPoolExecutor(WRITERS) as pool:
    list(pool.map(append, range(WRITERS)))

table = DeltaTable(URI, storage_options=OPTIONS).to_pyarrow_table()
rows = table.num_rows
writers = {w for w in table.column("who").to_pylist() if w != "seed"}
expected = 1 + WRITERS * EACH
assert rows == expected, f"the table holds {rows} rows and every commit that returned should make {expected}"
assert len(writers) == WRITERS, f"only {sorted(writers)} survived: a commit was lost rather than retried"
print(f"ok rows={rows} writers={len(writers)}")
PY
  # Into a file and grepped afterwards, never `| grep -q`: `grep -q` leaves on its first match,
  # the writer takes a SIGPIPE, and under `pipefail` the pipeline reports 141 — a refusal that
  # depends on how much output there was. The file also means a failure has something to show.
  docker run --rm --network host -v "$work:/w" python:3.12-slim \
    sh -c "pip install -q deltalake pyarrow boto3 && python /w/delta.py" >"$work/delta.out" 2>&1
  if grep -q '^ok ' "$work/delta.out"; then
    # The union alone is not evidence: writers that happened to take turns would produce it too,
    # and then this test would say nothing about the commit protocol it exists to exercise. The
    # server's own log is asked whether anybody was ever refused.
    # A count of the whole log, and it is right only because this is the first section to run.
    # Anything added above it has to take a baseline first: a cumulative counter answers "how many
    # ever" when the question is "how many just now".
    conflicts=$(grep -ac '_delta_log.*-> 412' "$log")
    if [ "$conflicts" -gt 0 ]; then
      pass "delta-rs: $conflicts commits lost the race, were told 412, and the table is their union"
    else
      fail "delta-rs: the table is right but no writer was ever refused; this run exercised no conflict"
    fi
  else
    fail "delta-rs: concurrent appends"
    tail -12 "$work/delta.out" | sed 's/^/          /'
  fi
else
  skip "delta-rs" "image unavailable"
fi

# --- pyiceberg: the same shape of promise, written by somebody else (M-271) --------------------
#
# A second implementation of "a table on top of an object store", asking for different things than
# delta-rs does. Its metadata is Avro manifests rather than JSON, and a scan reads parquet the way
# parquet is meant to be read - footer first, then the column ranges it needs - so this is where
# ranged reads of somebody else's file layout are exercised at all.
#
# **The concurrent commit here is not decided by this store, and that is worth saying plainly.**
# With a SQL catalog the arbiter is the catalog's own transaction: the writer that loses is told
# "concurrent update" by sqlite, and the object store is never asked to decide. Measured rather
# than assumed - four writers racing produced zero 412 here against dozens under delta-rs. What is
# asked of bochka is that nothing committed is lost while that happens, and that the table scans
# back as everybody's rows.
if have_image python:3.12-slim; then
  cat > "$work/iceberg.py" <<'ICEBERG'
import concurrent.futures as cf

import boto3
import pyarrow as pa
from pyiceberg.catalog.sql import SqlCatalog

ENDPOINT = "http://127.0.0.1:19200"
BUCKET = "consumers"
WRITERS, EACH = 4, 3
PROPERTIES = {
    "uri": "sqlite:////tmp/catalog.db",
    "warehouse": f"s3://{BUCKET}/iceberg",
    "s3.endpoint": ENDPOINT,
    "s3.access-key-id": "bochkaadmin",
    "s3.secret-access-key": "bochkasecret",
    "s3.region": "us-east-1",
}

client = boto3.client(
    "s3",
    endpoint_url=ENDPOINT,
    aws_access_key_id="bochkaadmin",
    aws_secret_access_key="bochkasecret",
    region_name="us-east-1",
)
try:
    client.create_bucket(Bucket=BUCKET)
except client.exceptions.ClientError:
    pass  # The delta-rs section got here first, which is fine: the two use different prefixes.


def rows_of(writer, round_):
    return pa.table({"n": pa.array([writer * 100 + round_], pa.int64()), "who": [f"w{writer}"]})


catalog = SqlCatalog("consumers", **PROPERTIES)
catalog.create_namespace_if_not_exists("db")
table = catalog.create_table_if_not_exists("db.race", schema=rows_of(0, 0).schema)
table.append(pa.table({"n": pa.array([0], pa.int64()), "who": ["seed"]}))


def append(writer):
    mine = SqlCatalog("consumers", **PROPERTIES).load_table("db.race")
    for round_ in range(EACH):
        # An outer retry around the catalog's own, for the reason the delta-rs section raises its
        # budget: how many times a client is willing to rebase is the client's property, and this
        # test is about what the store is left holding.
        for _ in range(20):
            try:
                mine.refresh()
                mine.append(rows_of(writer, round_))
                break
            except Exception as refused:
                failure = refused
        else:
            raise failure


with cf.ThreadPoolExecutor(WRITERS) as pool:
    list(pool.map(append, range(WRITERS)))

scanned = catalog.load_table("db.race").scan().to_arrow()
writers = {who for who in scanned.column("who").to_pylist() if who != "seed"}
expected = 1 + WRITERS * EACH
assert scanned.num_rows == expected, f"the table scans to {scanned.num_rows} rows where {expected} were committed"
assert len(writers) == WRITERS, f"only {sorted(writers)} survived: a snapshot took somebody else's rows with it"
print(f"ok rows={scanned.num_rows} writers={len(writers)}")
ICEBERG
  ranged_before=$(grep -ac -- '-> 206' "$log")
  docker run --rm --network host -v "$work:/w" python:3.12-slim \
    sh -c "pip install -q 'pyiceberg[sql-sqlite,pyarrow]' boto3 && python /w/iceberg.py" >"$work/iceberg.out" 2>&1
  if grep -q '^ok ' "$work/iceberg.out"; then
    # The scan is the claim, and on its own it could have been served by whole-object reads - which
    # would mean this section exercised nothing the one above does not. The baseline is taken
    # before the run rather than counted from zero, because the log is cumulative.
    ranged=$(( $(grep -ac -- '-> 206' "$log") - ranged_before ))
    if [ "$ranged" -gt 0 ]; then
      pass "pyiceberg: snapshots survive four concurrent writers, and the scan made $ranged ranged reads"
    else
      fail "pyiceberg: the table is right but nothing was read by range; parquet was not read as parquet"
    fi
  else
    fail "pyiceberg: concurrent appends and scan"
    tail -12 "$work/iceberg.out" | sed 's/^/          /'
  fi
else
  skip "pyiceberg" "image unavailable"
fi

# --- DuckDB over httpfs: a glob, a footer, and a great many ranges (M-272) ---------------------
#
# The third consumer, and the one that asks for a shape of traffic no other test here produces.
# `read_parquet('s3://.../*.parquet')` resolves its wildcard through `ListObjectsV2` and then reads
# each file the way parquet is meant to be read: footer, then the byte ranges of the columns the
# query wants. Hundreds of small ranged reads in a row, from one process, over one connection each
# time it can.
#
# That last part is why this section exists at all. Pointing DuckDB at bochka is what found the
# server closing the connection after **every** read: reading a request body was what marked the
# socket clean, and a `GET` has no body to read. Every test said connections were kept, because
# every test used a handler that read the body unconditionally.
if have_image python:3.12-slim; then
  cat > "$work/duck.py" <<'DUCKDB'
import io

import boto3
import duckdb
import pyarrow as pa
import pyarrow.parquet as pq

ENDPOINT = "http://127.0.0.1:19200"
BUCKET = "consumers"
FILES, ROWS = 3, 200_000

client = boto3.client(
    "s3",
    endpoint_url=ENDPOINT,
    aws_access_key_id="bochkaadmin",
    aws_secret_access_key="bochkasecret",
    region_name="us-east-1",
)
try:
    client.create_bucket(Bucket=BUCKET)
except client.exceptions.ClientError:
    pass

expected_rows = FILES * ROWS
expected_sum = 0
for part in range(FILES):
    numbers = list(range(part * ROWS, part * ROWS + ROWS))
    expected_sum += sum(numbers)
    table = pa.table(
        {
            "n": pa.array(numbers, pa.int64()),
            "part": pa.array([part] * ROWS, pa.int64()),
            "pad": pa.array([f"row-{i}" for i in range(ROWS)]),
        }
    )
    buffer = io.BytesIO()
    # Small row groups on purpose: the point of this consumer is many ranged reads per file, and a
    # file written as one row group is read as one range and proves nothing this harness needs.
    pq.write_table(table, buffer, row_group_size=2_000, compression="snappy")
    client.put_object(Bucket=BUCKET, Key=f"duck/part-{part}.parquet", Body=buffer.getvalue())

connection = duckdb.connect()
connection.execute("INSTALL httpfs; LOAD httpfs;")
for setting in (
    "SET s3_endpoint='127.0.0.1:19200'",
    "SET s3_use_ssl=false",
    "SET s3_url_style='path'",
    "SET s3_access_key_id='bochkaadmin'",
    "SET s3_secret_access_key='bochkasecret'",
    "SET s3_region='us-east-1'",
):
    connection.execute(setting)

rows, total = connection.execute(
    "SELECT count(*), sum(n) FROM read_parquet('s3://consumers/duck/*.parquet')"
).fetchone()
assert rows == expected_rows, f"the glob read {rows} rows where the three files hold {expected_rows}"
assert total == expected_sum, f"the sum is {total} rather than {expected_sum}: some range came back wrong"

# A second shape of the same read: a predicate, so the columns are fetched in pieces rather than
# whole. The expected answer is computed here rather than asked of DuckDB twice.
per_file = connection.execute(
    "SELECT part, count(*) FROM read_parquet('s3://consumers/duck/*.parquet') "
    "WHERE n % 9973 = 0 GROUP BY part ORDER BY part"
).fetchall()
expected_per_file = [
    (part, sum(1 for n in range(part * ROWS, part * ROWS + ROWS) if n % 9973 == 0)) for part in range(FILES)
]
assert per_file == expected_per_file, f"the filtered read gave {per_file} rather than {expected_per_file}"
print(f"ok rows={rows}")
DUCKDB
  listings_before=$(grep -ac 'list-type=2' "$log")
  ranged_before=$(grep -ac -- '-> 206' "$log")
  closed_before=$(ss -tan state time-wait "( sport = :$PORT )" 2>/dev/null | tail -n +2 | wc -l)
  docker run --rm --network host -v "$work:/w" python:3.12-slim \
    sh -c "pip install -q duckdb==$DUCKDB_VERSION pyarrow boto3 && python /w/duck.py" >"$work/duck.out" 2>&1
  sleep 1
  if grep -q '^ok ' "$work/duck.out"; then
    listings=$(( $(grep -ac 'list-type=2' "$log") - listings_before ))
    ranged=$(( $(grep -ac -- '-> 206' "$log") - ranged_before ))
    closed=$(( $(ss -tan state time-wait "( sport = :$PORT )" 2>/dev/null | tail -n +2 | wc -l) - closed_before ))
    if [ "$listings" -lt 1 ]; then
      fail "duckdb: the answer is right but no listing was made; the wildcard did not go through ListObjectsV2"
    elif [ "$ranged" -lt 100 ]; then
      fail "duckdb: only $ranged ranged reads; parquet was downloaded whole rather than read by range"
    elif [ "$closed" -gt 0 ]; then
      # The session cycle, and the reason this consumer was worth writing. A server that ends the
      # connection after each read makes a query of several hundred ranges into several hundred
      # handshakes; before M-272 that is exactly what happened, and nothing here could see it.
      fail "duckdb: $ranged ranged reads and this server closed $closed connections; keep-alive is not being honoured"
    else
      pass "duckdb: $listings listings, $ranged ranged reads, and not one connection closed from this end"
    fi
  else
    fail "duckdb: glob and filtered read"
    tail -12 "$work/duck.out" | sed 's/^/          /'
  fi
else
  skip "duckdb" "image unavailable"
fi

# --- DuckDB writing: COPY TO, and the listing that guards an overwrite (M-273) -----------------
#
# The other direction of the same consumer. Two things were worth measuring before writing this,
# and one of them contradicted the task it came from:
#
#   * a single-file `COPY … TO` **overwrites without asking anything**. No `HEAD`, no conditional
#     header - the key is simply written over. The existence check the task expected is not there;
#   * a partitioned `COPY` checks first, and it checks with a **listing**: one `ListObjectsV2` over
#     the prefix, and a refusal from DuckDB if anything came back. So the client refusing is an
#     oracle for our listing being truthful - a store that answered "empty" for a prefix full of
#     files would have that refusal turn into a silent overwrite of somebody's dataset.
#
# The pair is asserted together on purpose: the first `COPY` into a fresh prefix must be accepted
# and the second into the same prefix refused. A refusal on its own would also be produced by a
# store that refuses everything.
if have_image python:3.12-slim; then
  cat > "$work/duckwrite.py" <<'DUCKWRITE'
import boto3
import duckdb

ENDPOINT = "http://127.0.0.1:19200"
BUCKET = "consumers"

client = boto3.client(
    "s3",
    endpoint_url=ENDPOINT,
    aws_access_key_id="bochkaadmin",
    aws_secret_access_key="bochkasecret",
    region_name="us-east-1",
)
try:
    client.create_bucket(Bucket=BUCKET)
except client.exceptions.ClientError:
    pass

connection = duckdb.connect()
connection.execute("INSTALL httpfs; LOAD httpfs;")
for setting in (
    "SET s3_endpoint='127.0.0.1:19200'",
    "SET s3_use_ssl=false",
    "SET s3_url_style='path'",
    "SET s3_access_key_id='bochkaadmin'",
    "SET s3_secret_access_key='bochkasecret'",
    "SET s3_region='us-east-1'",
):
    connection.execute(setting)

# Written, then written over. The second value is what has to come back: a store that kept the
# first would look identical to one that lost the second until somebody read it.
connection.execute("COPY (SELECT 1 AS n) TO 's3://consumers/copy/one.parquet' (FORMAT parquet)")
connection.execute("COPY (SELECT 2 AS n) TO 's3://consumers/copy/one.parquet' (FORMAT parquet)")
after = connection.execute("SELECT n FROM read_parquet('s3://consumers/copy/one.parquet')").fetchall()
assert after == [(2,)], f"the overwrite left {after} rather than the row it wrote last"

# A partitioned write, whose keys carry `=` and reach the wire percent-encoded (`p%3D0`). Reading
# them back through a wildcard is what says the encoding survived the round trip in both places.
connection.execute(
    "COPY (SELECT i AS n, i % 3 AS p FROM range(30000) t(i)) "
    "TO 's3://consumers/copy/parts' (FORMAT parquet, PARTITION_BY (p))"
)
rows = connection.execute("SELECT count(*) FROM read_parquet('s3://consumers/copy/parts/*/*.parquet')").fetchone()[0]
assert rows == 30000, f"the partitioned write reads back as {rows} rows rather than 30000"

# And the same write again, which must be refused - by DuckDB, on the strength of what our listing
# said. The pair is the point: accepted into an empty prefix, refused into the one just filled.
try:
    connection.execute(
        "COPY (SELECT i AS n, i % 3 AS p FROM range(300) t(i)) "
        "TO 's3://consumers/copy/parts' (FORMAT parquet, PARTITION_BY (p))"
    )
    raise AssertionError("a second partitioned COPY into a full prefix was accepted: the listing came back empty")
except duckdb.IOException as refused:
    assert "not empty" in str(refused), f"refused for the wrong reason: {refused}"

print("ok overwrite=2 partitioned=30000")
DUCKWRITE
  listings_before=$(grep -ac 'list-type=2' "$log")
  writes_before=$(grep -ac 'handled PUT' "$log")
  docker run --rm --network host -v "$work:/w" python:3.12-slim \
    sh -c "pip install -q duckdb==$DUCKDB_VERSION boto3 && python /w/duckwrite.py" >"$work/duckwrite.out" 2>&1
  if grep -q '^ok ' "$work/duckwrite.out"; then
    listings=$(( $(grep -ac 'list-type=2' "$log") - listings_before ))
    writes=$(( $(grep -ac 'handled PUT' "$log") - writes_before ))
    if [ "$listings" -lt 1 ]; then
      fail "duckdb write: the refusal happened without a listing; something other than this store decided it"
    elif [ "$writes" -lt 4 ]; then
      fail "duckdb write: only $writes objects were written; the partitioned COPY did not reach this store"
    else
      pass "duckdb write: $writes objects written, and a second partitioned COPY refused on $listings listings"
    fi
  else
    fail "duckdb write: COPY TO and the overwrite check"
    tail -12 "$work/duckwrite.out" | sed 's/^/          /'
  fi
else
  skip "duckdb write" "image unavailable"
fi

# --- DuckDB writing in parts: the multipart upload a data engine makes (M-297) -----------------
#
# Multipart is checked elsewhere in this repository by clients that were told to do it - `aws-cli`
# and `mc` with a payload over their thresholds. That is a different question from this one. Here
# nobody asks for parts: an engine writes a file it cannot hold in memory, its own uploader decides
# to split, and the store has to accept parts arriving out of order from several threads and hand
# back one object.
#
# Measured before this was written, because the task assumed the sections above already reached it
# and they do not: a `COPY` of 1.6 MB goes as one `PUT` with a plain `ETag`. What decides the parts
# is the client's version, and it changed under this section once already:
#
#   * DuckDB 1.x cut parts itself at `s3_uploader_max_filesize / 10000`: 8 MB as shipped, 5 MiB
#     with the ceiling lowered to 50 GB, which is what this section used to do - about 23 MB of
#     parquet arrived as five parts of 5.25 MiB, from some 25 smaller writes;
#   * DuckDB 2.0 hands every write that is bigger than a part straight to the uploader as one part,
#     and its new async write queue coalesces the writer's buffers, for a remote file system, into
#     writes of 8 to 16 MiB with a smaller last one (`REMOTE_COALESCE_THRESHOLD` and
#     `DRAIN_TASK_BYTE_BUDGET` in v2.0.0). So the parts are the queue's writes - 8.4 to 13.2 MiB
#     measured, and the ceiling no longer matters - and where they fall depends on how far the
#     drain lagged. The same 23 MB came out as 3 parts on
#     most runs and as 2 on some (one 9.16 + 4.05 MiB coalesced), and the assertion below failed on
#     unrelated pull requests from 21.10, when 2.0.0 was released and pip picked it up.
#
# Hence the size: with no part over 16 MiB, ~67 MiB cannot arrive in fewer than five parts (the
# first CI run of this shape got six) - far enough from the `>= 3` below that timing cannot reach
# it. The alternative, `SET async_threads=0`, makes the parts deterministic by making the writes
# synchronous, and the writes that are no longer concurrent are the subject of this section.
#
# `COMPRESSION uncompressed` is not decoration either: the size above is the uncompressed size, and
# with the default codec the same rows are smaller by an amount nobody here has measured - which is
# a margin this section would be quietly giving away.
if have_image python:3.12-slim; then
  cat > "$work/duckparts.py" <<'DUCKPARTS'
import boto3
import duckdb

ENDPOINT = "http://127.0.0.1:19200"
BUCKET = "consumers"
ROWS = 900000

client = boto3.client(
    "s3",
    endpoint_url=ENDPOINT,
    aws_access_key_id="bochkaadmin",
    aws_secret_access_key="bochkasecret",
    region_name="us-east-1",
)
try:
    client.create_bucket(Bucket=BUCKET)
except client.exceptions.ClientError:
    pass

connection = duckdb.connect()
connection.execute("INSTALL httpfs; LOAD httpfs;")
for setting in (
    "SET s3_endpoint='127.0.0.1:19200'",
    "SET s3_use_ssl=false",
    "SET s3_url_style='path'",
    "SET s3_access_key_id='bochkaadmin'",
    "SET s3_secret_access_key='bochkasecret'",
    "SET s3_region='us-east-1'",
):
    connection.execute(setting)

connection.execute(
    "COPY (SELECT i AS n, hash(i)::VARCHAR AS a, hash(i * 7)::VARCHAR AS b, hash(i * 13)::VARCHAR AS c "
    f"FROM range({ROWS}) t(i)) "
    "TO 's3://consumers/parts/big.parquet' (FORMAT parquet, COMPRESSION uncompressed)"
)

head = client.head_object(Bucket=BUCKET, Key="parts/big.parquet")
etag = head["ETag"].strip('"')
assert "-" in etag, f"the object was written whole: ETag {etag} - this section did not reach multipart"
parts = int(etag.rsplit("-", 1)[1])
assert parts >= 3, f"only {parts} parts; the uploader did not really split"

# Read back through the same store, and compared with arithmetic rather than with a second query:
# the sum of the first ROWS integers is known without asking anybody who might be wrong in the
# same way twice.
rows, total = connection.execute(
    "SELECT count(*), sum(n) FROM read_parquet('s3://consumers/parts/big.parquet')"
).fetchone()
assert rows == ROWS, f"the assembled object reads back as {rows} rows rather than {ROWS}"
expected = ROWS * (ROWS - 1) // 2
assert total == expected, f"the assembled object sums to {total} rather than {expected}: parts were joined in the wrong order"

print(f"ok parts={parts} bytes={head['ContentLength']} rows={rows}")
DUCKPARTS
  creates_before=$(grep -ac 'uploads' "$log")
  parts_before=$(grep -ac 'partNumber=' "$log")
  completes_before=$(grep -acE 'POST [^ ]*uploadId=' "$log")
  docker run --rm --network host -v "$work:/w" python:3.12-slim \
    sh -c "pip install -q duckdb==$DUCKDB_VERSION boto3 && python /w/duckparts.py" >"$work/duckparts.out" 2>&1
  if grep -q '^ok ' "$work/duckparts.out"; then
    creates=$(( $(grep -ac 'uploads' "$log") - creates_before ))
    uploaded=$(( $(grep -ac 'partNumber=' "$log") - parts_before ))
    completes=$(( $(grep -acE 'POST [^ ]*uploadId=' "$log") - completes_before ))
    # All three, because each alone has a green way of being wrong: parts without a completion is
    # an upload nobody finished, and a completion without parts is a client that gave up and wrote
    # the file whole while the assertions above still passed on somebody else's object.
    if [ "$creates" -lt 1 ] || [ "$uploaded" -lt 3 ] || [ "$completes" -lt 1 ]; then
      fail "duckdb parts: $creates uploads created, $uploaded parts, $completes completed - not a multipart upload"
    else
      pass "duckdb parts: $(sed -n 's/^ok //p' "$work/duckparts.out"), $uploaded parts uploaded and $completes completed"
    fi
  else
    fail "duckdb parts: an engine splitting a file of its own accord"
    tail -12 "$work/duckparts.out" | sed 's/^/          /'
  fi
else
  skip "duckdb parts" "image unavailable"
fi

# --- the same commit protocol, through the terminator people actually run (M-299) --------------
#
# Every section above talks plain http to a server on a loopback port. That is not how any of this
# is deployed, and this project already paid for the difference once: `aws-cli` sends its body with
# a trailer **only** over TLS, and the two defects that found lived in exactly the path no harness
# went down (M-219, M-220).
#
# So the delta-rs race is run a second time, over TLS, through `deploy/nginx/nginx.conf` - the
# deployment's own configuration mounted rather than a small one written for this test. A proxy
# written here would prove that some proxy works.
#
# Its own server on its own port, because that configuration names its upstream (`127.0.0.1:9000`)
# and rewriting the file to point elsewhere would be testing a file nobody deploys. The section is
# therefore self-contained: its own store, its own log, its own conflicts counted in it. Only the
# ports nginx listens on are moved, and the helper refuses a copy that differs in anything else.
if have_image nginx:alpine && have_image alpine/openssl:latest && have_image python:3.12-slim; then
  tls_home="$work/tls-data"
  tls_log="$work/tls-bochka.log"
  BOCHKA_PORT=9000 BOCHKA_BIND_ADDRESS=127.0.0.1 BOCHKA_LOG=1 BOCHKA_DATA_DIR="$tls_home" \
    "$root/bochka-app/build/install/bochka-app/bin/bochka-app" >"$tls_log" 2>&1 &
  tls_server_pid=$!
  for _ in $(seq 1 50); do
    (exec 3<>/dev/tcp/127.0.0.1/9000) 2>/dev/null && break
    sleep 0.2
  done

  mkdir -p "$work/tls"
  # nginx:alpine carries no openssl binary, so the certificate comes from an image that does.
  docker run --rm -v "$work/tls:/tls" alpine/openssl:latest \
    req -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
    -keyout /tls/key.pem -out /tls/cert.pem >/dev/null 2>&1
  docker rm -f bochka-consumers-tls >/dev/null 2>&1
  shipped_nginx_conf "$work/nginx.conf" "$TLS_PORT" "$PLAIN_PORT" &&
    docker run -d --name bochka-consumers-tls --network host \
      -v "$work/nginx.conf:/etc/nginx/nginx.conf:ro" \
      -v "$work/tls:/etc/nginx/tls:ro" nginx:alpine >/dev/null 2>&1
  for _ in $(seq 1 25); do
    (exec 3<>/dev/tcp/127.0.0.1/"$TLS_PORT") 2>/dev/null && break
    sleep 0.2
  done

  if ! (exec 3<>/dev/tcp/127.0.0.1/9000) 2>/dev/null; then
    fail "delta-rs over TLS: the second store did not come up"
    tail -5 "$tls_log" | sed 's/^/          /'
  elif ! (exec 3<>/dev/tcp/127.0.0.1/"$TLS_PORT") 2>/dev/null; then
    fail "delta-rs over TLS: nginx from deploy/ did not come up on $TLS_PORT"
    docker logs bochka-consumers-tls 2>&1 | tail -5 | sed 's/^/          /'
    who_holds "$TLS_PORT" 2>&1 | sed 's/^/          /'
  else
    cat > "$work/deltatls.py" <<'DELTATLS'
import concurrent.futures as cf
import os

import boto3
import pyarrow as pa
import urllib3
from deltalake import CommitProperties, DeltaTable, write_deltalake

urllib3.disable_warnings()

ENDPOINT = os.environ["ENDPOINT"]
BUCKET = "consumers"
URI = f"s3://{BUCKET}/race-tls"
WRITERS, EACH = 6, 3

OPTIONS = {
    "AWS_ENDPOINT_URL": ENDPOINT,
    "AWS_ACCESS_KEY_ID": "bochkaadmin",
    "AWS_SECRET_ACCESS_KEY": "bochkasecret",
    "AWS_REGION": "us-east-1",
    "conditional_put": "etag",
    # The certificate is generated a few lines above this file and trusted by nobody. Saying so
    # here rather than turning verification off globally: this is the only endpoint that gets it.
    "allow_invalid_certificates": "true",
}
RETRIES = CommitProperties(max_commit_retries=128)

boto3.client(
    "s3",
    endpoint_url=ENDPOINT,
    aws_access_key_id=OPTIONS["AWS_ACCESS_KEY_ID"],
    aws_secret_access_key=OPTIONS["AWS_SECRET_ACCESS_KEY"],
    region_name=OPTIONS["AWS_REGION"],
    verify=False,
).create_bucket(Bucket=BUCKET)


def append(writer: int) -> None:
    for round_ in range(EACH):
        write_deltalake(
            URI,
            pa.table({"n": [writer * 100 + round_], "who": [f"w{writer}"]}),
            storage_options=OPTIONS,
            mode="append",
            commit_properties=RETRIES,
        )


write_deltalake(URI, pa.table({"n": [0], "who": ["seed"]}), storage_options=OPTIONS, mode="overwrite")
with cf.ThreadPoolExecutor(WRITERS) as pool:
    list(pool.map(append, range(WRITERS)))

table = DeltaTable(URI, storage_options=OPTIONS).to_pyarrow_table()
rows = table.num_rows
writers = {w for w in table.column("who").to_pylist() if w != "seed"}
expected = 1 + WRITERS * EACH
assert rows == expected, f"the table holds {rows} rows and every commit that returned should make {expected}"
assert len(writers) == WRITERS, f"only {sorted(writers)} survived: a commit was lost rather than retried"
print(f"ok rows={rows} writers={len(writers)}")
DELTATLS
    docker run --rm --network host -v "$work:/w" -e ENDPOINT="https://127.0.0.1:$TLS_PORT" python:3.12-slim \
      sh -c "pip install -q deltalake pyarrow boto3 && python /w/deltatls.py" >"$work/deltatls.out" 2>&1
    if grep -q '^ok ' "$work/deltatls.out"; then
      # From the store's own log rather than from nginx: what has to be true is that the refusal
      # was decided here and survived the proxy, not that some 412 happened somewhere.
      conflicts=$(grep -ac 'race-tls/_delta_log.*-> 412' "$tls_log")
      # And nginx is asked whether it was in the path at all. A client on `--network host` can
      # reach the store's own port directly, so "the commits worked" is not evidence that anything
      # was terminated - this counts what the proxy handled, and names the protocol it spoke.
      docker logs bochka-consumers-tls >"$work/nginx.log" 2>&1
      proxied=$(grep -ac ' HTTP/' "$work/nginx.log")
      spoke=$(grep -aoE 'HTTP/[0-9.]+' "$work/nginx.log" | sort | uniq -c | tr -s ' \n' ' ')
      if [ "$proxied" -lt 1 ]; then
        fail "delta-rs over TLS: nginx handled nothing; the client did not go through the terminator"
      elif [ "$conflicts" -gt 0 ]; then
        pass "delta-rs over TLS: $conflicts refused 412 behind the deployment's nginx, which handled $proxied requests ($spoke)"
      else
        fail "delta-rs over TLS: the table is right but nobody was refused; the run exercised no conflict"
      fi
    else
      fail "delta-rs over TLS: concurrent appends through the terminator"
      tail -12 "$work/deltatls.out" | sed 's/^/          /'
    fi

    # boto3 through the same file (M-312). delta-rs does not send `Expect`, so the section above
    # went through `deploy/nginx/nginx.conf` for months while that file broke every boto3 upload:
    # it forwarded `Expect`, bochka answered `100 Continue`, and nginx relayed that as the final
    # response. The first upload on a connection hung, or the next one did. So: boto3 at its
    # defaults, two uploads in a row on one client, single-part and multipart - and the client is
    # asked whether it actually sent `Expect`, because a check that stops exercising the header
    # reads exactly like one that passes.
    cat > "$work/expecttls.py" <<'EXPECTTLS'
import os
import time

import boto3
import urllib3
from boto3.s3.transfer import TransferConfig
from botocore.config import Config

urllib3.disable_warnings()

s3 = boto3.client(
    "s3",
    endpoint_url=os.environ["ENDPOINT"],
    aws_access_key_id="bochkaadmin",
    aws_secret_access_key="bochkasecret",
    region_name="us-east-1",
    verify=False,
    # No retries: a retry on a fresh connection is exactly what hides a connection left waiting for
    # a response that already went by. The short read timeout keeps a hang from costing minutes.
    config=Config(retries={"max_attempts": 1, "mode": "standard"}, read_timeout=20),
)
sent_expect = []
s3.meta.events.register(
    "before-send.s3.*",
    lambda request, **_: sent_expect.append(request.headers.get("Expect")) and None,
)
s3.create_bucket(Bucket="expect")

files = {"single": 2 * 1024 * 1024, "multipart": 20 * 1024 * 1024}
for name, size in files.items():
    with open(f"/w/expect-{name}.bin", "wb") as f:
        f.write(os.urandom(size))

for name in ["single", "single", "multipart", "multipart"]:
    start = time.monotonic()
    key = f"{name}-{len(sent_expect)}"
    s3.upload_file(f"/w/expect-{name}.bin", "expect", key, Config=TransferConfig(max_concurrency=1))
    size = s3.head_object(Bucket="expect", Key=key)["ContentLength"]
    assert size == files[name], f"{key} came back as {size} bytes, not {files[name]}"
    print(f"{key}: {time.monotonic() - start:.1f}s", flush=True)

expects = sum(1 for e in sent_expect if e == b"100-continue" or e == "100-continue")
assert expects > 0, "boto3 sent no `Expect: 100-continue` at all; this run did not exercise the header"
print(f"ok uploads=4 expect={expects}")
EXPECTTLS
    docker run --rm --network host -v "$work:/w" -e ENDPOINT="https://127.0.0.1:$TLS_PORT" python:3.12-slim \
      sh -c "pip install -q boto3 && python /w/expecttls.py" >"$work/expecttls.out" 2>&1
    if grep -q '^ok ' "$work/expecttls.out"; then
      pass "boto3 over TLS: two single-part and two multipart uploads in a row through the deployment's nginx, $(grep -o 'expect=[0-9]*' "$work/expecttls.out") requests carrying Expect"
    else
      fail "boto3 over TLS: uploads with Expect: 100-continue through the deployment's nginx"
      tail -6 "$work/expecttls.out" | sed 's/^/          /'
    fi
  fi
  docker rm -f bochka-consumers-tls >/dev/null 2>&1
  [ -n "${tls_server_pid:-}" ] && kill "$tls_server_pid" 2>/dev/null
else
  skip "delta-rs over TLS" "image unavailable"
fi

echo
echo "passed $passed, failed $failed, skipped $skipped"
[ "$failed" -eq 0 ] || exit 1
