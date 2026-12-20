# Implementation Notes - Syntax Highlighting
*This brief document explains the design and implementation details of how syntax highlighting works in NC Fork's built-in viewer.*

## Engine & Semantic Styles

NC Fork uses [Tree-sitter](https://tree-sitter.github.io/tree-sitter/) (`3rd_Party/tree-sitter/`, statically linked with 25 bundled language grammars) inside an isolated XPC service (`Highlighter.xpc`).

Tree-sitter query captures (e.g. `keyword.return`, `function.call`, `string.escape`, `diff.plus`) are mapped in [`Style.h`](../Source/Viewer/include/Viewer/Highlighting/Style.h) onto **18 semantic style slots**:

| Slot | Token | Theme Key / Fallback |
|---:|---|---|
| 0 | `Default` | `viewerTextColor` |
| 1 | `Comment` | `viewerTextSyntaxCommentColor` |
| 2 | `Preprocessor` | `viewerTextSyntaxPreprocessorColor` |
| 3 | `Keyword` | `viewerTextSyntaxKeywordColor` |
| 4 | `Operator` | `viewerTextSyntaxOperatorColor` |
| 5 | `Identifier` | `viewerTextSyntaxIdentifierColor` |
| 6 | `Number` | `viewerTextSyntaxNumberColor` |
| 7 | `String` | `viewerTextSyntaxStringColor` |
| 8 | `Type` | `viewerTextSyntaxTypeColor` (falls back to `Preprocessor`) |
| 9 | `Function` | `viewerTextSyntaxFunctionColor` (falls back to `Keyword`) |
| 10 | `Property` | `viewerTextSyntaxPropertyColor` (falls back to `Identifier`) |
| 11 | `Constant` | `viewerTextSyntaxConstantColor` (falls back to `Number`) |
| 12 | `Escape` | `viewerTextSyntaxEscapeColor` (falls back to `Preprocessor`) |
| 13 | `Punctuation` | `viewerTextSyntaxPunctuationColor` (falls back to `Operator`) |
| 14 | `Tag` | `viewerTextSyntaxTagColor` (falls back to `Keyword`) |
| 15 | `Attribute` | `viewerTextSyntaxAttributeColor` (falls back to `Type`) |
| 16 | `DiffAdd` | `viewerTextSyntaxDiffAddColor` |
| 17 | `DiffDelete` | `viewerTextSyntaxDiffDeleteColor` |

Themes without the newer 10 extended keys automatically fall back to the original 8 base colors, preserving compatibility with legacy user themes.

## Language Registry & Settings Files

Language mappings live in `Source/NimbleCommander/NimbleCommander/Resources/SyntaxHighlighting/`:
- `Main.json` maps language names to filename glob masks (matched via `FileMask` / `nc-ripgrep`) and settings filenames.
- Each `<lang>.json` file specifies the Tree-sitter grammar identifier (`"grammar"` / `"lexer"`), optional overrides, and optional regex fallback rules.
- Users can override bundled files by placing matching JSON files in `~/Library/Application Support/NC Fork/SyntaxHighlighting/`.

## XPC Isolation (`Highlighter.xpc`)

Because parsing untrusted files can trigger heavy allocations or parser edge cases, highlighting runs out-of-process in `Highlighter.xpc` (`Source/Viewer/source/Highlighting/Service.cpp` + `Highlighter.cpp`):

- **Input guardrails**: Inputs larger than `2 MiB` are skipped; Tree-sitter parses enforce a `250 ms` timeout (`ts_parser_set_timeout_micros`).
- **Wire encoding**: Output styles (1 byte per UTF-8 code unit) are RLE-compressed over XPC and validated on decode in `Client.cpp`.
- **Responsiveness**: The viewer waits briefly on initial open to avoid flicker and otherwise updates asynchronously without blocking UI interaction.

## Adding a New Language

1. Add the grammar repository and query file to `3rd_Party/tree-sitter/bootstrap.sh` and rebuild `libtree-sitter-pack.a`.
2. Register the grammar in `Source/Viewer/source/Highlighting/Highlighter.cpp`.
3. Add a `<lang>.json` descriptor and register its file masks in `Source/NimbleCommander/NimbleCommander/Resources/SyntaxHighlighting/Main.json`.
4. Add a regression test in `Source/Viewer/tests/` verifying representative token highlights.
