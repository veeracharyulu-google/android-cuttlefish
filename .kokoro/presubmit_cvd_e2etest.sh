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

set -o errexit -o nounset -o pipefail

function print_usage() {
  >&2 echo "usage: $0 [-c <config>] [-i <runner_index>] [-n <runners_total>]"
}

config="cvd"
runner_index="1"
runners_total="1"

while getopts ":c:i:n:" opt; do
  case "${opt}" in
    c)
      config="${OPTARG}"
      ;;
    i)
      runner_index="${OPTARG}"
      ;;
    n)
      runners_total="${OPTARG}"
      ;;
    \?)
      echo "Invalid option: ${OPTARG}" >&2
      print_usage
      exit 1
      ;;
    :)
      echo "Invalid option: ${OPTARG} requires an argument" >&2
      print_usage
      exit 1
      ;;
  esac
done

echo "config: ${config}"
echo "runner_index: ${runner_index}"
echo "runners_total: ${runners_total}"

readonly PKGS_DIR="${KOKORO_GFILE_DIR:-}/github/android-cuttlefish"

debs="$(find "${PKGS_DIR}" -maxdepth 1 -name '*.deb' 2>/dev/null || true)"
if [[ -z "${debs}" ]]; then
  echo "Error: no package found in ${PKGS_DIR}!" >&2
  exit 1
fi
echo "Packages found in ${PKGS_DIR}:"
echo "${debs}"

# realpath .kokoro/..
REPO_DIR="$(realpath "$(dirname "$0")"/..)"
TOOL_DIR="${REPO_DIR}/tools"

rbe_pkg_tmpdir=""
rbe_removed_dockerenv=false
function cleanup_rbe_tmp() {
  set +e
  if [[ "${rbe_removed_dockerenv}" == true ]] && [[ ! -e /.dockerenv ]]; then
    touch /.dockerenv 2>/dev/null || true
  fi
  if [[ -n "${rbe_pkg_tmpdir}" ]]; then
    rm -rf "${rbe_pkg_tmpdir}"
  fi
  rm -f "${REPO_DIR}/e2etests"/bazel-* 2>/dev/null || true
}
trap cleanup_rbe_tmp EXIT

function make_traversable() {
  local dir
  dir="$(realpath "$1")"
  while [[ "${dir}" != "/" ]]; do
    chmod a+rx "${dir}" 2>/dev/null || true
    dir="$(dirname "${dir}")"
  done
}

function unmount_rbe_ro_etc_files() {
  local f
  for f in "$@"; do
    if mountpoint -q "${f}" 2>/dev/null; then
      umount "${f}" || umount -l "${f}"
    fi
  done
}

function configure_rbe_proxy_and_sudoers() {
  cat > /etc/sudoers.d/kokoro-rbe-env <<'EOF'
Defaults always_set_home
Defaults env_keep += "SSL_CERT_FILE CURL_CA_BUNDLE REQUESTS_CA_BUNDLE NODE_EXTRA_CA_CERTS HTTPLIB2_CA_CERTS CLOUDSDK_CORE_CUSTOM_CA_CERTS_FILE JAVA_TOOL_OPTIONS GRPC_DEFAULT_SSL_ROOTS_FILE_PATH APT_CONFIG NETWORK_PROXY_ENABLED HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy DEBIAN_FRONTEND"
EOF
  chmod 0440 /etc/sudoers.d/kokoro-rbe-env
  visudo -cf /etc/sudoers.d/kokoro-rbe-env

  if [[ -f /var/cache/proxy.crt ]]; then
    chmod a+r /var/cache/proxy.crt* 2>/dev/null || true
    if ! grep -q '^ca_certificate *= */var/cache/proxy\.crt$' /etc/wgetrc 2>/dev/null; then
      echo 'ca_certificate = /var/cache/proxy.crt' >> /etc/wgetrc
    fi
    mkdir -p /usr/local/share/ca-certificates
    cp /var/cache/proxy.crt /usr/local/share/ca-certificates/rbe-proxy.crt
    if command -v update-ca-certificates >/dev/null 2>&1; then
      update-ca-certificates
    fi
  fi
}

