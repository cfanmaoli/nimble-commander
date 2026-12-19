#!/usr/bin/env bash
set -euo pipefail

CUR_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "${CUR_DIR}"

python3 - "${CUR_DIR}" <<'PY'
import concurrent.futures
import hashlib
import os
import shutil
import subprocess
import sys
import tarfile
import urllib.request
from pathlib import Path

CUR_DIR = Path(sys.argv[1])
TMP_DIR = CUR_DIR / "tree-sitter.tmp"
if TMP_DIR.exists():
    shutil.rmtree(TMP_DIR)
TMP_DIR.mkdir(parents=True)

TS_VERSION = "v0.27.3"
TS_URL = f"https://github.com/tree-sitter/tree-sitter/archive/refs/tags/{TS_VERSION}.tar.gz"

# Slim Core Pack (22 high-frequency languages, pure C99/C++17 scanners, pinned official releases).
# Tuple: (key, c_symbol, repo_url, subdir, query_relpath, inherit_keys)
GRAMMARS = [
    ("c",          "c",          "https://github.com/tree-sitter/tree-sitter-c/archive/refs/tags/v0.24.2.tar.gz",                       "",                     "queries/highlights.scm", ()),
    ("cpp",        "cpp",        "https://github.com/tree-sitter/tree-sitter-cpp/archive/refs/tags/v0.23.4.tar.gz",                     "",                     "queries/highlights.scm", ("c",)),
    ("swift",      "swift",      "https://github.com/alex-pinkus/tree-sitter-swift/releases/download/0.7.3/tree-sitter-swift.tar.gz",   "",                     "queries/highlights.scm", ()),
    ("rust",       "rust",       "https://github.com/tree-sitter/tree-sitter-rust/archive/refs/tags/v0.24.2.tar.gz",                    "",                     "queries/highlights.scm", ()),
    ("python",     "python",     "https://github.com/tree-sitter/tree-sitter-python/archive/refs/tags/v0.25.0.tar.gz",                  "",                     "queries/highlights.scm", ()),
    ("javascript", "javascript", "https://github.com/tree-sitter/tree-sitter-javascript/archive/refs/tags/v0.25.0.tar.gz",              "",                     "queries/highlights.scm", ()),
    ("typescript", "typescript", "https://github.com/tree-sitter/tree-sitter-typescript/archive/refs/tags/v0.23.2.tar.gz",              "typescript",           "queries/highlights.scm", ("javascript",)),
    ("tsx",        "tsx",        "https://github.com/tree-sitter/tree-sitter-typescript/archive/refs/tags/v0.23.2.tar.gz",              "tsx",                  "queries/highlights.scm", ("javascript", "typescript")),
    ("go",         "go",         "https://github.com/tree-sitter/tree-sitter-go/archive/refs/tags/v0.25.0.tar.gz",                      "",                     "queries/highlights.scm", ()),
    ("java",       "java",       "https://github.com/tree-sitter/tree-sitter-java/archive/refs/tags/v0.23.5.tar.gz",                    "",                     "queries/highlights.scm", ()),
    ("json",       "json",       "https://github.com/tree-sitter/tree-sitter-json/archive/refs/tags/v0.24.8.tar.gz",                    "",                     "queries/highlights.scm", ()),
    ("yaml",       "yaml",       "https://github.com/tree-sitter-grammars/tree-sitter-yaml/archive/refs/tags/v0.7.2.tar.gz",            "",                     "queries/highlights.scm", ()),
    ("toml",       "toml",       "https://github.com/tree-sitter-grammars/tree-sitter-toml/archive/refs/tags/v0.7.0.tar.gz",            "",                     "queries/highlights.scm", ()),
    ("bash",       "bash",       "https://github.com/tree-sitter/tree-sitter-bash/archive/refs/tags/v0.25.1.tar.gz",                    "",                     "queries/highlights.scm", ()),
    ("html",       "html",       "https://github.com/tree-sitter/tree-sitter-html/archive/refs/tags/v0.23.2.tar.gz",                    "",                     "queries/highlights.scm", ()),
    ("css",        "css",        "https://github.com/tree-sitter/tree-sitter-css/archive/refs/tags/v0.25.0.tar.gz",                     "",                     "queries/highlights.scm", ()),
    ("xml",        "xml",        "https://github.com/tree-sitter-grammars/tree-sitter-xml/archive/refs/tags/v0.7.0.tar.gz",             "xml",                  "queries/xml/highlights.scm", ()),
    ("markdown",   "markdown",   "https://github.com/tree-sitter-grammars/tree-sitter-markdown/archive/refs/tags/v0.5.4.tar.gz",        "tree-sitter-markdown", "tree-sitter-markdown/queries/highlights.scm", ()),
    ("diff",       "diff",       "https://github.com/tree-sitter-grammars/tree-sitter-diff/archive/refs/tags/v0.2.0.tar.gz",            "",                     "queries/highlights.scm", ()),
    ("lua",        "lua",        "https://github.com/tree-sitter-grammars/tree-sitter-lua/archive/refs/tags/v0.5.0.tar.gz",             "",                     "queries/highlights.scm", ()),
    ("make",       "make",       "https://github.com/tree-sitter-grammars/tree-sitter-make/archive/refs/tags/v1.1.1.tar.gz",            "",                     "queries/highlights.scm", ()),
    ("cmake",      "cmake",      "https://github.com/uyha/tree-sitter-cmake/archive/refs/tags/v0.7.6.tar.gz",                           "",                     "queries/highlights.scm", ()),
    ("dockerfile", "dockerfile", "https://github.com/camdencheek/tree-sitter-dockerfile/archive/refs/tags/v0.2.0.tar.gz",               "",                     "queries/highlights.scm", ()),
    ("ini",        "ini",        "https://github.com/justinmk/tree-sitter-ini/archive/refs/tags/v1.4.0.tar.gz",                         "",                     "queries/highlights.scm", ()),
    ("zig",        "zig",        "https://github.com/tree-sitter-grammars/tree-sitter-zig/archive/refs/tags/v1.1.2.tar.gz",             "",                     "queries/highlights.scm", ()),
]

