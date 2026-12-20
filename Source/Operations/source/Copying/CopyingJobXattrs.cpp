// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "CopyingJobInternal.h"
#include <Base/StackAllocator.h>
#include <cerrno>
#include <sys/xattr.h>

namespace nc::ops {

void CopyingJob::EraseXattrsFromNativeFD(int _fd_in) const
{
    auto *xnames = reinterpret_cast<char *>(m_Buffers[0].get());
    std::vector<char> dynamic_names;
    ssize_t xnamesizes = flistxattr(_fd_in, xnames, m_BufferSize, 0);
    if( xnamesizes < 0 && errno == ERANGE ) {
        const ssize_t needed = flistxattr(_fd_in, nullptr, 0, 0);
        if( needed > 0 ) {
            dynamic_names.resize(static_cast<size_t>(needed));
            xnames = dynamic_names.data();
            xnamesizes = flistxattr(_fd_in, xnames, dynamic_names.size(), 0);
        }
    }
    if( xnamesizes <= 0 )
        return;
    for( auto *s = xnames, *e = xnames + xnamesizes; s < e; s += std::string_view{s}.length() + 1 )
        fremovexattr(_fd_in, s, 0);
}

void CopyingJob::CopyXattrsFromNativeFDToNativeFD(int _fd_from, int _fd_to) const
{
    auto *xnames = reinterpret_cast<char *>(m_Buffers[0].get());
    std::vector<char> dynamic_names;
    ssize_t xnamesizes = flistxattr(_fd_from, xnames, m_BufferSize, 0);
    if( xnamesizes < 0 && errno == ERANGE ) {
        const ssize_t needed = flistxattr(_fd_from, nullptr, 0, 0);
        if( needed > 0 ) {
            dynamic_names.resize(static_cast<size_t>(needed));
            xnames = dynamic_names.data();
            xnamesizes = flistxattr(_fd_from, xnames, dynamic_names.size(), 0);
        }
    }
    if( xnamesizes <= 0 )
        return;

    auto *xdata = m_Buffers[1].get();
    std::vector<uint8_t> dynamic_value;
    for( auto *s = xnames, *e = xnames + xnamesizes; s < e; s += std::string_view{s}.length() + 1 ) {
        ssize_t xattrsize = fgetxattr(_fd_from, s, xdata, m_BufferSize, 0, 0);
        if( xattrsize >= 0 ) {
            fsetxattr(_fd_to, s, xdata, static_cast<size_t>(xattrsize), 0, 0);
        }
        else if( errno == ERANGE ) {
            const ssize_t needed = fgetxattr(_fd_from, s, nullptr, 0, 0, 0);
            if( needed > 0 ) {
                dynamic_value.resize(static_cast<size_t>(needed));
                xattrsize = fgetxattr(_fd_from, s, dynamic_value.data(), dynamic_value.size(), 0, 0);
                if( xattrsize >= 0 )
                    fsetxattr(_fd_to, s, dynamic_value.data(), static_cast<size_t>(xattrsize), 0, 0);
            }
        }
    }
}

void CopyingJob::CopyXattrsFromVFSFileToNativeFD(VFSFile &_source, int _fd_to) const
{
    auto *buf = m_Buffers[0].get();
    const size_t buf_sz = m_BufferSize;
    std::vector<uint8_t> dynamic_buf;
    _source.XAttrIterateNames([&](const std::string_view _name) {
        std::expected<size_t, Error> res = _source.XAttrGet(_name, buf, buf_sz);
        const void *src_ptr = buf;
        if( !res && res.error() == Error{Error::POSIX, ERANGE} ) {
            if( const auto needed = _source.XAttrGet(_name, nullptr, 0); needed && *needed > 0 ) {
                dynamic_buf.resize(*needed);
                res = _source.XAttrGet(_name, dynamic_buf.data(), dynamic_buf.size());
                src_ptr = dynamic_buf.data();
            }
        }
        if( res ) {
            StackAllocator alloc;
            const std::pmr::string name(_name, &alloc);
            fsetxattr(_fd_to, name.c_str(), src_ptr, *res, 0, 0);
        }
        return true;
    });
}

void CopyingJob::CopyXattrsFromVFSFileToPath(VFSFile &_file, const char *_fn_to) const
{
    auto *buf = m_Buffers[0].get();
    const size_t buf_sz = m_BufferSize;
    std::vector<uint8_t> dynamic_buf;
    _file.XAttrIterateNames([&](const std::string_view _name) {
        std::expected<size_t, Error> res = _file.XAttrGet(_name, buf, buf_sz);
        const void *src_ptr = buf;
        if( !res && res.error() == Error{Error::POSIX, ERANGE} ) {
            if( const auto needed = _file.XAttrGet(_name, nullptr, 0); needed && *needed > 0 ) {
                dynamic_buf.resize(*needed);
                res = _file.XAttrGet(_name, dynamic_buf.data(), dynamic_buf.size());
                src_ptr = dynamic_buf.data();
            }
        }
        if( res ) {
            StackAllocator alloc;
            const std::pmr::string name(_name, &alloc);
            setxattr(_fn_to, name.c_str(), src_ptr, *res, 0, XATTR_NOFOLLOW);
        }
        return true;
    });
}

} // namespace nc::ops