function prepare_rbe_cvd_host() {
  local src_pkgdir="$1"

  unmount_rbe_ro_etc_files /etc/passwd /etc/group

  if [[ -f /var/cache/proxy.crt ]]; then
    chmod a+r /var/cache/proxy.crt* 2>/dev/null || true
    cat > /etc/apt/apt.conf.d/99kokoro-proxy-ca <<'EOF'
Acquire::https::CaInfo "/var/cache/proxy.crt";
EOF
  fi

  export DEBIAN_FRONTEND=noninteractive
  apt-get update

  local extra_pkgs=()
  if apt-cache show libasound2t64 >/dev/null 2>&1; then
    extra_pkgs+=(libasound2t64)
  else
    extra_pkgs+=(libasound2)
  fi
  if apt-cache show lsb-base >/dev/null 2>&1; then
    extra_pkgs+=(lsb-base)
  fi

  apt-get install -y \
    aapt \
    adb \
    ca-certificates \
    curl \
    default-jre-headless \
    git \
    iproute2 \
    kmod \
    libegl1 \
    libgbm1 \
    libgles2 \
    libglvnd0 \
    libpulse0 \
    libvulkan-dev \
    libvulkan1 \
    mesa-utils \
    mesa-vulkan-drivers \
    patch \
    procps \
    python3 \
    qemu-system-arm \
    qemu-system-x86 \
    qemu-utils \
    sudo \
    unzip \
    vulkan-tools \
    vulkan-validationlayers \
    wget \
    zip \
    "${extra_pkgs[@]}"

  configure_rbe_proxy_and_sudoers

  # Cuttlefish's adb_flags.cpp disables adb_connector whenever
  # IsRunningInContainer() sees /.dockerenv, causing `adb wait-for-device` to
  # time out on RBE host-container runs (e.g. graphics_tests / RunXts). Remove
  # /.dockerenv and pair with DISABLE_CROSVM_SANDBOX=true so crosvm keeps
  # --enable_sandbox=false safely inside the RBE container.
  if [[ -e /.dockerenv ]]; then
    if mountpoint -q /.dockerenv 2>/dev/null; then
      umount /.dockerenv || umount -l /.dockerenv || true
    fi
    rm -f /.dockerenv && rbe_removed_dockerenv=true
  fi

  getent group kvm >/dev/null 2>&1 || groupadd -r kvm

  rbe_pkg_tmpdir="$(mktemp -d -t cvd_pkgs.XXXXXX)"
  cp "${src_pkgdir}"/*.deb "${rbe_pkg_tmpdir}/"
  chmod a+rx "${rbe_pkg_tmpdir}"
  chmod a+r "${rbe_pkg_tmpdir}"/*.deb

  local pkg
  for pkg in cuttlefish-base cuttlefish-metrics cuttlefish-user; do
    echo "Installing package: ${pkg}"
    apt-get install -y "${rbe_pkg_tmpdir}/${pkg}"_*_*64.deb
  done

  if ! ip link show cvd-ebr >/dev/null 2>&1; then
    /etc/init.d/cuttlefish-host-resources start
  fi

  local d
  for d in vhost-vsock vhost-net kvm; do
    ls -l "/dev/${d}"
    chmod a+rw "/dev/${d}"
  done

  if ! /etc/init.d/cuttlefish-operator status >/dev/null 2>&1; then
    /etc/init.d/cuttlefish-operator start
  fi
  local i
  for i in $(seq 1 10); do
    [[ -S /run/cuttlefish/operator ]] && break
    sleep 0.5
  done
  ls -la /run/cuttlefish || true
  if [[ -f /run/cuttlefish/operator.log ]]; then
    cat /run/cuttlefish/operator.log || true
  fi
  /etc/init.d/cuttlefish-operator status

  VK_LOADER_DEBUG=error,warn vulkaninfo --summary 2>&1 || true

  getent group kokoro >/dev/null 2>&1 || groupadd kokoro
  if ! id -u testrunner >/dev/null 2>&1; then
    useradd -G kvm,cvdnetwork,kokoro -m testrunner
  fi
  chmod a+rx /home/testrunner

  if [[ -L /usr/local/bin/bazel ]] && [[ "$(readlink -f /usr/local/bin/bazel)" == /usr/local/bazel/* ]]; then
    rm -f /usr/local/bin/bazel
  fi
}

if [[ "${KOKORO_JOB_CLUSTER:-}" == "RBE" ]]; then
  prepare_rbe_cvd_host "${PKGS_DIR}"

  make_traversable "${REPO_DIR}"
  make_traversable "$(pwd -P)"
  chgrp -R kokoro "${REPO_DIR}"
  chgrp kokoro .
  chmod -R g+w "${REPO_DIR}"
  chmod g+w .

  if ! command -v bazel >/dev/null 2>&1; then
    if [[ "${EUID}" -eq 0 ]]; then
      DEBIAN_FRONTEND=noninteractive "${TOOL_DIR}/buildutils/installbazel.sh"
    else
      sudo -E DEBIAN_FRONTEND=noninteractive "${TOOL_DIR}/buildutils/installbazel.sh"
    fi
  fi

  test_exit_code=0
  sudo -H -u testrunner CREDENTIAL_SOURCE=gce DISABLE_CROSVM_SANDBOX=true "${TOOL_DIR}/testutils/runcvde2etests_v2.sh" \
    -c "${config}" \
    -i "${runner_index}" \
    -n "${runners_total}" || test_exit_code=$?

  if [[ "${test_exit_code}" -ne 0 ]] && [[ -d kokoro_test_results ]]; then
    echo "=== Diagnostics for failed tests (exit code ${test_exit_code}) ==="
    df -h / /dev/shm /tmp || true
    /etc/init.d/cuttlefish-operator status || true
    for xml in $(find kokoro_test_results -name sponge_log.xml | sort); do
      test_dir="$(dirname "${xml}")"
      if grep -qE '<(failure|error)\b|failures="[1-9]|errors="[1-9]|TIMEOUT' "${xml}" \
         || grep -qE 'TIMEOUT|FAIL:' "${test_dir}/sponge_log.log" 2>/dev/null; then
        echo "=== FAILED TEST DIR: ${test_dir} ==="
        for log_file in "${test_dir}/sponge_log.log" \
          $(find "${test_dir}" -type f \( -name 'launcher.log' -o -name 'assemble_cvd.log' -o -name 'fetch.log' -o -name 'kernel.log' \) | sort); do
          if [[ -f "${log_file}" ]]; then
            echo "--- tail -n 100 ${log_file} ---"
            tail -n 100 "${log_file}" || true
          fi
        done
      fi
    done
  fi
  exit "${test_exit_code}"
fi

# Add test user to the kokoro group so it has access to the source dir
"${TOOL_DIR}/testutils/prepare_host.sh" -d "${PKGS_DIR}" -u testrunner -g kokoro

# Allow kokoro group to the source dir:
sudo chmod -R g+w /tmpfs/src

# Install bazel
command -v bazel &> /dev/null || sudo "${TOOL_DIR}/buildutils/installbazel.sh"

# Run as different user without sudo privileges
sudo -u testrunner CREDENTIAL_SOURCE=gce "${TOOL_DIR}/testutils/runcvde2etests_v2.sh" \
  -c ${config} \
  -i ${runner_index} \
  -n ${runners_total}
