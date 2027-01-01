// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/FileWindow.h>
#include <Utility/Encodings.h>
#include <MacTypes.h>
#include <functional>
#include <filesystem>

namespace nc::viewer {

/**
 * This class encapsulates working with file windows and decoding raw data into UniChars.
 * BigFileViewDataBackend has no ownership on FileWindow, it should be released by caller's code.
 */
class DataBackend
{
public:
    DataBackend(std::shared_ptr<nc::vfs::FileWindow> _fw, utility::Encoding _encoding);

    ////////////////////////////////////////////////////////////////////////////////////////////
    // settings
    [[nodiscard]] utility::Encoding Encoding() const;
    void SetEncoding(utility::Encoding _encoding);

    struct DecodedBuffer {
        std::unique_ptr<UniChar[]> chars;
        // Length is `size + 1` with byte_indices[size] == bytes_length so WorkingSet can share zero-copy.
        std::unique_ptr<uint32_t[]> byte_indices;
        size_t size = 0;
        size_t bytes_length = 0;
    };

    struct PreparedWindow {
        nc::vfs::FileWindow::PreparedWindow raw;
        std::shared_ptr<DecodedBuffer> decoded;
        utility::Encoding encoding = utility::Encoding::ENCODING_INVALID;
    };

    ////////////////////////////////////////////////////////////////////////////////////////////
    // operations
    std::expected<void, Error> MoveWindowSync(uint64_t _pos);
    [[nodiscard]] static std::expected<PreparedWindow, Error>
    PrepareWindow(const VFSFilePtr &_file, size_t _window_size, uint64_t _pos, utility::Encoding _encoding);
    [[nodiscard]] std::expected<PreparedWindow, Error> PrepareWindow(uint64_t _pos, utility::Encoding _encoding) const;
    bool CommitPreparedWindow(PreparedWindow &&_prepared) noexcept;

    ////////////////////////////////////////////////////////////////////////////////////////////
    // data access

    /**
     * Returns true if FileWindow is buffering whole file contents.
     * Thus no window movements is needed (and cannot be done).
     */
    [[nodiscard]] bool IsFullCoverage() const;

    /**
     * Whole file size.
     */
    [[nodiscard]] uint64_t FileSize() const;

    /**
     * Position of a file window (offset of it's first byte from the beginning of a file).
     */
    [[nodiscard]] uint64_t FilePos() const;

    [[nodiscard]] const void *Raw() const; // data of current file window

    /**
     * File window size. It will not change while this object lives
     */
    [[nodiscard]] uint64_t RawSize() const;

    [[nodiscard]] const UniChar *UniChars() const;              // decoded buffer
    [[nodiscard]] const uint32_t *UniCharToByteIndeces() const; // byte indeces within file window of decoded unichars
    [[nodiscard]] uint32_t UniCharsSize() const;                // decoded buffer size in unichars
    [[nodiscard]] std::shared_ptr<const DecodedBuffer> SharedDecodedBuffer() const noexcept;

    // Returns a filename component of the underlying VFS file's path
    [[nodiscard]] std::filesystem::path FileName() const;

private:
    void DecodeBuffer(); // called by internal update logic

    std::shared_ptr<nc::vfs::FileWindow> m_FileWindow;
    utility::Encoding m_Encoding;

    // Immutable shared decoded buffer replaced atomically on DecodeBuffer()/CommitPreparedWindow().
    std::shared_ptr<const DecodedBuffer> m_Decoded;
};

inline uint64_t DataBackend::FileSize() const
{
    return m_FileWindow->FileSize();
}

inline uint64_t DataBackend::FilePos() const
{
    return m_FileWindow->WindowPos();
}

inline const void *DataBackend::Raw() const
{
    return m_FileWindow->Window();
}

inline uint64_t DataBackend::RawSize() const
{
    return m_FileWindow->WindowSize();
}

inline const UniChar *DataBackend::UniChars() const
{
    return m_Decoded ? m_Decoded->chars.get() : nullptr;
}

inline const uint32_t *DataBackend::UniCharToByteIndeces() const
{
    return m_Decoded ? m_Decoded->byte_indices.get() : nullptr;
}

inline uint32_t DataBackend::UniCharsSize() const
{
    return m_Decoded ? static_cast<uint32_t>(m_Decoded->size) : 0;
}

inline std::shared_ptr<const DataBackend::DecodedBuffer> DataBackend::SharedDecodedBuffer() const noexcept
{
    return m_Decoded;
}

inline bool DataBackend::IsFullCoverage() const
{
    return m_FileWindow->FileSize() == m_FileWindow->WindowSize();
}

} // namespace nc::viewer
