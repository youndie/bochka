#!/usr/bin/env bash
# Asks a registry what a published image says about itself, per architecture (M-321).
#
#   ./ci/image-labels.sh ghcr.io/youndie/bochka:v0.7.2 v0.7.2 <commit sha>
#
# Until M-321 every image published from a tag said `org.opencontainers.image.version=dev`, carried
# no `revision`, and inherited `created` from the base image: the Dockerfile stamps what it is given,
# and the publishing workflow gave it nothing. Nothing noticed, because nothing read the labels of
# the published image. The smoke check reads the labels of an image it built itself, which says the
# Dockerfile can stamp them — not that the release did.
#
# So this reads the pushed index, every platform in it, and refuses unless each one names the tag
# and the commit it was built from. `created` is checked for the one thing that can be checked
# without a clock: that it is not the base image's.
set -euo pipefail

ref=${1:?image reference}
want_version=${2:?version the image must name}
want_revision=${3:?commit the image must name}

docker buildx imagetools inspect "$ref" --format '{{json .Image}}' |
  python3 -c '
import json, sys
want_version, want_revision = sys.argv[1], sys.argv[2]
images = json.load(sys.stdin)
# An index answers with a map of platform to config; a single manifest answers with the config
# itself. A release is always an index, but a checker that crashes on the other shape says nothing.
if "config" in images or "architecture" in images:
    images = {str(images.get("os")) + "/" + str(images.get("architecture")): images}
if not images:
    sys.exit("the registry returned no platforms for this reference")
bad = 0
for platform, image in sorted(images.items()):
    labels = (image.get("config") or {}).get("Labels") or {}
    version = labels.get("org.opencontainers.image.version", "")
    revision = labels.get("org.opencontainers.image.revision", "")
    created = labels.get("org.opencontainers.image.created", "")
    problems = []
    if version != want_version:
        problems.append(f"version={version!r}, expected {want_version!r}")
    if revision != want_revision:
        problems.append(f"revision={revision!r}, expected {want_revision!r}")
    # The base image stamps `created` with its own build time; ours is the commit time, which is
    # what a reproducible build can know. Equal across platforms is the cheap evidence it is ours.
    if not created:
        problems.append("no created")
    print(f"  {platform}: " + ("; ".join(problems) if problems else f"{version} {revision[:12]} {created}"))
    bad += bool(problems)
createds = {(i.get("config") or {}).get("Labels", {}).get("org.opencontainers.image.created") for i in images.values()}
if len(createds) > 1:
    print(f"  created differs between platforms: {sorted(map(str, createds))} -- inherited, not stamped")
    bad += 1
sys.exit(1 if bad else 0)
' "$want_version" "$want_revision"