COMMON_CFLAGS = [
    "-Os",
    "-arch", "arm64",
    "-mmacosx-version-min=13.0",
    "-fPIC",
    "-w",
]

url_cache: dict[str, Path] = {}

URL_SHA256 = {
    TS_URL: "4aa0c32f52ea3088a26e96caded6c663ff8f10069a0e11011f15f320c0e0e0d7",
    "https://github.com/tree-sitter/tree-sitter-c/archive/refs/tags/v0.24.2.tar.gz": "2eeb4db31f8fa0865e45488503d13403923bcb485a1bdb637abff8c42dd97364",
    "https://github.com/tree-sitter/tree-sitter-cpp/archive/refs/tags/v0.23.4.tar.gz": "7a2c55afe3028f4105f25762ea58cc16537d1f5a1dcd9cca90410b3cd5d46051",
    "https://github.com/alex-pinkus/tree-sitter-swift/releases/download/0.7.3/tree-sitter-swift.tar.gz": "c595b41459b0816f246ec27f60e08392ff453135e12ef47a1852ed37fe6705fe",
    "https://github.com/tree-sitter/tree-sitter-rust/archive/refs/tags/v0.24.2.tar.gz": "061e90a539a55a6aa65dceb0ad6425c50ab1a6e3e6d4ba430e2795ed4550f10e",
    "https://github.com/tree-sitter/tree-sitter-python/archive/refs/tags/v0.25.0.tar.gz": "4609a3665a620e117acf795ff01b9e965880f81745f287a16336f4ca86cf270c",
    "https://github.com/tree-sitter/tree-sitter-javascript/archive/refs/tags/v0.25.0.tar.gz": "9712fc283d3dc01d996d20b6392143445d05867a7aad76fdd723824468428b86",
    "https://github.com/tree-sitter/tree-sitter-typescript/archive/refs/tags/v0.23.2.tar.gz": "2c4ce711ae8d1218a3b2f899189298159d672870b5b34dff5d937bed2f3e8983",
    "https://github.com/tree-sitter/tree-sitter-go/archive/refs/tags/v0.25.0.tar.gz": "2dc241b97872c53195e01b86542b411a3c1a6201d9c946c78d5c60c063bba1ef",
    "https://github.com/tree-sitter/tree-sitter-java/archive/refs/tags/v0.23.5.tar.gz": "cb199e0faae4b2c08425f88cbb51c1a9319612e7b96315a174a624db9bf3d9f0",
    "https://github.com/tree-sitter/tree-sitter-json/archive/refs/tags/v0.24.8.tar.gz": "acf6e8362457e819ed8b613f2ad9a0e1b621a77556c296f3abea58f7880a9213",
    "https://github.com/tree-sitter-grammars/tree-sitter-yaml/archive/refs/tags/v0.7.2.tar.gz": "aeaff5731bb8b66c7054c8aed33cd5edea5f4cd2ac71654f3f6c2ba2073d8fac",
    "https://github.com/tree-sitter-grammars/tree-sitter-toml/archive/refs/tags/v0.7.0.tar.gz": "7d52a7d4884f307aabc872867c69084d94456d8afcdc63b0a73031a8b29036dc",
    "https://github.com/tree-sitter/tree-sitter-bash/archive/refs/tags/v0.25.1.tar.gz": "2e785a761225b6c433410ef9c7b63cfb0a4e83a35a19e0f2aec140b42c06b52d",
    "https://github.com/tree-sitter/tree-sitter-html/archive/refs/tags/v0.23.2.tar.gz": "21fa4f2d4dcb890ef12d09f4979a0007814f67f1c7294a9b17b0108a09e45ef7",
    "https://github.com/tree-sitter/tree-sitter-css/archive/refs/tags/v0.25.0.tar.gz": "03965344d8c0435dc54fb45b281578420bb7db8b99df4d34e7e74105a274cb79",
    "https://github.com/tree-sitter-grammars/tree-sitter-xml/archive/refs/tags/v0.7.0.tar.gz": "4330a6b3685c2f66d108e1df0448eb40c468518c3a66f2c1607a924c262a3eb9",
    "https://github.com/tree-sitter-grammars/tree-sitter-markdown/archive/refs/tags/v0.5.4.tar.gz": "481ce2c1cce7b1130bc8455c186052bd0fa461f1ff488666994c6a3da7fca2ac",
    "https://github.com/tree-sitter-grammars/tree-sitter-diff/archive/refs/tags/v0.2.0.tar.gz": "6092f7fd11e186d96d3c130fdbe8d03cfc426ee9cc62cf4a2112571b1b0372e6",
    "https://github.com/tree-sitter-grammars/tree-sitter-lua/archive/refs/tags/v0.5.0.tar.gz": "cf01b93f4b61b96a6d27942cf28eeda4cbce7d503c3bef773a8930b3d778a2d9",
    "https://github.com/tree-sitter-grammars/tree-sitter-make/archive/refs/tags/v1.1.1.tar.gz": "31affca06041623cfa5f6a728cb3f0f2a8eb7fd01607e1a2681ea1f318367211",
    "https://github.com/uyha/tree-sitter-cmake/archive/refs/tags/v0.7.6.tar.gz": "388129103b886be0f2191c9ddda6ddcee1e21c284838a0e86cc538431c6759c3",
    "https://github.com/camdencheek/tree-sitter-dockerfile/archive/refs/tags/v0.2.0.tar.gz": "8cbdf50838cc55e841aa9585a1a09e5b8c41454ae30ce0a93a7bd71adb140818",
    "https://github.com/justinmk/tree-sitter-ini/archive/refs/tags/v1.4.0.tar.gz": "300adc8b5db7604dff2b156a3962c1fbc955d89dc8be6da90e6dfe2adc950d9b",
    "https://github.com/tree-sitter-grammars/tree-sitter-zig/archive/refs/tags/v1.1.2.tar.gz": "612d67059faa90ec7691e5d786d70d8f7c2c8b15b83de901b9b801122ad4cf25",
}

