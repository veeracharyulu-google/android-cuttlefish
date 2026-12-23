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

readonly CONFIG_PODCVD="podcvd"
readonly CONFIG_PODCVD_WITH_GPU="podcvd_with_gpu"

config="${CONFIG_PODCVD}"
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

case "${config}" in
  "${CONFIG_PODCVD}" | "${CONFIG_PODCVD_WITH_GPU}") ;;
  *)
    echo "ERROR: invalid configuration name '${config}'" >&2
    print_usage
    exit 1
    ;;
esac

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
rbe_ext4_img=""
rbe_ext4_root=""
rbe_ext4_mounted=false
rbe_loop_dev=""
rbe_bind_mounts=()

function cleanup_rbe() {
  set +e
  if [[ -n "${rbe_pkg_tmpdir}" ]]; then
    rm -rf "${rbe_pkg_tmpdir}"
  fi
  if [[ "${rbe_ext4_mounted}" == true ]]; then
    if id testrunner >/dev/null 2>&1; then
      local testrunner_uid
      testrunner_uid="$(id -u testrunner)"
      sudo -H -u testrunner \
        CONTAINERS_STORAGE_CONF="/tmp/podcvd-podman-config/storage.conf" \
        XDG_RUNTIME_DIR="/run/user/${testrunner_uid}" \
        podcvd clear >/dev/null 2>&1 || true
      sudo -H -u testrunner \
        CONTAINERS_STORAGE_CONF="/tmp/podcvd-podman-config/storage.conf" \
        XDG_RUNTIME_DIR="/run/user/${testrunner_uid}" \
        podman system reset --force >/dev/null 2>&1 || true
    fi
    local mp
    for mp in "${rbe_bind_mounts[@]}"; do
      umount -l "${mp}" >/dev/null 2>&1 || true
    done
    umount -l "${rbe_ext4_root}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${rbe_loop_dev}" ]]; then
    losetup -d "${rbe_loop_dev}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${rbe_ext4_img}" ]]; then
    rm -f "${rbe_ext4_img}" || true
  fi
  rm -f "${REPO_DIR}/e2etests"/bazel-* 2>/dev/null || true
}
trap cleanup_rbe EXIT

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

