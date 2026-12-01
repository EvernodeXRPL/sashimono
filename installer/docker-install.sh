#!/bin/bash
# Rootless docker installation script (all downloads SHA-256 verified).
set -euo pipefail

docker_bin=$(realpath "$1")

DOCKER_VERSION="27.0.1"
DOCKER_TGZ_URL="https://download.docker.com/linux/static/stable/x86_64/docker-${DOCKER_VERSION}.tgz"
DOCKER_TGZ_SHA256="1e65f8bd3ac5ba8a4267a680a5427b59f8af1c1a3853bdbf77cdcaa33d5f6504"
DOCKER_ROOTLESS_TGZ_URL="https://download.docker.com/linux/static/stable/x86_64/docker-rootless-extras-${DOCKER_VERSION}.tgz"
DOCKER_ROOTLESS_TGZ_SHA256="772f4da6b1c684b9b499954741053c16c69d3528cbb1c35a13526102ff96bcdd"
ROOTLESSKIT_URL="https://github.com/EvernodeXRPL/rootlesskit/releases/download/v1.1.1-evernode-patch1/rootlesskit"
ROOTLESSKIT_SHA256="5e752c03f42bf55f99352aa7c71b26133cf4cbad4d652087edaaca4f0eb9dc98"

# Silently exit if docker_bin is not empty.
if [ -z "$(ls -A "$docker_bin" 2>/dev/null)" ]; then

    mkdir -p "$docker_bin"

    # Download docker packages into a tmp dir, verify SHA-256 digests, and extract into docker bin.
    echo "Installing rootless docker packages into $docker_bin"

    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT

    curl -fsSL -m 180 "$DOCKER_TGZ_URL" --output "$tmp/docker.tgz"
    sha256sum --status -c <<<"$DOCKER_TGZ_SHA256  $tmp/docker.tgz" || { echo "Error: docker-${DOCKER_VERSION}.tgz SHA-256 verification failed." >&2; exit 1; }

    curl -fsSL -m 180 "$DOCKER_ROOTLESS_TGZ_URL" --output "$tmp/rootless.tgz"
    sha256sum --status -c <<<"$DOCKER_ROOTLESS_TGZ_SHA256  $tmp/rootless.tgz" || { echo "Error: docker-rootless-extras-${DOCKER_VERSION}.tgz SHA-256 verification failed." >&2; exit 1; }

    # Override rootlesskit with our own version based on original rootlesskit v1.1.1
    # We need this custom version to have outbound ipv6 address support (https://github.com/EvernodeXRPL/rootlesskit/tree/outbound-addr-support)
    curl -fsSL -m 180 "$ROOTLESSKIT_URL" --output "$tmp/rootlesskit"
    sha256sum --status -c <<<"$ROOTLESSKIT_SHA256  $tmp/rootlesskit" || { echo "Error: rootlesskit SHA-256 verification failed." >&2; exit 1; }

    tar -zxf "$tmp/docker.tgz" --strip-components=1 -C "$docker_bin"
    tar -zxf "$tmp/rootless.tgz" --strip-components=1 -C "$docker_bin"
    install -m 0755 "$tmp/rootlesskit" "$docker_bin/rootlesskit"

    chown -R "$(id -u):$(id -g)" "$docker_bin"/*

fi

# Clear the image cache, so an upgrade also drops cache files in older layouts. Instances pull an image again when it isn't cached.
[ -d "$docker_bin" ] && rm -rf "$docker_bin/images" "$docker_bin/download-frozen-image-v2.sh"

exit 0
