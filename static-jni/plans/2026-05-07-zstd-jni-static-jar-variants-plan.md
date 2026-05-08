# zstd-jni Static JAR Variants Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Produce per-platform static-archive (`.a`) classifier JARs of `com.github.luben:zstd-jni`, parallel to the existing shared-library classifier JARs, without changing the existing build (`build.sbt`, `make_so.sh`, `CMakeLists.txt`, `.github/workflows/*`). All new code lives under `static-jni/`.

**Architecture:** A standalone `static-jni/Makefile.static` compiles every C/asm translation unit under `src/main/native/` into a `libzstd-jni.a` for one target. A driver script `static-jni/scripts/stage-natives.sh <stage-dir> <profile>` resolves the build profile, layers `cflags/{base,os,arch}.txt` into a `USER_CFLAGS` make variable, runs `Makefile.static`, then assembles the result into `META-INF/native/{lib,include}` and writes a `<classifier>-static.jar` plus a generated main POM into the stage dir in Maven repo layout. The shared-lib JARs from `build.sbt` are unaffected; consumers continue to depend on those for runtime classpath use, and on the new `<classifier>-static` artifacts when they want the static archive (e.g. for GraalVM Native Image).

**Tech stack:** GNU make, clang (preferred, for ThinLTO) or gcc, `jar` (from JDK), bash.

**Spec:** `static-jni/specs/2026-05-07-zstd-jni-static-jar-variants-design.md`.

**Working directory for all commands:** `$ZSTD_DIR` (the zstd-jni repo root).

---

## File map

| File | Change |
|---|---|
| `static-jni/cflags/base.txt` | New. Base CFLAGS appended on every platform (LTO, function-sections, stack protector, `-Qunused-arguments`). |
| `static-jni/cflags/linux.txt` | New. Linux-only CFLAGS layered on top (`-fbasic-block-sections=all`, `-fstack-clash-protection`, `-fuse-ld=lld`). |
| `static-jni/Makefile.static` | New. Compiles `*.c` / `decompress/*.S` from `../src/main/native/` to `.o`, then `ar`s into `libzstd-jni.a`. Threads `USER_CFLAGS` through. |
| `static-jni/scripts/stage-natives.sh` | New. Driver: resolves profile → cflags + CC + AR → invokes Makefile.static → assembles JAR + POM under `<stage>/com/github/luben/zstd-jni/<version>/`. |
| `static-jni/specs/2026-05-07-zstd-jni-static-jar-variants-design.md` | Design doc. |
| `static-jni/plans/2026-05-07-zstd-jni-static-jar-variants-plan.md` | This file. |

No existing files modified. No edits to `build.sbt`, `CMakeLists.txt`, `make_so.sh`, `make_so_cross*.sh`, `.github/workflows/*`, or any Java/C source.

---

## Task 1 — Empirical gate: confirm Makefile.static produces a `.a` on the host

This task validates the central assumption that the rest of the plan rests on: the Makefile + cflags layering produces a non-empty `libzstd-jni.a` whose member `.o` files contain the expected `Java_*` symbols.

- [ ] **Step 1: Confirm baseline — no archive exists yet.**

```bash
cd "$ZSTD_DIR"
ls static-jni/build 2>/dev/null || echo "no build dir yet (expected)"
```

- [ ] **Step 2: Run the Makefile directly with no cflags layering.**

```bash
cd "$ZSTD_DIR/static-jni"
make -f Makefile.static print-config
make -f Makefile.static
ls -l build/static/libzstd-jni.a
```

Expected: `print-config` prints non-empty `SOURCES_C`, `SOURCES_S`, `OBJECTS` counts. `make` emits `==> Built build/static/libzstd-jni.a (version <ver>)`. The archive is non-empty.

If the build fails for missing JNI headers: set `JAVA_HOME` to a JDK 8+ install and retry. The Makefile auto-detects the OS-specific `include/<os>/` subdir.

- [ ] **Step 3: Symbol sanity-check.**

```bash
cd "$ZSTD_DIR/static-jni"
mkdir -p /tmp/aextract && (cd /tmp/aextract && rm -f * && llvm-ar x "$PWD/build/static/libzstd-jni.a" 2>/dev/null \
  || ar x "$PWD/build/static/libzstd-jni.a")
nm -g /tmp/aextract/jni_zstd.o 2>/dev/null | grep -E ' T Java_com_github_luben_zstd_' | head -5 \
  || llvm-nm --bitcode /tmp/aextract/jni_zstd.o 2>/dev/null | grep -E 'Java_com_github_luben_zstd_' | head -5
```

Expected: at least 3–5 `Java_com_github_luben_zstd_*` lines. If 0, either the archive is bitcode-only (re-run with `llvm-nm --bitcode`) OR the compile dropped the JNI sources — investigate.

If the `.a` is missing or the symbol check returns 0 results: STOP. Reread `Makefile.static` and the spec; do not proceed to Task 2.

