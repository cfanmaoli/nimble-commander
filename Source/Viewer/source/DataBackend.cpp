// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "DataBackend.h"
#include <Utility/Encodings.h>
#include <Utility/PathManip.h>

namespace nc::viewer {

DataBackend::DataBackend(std::shared_ptr<nc::vfs::FileWindow> _fw, utility::Encoding _encoding)
    : m_FileWindow(std::move(_fw)), m_Encoding(_encoding)
{
    assert(utility::IsValidEncoding(_encoding));
    DecodeBuffer();
}

void DataBackend::DecodeBuffer()
{
    assert(utility::BytesForCodeUnit(m_Encoding) <= 2); // TODO: support for UTF-32 in the future
    const size_t win_size = m_FileWindow->WindowSize();
    auto decoded = std::make_shared<DecodedBuffer>();
    decoded->chars = std::make_unique<UniChar[]>(win_size);
    decoded->byte_indices = std::make_unique<uint32_t[]>(win_size + 1);
    decoded->bytes_length = win_size;
    const bool odd = (utility::BytesForCodeUnit(m_Encoding) == 2) && ((m_FileWindow->WindowPos() & 1) == 1);
    utility::InterpretAsUnichar(m_Encoding,
                                reinterpret_cast<const unsigned char *>(m_FileWindow->Window()) + (odd ? 1 : 0),
                                win_size - (odd ? 1 : 0),
                                decoded->chars.get(),
                                decoded->byte_indices.get(),
                                &decoded->size);
    decoded->byte_indices[decoded->size] = static_cast<uint32_t>(win_size);
    m_Decoded = std::move(decoded);
}

utility::Encoding DataBackend::Encoding() const
{
    return m_Encoding;
}

void DataBackend::SetEncoding(utility::Encoding _encoding)
{
    if( _encoding != m_Encoding ) {
        assert(utility::IsValidEncoding(_encoding));
        m_Encoding = _encoding;
        DecodeBuffer();
    }
}

std::expected<void, Error> DataBackend::MoveWindowSync(uint64_t _pos)
{
    if( _pos == m_FileWindow->WindowPos() )
        return {}; // nothing to do

    if( const std::expected<void, Error> ret = m_FileWindow->MoveWindow(_pos); !ret )
        return ret;

    DecodeBuffer();
    return {};
}

std::expected<DataBackend::PreparedWindow, Error>
DataBackend::PrepareWindow(const VFSFilePtr &_file, size_t _window_size, uint64_t _pos, utility::Encoding _encoding)
{
    assert(utility::IsValidEncoding(_encoding));
    auto raw = nc::vfs::FileWindow::PrepareWindowBuffer(_file, _window_size, static_cast<size_t>(_pos));
    if( !raw )
        return std::unexpected(raw.error());

    PreparedWindow prepared;
    prepared.encoding = _encoding;
    prepared.decoded = std::make_shared<DecodedBuffer>();
    prepared.decoded->chars = std::make_unique<UniChar[]>(raw->size);
    prepared.decoded->byte_indices = std::make_unique<uint32_t[]>(raw->size + 1);
    prepared.decoded->bytes_length = raw->size;

    assert(utility::BytesForCodeUnit(_encoding) <= 2); // TODO: support for UTF-32 in the future
    const bool odd = (utility::BytesForCodeUnit(_encoding) == 2) && ((raw->pos & 1) == 1);
    utility::InterpretAsUnichar(_encoding,
                                raw->data.get() + (odd ? 1 : 0),
                                raw->size - (odd ? 1 : 0),
                                prepared.decoded->chars.get(),
                                prepared.decoded->byte_indices.get(),
                                &prepared.decoded->size);
    prepared.decoded->byte_indices[prepared.decoded->size] = static_cast<uint32_t>(raw->size);
    prepared.raw = std::move(*raw);
    return prepared;
}

std::expected<DataBackend::PreparedWindow, Error> DataBackend::PrepareWindow(uint64_t _pos,
                                                                             utility::Encoding _encoding) const
{
    return PrepareWindow(m_FileWindow->File(), m_FileWindow->WindowSize(), _pos, _encoding);
}

bool DataBackend::CommitPreparedWindow(PreparedWindow &&_prepared) noexcept
{
    if( _prepared.encoding != m_Encoding || _prepared.raw.data == nullptr || !_prepared.decoded ||
        _prepared.raw.size != m_FileWindow->WindowSize() )
        return false;
    m_FileWindow->CommitPreparedWindow(std::move(_prepared.raw));
    m_Decoded = std::move(_prepared.decoded);
    return true;
}

std::filesystem::path DataBackend::FileName() const
{
    if( !m_FileWindow->File() ) {
        return {};
    }
    const char *path = m_FileWindow->File()->Path();
    if( path == nullptr ) {
        return {};
    }

    return utility::PathManip::Filename(path);
}

} // namespace nc::viewer
