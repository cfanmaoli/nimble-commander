// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Session.h"
#include "Errors.h"

namespace nc::vfs::sftp {

Session::~Session() = default;

size_t Session::PreferredIOSize() const noexcept
{
    return 0;
}

std::expected<void, Error> Session::RenameReplacing([[maybe_unused]] std::string_view _old_path,
                                                    [[maybe_unused]] std::string_view _new_path)
{
    return std::unexpected(Error{ErrorDomain, Errors::fx_op_unsupported});
}

std::vector<SymlinkResolution> Session::ResolveSymlinks(std::span<const std::string> _paths)
{
    std::vector<SymlinkResolution> results(_paths.size());
    for( size_t i = 0; i < _paths.size(); ++i ) {
        if( IsCancelled() || !Alive() )
            break;
        if( auto target = ReadLink(_paths[i]) )
            results[i].target = std::move(*target);
        if( IsCancelled() || !Alive() )
            break;
        if( auto attrs = Stat(_paths[i], true) )
            results[i].target_attrs = *attrs;
    }
    return results;
}

void Session::SetCancelChecker(const VFSCancelChecker *_checker) noexcept
{
    m_CancelChecker = _checker;
}

bool Session::IsCancelled() const
{
    return m_CancelChecker != nullptr && *m_CancelChecker && (*m_CancelChecker)();
}

CancelScope::CancelScope(Session &_session, const VFSCancelChecker &_checker) noexcept : m_Session(_session)
{
    m_Session.SetCancelChecker(&_checker);
}

CancelScope::~CancelScope()
{
    m_Session.SetCancelChecker(nullptr);
}

} // namespace nc::vfs::sftp