def fetch_and_extract(url: str, name: str) -> Path:
    dest = TMP_DIR / "src" / name
    dest.mkdir(parents=True, exist_ok=True)
    tgz = TMP_DIR / f"{name}.tar.gz"
    req = urllib.request.Request(url, headers={"User-Agent": "nc-fork-bootstrap"})
    with urllib.request.urlopen(req, timeout=60) as resp, open(tgz, "wb") as f:
        shutil.copyfileobj(resp, f)
    expected = URL_SHA256.get(url)
    if not expected:
        raise RuntimeError(f"Missing SHA256 pin for {url}")
    actual = hashlib.sha256(tgz.read_bytes()).hexdigest()
    if actual != expected:
        raise RuntimeError(f"SHA256 mismatch for {url}: expected {expected}, got {actual}")
    with tarfile.open(tgz, "r:gz") as tf:
        tf.extractall(dest, filter="data")
    # If extracted into a single top-level directory, step into it.
    kids = [p for p in dest.iterdir() if not p.name.startswith(".")]
    if len(kids) == 1 and kids[0].is_dir():
        return kids[0]
    return dest

# Download all unique URLs in parallel
unique_urls: dict[str, str] = {"tree-sitter": TS_URL}
for key, _, url, _, _, _ in GRAMMARS:
    if url not in unique_urls.values():
        unique_urls[key] = url

