#!/usr/bin/env bash
set -euxo pipefail

export CABAL_DIR="$SRC_DIR/.cabal"

# ghc 9.6.7 osx-arm64 shipped unlit linked to a stale ghc-9.2.8 libiconv_compat path;
# no-op on ghc builds without the stale path (the awk match guards the rewrite)
if [[ "$(uname)" == "Darwin" ]]; then
  for u in "$BUILD_PREFIX"/lib/ghc-*/lib/bin/unlit "$BUILD_PREFIX"/lib/ghc-*/bin/unlit-ghc-*; do
    [[ -f "$u" ]] || continue
    old=$(otool -L "$u" | awk '/ghc-9\.2\.8\/lib\/libiconv_compat\.dylib/{print $1}')
    if [[ -n "$old" ]]; then
      install_name_tool -change "$old" "@rpath/ghc-9.6.7/lib/libiconv_compat.dylib" "$u"
      codesign -f -s - "$u" || true
    fi
  done
fi

if [[ "${target_platform:-}" == win-* ]]; then
  # rattler-build sets USERPROFILE to the work dir; getAppUserDataDirectory fails unless these exist
  mkdir -p "$USERPROFILE/AppData/Roaming" "$USERPROFILE/AppData/Local"
  export APPDATA="$USERPROFILE/AppData/Roaming"
  export LOCALAPPDATA="$USERPROFILE/AppData/Local"
fi

cabal update hackage.haskell.org,2026-12-18T00:00:00Z

cd "$SRC_DIR"

