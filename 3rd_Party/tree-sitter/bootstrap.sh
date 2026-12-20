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

TS_REPO = "https://github.com/tree-sitter/tree-sitter.git"
TS_COMMIT = "a1e07467b9bcfffe154936c496450ef0f7c0e80a"  # v0.27.3

# Slim Core Pack (25 high-frequency languages, pure C99/C++17 scanners, pinned to commit SHAs or release assets).
# Tuple: (key, c_symbol, source, subdir, query_relpath, inherit_keys)
#   source is either (git_repo_url, commit_sha) or a release asset tarball URL verified via URL_SHA256.
GRAMMARS = [
    ("c",          "c",          ("https://github.com/tree-sitter/tree-sitter-c.git", "b780e47fc780ddc8da13afa35a3f4ed5c157823d"),                         "",                     "queries/highlights.scm", ()),
    ("cpp",        "cpp",        ("https://github.com/tree-sitter/tree-sitter-cpp.git", "f41e1a044c8a84ea9fa8577fdd2eab92ec96de02"),                       "",                     "queries/highlights.scm", ("c",)),
    ("swift",      "swift",      "https://github.com/alex-pinkus/tree-sitter-swift/releases/download/0.7.3/tree-sitter-swift.tar.gz",                       "",                     "queries/highlights.scm", ()),
    ("rust",       "rust",       ("https://github.com/tree-sitter/tree-sitter-rust.git", "77a3747266f4d621d0757825e6b11edcbf991ca5"),                      "",                     "queries/highlights.scm", ()),
    ("python",     "python",     ("https://github.com/tree-sitter/tree-sitter-python.git", "293fdc02038ee2bf0e2e206711b69c90ac0d413f"),                    "",                     "queries/highlights.scm", ()),
    ("javascript", "javascript", ("https://github.com/tree-sitter/tree-sitter-javascript.git", "44c892e0be055ac465d5eeddae6d3e194424e7de"),                "",                     "queries/highlights.scm", ()),
    ("typescript", "typescript", ("https://github.com/tree-sitter/tree-sitter-typescript.git", "f975a621f4e7f532fe322e13c4f79495e0a7b2e7"),                "typescript",           "queries/highlights.scm", ("javascript",)),
    ("tsx",        "tsx",        ("https://github.com/tree-sitter/tree-sitter-typescript.git", "f975a621f4e7f532fe322e13c4f79495e0a7b2e7"),                "tsx",                  "queries/highlights.scm", ("javascript", "typescript")),
    ("go",         "go",         ("https://github.com/tree-sitter/tree-sitter-go.git", "1547678a9da59885853f5f5cc8a99cc203fa2e2c"),                        "",                     "queries/highlights.scm", ()),
    ("java",       "java",       ("https://github.com/tree-sitter/tree-sitter-java.git", "94703d5a6bed02b98e438d7cad1136c01a60ba2c"),                      "",                     "queries/highlights.scm", ()),
    ("json",       "json",       ("https://github.com/tree-sitter/tree-sitter-json.git", "ee35a6ebefcef0c5c416c0d1ccec7370cfca5a24"),                      "",                     "queries/highlights.scm", ()),
    ("yaml",       "yaml",       ("https://github.com/tree-sitter-grammars/tree-sitter-yaml.git", "7708026449bed86239b1cd5bce6e3c34dbca6415"),             "",                     "queries/highlights.scm", ()),
    ("toml",       "toml",       ("https://github.com/tree-sitter-grammars/tree-sitter-toml.git", "64b56832c2cffe41758f28e05c756a3a98d16f41"),             "",                     "queries/highlights.scm", ()),
    ("bash",       "bash",       ("https://github.com/tree-sitter/tree-sitter-bash.git", "a06c2e4415e9bc0346c6b86d401879ffb44058f7"),                      "",                     "queries/highlights.scm", ()),
    ("html",       "html",       ("https://github.com/tree-sitter/tree-sitter-html.git", "5a5ca8551a179998360b4a4ca2c0f366a35acc03"),                      "",                     "queries/highlights.scm", ()),
    ("css",        "css",        ("https://github.com/tree-sitter/tree-sitter-css.git", "dda5cfc5722c429eaba1c910ca32c2c0c5bb1a3f"),                       "",                     "queries/highlights.scm", ()),
    ("xml",        "xml",        ("https://github.com/tree-sitter-grammars/tree-sitter-xml.git", "4b64dd3a03ec002258d6268d712fd93716d6ab57"),              "xml",                  "queries/xml/highlights.scm", ()),
    ("markdown",   "markdown",   ("https://github.com/tree-sitter-grammars/tree-sitter-markdown.git", "41ff24a6c775492c543b09228aeb98d1cd2b3a0f"),         "tree-sitter-markdown", "tree-sitter-markdown/queries/highlights.scm", ()),
    ("diff",       "diff",       ("https://github.com/tree-sitter-grammars/tree-sitter-diff.git", "ada384ac7bfc1307f32de474620120add29998fb"),             "",                     "queries/highlights.scm", ()),
    ("lua",        "lua",        ("https://github.com/tree-sitter-grammars/tree-sitter-lua.git", "10fe0054734eec83049514ea2e718b2a56acd0c9"),              "",                     "queries/highlights.scm", ()),
    ("make",       "make",       ("https://github.com/tree-sitter-grammars/tree-sitter-make.git", "5e9e8f8ff3387b0edcaa90f46ddf3629f4cfeb1d"),             "",                     "queries/highlights.scm", ()),
    ("cmake",      "cmake",      ("https://github.com/uyha/tree-sitter-cmake.git", "a3ec2b2144daf7132e7ee824d8cab9610523d10f"),                            "",                     "queries/highlights.scm", ()),
    ("dockerfile", "dockerfile", ("https://github.com/camdencheek/tree-sitter-dockerfile.git", "868e44ce378deb68aac902a9db68ff82d2299dd0"),                "",                     "queries/highlights.scm", ()),
    ("ini",        "ini",        ("https://github.com/justinmk/tree-sitter-ini.git", "f0285fe577ad298ad79f8633e643ad60646e3027"),                          "",                     "queries/highlights.scm", ()),
    ("zig",        "zig",        ("https://github.com/tree-sitter-grammars/tree-sitter-zig.git", "b670c8df85a1568f498aa5c8cae42f51a90473c0"),              "",                     "queries/highlights.scm", ()),
]

