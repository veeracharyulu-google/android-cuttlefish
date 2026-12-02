#!/usr/bin/env bash

# Copyright (C) 2026 The Android Open Source Project
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -o errexit -o nounset -o pipefail -o xtrace

# realpath .kokoro/..
REPO_DIR="$(realpath "$(dirname "$0")"/..)"
TOOL_DIR="${REPO_DIR}/tools"

if [[ -r /etc/os-release ]]; then
    source /etc/os-release
fi

if [[ "${VERSION_ID:-}" == "12" ]]; then
    CACHE_CONFIG_FILE="${REPO_DIR}/.config/cache-config.env"
elif [[ "${VERSION_ID:-}" == "13" ]]; then
    CACHE_CONFIG_FILE="${REPO_DIR}/.config/cache-config-debian-13.env"
else
    echo "Unsupported Debian version: ${VERSION_ID:-unknown}" >&2
    exit 1
fi
readonly CACHE_CONFIG_FILE

if [ -f "$CACHE_CONFIG_FILE" ]; then
    source "$CACHE_CONFIG_FILE"
fi

if [[ "${KOKORO_JOB_CLUSTER:-}" == "RBE" ]]; then
    export DEBIAN_FRONTEND=noninteractive
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0=safe.directory
    export GIT_CONFIG_VALUE_0="${REPO_DIR}"
    export HOME="${HOME:-/root}"
    mkdir -p "${HOME}"
    echo 'DEBUILD_PRESERVE_ENV=yes' >> "${HOME}/.devscripts"
    echo 'DEBUILD_PRESERVE_ENV=yes' >> /etc/devscripts.conf
    cat <<'EOF' > /etc/apt/apt.conf.d/99kokoro-rbe
APT::Install-Recommends "false";
APT::Install-Suggests "false";
EOF
    if ! command -v sudo >/dev/null 2>&1 && [[ "$(id -u)" -eq 0 ]]; then
        cat <<'EOF' > /usr/local/bin/sudo
#!/bin/sh
exec "$@"
EOF
        chmod +x /usr/local/bin/sudo
    fi
    apt-get update -y
    apt-get install -y ca-certificates curl git wget
    if [[ -f /var/cache/proxy.crt ]]; then
        cp /var/cache/proxy.crt /usr/local/share/ca-certificates/rbe-proxy.crt
        update-ca-certificates
        echo 'ca_certificate = /var/cache/proxy.crt' >> /etc/wgetrc
        echo 'ca_certificate = /var/cache/proxy.crt' >> "${HOME}/.wgetrc"
        export CURL_CA_BUNDLE="${CURL_CA_BUNDLE:-/var/cache/proxy.crt}"
        export NODE_EXTRA_CA_CERTS="${NODE_EXTRA_CA_CERTS:-/var/cache/proxy.crt}"
        export GIT_SSL_CAINFO="${GIT_SSL_CAINFO:-/var/cache/proxy.crt}"
    fi
    "${TOOL_DIR}/buildutils/setup_build_env.sh"
    (cd "${REPO_DIR}/base/cvd" && bazel build //:build_compilation_mode_txt)
fi

"${TOOL_DIR}/buildutils/build_packages.sh" -r "${BAZEL_REMOTE_CACHE}" -c "${CACHE_VERSION}"

if [[ "${VERSION_ID:-}" == "13" ]]; then
    "${TOOL_DIR}/buildutils/build_package.sh" "${REPO_DIR}/container"
fi
