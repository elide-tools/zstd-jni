#!/usr/bin/env bash
# stage-natives.sh — build zstd-jni's static-archive JAR for one platform/arch
# profile and stage it in Maven repo layout under a local directory.
#
# Lives outside the canonical build (no edits to build.sbt / make_so.sh /
# CMakeLists.txt) so it doesn't pollute upstream-bound diffs. Intended
# workflow:
#
#   1. (once per branch update) run with --prep-deps to install build
#      dependencies in the current host/container.
#   2. for each platform host (mac, linux container, bsd vm), run with the
#      appropriate profile and a shared $STAGE directory. rsync between
#      hosts to merge per-host outputs into a single tree.
#
# The stage dir ends up in standard Maven repo layout
# (groupId/artifactId/version/...), ready to upload to a private repo or
# rsync as a unit.

set -euo pipefail

# ---------------------------------------------------------------------------
# Locate ZSTD_DIR (the zstd-jni checkout root) — script lives at
# zstd-jni/static-jni/scripts/stage-natives.sh, so the parent of static-jni/
# is the canonical answer. Honors ZSTD_DIR env var as an override.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATIC_JNI_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if [[ -n "${ZSTD_DIR:-}" ]]; then
  : # explicit override wins
elif [[ -f "$STATIC_JNI_DIR/../build.sbt" ]]; then
  ZSTD_DIR="$(cd "$STATIC_JNI_DIR/.." && pwd)"
else
  ZSTD_DIR="$STATIC_JNI_DIR/.."
fi

GROUP_ID="com.github.luben"
ARTIFACT_ID="zstd-jni"