If the archive is present and symbols are visible: continue.

---

## Task 2 — Stage one platform end-to-end

Runs the driver script for the host platform and asserts the produced JAR has the right contents.

- [ ] **Step 1: Run the staging script for the host's native profile.**

On a Linux host (Alpine, AlmaLinux, Debian, Ubuntu, …):

```bash
cd "$ZSTD_DIR"
./static-jni/scripts/stage-natives.sh /tmp/zstd-stage linux
```

On a macOS host:

```bash
cd "$ZSTD_DIR"
./static-jni/scripts/stage-natives.sh /tmp/zstd-stage mac
```

Expected: prints `==> profile=… → classifier=…`, `==> Built …libzstd-jni.a`, ends with a `==> Stage tree under /tmp/zstd-stage:` listing showing one `.jar` plus its sidecars and one `.pom`.

- [ ] **Step 2: Inspect the JAR.**

```bash
VERSION=$(cat "$ZSTD_DIR/version")
# Substitute the right classifier for your host (linux_amd64 / linux_aarch64 /
# darwin_aarch64 / darwin_x86_64).
JAR=/tmp/zstd-stage/com/github/luben/zstd-jni/$VERSION/zstd-jni-$VERSION-linux_amd64-static.jar
unzip -l "$JAR" | head -20
unzip -p "$JAR" META-INF/MANIFEST.MF
```

Expected:
- `META-INF/native/lib/libzstd-jni.a` is present and non-empty.
- `META-INF/native/include/zstd.h`, `zdict.h`, `zstd_errors.h` are present.
- The manifest declares `Implementation-Title: zstd-jni`, the right version, and a `Bundle-SymbolicName` ending in `-static`.

- [ ] **Step 3: Inspect the POM.**

```bash
POM=/tmp/zstd-stage/com/github/luben/zstd-jni/$VERSION/zstd-jni-$VERSION.pom
cat "$POM" | head -20
```

Expected: a minimal Maven POM with the right groupId/artifactId/version. SHA-1 and MD5 sidecars exist next to it.

- [ ] **Step 4: Verify the archive is bitcode-indexed (LTO sanity).**

```bash
ARCHIVE=$ZSTD_DIR/static-jni/build/linux_amd64/libzstd-jni.a   # adjust classifier
mkdir -p /tmp/aextract && (cd /tmp/aextract && rm -f * && llvm-ar x "$ARCHIVE")
file /tmp/aextract/jni_zstd.o
```

Expected with `-flto=thin` in `USER_CFLAGS` (which `cflags/base.txt` provides): `LLVM IR bitcode` (or similar). Without LTO: a normal `ELF 64-bit` / `Mach-O` object. Either is acceptable; this just confirms the LTO flag flowed through.

If everything looks right: continue. Otherwise STOP and diagnose before adding more profiles.

---

## Task 3 — Cross-arch Linux build in a container

Validates the container/cross-compile path so we can produce non-host-arch JARs.

- [ ] **Step 1: Spawn an Alpine container and prep deps.**

```bash
cd "$ZSTD_DIR"
docker run --rm -v "$PWD:/src" -w /src alpine:3.21 \
  ./static-jni/scripts/stage-natives.sh --prep-deps
```

Expected: `apk add` runs to completion (or no-ops if already cached). Exit 0.

- [ ] **Step 2: Build linux_amd64 in the container.**

```bash
docker run --rm -v "$PWD:/src" -v /tmp/zstd-stage:/stage -w /src alpine:3.21 \
  sh -c "./static-jni/scripts/stage-natives.sh --prep-deps && \
         ./static-jni/scripts/stage-natives.sh /stage linux"
```

Expected: same output shape as Task 2 Step 1, classifier `linux_amd64-static`.

- [ ] **Step 3: Build linux_aarch64 natively on Apple Silicon (or via QEMU).**

```bash
# Native arm64 host (e.g. Apple Silicon Docker → linux/arm64):
docker run --platform linux/arm64 --rm -v "$PWD:/src" -v /tmp/zstd-stage:/stage \
  -w /src alpine:3.21 \
  sh -c "./static-jni/scripts/stage-natives.sh --prep-deps && \
         ./static-jni/scripts/stage-natives.sh /stage linux"
```

Expected: classifier `linux_aarch64-static`. Inspect with `file` on an extracted `.o` to confirm the arch.

- [ ] **Step 4: Build linux_riscv64 cross-compiled.**

```bash
# AlmaLinux container with riscv64 cross gcc:
docker run --rm -v "$PWD:/src" -v /tmp/zstd-stage:/stage -w /src \
  -e CC=riscv64-linux-gnu-gcc \
  almalinux:9 sh -c "yum install -y gcc gcc-riscv64-linux-gnu make java-17-openjdk-devel && \
                     ./static-jni/scripts/stage-natives.sh /stage linux-riscv64"
```

