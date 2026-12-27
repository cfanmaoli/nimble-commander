#!/usr/bin/env python3
"""Verify that every unit/integration test source under Source/ is wired into an Xcode UT/IT target."""

import argparse
from pathlib import Path
import posixpath
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
SOURCE_DIR = ROOT / "Source"
TEST_RE = re.compile(r"(?:^|/)[Tt]ests/.+(?:_UT|_IT|_Tests|_UnitTests|_IntegrationTests)\.(?:cpp|m|mm|swift)$")
PBX_ID = r"[0-9A-Fa-f]{24}"
PBX_OBJ = re.compile(
    rf"^\t\t({PBX_ID})[ \t]*=[ \t]*\{{(?:([^\n]*)\}};[ \t]*$|\n(.*?)^\t\t\}};[ \t]*$)",
    re.MULTILINE | re.DOTALL,
)
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.DOTALL)
LINE_COMMENT = re.compile(r"//[^\n]*")
INCLUDE = re.compile(r'^[ \t]*#[ \t]*include[ \t]+"([^"\n]+)"', re.MULTILINE)


def pbx_field(record: str, name: str) -> str:
    match = re.search(rf"\b{name}\s*=\s*([^;]+);", record)
    return match[1].strip().strip('"') if match else ""


def collect_local_includes(start_path: Path, visited: set[str]) -> None:
    queue = [start_path]
    while queue:
        current = queue.pop()
        norm = posixpath.normpath(current.relative_to(ROOT).as_posix())
        if norm in visited:
            continue
        visited.add(norm)
        if not current.is_file() or current.suffix not in {".cpp", ".cc", ".c", ".h", ".hpp", ".m", ".mm"}:
            continue
        text = current.read_text(encoding="utf-8", errors="ignore")
        text = BLOCK_COMMENT.sub("", text)
        text = LINE_COMMENT.sub("", text)
        for inc in INCLUDE.findall(text):
            candidate = Path(posixpath.normpath((current.parent / inc).as_posix()))
            if candidate.is_file():
                try:
                    cand_norm = posixpath.normpath(candidate.relative_to(ROOT).as_posix())
                except ValueError:
                    continue
                if cand_norm not in visited:
                    queue.append(candidate)


def parse_pbxproj_compiled_tests(pbx_path: Path) -> set[str]:
    mod_dir = pbx_path.parents[1]
    text = BLOCK_COMMENT.sub("", pbx_path.read_text(encoding="utf-8"))
    objects = {key: single or multi for key, single, multi in PBX_OBJ.findall(text)}
    kinds = {key: pbx_field(rec, "isa") for key, rec in objects.items()}

    def refs(key: str, field: str) -> list[str]:
        return re.findall(PBX_ID, pbx_field(objects[key], field))

    groups = {
        child: key
        for key, kind in kinds.items()
        if kind == "PBXGroup"
        for child in refs(key, "children")
    }

    def source_path(key: str, seen: set[str] | None = None) -> Path | None:
        if seen is None:
            seen = set()
        if key in seen or key not in objects:
            return None
        seen.add(key)
        rec = objects[key]
        tree = pbx_field(rec, "sourceTree")
        path = pbx_field(rec, "path")
        if tree == "SOURCE_ROOT":
            return mod_dir / path
        if tree == "<group>":
            parent = source_path(groups[key], seen) if key in groups else mod_dir
            if parent is None:
                return None
            return (parent / path) if path else parent
        return None

    compiled: set[str] = set()
    targets = [
        target
        for key, kind in kinds.items()
        if kind == "PBXProject"
        for target in refs(key, "targets")
        if kinds.get(target) == "PBXNativeTarget" and pbx_field(objects[target], "name").endswith(("UT", "IT"))
    ]
    for target in targets:
        for phase in refs(target, "buildPhases"):
            if kinds.get(phase) != "PBXSourcesBuildPhase":
                continue
            for build_file in refs(phase, "files"):
                if build_file not in objects:
                    continue
                file_ref = pbx_field(objects[build_file], "fileRef")
                resolved = source_path(file_ref)
                if resolved is None:
                    continue
                abs_path = Path(posixpath.normpath(resolved.as_posix()))
                try:
                    _ = abs_path.relative_to(ROOT)
                except ValueError:
                    continue
                collect_local_includes(abs_path, compiled)
    return compiled


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verbose", action="store_true", help="print per-module registration counts")
    args = parser.parse_args()

    all_tests = sorted(
        p.relative_to(ROOT).as_posix()
        for p in SOURCE_DIR.rglob("*")
        if p.is_file() and TEST_RE.search(p.relative_to(ROOT).as_posix())
    )
    projects = sorted(SOURCE_DIR.glob("*/*.xcodeproj/project.pbxproj"))

    compiled_all: set[str] = set()
    per_project: list[tuple[str, int]] = []
    for pbx in projects:
        proj_compiled = parse_pbxproj_compiled_tests(pbx)
        compiled_all.update(proj_compiled)
        proj_tests = sum(1 for t in all_tests if t in proj_compiled and t.startswith(pbx.parents[1].relative_to(ROOT).as_posix() + "/"))
        per_project.append((pbx.parents[1].name, proj_tests))

    if args.verbose:
        for mod_name, count in per_project:
            print(f"  {mod_name}: {count} test file(s)")

    unregistered = [t for t in all_tests if t not in compiled_all]
    if unregistered:
        print("Unregistered test file(s) not compiled by any Xcode UT/IT target:", file=sys.stderr)
        for path in unregistered:
            print(f"  - {path}", file=sys.stderr)
        return 1

    print(f"Test registration check passed: {len(all_tests)} test file(s) registered across {len(projects)} Xcode projects.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