usage() {
  cat <<EOF
Usage: $0 <stage-dir> <profile> [--prep-deps]
       $0 --prep-deps

  <stage-dir>    Absolute path to a writable directory. Created if missing.
  <profile>      Build profile to activate. One of:
                   linux | linux-aarch64 | linux-riscv64
                   mac   | mac-m1-cross-compile | mac-intel-cross-compile
                   freebsd | openbsd
                   aix-ppc64
  --prep-deps    Install build deps (clang, llvm-ar, JDK, make) on the
                 current host/container. Idempotent. Can run alone or
                 alongside <stage-dir> <profile>.

Environment:
  ZSTD_DIR         Path to the zstd-jni checkout. Default: $ZSTD_DIR
  JAVA_HOME        Path to the JDK. Auto-detected if unset.
  VERBOSE          When non-empty, surface make/clang output to the terminal
                   instead of swallowing it under \`make -s\`.
  EXTRA_CFLAGS     Appended to USER_CFLAGS for ad-hoc experimentation.
  KEEP_WORK        When non-empty, leave the per-classifier build/work dir
                   in place after staging (default: cleaned).
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing.
# ---------------------------------------------------------------------------
PREP=0
STAGE=""
PROFILE=""

if [[ $# -eq 0 ]]; then
  usage >&2; exit 1
fi

# Allow `--prep-deps` to appear standalone or alongside positional args.
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --prep-deps) PREP=1 ;;
    -h|--help)   usage; exit 0 ;;
    *)           ARGS+=("$arg") ;;
  esac
done

if [[ ${#ARGS[@]} -eq 2 ]]; then
  STAGE="${ARGS[0]}"
  PROFILE="${ARGS[1]}"
elif [[ ${#ARGS[@]} -eq 0 && $PREP -eq 1 ]]; then
  : # prep-only mode
elif [[ ${#ARGS[@]} -ne 0 ]]; then
  echo "Wrong number of positional arguments." >&2
  usage >&2; exit 1
fi

# ---------------------------------------------------------------------------
# Helpers.
# ---------------------------------------------------------------------------
host_arch() {
  case "$(uname -m)" in
    x86_64|amd64)        echo amd64 ;;
    aarch64|arm64)       echo arm64 ;;
    riscv64)             echo riscv64 ;;
    ppc64le)             echo ppc64le ;;
    ppc64)               echo ppc64 ;;
    s390x)               echo s390x ;;
    *)                   uname -m ;;
  esac
}

# Map (CFLAGS_ARCH, target-arch) → the classifier zstd-jni's build.sbt uses.
# zstd-jni's classifiers are <os>_<arch> with these arch tokens (per build.sbt):
#   linux:    amd64 / i386 / aarch64 / arm / ppc64 / ppc64le / mips64 /
#             loongarch64 / s390x / riscv64
#   darwin:   x86_64 / aarch64
#   freebsd:  amd64 / i386
#   aix:      ppc64
classifier_for() {
  local os="$1" arch="$2"
  case "$os/$arch" in
    linux/amd64)        echo linux_amd64 ;;
    linux/arm64)        echo linux_aarch64 ;;
    linux/riscv64)      echo linux_riscv64 ;;
    linux/ppc64le)      echo linux_ppc64le ;;
    linux/ppc64)        echo linux_ppc64 ;;
    linux/s390x)        echo linux_s390x ;;
    linux/mips64)       echo linux_mips64 ;;
    linux/loongarch64)  echo linux_loongarch64 ;;
    linux/i386)         echo linux_i386 ;;
    linux/arm)          echo linux_arm ;;
    darwin/amd64)       echo darwin_x86_64 ;;
    darwin/arm64)       echo darwin_aarch64 ;;
    freebsd/amd64)      echo freebsd_amd64 ;;
    freebsd/i386)       echo freebsd_i386 ;;
    aix/ppc64)          echo aix_ppc64 ;;
    *)
      echo "Cannot map $os/$arch to a build.sbt classifier" >&2
      return 1
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Toolchain prep — Alpine / AlmaLinux / Mac. Mirrors netty's stage-natives.sh
# but trimmed to what zstd-jni actually needs (no autotools, no Rust, no APR).
# ---------------------------------------------------------------------------
prep_deps() {
  if command -v apk >/dev/null 2>&1; then
    # Alpine Linux + musl. Pick the highest clang/llvm major version the
    # current Alpine release indexes (3.21 → up to 19, 3.23 → up to 21,
    # edge → 22+). Override via CLANG_MAJOR=NN (e.g. CLANG_MAJOR=22 forces
    # clang22; only present on alpine:edge today).
    apk update >/dev/null 2>&1 || true
    local clang_major
    if [[ -n "${CLANG_MAJOR:-}" ]]; then
      clang_major="$CLANG_MAJOR"
    else
      clang_major=$(apk search 2>/dev/null \
        | grep -oE '^clang[0-9]+-[0-9]' \
        | grep -oE '^clang[0-9]+' \
        | sort -uV | tail -1 | sed 's/^clang//')
    fi
    if [[ -z "$clang_major" ]]; then
      echo "FATAL: no clangNN package found in apk index" >&2
      return 1
    fi
    if ! apk search "clang${clang_major}" 2>/dev/null | grep -q "^clang${clang_major}-"; then
      echo "FATAL: clang${clang_major} not in apk index. Use alpine:edge for clang22." >&2
      return 1
    fi
    echo "==> Alpine: installing clang$clang_major + llvm$clang_major"
    if ! command -v clang-${clang_major} >/dev/null 2>&1; then
      # `lld` is the unversioned latest on Alpine (no `lldNN` per-major
      # subpackage). Install it alongside the chosen clang/llvm major.
      apk add --no-cache --quiet \
        build-base "clang${clang_major}" "clang${clang_major}-extra-tools" \
        "llvm${clang_major}" lld compiler-rt \
        make musl-dev linux-headers libstdc++-dev openjdk17-jdk \
        rsync which file >/dev/null 2>&1 || true
    fi
    # Symlink unversioned tool names so the Makefile's defaults find them.
    # Alpine names them `/usr/bin/clang-NN`, `/usr/bin/llvm-ar`,
    # `/usr/lib/llvmNN/bin/<tool>`, etc. — vary across releases.
    for tool in clang clang++; do
      if [[ -x "/usr/bin/${tool}-${clang_major}" && ! -e "/usr/local/bin/${tool}" ]]; then
        ln -sf "/usr/bin/${tool}-${clang_major}" "/usr/local/bin/${tool}"
      fi
    done
    # llvm-ar / llvm-ranlib / llvm-nm: prefer per-version path
    # /usr/lib/llvmNN/bin/, fall back to unversioned /usr/bin/.
    for tool in ar ranlib nm objcopy strip; do
      local src=""
      if [[ -x "/usr/lib/llvm${clang_major}/bin/llvm-${tool}" ]]; then
        src="/usr/lib/llvm${clang_major}/bin/llvm-${tool}"
      elif [[ -x "/usr/bin/llvm${clang_major}-${tool}" ]]; then
        src="/usr/bin/llvm${clang_major}-${tool}"
      elif [[ -x "/usr/bin/llvm-${tool}" ]]; then
        continue   # already on PATH
      fi
      if [[ -n "$src" && ! -e "/usr/local/bin/llvm-${tool}" ]]; then
        ln -sf "$src" "/usr/local/bin/llvm-${tool}"
      fi
    done
    # ld.lld lives at /usr/bin/ld.lld on Alpine (unversioned package);
    # nothing to symlink.
    if [[ -z "${JAVA_HOME:-}" && -d /usr/lib/jvm/java-17-openjdk ]]; then
      export JAVA_HOME=/usr/lib/jvm/java-17-openjdk
    fi
  elif command -v yum >/dev/null 2>&1; then
    # AlmaLinux/Rocky/RHEL 9 — gcc fallback, no clang22 by default.
    local need=0
    command -v gcc        >/dev/null 2>&1 || need=1
    command -v g++        >/dev/null 2>&1 || need=1
    command -v make       >/dev/null 2>&1 || need=1
    command -v rsync      >/dev/null 2>&1 || need=1
    command -v javac      >/dev/null 2>&1 || need=1
    if [[ $need -eq 1 ]]; then
      yum install -y -q epel-release >/dev/null 2>&1 || true
      yum install -y -q gcc gcc-c++ libstdc++-static make rsync which \
        java-17-openjdk-devel >/dev/null 2>&1 || true
    fi
    if [[ -z "${JAVA_HOME:-}" ]]; then
      JAVA_HOME=$(ls -d /usr/lib/jvm/java-17-openjdk* 2>/dev/null | head -1)
      [[ -n "$JAVA_HOME" ]] && export JAVA_HOME
    fi
  elif [[ "$(uname -s)" == "Darwin" ]]; then
    # Mac: assume Xcode (clang) is already installed. JDK auto-detect via
    # /usr/libexec/java_home is handled by `resolve_java_home` below.
    :
  fi
}

# ---------------------------------------------------------------------------
# Discover JAVA_HOME if the caller didn't set one.
# ---------------------------------------------------------------------------
resolve_java_home() {
  if [[ -n "${JAVA_HOME:-}" && -f "$JAVA_HOME/include/jni.h" ]]; then
    return 0
  fi
  if [[ -x /usr/libexec/java_home ]]; then
    JAVA_HOME=$(/usr/libexec/java_home 2>/dev/null || true)
    [[ -n "$JAVA_HOME" ]] && export JAVA_HOME && return 0
  fi
  for cand in \
      /usr/lib/jvm/java-17-openjdk \
      /usr/lib/jvm/default-java \
      $(ls -d /usr/lib/jvm/java-17-openjdk* 2>/dev/null) \
      $(ls -d /usr/lib/jvm/temurin-* 2>/dev/null) \
      $(ls -d /usr/lib/jvm/zulu-* 2>/dev/null); do
    if [[ -f "$cand/include/jni.h" ]]; then
      export JAVA_HOME="$cand"
      return 0
    fi
  done
  # Fall through: the Makefile will use the bundled jni/ headers.
  return 0
}

# ---------------------------------------------------------------------------
# Toolchain selection: prefer clang ≥ 8 (ThinLTO-capable) + llvm-ar; fall
# back to gcc/binutils otherwise.
# ---------------------------------------------------------------------------
select_toolchain() {
  local cc_override="${1:-}"
  if [[ -n "$cc_override" ]]; then
    STATIC_CC="$cc_override"
  elif command -v clang >/dev/null 2>&1 && \
       clang --version 2>&1 | head -1 | grep -qvE 'version (3|4|5|6|7)\.'; then
    STATIC_CC=clang
  elif command -v gcc >/dev/null 2>&1; then
    STATIC_CC=gcc
  else
    STATIC_CC=cc
  fi

  if command -v llvm-ar >/dev/null 2>&1; then
    STATIC_AR=llvm-ar
    STATIC_RANLIB=$(command -v llvm-ranlib || echo ranlib)
  else
    STATIC_AR=ar
    STATIC_RANLIB=ranlib
  fi
}

# ---------------------------------------------------------------------------
# Concatenate cflags/<base|os|arch>.txt into USER_CFLAGS. Mirrors netty's
# layering: every line that's not blank or a `#` comment is appended in
# order: base → os → arch → EXTRA_CFLAGS.
# ---------------------------------------------------------------------------
load_cflags() {
  local cflags_os="$1" cflags_arch="$2"
  USER_CFLAGS=""
  CFLAGS_LOADED=()
  for f in \
      "$STATIC_JNI_DIR/cflags/base.txt" \
      "$STATIC_JNI_DIR/cflags/$cflags_os.txt" \
      "$STATIC_JNI_DIR/cflags/$cflags_arch.txt"; do
    [[ -f "$f" ]] || continue
    local flags
    flags=$(awk '!/^[[:space:]]*#/ && !/^[[:space:]]*$/' "$f" | tr '\n' ' ')
    flags="${flags%% }"
    [[ -z "$flags" ]] && continue
    USER_CFLAGS="${USER_CFLAGS:+$USER_CFLAGS }$flags"
    CFLAGS_LOADED+=("$(basename "$f")")
  done
  if [[ -n "${EXTRA_CFLAGS:-}" ]]; then
    USER_CFLAGS="${USER_CFLAGS:+$USER_CFLAGS }$EXTRA_CFLAGS"
    CFLAGS_LOADED+=("EXTRA_CFLAGS")
  fi
  if [[ -n "$USER_CFLAGS" ]]; then
    echo "==> User CFLAGS from ${CFLAGS_LOADED[*]}: $USER_CFLAGS"
  fi
}

# ---------------------------------------------------------------------------
# Stage assembly.
# ---------------------------------------------------------------------------
write_pom() {
  local pom_path="$1" version="$2"
  cat > "$pom_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0
                             http://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <groupId>$GROUP_ID</groupId>
  <artifactId>$ARTIFACT_ID</artifactId>
  <version>$version</version>
  <packaging>jar</packaging>
  <name>zstd-jni</name>
  <description>JNI bindings for Zstd native library that provides fast and high compression lossless algorithm for Java and all JVM languages.</description>
  <url>https://github.com/luben/zstd-jni</url>
  <licenses>
    <license>
      <name>BSD 2-Clause License</name>
      <url>https://opensource.org/licenses/BSD-2-Clause</url>
    </license>
  </licenses>
  <scm>
    <url>git@github.com:luben/zstd-jni.git</url>
    <connection>scm:git:git@github.com:luben/zstd-jni.git</connection>
  </scm>
</project>
EOF
}

write_manifest() {
  local mf_path="$1" version="$2" classifier="$3"
  cat > "$mf_path" <<EOF
Manifest-Version: 1.0
Implementation-Title: zstd-jni
Implementation-Version: $version
Bundle-SymbolicName: $GROUP_ID.zstd-jni.${classifier}-static
Created-By: static-jni/scripts/stage-natives.sh
EOF
}

compute_checksums() {
  local f="$1"
  if command -v sha1sum >/dev/null 2>&1; then
    (cd "$(dirname "$f")" && sha1sum "$(basename "$f")" | awk '{print $1}' > "${f}.sha1")
  elif command -v shasum >/dev/null 2>&1; then
    (cd "$(dirname "$f")" && shasum -a 1 "$(basename "$f")" | awk '{print $1}' > "${f}.sha1")
  fi
  if command -v md5sum >/dev/null 2>&1; then
    (cd "$(dirname "$f")" && md5sum "$(basename "$f")" | awk '{print $1}' > "${f}.md5")
  elif command -v md5 >/dev/null 2>&1; then
    (cd "$(dirname "$f")" && md5 -q "$(basename "$f")" > "${f}.md5")
  fi
}

# ---------------------------------------------------------------------------
# Profile resolution. Maps a --profile arg into:
#   CFLAGS_OS, CFLAGS_ARCH (which cflags/*.txt files to load)
#   TARGET_OS, TARGET_ARCH (which classifier the output JAR uses)
#   CC_OVERRIDE            (optional cross compiler)
# ---------------------------------------------------------------------------
resolve_profile() {
  local profile="$1"
  CC_OVERRIDE=""
  case "$profile" in
    linux)
      CFLAGS_OS=linux; CFLAGS_ARCH=$(host_arch)
      TARGET_OS=linux; TARGET_ARCH=$(host_arch)
      ;;
    linux-aarch64)
      # Native arm64 host (Apple Silicon Docker → linux/arm64) producing the
      # linux_aarch64 classifier. For an amd64 host cross-compiling to arm64,
      # set CC=aarch64-linux-gnu-gcc explicitly via the env.
      CFLAGS_OS=linux; CFLAGS_ARCH=arm64
      TARGET_OS=linux; TARGET_ARCH=arm64
      [[ "$(host_arch)" != arm64 ]] && \
        CC_OVERRIDE="${CC:-aarch64-linux-gnu-gcc}"
      ;;
    linux-riscv64)
      CFLAGS_OS=linux; CFLAGS_ARCH=riscv64
      TARGET_OS=linux; TARGET_ARCH=riscv64
      [[ "$(host_arch)" != riscv64 ]] && \
        CC_OVERRIDE="${CC:-riscv64-linux-gnu-gcc}"
      ;;
    mac)
      CFLAGS_OS=darwin; CFLAGS_ARCH=$(host_arch)
      TARGET_OS=darwin; TARGET_ARCH=$(host_arch)
      ;;
    mac-m1-cross-compile)
      CFLAGS_OS=darwin; CFLAGS_ARCH=arm64
      TARGET_OS=darwin; TARGET_ARCH=arm64
      CC_OVERRIDE="${CC:-cc -target arm64-apple-macos11 -mmacosx-version-min=11}"
      ;;
    mac-intel-cross-compile)
      CFLAGS_OS=darwin; CFLAGS_ARCH=amd64
      TARGET_OS=darwin; TARGET_ARCH=amd64
      CC_OVERRIDE="${CC:-cc -target x86_64-apple-macos10.12 -mmacosx-version-min=10.12}"
      ;;
    freebsd)
      CFLAGS_OS=freebsd; CFLAGS_ARCH=$(host_arch)
      TARGET_OS=freebsd; TARGET_ARCH=$(host_arch)
      ;;
    openbsd)
      CFLAGS_OS=openbsd; CFLAGS_ARCH=$(host_arch)
      TARGET_OS=openbsd; TARGET_ARCH=$(host_arch)
      ;;
    aix-ppc64)
      CFLAGS_OS=aix; CFLAGS_ARCH=ppc64
      TARGET_OS=aix; TARGET_ARCH=ppc64
      ;;
    *)
      echo "Unknown profile: $profile" >&2
      usage >&2
      exit 1
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Main flow.
# ---------------------------------------------------------------------------
if [[ $PREP -eq 1 ]]; then
  echo "==> Installing build dependencies"
  prep_deps
  if [[ -z "$PROFILE" ]]; then
    exit 0
  fi
