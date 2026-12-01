// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "ArchiveMutation.h"
#include <Base/Error.h>
#include <VFS/VFSDeclarations.h>
#include <VFS/VFSFile.h>
#include <cstdint>
#include <optional>

namespace nc::vfs::arc {

// Attempts a zero-recompression ZIP rewrite: untouched, renamed, and metadata-modified entries
// have their raw compressed payload bytes streamed verbatim from _src_file to _out_file while only
// newly added/overwritten StagedFile entries are deflated.
//
// Returns:
//   - std::nullopt if the source ZIP uses features not handled by the fast path (e.g. encryption,
//     multi-disk archive, non-standard entry layout) and the caller should fall back to
//     RewriteArchiveWithLibarchive().
//   - std::expected<void, Error> with success or a hard I/O / cancellation error once writing begins.
[[nodiscard]] std::optional<std::expected<void, Error>> TryRewriteZipFast(VFSFile &_src_file,
                                                                          uint32_t _expected_entry_count,
                                                                          const ArchiveOverlay &_overlay,
                                                                          VFSFile &_out_file,
                                                                          const VFSCancelChecker &_cancel_checker = {});

} // namespace nc::vfs::arc
