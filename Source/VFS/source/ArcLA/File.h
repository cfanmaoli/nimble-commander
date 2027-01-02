// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "Host.h"
#include <cstdint>
#include <string>

namespace nc::vfs {
struct AppleDoubleEA;
}

namespace nc::vfs::arc {

class File final : public VFSFile
{
public:
    File(std::string_view _relative_path, const std::shared_ptr<ArchiveHost> &_host);
    ~File() override;

    std::expected<void, Error> Open(unsigned long _open_flags, const VFSCancelChecker &_cancel_checker) override;
    bool IsOpened() const override;
    std::expected<void, Error> Close() override;
    std::expected<size_t, Error> Read(void *_buf, size_t _size) override;
    std::expected<size_t, Error> ReadAt(off_t _pos, void *_buf, size_t _size) override;
    std::expected<size_t, Error> Write(const void *_buf, size_t _size) override;
    std::expected<uint64_t, Error> Seek(off_t _off, int _basis) override;
    ReadParadigm GetReadParadigm() const override;
    WriteParadigm GetWriteParadigm() const override;
    std::expected<uint64_t, Error> Pos() const override;
    std::expected<uint64_t, Error> Size() const override;
    bool Eof() const override;
    unsigned XAttrCount() const override;
    void XAttrIterateNames(const XAttrIterateNamesCallback &_handler) const override;
    std::expected<size_t, Error> XAttrGet(std::string_view _xattr_name, void *_buffer, size_t _buf_size) const override;

private:
    enum class Mode : uint8_t {
        None,
        ArchiveRead,
        DirectZipStore,
        DirectZipDeflate,
        DirectZipZstd,
        DirectTar,
        StagedRead,
        StagedWrite,
    };

    struct DirectZipState;

    void DiscardStagedWrite() noexcept;

    Mode m_Mode = Mode::None;
    std::unique_ptr<State> m_State;
    std::unique_ptr<DirectZipState> m_DirectZip;
    VFSFilePtr m_DirectTarBacking;
    uint64_t m_DirectTarOffset = 0;
    std::vector<AppleDoubleEA> m_EA;
    int m_StagingFD = -1;
    std::string m_StagingPath;
    uint16_t m_WriteMode = 0644;
    bool m_AllowOverwrite = true;
    ssize_t m_Position = 0;
    ssize_t m_Size = 0;
};

} // namespace nc::vfs::arc