print(f"Downloading {len(unique_urls)} tarballs...")
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    futs = {ex.submit(fetch_and_extract, url, name): (name, url) for name, url in unique_urls.items()}
    for fut in concurrent.futures.as_completed(futs):
        name, url = futs[fut]
        url_cache[url] = fut.result()

ts_root = url_cache[TS_URL]
ts_include = ts_root / "lib" / "include"
ts_src = ts_root / "lib" / "src"

OBJ_DIR = TMP_DIR / "obj"
OBJ_DIR.mkdir(parents=True)

# 1. Compile tree-sitter runtime
rt_obj = OBJ_DIR / "ts_runtime.o"
subprocess.run([
    "clang", *COMMON_CFLAGS, "-std=c11",
    f"-I{ts_include}", f"-I{ts_src}",
    "-c", str(ts_src / "lib.c"),
    "-o", str(rt_obj),
], check=True)
print(f"Compiled runtime: {rt_obj.stat().st_size / 1024:.1f} KiB")

# 2. Compile each grammar in parallel and localize internal symbols via ld -r
def build_grammar(spec):
    key, c_sym, url, subdir, query_rel, _ = spec
    repo_dir = url_cache[url]
    gram_dir = (repo_dir / subdir) if subdir else repo_dir
    src_dir = gram_dir / "src"
    parser_c = src_dir / "parser.c"
    if not parser_c.exists():
        raise FileNotFoundError(f"Missing parser.c for {key} in {src_dir}")

    parts = []
    p_obj = OBJ_DIR / f"{key}_parser.o"
    subprocess.run([
        "clang", *COMMON_CFLAGS, "-std=c11",
        f"-I{src_dir}", f"-I{ts_include}",
        "-c", str(parser_c), "-o", str(p_obj),
    ], check=True)
    parts.append(p_obj)

    for cand in ("scanner.c", "scanner.cc", "scanner.cpp"):
        sc = src_dir / cand
        if sc.exists():
            s_obj = OBJ_DIR / f"{key}_scanner.o"
            if cand == "scanner.c":
                cmd = ["clang", *COMMON_CFLAGS, "-std=c11", f"-I{src_dir}", f"-I{ts_include}", "-c", str(sc), "-o", str(s_obj)]
            else:
                cmd = ["clang++", *COMMON_CFLAGS, "-std=c++17", f"-I{src_dir}", f"-I{ts_include}", "-c", str(sc), "-o", str(s_obj)]
            subprocess.run(cmd, check=True)
            parts.append(s_obj)
            break

    merged = OBJ_DIR / f"grammar_{key}.o"
    subprocess.run([
        "ld", "-r", "-arch", "arm64",
        "-exported_symbol", f"_tree_sitter_{c_sym}",
        *[str(p) for p in parts],
        "-o", str(merged),
    ], check=True)

    # Read highlights.scm
    qpath = repo_dir / query_rel
    if not qpath.exists():
        qpath = gram_dir / "queries" / "highlights.scm"
    query_text = qpath.read_text(encoding="utf-8") if qpath.exists() else ""
    return key, c_sym, merged, query_text