extra_ghc_opts=()
inst_dir="$PREFIX/bin"
inc_dir="$PREFIX/include"
lib_dir="$PREFIX/lib"
if [[ "${target_platform:-}" == win-* ]]; then
  # tag tarball symlinks are dangling on win; replace them with real copies
  for f in movie.jpg lalune.jpg; do
    rm -f "benchmark/$f"
    cp "test/$f" "benchmark/$f"
  done
  rm -f data/translations/no.yaml
  cp data/translations/nb.yaml data/translations/no.yaml
  for f in tables.native testsuite.native; do
    rm -f "pandoc-lua-engine/test/$f"
    cp "test/$f" "pandoc-lua-engine/test/$f"
  done
  inst_dir="$LIBRARY_BIN"
  inc_dir="$LIBRARY_INC"
  lib_dir="$LIBRARY_LIB"
  # ghc's windres wrapper mangles the manifest path; deps and build-tools (alex, happy) need the flag too
  printf 'package *\n  ghc-options: -fno-embed-manifest\n' >> cabal.project.local
  # ghc 9.10/9.12 win confs lack extra-ghci-libraries; GHCi/TH then crashes in fs.o (file open)
  GHC_PKGDB="$(cygpath -u "$(ghc --print-libdir)")/package.conf.d"
  echo "DIAG ghciconf: db = $GHC_PKGDB"
  for f in "$GHC_PKGDB"/ghc-internal-*.conf "$GHC_PKGDB"/base-*.conf "$GHC_PKGDB"/ghc-prim-*.conf; do
    [[ -f "$f" ]] || continue
    # drop an existing field and its indented continuation lines, then append ours
    awk 'BEGIN{skip=0} /^extra-ghci-libraries:/{skip=1; next} skip && /^[ \t]/{next} {skip=0; print}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    [[ -n "$(tail -c1 "$f")" ]] && echo >> "$f"
    printf 'extra-ghci-libraries: wsock32 user32 shell32 kernel32 advapi32 mingwex ws2_32 shlwapi ole32 rpcrt4 ntdll ucrtbase\n' >> "$f"
    echo "DIAG ghciconf: patched $(basename "$f")"
  done
  ghc-pkg recache --global
  ghc-pkg check --global || true
  grep -n 'extra-ghci-libraries' "$GHC_PKGDB"/*.conf || true
  # autoconf eval under msys eats backslashes in native paths
  for v in CC CXX CPP LD AR NM RANLIB; do
    if [[ -n "${!v:-}" && "${!v}" != *" "* ]]; then
      export "$v=$(cygpath -m "${!v}")"
    fi
  done
  echo "DIAG: CC=${CC:-unset} CXX=${CXX:-unset}" || true
  echo "DIAG: CFLAGS=${CFLAGS:-unset} CPPFLAGS=${CPPFLAGS:-unset} LDFLAGS=${LDFLAGS:-unset}" || true
  echo "DIAG: $(command -v gcc x86_64-w64-mingw32-gcc || true)" || true
  # cabal hands ghc's backslash gcc path to configure, whose msys eval eats the backslashes
  win_gcc="$(cygpath -m "$(command -v x86_64-w64-mingw32-gcc)")"
  extra_ghc_opts+=(--with-gcc="$win_gcc")
  echo "DIAG: ghc=$(command -v ghc || echo none)" || true
  ghc --info | grep -iE 'c compiler|gcc' | sed 's/^/DIAG: /' || true
  if [[ -n "${CC:-}" ]]; then
    mkdir -p "$SRC_DIR/diag" || true
    printf '#include <stdio.h>\nint main(void){puts("hello");return 0;}\n' > "$SRC_DIR/diag/conftest.c" || true
    (
      cd "$SRC_DIR/diag"
      rc=0
      eval "$CC conftest.c -o conftest.exe" || rc=$?
      echo "DIAG: eval-compile rc=$rc"
      rc=0
      ./conftest.exe || rc=$?
      echo "DIAG: run rc=$rc"
    ) || true
  fi
  # win preflight: run one dep's configure standalone so config.log is visible
  echo "DIAG: tools: $(command -v sh sed awk cmp expr tr 2>&1 | tr '\n' ' ')" || true
  pf_dir="$SRC_DIR/diag/pf"
  mkdir -p "$pf_dir"
  (cd "$pf_dir" && cabal get unix-time-0.6.0) || true
  if [[ -f "$pf_dir/unix-time-0.6.0/configure" ]]; then
    pf_rc=0
    (
      cd "$pf_dir/unix-time-0.6.0"
      pf_rc=0
      sh ./configure CC="$win_gcc" >"$pf_dir/configure.out" 2>&1 || pf_rc=$?
      echo "DIAG: preflight configure rc=$pf_rc"
      tail -n 40 "$pf_dir/configure.out" || true
      if [[ -f config.log ]]; then
        tail -n 120 config.log || true
      fi
      exit "$pf_rc"
    ) || pf_rc=$?
    if [[ "$pf_rc" -ne 0 ]]; then
      exit 1
    fi
  else
    echo "DIAG: preflight skipped, no configure in unix-time sdist"
  fi
else
  extra_ghc_opts+=(--ghc-options="-optl-Wl,-rpath,$PREFIX/lib")
fi

# splitmix >= 0.1.2 needs getentropy, missing from the glibc 2.17 sysroot (same as cabal-feedstock)
cabal_args=(
  --installdir="$inst_dir"
  --install-method=copy
  --overwrite-policy=always
  --enable-executable-stripping
  --constraint="splitmix <0.1.2"
  --extra-include-dirs="$inc_dir"
  --extra-lib-dirs="$lib_dir"
  "${extra_ghc_opts[@]}"
)
if ! cabal install pandoc-cli --jobs="${CPU_COUNT:-2}" "${cabal_args[@]}"; then
  if [[ "${target_platform:-}" != win-* ]]; then
    exit 1
  fi
  echo "DIAG: parallel cabal install failed; retrying serially with -v2"
  if ! cabal install pandoc-cli --jobs=1 -v2 "${cabal_args[@]}"; then
    echo "DIAG: serial retry failed too"
    while IFS= read -r f; do
      echo "DIAG: config.log: $f"
      tail -n 60 "$f" || true
    done < <(find "${TMP:-/tmp}" "${TEMP:-/tmp}" "$SRC_DIR/dist-newstyle" "${CABAL_DIR:-$HOME/.cabal}" /tmp /[a-z]/tmp -maxdepth 6 -name config.log 2>/dev/null | sort -u)
    exit 1
  fi
  echo "DIAG: serial retry succeeded (first failure was parallel/flaky)"
fi

bash "$RECIPE_DIR/collect_licenses.sh"