fi

if [[ -z "$PROFILE" ]]; then
  echo "Missing <stage-dir> and <profile>." >&2
  usage >&2
  exit 1
fi

if [[ ! -d "$ZSTD_DIR" ]]; then
  echo "ZSTD_DIR not found: $ZSTD_DIR" >&2
  exit 1
fi

if [[ ! -f "$ZSTD_DIR/version" ]]; then
  echo "version file not found at $ZSTD_DIR/version — wrong ZSTD_DIR?" >&2
  exit 1
fi

VERSION=$(< "$ZSTD_DIR/version")
VERSION="${VERSION//[$'\n\r ']/}"
[[ -z "$VERSION" ]] && { echo "Empty version" >&2; exit 1; }

resolve_profile "$PROFILE"
resolve_java_home
select_toolchain "$CC_OVERRIDE"
load_cflags "$CFLAGS_OS" "$CFLAGS_ARCH"

CLASSIFIER=$(classifier_for "$TARGET_OS" "$TARGET_ARCH")
echo "==> profile=$PROFILE → classifier=$CLASSIFIER (version $VERSION)"
echo "==> CC=$STATIC_CC AR=$STATIC_AR RANLIB=$STATIC_RANLIB"

# Canonicalise STAGE.
mkdir -p "$STAGE"
STAGE="$(cd "$STAGE" && pwd)"

