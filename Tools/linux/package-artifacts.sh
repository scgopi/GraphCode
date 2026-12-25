#!/usr/bin/env bash
# Inspects ELF linkage/glibc bounds and packages graphcoded, graphcode, and zmx into a tarball.
set -euo pipefail

max_glibc_from_stream() {
  local versions
  versions="$(grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' || true)"
  if [[ -z "$versions" ]]; then
    echo "none"
    return 0
  fi
  printf '%s\n' "$versions" | sed 's/^GLIBC_//' | awk '
    function cmp(a, b,    pa, pb, na, nb, i, m, va, vb) {
      na = split(a, pa, ".")
      nb = split(b, pb, ".")
      m = na > nb ? na : nb
      for (i = 1; i <= m; i++) {
        va = (i <= na) ? pa[i] + 0 : 0
        vb = (i <= nb) ? pb[i] + 0 : 0
        if (va != vb) return va - vb
      }
      return 0
    }
    NR == 1 || cmp($0, best) > 0 { best = $0 }
    END { print best }
  '
}

version_le() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    na = split(a, pa, ".")
    nb = split(b, pb, ".")
    m = na > nb ? na : nb
    for (i = 1; i <= m; i++) {
      va = (i <= na) ? pa[i] + 0 : 0
      vb = (i <= nb) ? pb[i] + 0 : 0
      if (va < vb) exit 0
      if (va > vb) exit 1
    }
    exit 0
  }'
}

if [[ "${1:-}" == "--lib" ]]; then
  return 0 2>/dev/null || exit 0
fi

arch=""
graphcoded_bin=""
graphcode_bin=""
zmx_bin=""
out_dir=""
max_glibc="2.35"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) arch="${2:-}"; shift 2 ;;
    --graphcoded) graphcoded_bin="${2:-}"; shift 2 ;;
    --graphcode) graphcode_bin="${2:-}"; shift 2 ;;
    --zmx) zmx_bin="${2:-}"; shift 2 ;;
    --out-dir) out_dir="${2:-}"; shift 2 ;;
    --max-glibc) max_glibc="${2:-}"; shift 2 ;;
    *) echo "package-artifacts: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$arch" || -z "$graphcoded_bin" || -z "$graphcode_bin" || -z "$zmx_bin" || -z "$out_dir" ]]; then
  echo "Usage: package-artifacts.sh --arch <x86_64|arm64> --graphcoded <path> --graphcode <path> --zmx <path> --out-dir <dir> [--max-glibc 2.35]" >&2
  exit 2
fi

case "$arch" in
  x86_64) expected_machine="X86-64" ;;
  arm64) expected_machine="AArch64" ;;
  *) echo "package-artifacts: unsupported --arch '$arch'" >&2; exit 2 ;;
esac

for bin in "$graphcoded_bin" "$graphcode_bin" "$zmx_bin"; do
  if [[ ! -x "$bin" ]]; then
    echo "package-artifacts: missing executable: $bin" >&2
    exit 1
  fi
  machine_line="$(readelf -h "$bin" | grep -E 'Machine:')"
  if ! grep -Fq "$expected_machine" <<<"$machine_line"; then
    echo "package-artifacts: $bin has wrong ELF machine ($machine_line; expected $expected_machine)" >&2
    exit 1
  fi
done

zmx_glibc="$(readelf --version-info "$zmx_bin" 2>/dev/null | max_glibc_from_stream)"
if [[ "$zmx_glibc" != "none" ]]; then
  echo "package-artifacts: expected static musl zmx with no GLIBC symbols, found GLIBC_$zmx_glibc" >&2
  exit 1
fi

graphcoded_glibc="$(readelf --version-info "$graphcoded_bin" 2>/dev/null | max_glibc_from_stream)"
graphcode_glibc="$(readelf --version-info "$graphcode_bin" 2>/dev/null | max_glibc_from_stream)"

for pair in "graphcoded:$graphcoded_glibc" "graphcode:$graphcode_glibc"; do
  name="${pair%%:*}"
  ver="${pair#*:}"
  if [[ "$ver" != "none" ]] && ! version_le "$ver" "$max_glibc"; then
    echo "package-artifacts: $name requires GLIBC_$ver, exceeding bound $max_glibc" >&2
    exit 1
  fi
done

for bin in "$graphcoded_bin" "$graphcode_bin"; do
  ldd_out="$(ldd "$bin" 2>&1 || true)"
  if grep -q 'libswift' <<<"$ldd_out"; then
    echo "package-artifacts: $bin dynamically links Swift runtime (expected --static-swift-stdlib):" >&2
    echo "$ldd_out" >&2
    exit 1
  fi
done

build_os="$(awk -F= '$1 == "PRETTY_NAME" { gsub(/^"|"$/, "", $2); print $2 }' /etc/os-release 2>/dev/null || echo "unknown")"
swift_ver="$(swift --version 2>/dev/null | head -n 1 || echo "unknown")"

bundle_name="graphcode-linux-${arch}"
stage_root="$(mktemp -d /tmp/gc-linux-stage.XXXXXX)"
trap 'rm -rf "$stage_root"' EXIT

bundle_dir="$stage_root/$bundle_name"
mkdir -p "$bundle_dir"
cp "$graphcoded_bin" "$bundle_dir/graphcoded"
cp "$graphcode_bin" "$bundle_dir/graphcode"
cp "$zmx_bin" "$bundle_dir/zmx"
chmod 0755 "$bundle_dir/graphcoded" "$bundle_dir/graphcode" "$bundle_dir/zmx"

cat >"$bundle_dir/COMPATIBILITY.txt" <<EOF
artifact=$bundle_name
arch=$arch
build_os=$build_os
swift_toolchain=$swift_ver
max_glibc_bound=$max_glibc
graphcoded_max_glibc=$graphcoded_glibc
graphcode_max_glibc=$graphcode_glibc
zmx_max_glibc=$zmx_glibc (static musl)

--- ldd graphcoded ---
$(ldd "$bundle_dir/graphcoded" 2>&1 || true)

--- ldd graphcode ---
$(ldd "$bundle_dir/graphcode" 2>&1 || true)

--- ldd zmx ---
$(ldd "$bundle_dir/zmx" 2>&1 || true)
EOF

(
  cd "$bundle_dir"
  sha256sum graphcoded graphcode zmx >SHA256SUMS
)

mkdir -p "$out_dir"
tarball="$out_dir/${bundle_name}.tar.gz"
tar -czf "$tarball" -C "$stage_root" "$bundle_name"
cp "$bundle_dir/COMPATIBILITY.txt" "$out_dir/COMPATIBILITY.txt"
(
  cd "$out_dir"
  sha256sum "${bundle_name}.tar.gz" >SHA256SUMS
)

echo "package-artifacts: packaged $tarball"
cat "$out_dir/COMPATIBILITY.txt"