Expected: classifier `linux_riscv64-static`. Skip this step if no riscv64 toolchain is available locally — the script's profile is wired and CI handles it.

If any container step fails: file the failure path; the JAR/Makefile contract is unchanged so the fix is in `prep_deps` or `select_toolchain` in `stage-natives.sh`.

---

## Task 4 — macOS build (host + cross-compile)

Skip on Linux hosts. On a Mac:

- [ ] **Step 1: Native host arch.**

```bash
./static-jni/scripts/stage-natives.sh /tmp/zstd-stage mac
```

- [ ] **Step 2: Cross-compile to the other arch.**

On Apple Silicon, target Intel:

```bash
./static-jni/scripts/stage-natives.sh /tmp/zstd-stage mac-intel-cross-compile
```

On Intel, target Apple Silicon:

```bash
./static-jni/scripts/stage-natives.sh /tmp/zstd-stage mac-m1-cross-compile
```

Expected: both `darwin_aarch64-static.jar` and `darwin_x86_64-static.jar` present in the stage tree. `lipo -info` on an extracted `.o` member shows the right architecture.

---

## Task 5 — End-to-end staged tree

No file changes. Confirm the stage directory holds a usable Maven repo for the platforms you've built.

- [ ] **Step 1: List the stage tree.**

```bash
find /tmp/zstd-stage/com/github/luben -type f | sort
```

Expected layout (subset, depending on which platforms you ran):

```
com/github/luben/zstd-jni/<version>/zstd-jni-<version>.pom
com/github/luben/zstd-jni/<version>/zstd-jni-<version>.pom.sha1
com/github/luben/zstd-jni/<version>/zstd-jni-<version>.pom.md5
com/github/luben/zstd-jni/<version>/zstd-jni-<version>-linux_amd64-static.jar
com/github/luben/zstd-jni/<version>/zstd-jni-<version>-linux_amd64-static.jar.sha1
com/github/luben/zstd-jni/<version>/zstd-jni-<version>-linux_amd64-static.jar.md5
com/github/luben/zstd-jni/<version>/zstd-jni-<version>-linux_aarch64-static.jar
…
```

- [ ] **Step 2: Resolve from the stage tree as a Maven repo.**

Drop a one-off pom into a scratch dir, declare zstd-jni's `-static` artifact, and verify Maven (or any build tool) picks it up:

```bash
cd "$(mktemp -d)"
cat > pom.xml <<'EOF'
<?xml version="1.0"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>tmp</groupId><artifactId>tmp</artifactId><version>1</version>
  <repositories>
    <repository><id>local-stage</id><url>file:///tmp/zstd-stage</url></repository>
  </repositories>
  <dependencies>
    <dependency>
      <groupId>com.github.luben</groupId>
      <artifactId>zstd-jni</artifactId>
      <version>__VERSION__</version>
      <classifier>linux_amd64-static</classifier>
    </dependency>
  </dependencies>
</project>
EOF
sed -i '' "s/__VERSION__/$(cat $ZSTD_DIR/version)/" pom.xml || \
  sed -i "s/__VERSION__/$(cat $ZSTD_DIR/version)/" pom.xml
mvn -q dependency:resolve
ls ~/.m2/repository/com/github/luben/zstd-jni/$(cat $ZSTD_DIR/version)/*.jar
```

Expected: BUILD SUCCESS; `~/.m2/repository/...zstd-jni-<ver>-linux_amd64-static.jar` is present.

If resolution fails: the stage layout or the generated POM is wrong — diff against a known-good Maven artifact and adjust `write_pom` / staging paths.

---

## Out-of-tree follow-ups (not part of this plan)

After the initial cut lands and is validated locally:

1. **CI matrix.** Wire the script into `.github/workflows/ci.yml` so each existing per-platform job (linux, macos x86_64, macos arm64, windows-cross, the QEMU cross matrix) additionally produces a `-static` JAR alongside its shared-lib upload.

2. **Windows static archive.** Different toolchain (MSYS/MinGW today, possibly MSVC tomorrow); deferred.

3. **sbt integration (optional).** Add `<arch>_static` configs to `build.sbt` paralleling `Linux_amd64`/`Darwin_aarch64`/etc., so `./sbt publish` produces both shared-lib and `-static` JARs in one pass. Picks up the pre-built `.a` from `static-jni/build/<classifier>/`.

4. **Per-arch cflags files.** `cflags/amd64.txt`, `cflags/arm64.txt`, etc. for arch-specific tuning (e.g. `-mcpu=apple-m1` on darwin_aarch64). Empty by default — add as needed.

5. **Source-level static-JNI tweaks.** If a Static-JNI consumer (Native Image feature) needs tweaks similar to netty's `__attribute__((alias))` exports, they go here. Not needed at v1 because zstd-jni's symbols are already namespaced (`Java_com_github_luben_zstd_*`).
