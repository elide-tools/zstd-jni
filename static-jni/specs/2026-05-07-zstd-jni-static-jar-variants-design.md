# zstd-jni static-library JAR variants — design

Date: 2026-05-07
Repo in scope: `zstd-jni` (this design).
Pattern source: `forks/netty/static-jni/specs/2026-04-28-netty-static-jar-variants-design.md`.

## Goal

Produce per-platform static-archive (`.a`) JAR variants of `zstd-jni` so a downstream Static-JNI build (e.g. GraalVM Native Image) can link the JNI bindings + bundled zstd into a single static binary. Existing shared-library classifier JARs (the runtime artifacts) are unchanged.

## Scope

In scope:
- Per-platform `<classifier>-static.jar` for each existing classifier in `build.sbt`:
  `linux_amd64`, `linux_i386`, `linux_aarch64`, `linux_arm`, `linux_ppc64`, `linux_ppc64le`,
  `linux_mips64`, `linux_loongarch64`, `linux_s390x`, `linux_riscv64`,
  `darwin_x86_64`, `darwin_aarch64`,
  `freebsd_amd64`, `freebsd_i386`,
  `aix_ppc64`,
  `win_amd64`, `win_x86`, `win_aarch64` (deferred — see below).

Out of scope:
- `win_*` static archives. The MSYS/MinGW path uses gcc directly with a version script that does not apply to a `.a`. Static-JNI on Windows usually wants `.lib` + a different toolchain. Defer to a follow-up.
- `Cloud` aggregate classifier — it bundles three shared libs into one JAR and is not a real per-platform target.
- Android `.aar` — not a static-archive use case.
- Any change to the JNI loader, Java sources, or `Native.java`. Static-archive consumers handle linking/loading themselves.

## Decisions (locked)

| # | Decision | Choice |
|---|---|---|
| 1 | Classifier scheme | Suffix `-static` on every existing per-arch classifier (e.g. `linux_amd64-static`, `darwin_aarch64-static`). Same `groupId:artifactId` (`com.github.luben:zstd-jni`) as the shared-lib variant. |
| 2 | JAR contents | `libzstd-jni.a` + zstd's public `.h` headers (`zstd.h`, `zdict.h`, `zstd_errors.h`). No Java classes, no `.so`/`.dylib`. |
| 3 | Build trigger | Always-on for in-scope classifiers when the staging script is invoked. Driven from outside `build.sbt`; existing sbt configs untouched. |
| 4 | How to obtain `.a` | Standalone `static-jni/Makefile.static` compiles each `*.c` and `decompress/*.S` to `.o` with `USER_CFLAGS` threaded through, then `ar`s into `libzstd-jni.a`. No autotools/libtool. |
| 5 | cflags layering | `cflags/base.txt` (every platform) + `cflags/<os>.txt` + `cflags/<arch>.txt`, concatenated in order, threaded into the Makefile via `USER_CFLAGS`. Same shape as the netty fork. |
| 6 | Cross-platform driver | `static-jni/scripts/stage-natives.sh <stage-dir> <profile>`. Detects host (Alpine/AlmaLinux/Mac), installs clang22 + LLVM tools, runs Makefile.static with the right CFLAGS, assembles the JAR + POM under `<stage-dir>` in Maven repo layout. |
| 7 | JAR + POM assembly | Direct: `jar` (or `zip`) for the JAR; a hand-templated POM file. No sbt involvement on the static path. The existing sbt build remains the source of truth for the shared-lib classifier JARs. |
| 8 | Failure mode | If the expected `.a` is missing after Makefile.static runs, the script fails loudly with the missing path. |

Symbol-export trick: zstd-jni's JNI symbols are already namespaced (`Java_com_github_luben_zstd_*`). No `__attribute__((alias))` workaround is needed (unlike netty's `Java_*` aliasing for short-named symbols).

