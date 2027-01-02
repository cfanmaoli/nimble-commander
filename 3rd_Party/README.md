# 3rd Party Dependencies

## Approach

Nimble Commander is built with the goal of being as hermetic as reasonably possible.  
This means:
  * All dependencies are linked statically into a single executable binary.
  * Symbol visibility is hidden in both 3rd-party libraries and Nimble Commander itself.
  * Both 3rd-party libraries and Nimble Commander are built with link-time optimization.

Dependencies are manually bootstrapped, and the precompiled versions are stored directly within the Nimble Commander repository.

The following flags or their equivalents (e.g., when the 3rd-party library uses CMake or Xcode projects) should be uniformly applied:

| Flag                       | Comments
| -------------------------- | -------------------------------------------------------
| -std=c++23                 | Enable C++23
| -arch arm64                | Build for Apple Silicon (the only architecture the app uses; Sparkle is thinned to arm64)
| -mmacosx-version-min=14.0  | Minimum supported target version of macOS is 14.0
| -DNDEBUG                   | Disable debug assertions
| -fvisibility=hidden        | Set symbol visibility to hidden
| -flto                      | Enable link-time optimization
| -Os                        | Optimization level 2 plus reduced code size
| -ffile-prefix-map=$PWD=/nc-build | Keep the local checkout path out of the precompiled artifacts

## Rebuilding

`3rd_Party/bootstrap.sh` rebuilds all dependencies in topological order. Each dependency directory contains its own `bootstrap.sh` script, which downloads, builds, and installs the library. Only headers and compiled artifacts are retained afterwards.  
NB! Ensure the correct Xcode version is selected before running the bootstrap script.  
Verify the Xcode version with `xcode-select -p`.

The precompiled libraries are committed to the repository, so the path of the machine that built
them must not end up inside them. Apply the `-ffile-prefix-map` flag from the table above when
building, or run `Scripts/scrub_build_paths.py` afterwards - it rewrites the paths embedded in the
already built `.a` files.

## Libraries

| Library         | Version    | Released   | Source Code
| --------------- | ---------- | ---------- | -----------------------------------------
| bz2             | 1.0.8      | 2019.07.13 | https://sourceware.org/git/bzip2.git
| Catch2          | 3.16.1     | 2026.10.08 | https://github.com/catchorg/Catch2
| curl            | 8.23.0     | 2026.10.14 | https://github.com/curl/curl.git
| fmt             | 12.2.1     | 2026.11.07 | https://github.com/fmtlib/fmt.git
| frozen          | 1.2.0      | 2024.06.02 | https://github.com/serge-sans-paille/frozen
| libarchive      | 3.8.11     | 2026.10.30 | https://github.com/libarchive/libarchive.git
| libdeflate      | 1.27       | 2026.11.30 | https://github.com/ebiggers/libdeflate.git
| libghostty-vt   | 1.0.2      | 2026.11.25 | https://github.com/ghostty-org/ghostty
| libssh2         | 1.11.1     | 2024.10.16 | https://github.com/libssh2/libssh2.git
| lz4             | 1.11.1     | 2026.11.10 | https://github.com/lz4/lz4.git
| lzma(xz)        | 5.8.4      | 2026.09.09 | https://github.com/tukaani-project/xz.git
| lzo             | 2.10       | 2017.03.01 | http://www.oberhumer.com/opensource/lzo/download/lzo-2.10.tar.gz
| magic_enum      | 0.9.8      | 2026.05.03 | https://github.com/Neargye/magic_enum
| nc-ripgrep      | 0.1.0      | 2026.12.18 | Local Rust staticlib (ripgrep core crates)
| openssl         | 3.6.5      | 2026.09.29 | https://github.com/openssl/openssl.git
| pstld           | ed6d535    | 2026.11.26 | https://github.com/mikekazakov/pstld
| pugixml         | 1.16       | 2026.06.16 | https://github.com/zeux/pugixml.git
| sparkle         | 2.10.1     | 2026.10.25 | https://github.com/sparkle-project/Sparkle.git
| spdlog          | 1.17.0     | 2026.01.04 | https://github.com/gabime/spdlog.git
| tree-sitter     | 0.27.3     | 2026.12.14 | https://github.com/tree-sitter/tree-sitter.git
| unordered_dense | 5.3.3      | 2026.10.22 | https://github.com/martinus/unordered_dense.git
| xxhash          | 0.8.4      | 2026.09.18 | https://github.com/Cyan4973/xxHash.git
| yyjson          | 0.13.0     | 2026.09.09 | https://github.com/ibireme/yyjson
| zlib-ng         | 2.3.3      | 2026.02.03 | https://github.com/zlib-ng/zlib-ng.git
| zstd            | 1.5.7      | 2025.02.19 | https://github.com/facebook/zstd.git