function prepare_rbe_podcvd_pre() {
  if ! grep -q 'metadata\.google\.internal' /etc/hosts; then
    echo '169.254.169.254 metadata.google.internal metadata' >> /etc/hosts || true
  fi

  unmount_rbe_ro_etc_files \
    /etc/passwd /etc/group /etc/shadow /etc/gshadow /etc/subuid /etc/subgid

  if [[ -f /var/cache/proxy.crt ]]; then
    chmod a+r /var/cache/proxy.crt* 2>/dev/null || true
    cat > /etc/apt/apt.conf.d/99kokoro-proxy-ca <<'EOF'
Acquire::https::CaInfo "/var/cache/proxy.crt";
EOF
  fi

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    aapt \
    adb \
    ca-certificates \
    curl \
    default-jre-headless \
    e2fsprogs \
    fuse-overlayfs \
    git \
    gnupg \
    iproute2 \
    kmod \
    procps \
    python3 \
    slirp4netns \
    sudo \
    unzip \
    wget \
    zip
  apt-get install -y podman
  mount --make-rshared / || true
  # On RBE GPU pools (runtime: "nvidia"), nvidia-container-runtime overmounts
  # paths under /proc, which causes Linux mnt_already_visible() to reject
  # mounting procfs inside rootless Podman's user namespace with EPERM. Mount a
  # fresh uncovered procfs on /proc so rootless Podman succeeds cleanly.
  if awk '$2 ~ /^\/proc\//' /proc/mounts | grep -q .; then
    mount -t proc proc /proc
  fi

  # Mount a sparse loopback ext4 filesystem so Podman's rootless_storage_path,
  # /tmp, and /var/tmp are not backed by overlayfs (avoids EINVAL on :O mounts).
  rbe_ext4_img="/var/lib/podcvd-ext4.img"
  rbe_ext4_root="/var/lib/podcvd-ext4"
  mkdir -p "${rbe_ext4_root}"
  chmod 0755 "${rbe_ext4_root}"

  if [[ ! -e /dev/loop-control ]]; then
    mknod -m 0660 /dev/loop-control c 10 237 || true
  fi

  truncate -s 100G "${rbe_ext4_img}"
  mkfs.ext4 -F -q -m 0 -E lazy_itable_init=1,lazy_journal_init=1 "${rbe_ext4_img}"

  local loop_dev=""
  local _attempt loop_num candidate_loop i
  for _attempt in 1 2 3; do
    loop_num="$(python3 -c 'import fcntl, os; fd = os.open("/dev/loop-control", os.O_RDWR); print(fcntl.ioctl(fd, 0x4C82)); os.close(fd)' 2>/dev/null || true)"
    if [[ "${loop_num}" =~ ^[0-9]+$ ]]; then
      candidate_loop="/dev/loop${loop_num}"
      if [[ ! -b "${candidate_loop}" ]]; then
        mknod -m 0660 "${candidate_loop}" b 7 "${loop_num}" || true
      fi
      if losetup "${candidate_loop}" "${rbe_ext4_img}"; then
        loop_dev="${candidate_loop}"
        break
      fi
    fi
  done
  if [[ -z "${loop_dev}" ]]; then
    for i in $(seq 0 15); do
      if [[ ! -b "/dev/loop${i}" ]]; then
        mknod -m 0660 "/dev/loop${i}" b 7 "${i}" || true
      fi
    done
    loop_dev="$(losetup -f --show "${rbe_ext4_img}" 2>/dev/null || true)"
  fi

  if [[ -n "${loop_dev}" ]] && mount -t ext4 -o user_xattr "${loop_dev}" "${rbe_ext4_root}"; then
    rbe_loop_dev="${loop_dev}"
    rbe_ext4_mounted=true
    chmod 0755 "${rbe_ext4_root}"
    mkdir -p "${rbe_ext4_root}/containers" "${rbe_ext4_root}/tmp" "${rbe_ext4_root}/var_tmp"
    chmod 1777 "${rbe_ext4_root}/containers" "${rbe_ext4_root}/tmp" "${rbe_ext4_root}/var_tmp"
    cp -a /tmp/. "${rbe_ext4_root}/tmp/" 2>/dev/null || true
    mount --bind "${rbe_ext4_root}/tmp" /tmp
    rbe_bind_mounts+=("/tmp")
    cp -a /var/tmp/. "${rbe_ext4_root}/var_tmp/" 2>/dev/null || true
    mount --bind "${rbe_ext4_root}/var_tmp" /var/tmp
    rbe_bind_mounts+=("/var/tmp")
  else
    echo "WARNING: loopback ext4 mount failed; falling back to tmpfs for Podman graphroot" >&2
    if [[ -n "${loop_dev}" ]]; then
      losetup -d "${loop_dev}" || true
    fi
    rm -f "${rbe_ext4_img}" || true
    rbe_ext4_img=""
    mount -t tmpfs -o size=12G tmpfs "${rbe_ext4_root}"
    rbe_ext4_mounted=true
    chmod 0755 "${rbe_ext4_root}"
    mkdir -p "${rbe_ext4_root}/containers"
    chmod 1777 "${rbe_ext4_root}/containers"
  fi
  df -Th / /tmp /var/tmp "${rbe_ext4_root}" 2>&1 || true

  mkdir -p /etc/containers
  cat > /etc/containers/storage.conf <<EOF
[storage]
driver = "overlay"
graphroot = "${rbe_ext4_root}/containers/root/storage"
rootless_storage_path = "${rbe_ext4_root}/containers/\$UID/storage"
EOF

  configure_rbe_proxy_and_sudoers

  getent group kokoro >/dev/null || groupadd kokoro

  if [[ ! -d "/lib/modules/$(uname -r)" ]]; then
    cat > /usr/local/sbin/modprobe <<'EOF'
#!/bin/bash
if [[ -d "/lib/modules/$(uname -r)" ]]; then
  exec /sbin/modprobe "$@"
fi
echo "Skipping modprobe $* in container without /lib/modules/$(uname -r)" >&2
exit 0
EOF
    chmod 0755 /usr/local/sbin/modprobe
  fi

  if [[ -L /usr/local/bin/bazel ]] && [[ "$(readlink -f /usr/local/bin/bazel)" == /usr/local/bazel/* ]]; then
    rm -f /usr/local/bin/bazel
  fi
}

install_pkgs_dir="${PKGS_DIR}"
if [[ "${KOKORO_JOB_CLUSTER:-}" == "RBE" ]]; then
  prepare_rbe_podcvd_pre
  rbe_pkg_tmpdir="$(mktemp -d -t podcvd_pkgs.XXXXXX)"
  cp "${PKGS_DIR}"/*.deb "${rbe_pkg_tmpdir}/"
  chmod a+rx "${rbe_pkg_tmpdir}"
  chmod a+r "${rbe_pkg_tmpdir}"/*.deb
  install_pkgs_dir="${rbe_pkg_tmpdir}"
fi

if [[ "${config}" == "${CONFIG_PODCVD_WITH_GPU}" ]]; then
  sudo install -m 0755 -d /etc/apt/keyrings
  sudo curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey -o /etc/apt/keyrings/nvidia-container-toolkit.asc
  sudo curl -sL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list -o /etc/apt/sources.list.d/nvidia-container-toolkit.list
  sudo sed -i 's#deb https://#deb [signed-by=/etc/apt/keyrings/nvidia-container-toolkit.asc] https://#g' /etc/apt/sources.list.d/nvidia-container-toolkit.list
  # Only refresh the NVIDIA source just added above, leave the rest of the
  # package index untouched.
  sudo apt-get update \
    -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/nvidia-container-toolkit.list \
    -o Dir::Etc::sourceparts=- \
    -o APT::Get::List-Cleanup=0
  sudo apt-get install -y nvidia-container-toolkit
fi

if [[ "${KOKORO_JOB_CLUSTER:-}" != "RBE" ]]; then
  sudo apt-get install -y podman
fi

# Add test user to the kokoro group so it has access to the source dir
"${TOOL_DIR}/testutils/prepare_host_podcvd.sh" -d "${install_pkgs_dir}" -u testrunner -g kokoro

if [[ "${KOKORO_JOB_CLUSTER:-}" == "RBE" ]]; then
  if [[ ! -f /etc/cuttlefish-podcvd/cert.pem ]] || ! ip link show podcvd >/dev/null 2>&1; then
    /etc/init.d/cuttlefish-podcvd start
  fi
  chmod a+rw /dev/net/tun || true
  if [[ "${config}" == "${CONFIG_PODCVD_WITH_GPU}" ]]; then
    chmod a+rw /dev/nvidia* /dev/dri/* 2>/dev/null || true
  fi

  make_traversable "${REPO_DIR}"
  make_traversable "$(pwd -P)"
  chgrp -R kokoro "${REPO_DIR}"
  chgrp kokoro .
  chmod -R g+w "${REPO_DIR}"
  chmod g+w .

  # Build container image including cuttlefish-metrics
  # image-builder.sh -m dev expects the prebuilt *.deb files in the repo root
  cp "${PKGS_DIR}"/*.deb "${REPO_DIR}/"
  chmod a+r "${REPO_DIR}"/*.deb

  testrunner_uid="$(id -u testrunner)"
  sudo -H -u testrunner \
    CONTAINERS_STORAGE_CONF="/tmp/podcvd-podman-config/storage.conf" \
    XDG_RUNTIME_DIR="/run/user/${testrunner_uid}" \
    "${REPO_DIR}/container/image/image-builder.sh" -c podman -m dev -M -t localhost/cuttlefish-orchestration:latest
  # image-builder.sh does not propagate podman build failures
  sudo -H -u testrunner \
    CONTAINERS_STORAGE_CONF="/tmp/podcvd-podman-config/storage.conf" \
    XDG_RUNTIME_DIR="/run/user/${testrunner_uid}" \
    podman image exists localhost/cuttlefish-orchestration:latest

  # Bind-mount the RBE proxy CA bundle into nested runtime podcvd containers
  # after image-builder.sh finishes (Containerfile runs update-ca-certificates).
  if [[ -f /var/cache/proxy.crt ]]; then
    mkdir -p /etc/containers/containers.conf.d
    cat > /etc/containers/containers.conf.d/99-kokoro-rbe.conf <<'EOF'
[containers]
volumes = [
  "/etc/ssl/certs/ca-certificates.crt:/etc/ssl/certs/ca-certificates.crt:ro",
]
EOF
  fi

  if ! command -v bazel >/dev/null 2>&1; then
    if [[ "${EUID}" -eq 0 ]]; then
      DEBIAN_FRONTEND=noninteractive "${TOOL_DIR}/buildutils/installbazel.sh"
    else
      sudo -E DEBIAN_FRONTEND=noninteractive "${TOOL_DIR}/buildutils/installbazel.sh"
    fi
  fi

  # Preflight podcvd and :O overlay mounts on loopback ext4.
  cat /tmp/podcvd-podman-config/storage.conf || true
  sudo -H -u testrunner \
    CONTAINERS_STORAGE_CONF="/tmp/podcvd-podman-config/storage.conf" \
    XDG_RUNTIME_DIR="/run/user/${testrunner_uid}" \
    podman info --format 'driver={{ .Store.GraphDriverName }} graphroot={{ .Store.GraphRoot }}' || true
  sudo -H -u testrunner \
    CONTAINERS_STORAGE_CONF="/tmp/podcvd-podman-config/storage.conf" \
    XDG_RUNTIME_DIR="/run/user/${testrunner_uid}" \
    podcvd help
  test_o_dir="$(sudo -H -u testrunner mktemp -d /tmp/podcvd-overlay-check.XXXXXX)"
  if ! sudo -H -u testrunner \
    CONTAINERS_STORAGE_CONF="/tmp/podcvd-podman-config/storage.conf" \
    XDG_RUNTIME_DIR="/run/user/${testrunner_uid}" \
    podman run --rm \
      --entrypoint /bin/ls \
      -v "${test_o_dir}:/product_out:O" \
      -v "${test_o_dir}:/host_out:O" \
      localhost/cuttlefish-orchestration:latest -ld /product_out /host_out; then
    dmesg | grep -iE 'overlay|fuse|crun|podman' | tail -n 30 || true
    rm -rf "${test_o_dir}"
    exit 1
  fi
  rm -rf "${test_o_dir}"

  test_exit_code=0
  sudo -H -u testrunner CREDENTIAL_SOURCE=gce "${TOOL_DIR}/testutils/runcvde2etests_v2.sh" \
    -c "${config}" \
    -i "${runner_index}" \
    -n "${runners_total}" || test_exit_code=$?

  if [[ "${test_exit_code}" -ne 0 ]] && [[ -d kokoro_test_results ]]; then
    echo "=== Diagnostics for failed tests (exit code ${test_exit_code}) ==="
    df -h / /dev/shm /tmp || true
    for xml in $(find kokoro_test_results -name sponge_log.xml | sort); do
      test_dir="$(dirname "${xml}")"
      if grep -qE '<(failure|error)\b|failures="[1-9]|errors="[1-9]|TIMEOUT' "${xml}" \
         || grep -qE 'TIMEOUT|FAIL:' "${test_dir}/sponge_log.log" 2>/dev/null; then
        echo "=== FAILED TEST DIR: ${test_dir} ==="
        for log_file in "${test_dir}/sponge_log.log" \
          $(find "${test_dir}" -type f \( -name 'launcher.log' -o -name 'assemble_cvd.log' -o -name 'fetch.log' \) | sort); do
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

# Build container image including cuttlefish-metrics
# image-builder.sh -m dev expects the prebuilt *.deb files in the repo root
cp "${PKGS_DIR}"/*.deb "${REPO_DIR}/"
sudo -u testrunner "${REPO_DIR}/container/image/image-builder.sh" -c podman -m dev -M -t localhost/cuttlefish-orchestration:latest
# image-builder.sh does not propagate podman build failures
sudo -u testrunner podman image exists localhost/cuttlefish-orchestration:latest

# Allow kokoro group to the source dir:
sudo chmod -R g+w /tmpfs/src

# Install bazel
command -v bazel &> /dev/null || sudo "${TOOL_DIR}/buildutils/installbazel.sh"

# Run as different user without sudo privileges
sudo -u testrunner CREDENTIAL_SOURCE=gce "${TOOL_DIR}/testutils/runcvde2etests_v2.sh" \
  -c ${config} \
  -i ${runner_index} \
  -n ${runners_total}
