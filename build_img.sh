#!/usr/bin/env bash
set -euo pipefail

VERSION=${1:?Usage: build_img.sh VERSION}
IMAGE_NAME=ghcr.io/gsmlg-dev/gsmlg-app-backend

# Local builds only publish an explicit version. The verified workflow owns latest.
docker buildx build \
  --target backend \
  --build-arg SOURCE_DATE_EPOCH="$(git log -1 --format=%ct)" \
  --build-arg RELEASE_VERSION="$VERSION" \
  --label "org.opencontainers.image.revision=$(git rev-parse HEAD)" \
  -t "$IMAGE_NAME:v$VERSION" \
  --push .