WORK_DIR="$STATIC_JNI_DIR/build/$CLASSIFIER"
JAR_WORK="$WORK_DIR/jar-work"
rm -rf "$WORK_DIR"
mkdir -p "$JAR_WORK/META-INF/native/lib" "$JAR_WORK/META-INF/native/include"

# ---------------------------------------------------------------------------
# Build the static archive.
# ---------------------------------------------------------------------------
MAKE_FLAGS=()
[[ -z "${VERBOSE:-}" ]] && MAKE_FLAGS+=(-s)

echo "==> Building libzstd-jni.a → $WORK_DIR"
(
  cd "$STATIC_JNI_DIR"
  make -f Makefile.static "${MAKE_FLAGS[@]}" \
    CC="$STATIC_CC" \
    AR="$STATIC_AR" \
    RANLIB="$STATIC_RANLIB" \
    USER_CFLAGS="$USER_CFLAGS" \
    BUILD_DIR="build/$CLASSIFIER" \
    ZSTD_JNI_ROOT="$ZSTD_DIR"
)

ARCHIVE="$WORK_DIR/libzstd-jni.a"
if [[ ! -f "$ARCHIVE" ]]; then
  echo "FATAL: archive not produced at $ARCHIVE" >&2
  exit 1
fi
echo "==> Built $ARCHIVE ($(wc -c <"$ARCHIVE") bytes)"