built_objs = [rt_obj]
raw_queries: dict[str, str] = {}
grammar_syms: list[tuple[str, str]] = []

with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    results = list(ex.map(build_grammar, GRAMMARS))

total_gram_bytes = 0
for key, c_sym, obj_path, qtext in results:
    sz = obj_path.stat().st_size
    total_gram_bytes += sz
    print(f"  {key:12s} {sz / 1024:6.1f} KiB  query={len(qtext):5d} B")
    built_objs.append(obj_path)
    raw_queries[key] = qtext
    grammar_syms.append((key, c_sym))

print(f"Total grammar objects: {total_gram_bytes / (1024 * 1024):.2f} MiB")

# Resolve query inheritance
final_queries: dict[str, str] = {}
for key, _, _, _, _, inherits in GRAMMARS:
    chunks = []
    for parent in inherits:
        if raw_queries.get(parent):
            chunks.append(raw_queries[parent])
    if raw_queries.get(key):
        chunks.append(raw_queries[key])
    final_queries[key] = "\n\n".join(chunks)

# 3. Generate include/tree_sitter/nc_ts_pack.h and embedded nc_ts_pack.c
inc_out = CUR_DIR / "include" / "tree_sitter"
lib_out = CUR_DIR / "lib"
if (CUR_DIR / "include").exists():
    shutil.rmtree(CUR_DIR / "include")
if lib_out.exists():
    shutil.rmtree(lib_out)
inc_out.mkdir(parents=True)
lib_out.mkdir(parents=True)

shutil.copy2(ts_include / "tree_sitter" / "api.h", inc_out / "api.h")

header_code = """// Generated by 3rd_Party/tree-sitter/bootstrap.sh. Do not edit manually.
#pragma once

#include <stddef.h>
#include <tree_sitter/api.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns the compiled TSLanguage for a grammar key (e.g. "cpp", "swift", "rust"), or NULL if unknown.
const TSLanguage *nc_ts_language(const char *name);

// Returns the built-in highlights.scm query text for a grammar key, or NULL if unknown.
const char *nc_ts_highlights_query(const char *name);

// Returns the number of bundled grammars.
size_t nc_ts_language_count(void);

// Returns the grammar key at index [0, nc_ts_language_count()), or NULL if out of range.
const char *nc_ts_language_name(size_t index);

#ifdef __cplusplus
}
#endif
"""
(inc_out / "nc_ts_pack.h").write_text(header_code, encoding="utf-8")

def to_c_bytes(data: bytes) -> str:
    # Emit as C hex array (avoids MSVC/Clang string literal length limits)
    lines = []
    for i in range(0, len(data), 20):
        chunk = data[i:i+20]
        lines.append("    " + ", ".join(f"0x{b:02x}" for b in chunk) + ",")
    lines.append("    0x00")
    return "\n".join(lines)

c_lines = [
    '#include <string.h>',
    '#include <tree_sitter/nc_ts_pack.h>',
    '',
]
for key, c_sym in grammar_syms:
    c_lines.append(f'extern const TSLanguage *tree_sitter_{c_sym}(void);')
c_lines.append('')

for key, _ in grammar_syms:
    qbytes = final_queries[key].encode("utf-8")
    c_lines.append(f'static const unsigned char kQuery_{key}[] = {{')
    c_lines.append(to_c_bytes(qbytes))
    c_lines.append('};')
    c_lines.append('')

c_lines.append('typedef struct {')
c_lines.append('    const char *name;')
c_lines.append('    const TSLanguage *(*fn)(void);')
c_lines.append('    const unsigned char *query;')
c_lines.append('} nc_ts_entry_t;')
c_lines.append('')
c_lines.append('static const nc_ts_entry_t kEntries[] = {')
for key, c_sym in grammar_syms:
    c_lines.append(f'    {{"{key}", tree_sitter_{c_sym}, kQuery_{key}}},')
