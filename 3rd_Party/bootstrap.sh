#!/bin/sh
set -o pipefail
set -o xtrace
set -e

# pour yourself some coffee and relax, it'll take a while
./z/bootstrap.sh
./libdeflate/bootstrap.sh
./bz2/bootstrap.sh
./lzma/bootstrap.sh
./zstd/bootstrap.sh
./lz4/bootstrap.sh
./lzo/bootstrap.sh
./OpenSSL/bootstrap.sh
./libssh2/bootstrap.sh
./libcurl/bootstrap.sh
./pugixml/bootstrap.sh
./libarchive/bootstrap.sh
./fmt/bootstrap.sh
./spdlog/bootstrap.sh
./Sparkle/bootstrap.sh
./frozen/bootstrap.sh
./pstld/bootstrap.sh
./unordered_dense/bootstrap.sh
./Catch2/bootstrap.sh
./yyjson/bootstrap.sh
./xxhash/bootstrap.sh
./magic_enum/bootstrap.sh
./libghostty-vt/bootstrap.sh
./nc-ripgrep/bootstrap.sh
./tree-sitter/bootstrap.sh