# ---------------------------------------------------------------------------
# Assemble JAR contents.
#   META-INF/MANIFEST.MF
#   META-INF/native/lib/libzstd-jni.a
#   META-INF/native/include/{zstd.h,zdict.h,zstd_errors.h}
# ---------------------------------------------------------------------------
cp "$ARCHIVE" "$JAR_WORK/META-INF/native/lib/libzstd-jni.a"
for h in zstd.h zdict.h zstd_errors.h; do
  if [[ -f "$ZSTD_DIR/src/main/native/$h" ]]; then
    cp "$ZSTD_DIR/src/main/native/$h" "$JAR_WORK/META-INF/native/include/$h"
  else
    echo "WARN: header $h missing under $ZSTD_DIR/src/main/native/" >&2
  fi
done

mkdir -p "$JAR_WORK/META-INF"
write_manifest "$JAR_WORK/META-INF/MANIFEST.MF" "$VERSION" "$CLASSIFIER"

# ---------------------------------------------------------------------------
# Stage the JAR + (one-time) main POM under Maven repo layout.
# ---------------------------------------------------------------------------
GROUP_PATH="${GROUP_ID//./\/}"
TARGET_DIR="$STAGE/$GROUP_PATH/$ARTIFACT_ID/$VERSION"
mkdir -p "$TARGET_DIR"