JNI-loader fallback (netty's static-link branch in `JNI_OnLoad`): not added here. Static-archive consumers (Native Image feature) own the loader semantics.

## JAR layout

```
com.github.luben:zstd-jni:<version>:<existingClassifier>-static
└── META-INF/
    ├── MANIFEST.MF
    └── native/
        ├── lib/
        │   └── libzstd-jni.a
        └── include/
            ├── zstd.h
            ├── zdict.h
            └── zstd_errors.h
```

Manifest is minimal:

```
Manifest-Version: 1.0
Implementation-Title: zstd-jni
Implementation-Version: <version>
Bundle-SymbolicName: com.github.luben.zstd-jni.<existingClassifier>-static
```

No `Bundle-NativeCode`, no OSGi runtime directives — these are runtime-loader directives that don't apply to a build-time-only artifact.

## Maven repo stage layout

```
<stage>/com/github/luben/zstd-jni/<version>/
  zstd-jni-<version>.pom                                  ← main POM, generated once per stage
  zstd-jni-<version>-<classifier>-static.jar              ← per platform/arch (this design)
  zstd-jni-<version>-<classifier>-static.jar.sha1
  zstd-jni-<version>-<classifier>-static.jar.md5
  zstd-jni-<version>-<classifier>.jar                     ← shared-lib (existing path; unchanged here)
```

The main POM declares the artifact at `com.github.luben:zstd-jni:<version>` with packaging `jar`. Classifier artifacts (`-static` and shared-lib) attach to the same POM via Maven's classifier resolution; no per-classifier POM is generated.

## Implementation shape

### `static-jni/cflags/`

- `base.txt` — flags every platform gets (LTO, function-sections, stack protector). Adapted from netty's; drops `-DNETTY_JNI_UTIL_BUILD_STATIC` and the C++-only flags.
- `linux.txt` — clang+linux-only flags (`-fbasic-block-sections=all`, `-fstack-clash-protection`, `-fuse-ld=lld`).
- Per-arch files (`amd64.txt`, `arm64.txt`, …) added on demand.

Each file: one flag per line; blank lines and `#` comment lines ignored.

### `static-jni/Makefile.static`

Single target Makefile, parameterised by:

| Variable | Default | Notes |
|---|---|---|
| `CC` | `clang` | The compiler. Set to `clang` on Alpine, Apple's clang on Mac, can be overridden to a cross gcc/clang for a target arch. |
| `AR` | `llvm-ar` | Static-archive tool. `llvm-ar` understands LLVM bitcode .o members (needed for `-flto=thin`). |
| `RANLIB` | `llvm-ranlib` | Same reason. |
| `USER_CFLAGS` | (empty) | Threaded in by `stage-natives.sh` from cflags/*.txt; appended to the project's mandatory CFLAGS. |
| `BUILD_DIR` | `build/static` | Per-arch output root. The script overrides this to a per-classifier dir. |
| `JAVA_HOME` | (auto-detected) | For `<jni.h>` and `<jni_md.h>`. |

Compile units (`$(SRC_ROOT)`/=`../src/main/native`):
- `*.c`
- `legacy/*.c`
- `common/*.c`
- `compress/*.c`
- `decompress/*.[cS]`
- `dictBuilder/*.c`

Mandatory CFLAGS (always present regardless of `USER_CFLAGS`):
- `-std=c99`
- `-O3`
- `-fPIC`
- `-DZSTD_LEGACY_SUPPORT=4`
- `-DZSTD_MULTITHREAD=1`
- `-I../jni -I../src/main/native -I../src/main/native/common -I../src/main/native/legacy`
- `-I$JAVA_HOME/include -I$JAVA_HOME/include/{linux,darwin,...}`

Output: `$(BUILD_DIR)/libzstd-jni.a`. No symbol stripping at archive level — the consumer's final link controls that.

### `static-jni/scripts/stage-natives.sh`

Driver script. Same shape as `forks/netty/static-jni/scripts/stage-natives.sh`, simplified for zstd-jni's flat source tree. Modes:

| Mode | Behavior |
|---|---|
| `--prep-deps` | Install build dependencies (Alpine: `clang22`, `llvm22`, `lld22`, `make`, `openjdk17-jdk`; AlmaLinux: gcc + java; Mac: assumes Xcode) — idempotent. |
| `<stage-dir> <profile>` | Build the `.a` for one profile, assemble the `-static.jar`, write into the stage dir. |

Profiles (subset for v1):
- `linux` — host arch (auto-detected from `uname -m`).
- `linux-aarch64` — for native arm64 hosts (Apple Silicon Docker → linux/arm64).
- `linux-riscv64` — cross-compile via `riscv64-linux-gnu-gcc` (or matching clang triple).
- `mac` — host arch.
- `mac-m1-cross-compile` — `arm64-apple-macos11`.
- `mac-intel-cross-compile` — `x86_64-apple-macos10.12`.
- `freebsd` — host arch.

Other profiles (`aix-ppc64`, `linux-{arm,ppc64,ppc64le,mips64,loongarch64,s390x}`) are wired in the script via the same shape but verified individually as hosts/CI containers come online.

Workflow:
1. Resolve `STAGE` to absolute path; create if missing.
2. Detect host (Alpine via `apk`, AlmaLinux via `yum`, Mac via `command -v xcrun`).
3. Install deps (one-time per container).
4. Pick `CC`/`AR`/`RANLIB`/`STATIC_LTO_FLAGS` based on toolchain availability.
5. Concatenate `cflags/base.txt` + `cflags/<os>.txt` + `cflags/<arch>.txt` → `USER_CFLAGS`.
6. Invoke `make -f Makefile.static` with `BUILD_DIR=<per-classifier-dir>`.
7. Assert `libzstd-jni.a` exists (fail loudly if not).
8. Assemble JAR contents under `<stage-work>/META-INF/native/{lib,include}`, run `jar cMf`.
9. Generate `zstd-jni-<version>.pom` (main POM, once) under `<stage>/com/github/luben/zstd-jni/<version>/`.
10. Move JAR to `<stage>/com/github/luben/zstd-jni/<version>/zstd-jni-<version>-<classifier>-static.jar`.
11. Compute SHA-1 + MD5 sidecars (Maven repos require these; signing is out of scope here).

Environment knobs:

| Var | Behavior |
|---|---|
| `VERBOSE` | Drops `make -s`, surfaces compiler output. |
| `EXTRA_CFLAGS` | Appended to USER_CFLAGS for ad-hoc experimentation. |
| `JAVA_HOME` | Override JDK path. |
| `STATIC_JNI_DIR` | Override the script-resolved `static-jni/` root (rarely needed). |

### Files added (no files modified)

```
static-jni/
├── cflags/
│   ├── base.txt
│   └── linux.txt
├── Makefile.static
├── plans/
│   └── 2026-05-07-zstd-jni-static-jar-variants-plan.md
├── scripts/
│   └── stage-natives.sh
└── specs/
    └── 2026-05-07-zstd-jni-static-jar-variants-design.md
```

`build.sbt`, `CMakeLists.txt`, `make_so.sh`, and `.github/workflows/*` are unchanged in this design. The static-archive pipeline is fully orthogonal to the existing shared-lib pipeline.

## Verification

1. **Empirical gate.** Run `scripts/stage-natives.sh <stage> linux` on an Alpine/clang22 host. Assert `<stage>/com/github/luben/zstd-jni/<version>/zstd-jni-<version>-linux_amd64-static.jar` exists and contains `META-INF/native/lib/libzstd-jni.a` plus `META-INF/native/include/zstd.h`.
2. **Symbol sanity.** `ar x` the `.a` and `nm -g` the resulting `.o`s. Expect `T Java_com_github_luben_zstd_*` symbols.
3. **Bitcode-archive sanity (LTO).** When `-flto=thin` is in `USER_CFLAGS`, expect `nm` on a `.o` member to print `no symbols` (bitcode) and `llvm-nm --bitcode` to print real symbols. Confirms the archive is bitcode-indexed.
4. **Cross-arch.** Run with `linux-aarch64` and `linux-riscv64` profiles in a matching container; assert produced `.a` is for the right arch (`file libzstd-jni.a` extracts one `.o` and shows the architecture).
5. **Mac.** Run with `mac` and `mac-m1-cross-compile`; assert produced `.a` is universal-arch-compatible (`lipo -info` on a member's `.o` shows the right arch).

## Implementation guardrails

- Existing `build.sbt`, `make_so.sh`, `make_so_cross*.sh`, `CMakeLists.txt`, `.github/workflows/*` are not edited as part of the initial cut. The static-archive path is a parallel, additive pipeline.
- Diffs to upstream zstd-jni source (Java + C) are zero. All new files live under `static-jni/`.
- Commit messages: terse, factual; match upstream style. No marketing language. Group related changes per commit.
- Spec + plan live inside `static-jni/` (alongside scripts) so they ship with the fork — mirrors the netty pattern.

## Follow-ups (deferred)

1. Wire the `static-jni/` outputs into the GHA workflow matrix, so each platform job in `.github/workflows/ci.yml` produces both shared-lib and `-static` JARs.
2. Windows static archive (`win_amd64-static`, `win_x86-static`, `win_aarch64-static`) — needs a different toolchain story.
3. Optional sbt integration: extend `build.sbt` with `<arch>_static` configs that pick up the pre-built `.a` from `static-jni/build/static/<classifier>/`, so `./sbt publish` produces both shared and static JARs in one shot.
4. Co-publish to a private Maven repo (the staging dir's contents are already in repo layout — `aws s3 cp --recursive` or `mvn deploy:deploy-file` work today).