COMMON_CFLAGS = [
    "-Os",
    "-arch", "arm64",
    "-mmacosx-version-min=14.0",
    f"-ffile-prefix-map={TMP_DIR}=/nc-build",
    "-fPIC",
    "-w",
]

source_cache: dict = {}

URL_SHA256 = {
    "https://github.com/alex-pinkus/tree-sitter-swift/releases/download/0.7.3/tree-sitter-swift.tar.gz": "c595b41459b0816f246ec27f60e08392ff453135e12ef47a1852ed37fe6705fe",
}

def safe_extract_tar(tf: tarfile.TarFile, dest: Path) -> None:
    if hasattr(tarfile, "data_filter"):
        tf.extractall(dest, filter="data")
        return
    dest_resolved = dest.resolve()
    for member in tf.getmembers():
        if member.isdev() or member.isfifo():
            raise RuntimeError(f"Refusing special tar member: {member.name}")
        target = (dest_resolved / member.name).resolve()
        if not str(target).startswith(str(dest_resolved) + os.sep) and target != dest_resolved:
            raise RuntimeError(f"Tar path traversal blocked: {member.name}")
        if member.issym() or member.islnk():
            link_target = (target.parent / member.linkname).resolve() if member.issym() else (dest_resolved / member.linkname).resolve()
            if not str(link_target).startswith(str(dest_resolved) + os.sep) and link_target != dest_resolved:
                raise RuntimeError(f"Tar link escape blocked: {member.name} -> {member.linkname}")
    tf.extractall(dest)

def fetch_source(source, name: str) -> Path:
    dest = TMP_DIR / "src" / name
    dest.mkdir(parents=True, exist_ok=True)
    if isinstance(source, tuple):
        repo_url, commit_sha = source
        subprocess.run(["git", "init", "-q"], cwd=dest, check=True)
        subprocess.run(["git", "remote", "add", "origin", repo_url], cwd=dest, check=True)
        subprocess.run(["git", "fetch", "-q", "--depth", "1", "origin", commit_sha], cwd=dest, check=True)
        subprocess.run(["git", "checkout", "-q", "--detach", "FETCH_HEAD"], cwd=dest, check=True)
        head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=dest, text=True).strip()
        if head != commit_sha:
            raise RuntimeError(f"Commit mismatch for {repo_url}: expected {commit_sha}, got {head}")
        return dest
    url = source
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
        safe_extract_tar(tf, dest)
    # If extracted into a single top-level directory, step into it.
    kids = [p for p in dest.iterdir() if not p.name.startswith(".")]
    if len(kids) == 1 and kids[0].is_dir():
        return kids[0]
    return dest

# Fetch all unique sources in parallel
ts_source = (TS_REPO, TS_COMMIT)
unique_sources: dict[str, object] = {"tree-sitter": ts_source}
for key, _, source, _, _, _ in GRAMMARS:
    if source not in unique_sources.values():
        unique_sources[key] = source

print(f"Fetching {len(unique_sources)} pinned sources...")
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    futs = {ex.submit(fetch_source, src, name): (name, src) for name, src in unique_sources.items()}
    for fut in concurrent.futures.as_completed(futs):
        name, src = futs[fut]
        source_cache[src] = fut.result()

ts_root = source_cache[ts_source]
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
    key, c_sym, source, subdir, query_rel, _ = spec
    repo_dir = source_cache[source]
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
    "clang", "-arch", "arm64", "-mmacosx-version-min=14.0",
    f"-I{CUR_DIR / 'include'}",
    str(verify_c), str(out_lib), "-lc++",
    "-o", str(verify_bin),
], check=True)
subprocess.run([str(verify_bin)], check=True)

# 6. Verify deployment target 14.0
otool_out = subprocess.check_output(["otool", "-l", str(out_lib)], text=True)
assert "minos 14.0" in otool_out, "Missing minos 14.0 in libtree-sitter-pack.a"

print(f"\nSUCCESS: {out_lib} ({out_lib.stat().st_size / (1024 * 1024):.2f} MiB)")
shutil.rmtree(TMP_DIR)
PY