c_lines.append('};')
c_lines.append('')
c_lines.append('static const size_t kEntryCount = sizeof(kEntries) / sizeof(kEntries[0]);')
c_lines.append('')
c_lines.append('const TSLanguage *nc_ts_language(const char *name) {')
c_lines.append('    if (!name) return NULL;')
c_lines.append('    for (size_t i = 0; i < kEntryCount; ++i) {')
c_lines.append('        if (strcmp(kEntries[i].name, name) == 0) return kEntries[i].fn();')
c_lines.append('    }')
c_lines.append('    return NULL;')
c_lines.append('}')
c_lines.append('')
c_lines.append('const char *nc_ts_highlights_query(const char *name) {')
c_lines.append('    if (!name) return NULL;')
c_lines.append('    for (size_t i = 0; i < kEntryCount; ++i) {')
c_lines.append('        if (strcmp(kEntries[i].name, name) == 0) return (const char *)kEntries[i].query;')
c_lines.append('    }')
c_lines.append('    return NULL;')
c_lines.append('}')
c_lines.append('')
c_lines.append('size_t nc_ts_language_count(void) { return kEntryCount; }')
c_lines.append('')
c_lines.append('const char *nc_ts_language_name(size_t index) {')
c_lines.append('    return (index < kEntryCount) ? kEntries[index].name : NULL;')
c_lines.append('}')

pack_c = TMP_DIR / "nc_ts_pack.c"
pack_c.write_text("\n".join(c_lines) + "\n", encoding="utf-8")
pack_obj = OBJ_DIR / "nc_ts_pack.o"
subprocess.run([
    "clang", *COMMON_CFLAGS, "-std=c11",
    f"-I{CUR_DIR / 'include'}",
    "-c", str(pack_c), "-o", str(pack_obj),
], check=True)
built_objs.append(pack_obj)

# 4. Archive & strip
out_lib = lib_out / "libtree-sitter-pack.a"
subprocess.run(["libtool", "-static", "-o", str(out_lib), *[str(o) for o in built_objs]], check=True)
subprocess.run(["strip", "-S", str(out_lib)], check=True)

# 5. Compile & run a verification binary that validates EVERY bundled grammar's TSQuery!
verify_c = TMP_DIR / "verify.c"
verify_c.write_text(r"""
#include <stdio.h>
#include <string.h>
#include <tree_sitter/nc_ts_pack.h>

int main(void) {
    size_t n = nc_ts_language_count();
    int failed = 0;
    for (size_t i = 0; i < n; ++i) {
        const char *name = nc_ts_language_name(i);
        const TSLanguage *lang = nc_ts_language(name);
        const char *qsrc = nc_ts_highlights_query(name);
        if (!lang) {
            fprintf(stderr, "FAIL [%s]: NULL TSLanguage\n", name);
            failed++;
            continue;
        }
        uint32_t err_off = 0;
        TSQueryError err_type = TSQueryErrorNone;
        TSQuery *q = ts_query_new(lang, qsrc, (uint32_t)strlen(qsrc), &err_off, &err_type);
        if (!q) {
            fprintf(stderr, "FAIL [%s]: TSQuery error=%d at offset=%u (snippet: %.80s)\n",
                    name, (int)err_type, err_off, qsrc + (err_off < strlen(qsrc) ? err_off : 0));
            failed++;
            continue;
        }
        printf("OK   [%-12s] abi=%u patterns=%u captures=%u\n",
               name, ts_language_abi_version(lang), ts_query_pattern_count(q), ts_query_capture_count(q));
        ts_query_delete(q);
    }
    return failed ? 1 : 0;
}
""", encoding="utf-8")
verify_bin = TMP_DIR / "verify"
subprocess.run([
    "clang", "-arch", "arm64", "-mmacosx-version-min=13.0",
    f"-I{CUR_DIR / 'include'}",
    str(verify_c), str(out_lib), "-lc++",
    "-o", str(verify_bin),
], check=True)
subprocess.run([str(verify_bin)], check=True)

# 6. Verify deployment target 13.0
otool_out = subprocess.check_output(["otool", "-l", str(out_lib)], text=True)
assert "minos 13.0" in otool_out, "Missing minos 13.0 in libtree-sitter-pack.a"

print(f"\nSUCCESS: {out_lib} ({out_lib.stat().st_size / (1024 * 1024):.2f} MiB)")
shutil.rmtree(TMP_DIR)
PY