JAR_PATH="$TARGET_DIR/${ARTIFACT_ID}-${VERSION}-${CLASSIFIER}-static.jar"
POM_PATH="$TARGET_DIR/${ARTIFACT_ID}-${VERSION}.pom"

# The `jar` tool from the JDK preferred (it gets the manifest right by
# default). Fall back to `zip` if no jar is on PATH (rare; Alpine's openjdk
# ships jar in the -jdk package).
if command -v jar >/dev/null 2>&1; then
  (cd "$JAR_WORK" && jar cMf "$JAR_PATH" .)
elif command -v zip >/dev/null 2>&1; then
  (cd "$JAR_WORK" && zip -qr "$JAR_PATH" .)
else
  echo "FATAL: neither 'jar' nor 'zip' on PATH" >&2
  exit 1
fi

if [[ ! -s "$JAR_PATH" ]]; then
  echo "FATAL: empty JAR at $JAR_PATH" >&2
  exit 1
fi

[[ -f "$POM_PATH" ]] || write_pom "$POM_PATH" "$VERSION"
[[ -f "${POM_PATH}.sha1" ]] || compute_checksums "$POM_PATH"
compute_checksums "$JAR_PATH"

if [[ -z "${KEEP_WORK:-}" ]]; then
  rm -rf "$JAR_WORK"
fi

echo
echo "==> Staged:"
ls -l "$JAR_PATH" "$POM_PATH"
echo
echo "==> Stage tree under $STAGE:"
find "$STAGE/$GROUP_PATH/$ARTIFACT_ID" -type f \
  \( -name "*.jar" -o -name "*.pom" -o -name "*.sha1" -o -name "*.md5" \) 2>/dev/null \
  | sort \
  | sed "s|^$STAGE/||"
