// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "OSDetector.h"
#include "Session.h"

namespace nc::vfs::sftp {

static const auto g_Linux = "Linux";
static const auto g_MacOSX = "Darwin";
static const auto g_DragonFlyBSD = "DragonFly";
static const auto g_FreeBSD = "FreeBSD";
static const auto g_OpenBSD = "OpenBSD";
static const auto g_NetBSD = "NetBSD";

OSDetector::OSDetector(Session &_session) : m_Session(_session)
{
}

OSType OSDetector::Detect()
{
    return TryDetect().value_or(OSType::Unknown);
}

std::expected<OSType, Error> OSDetector::TryDetect()
{
    const std::expected<std::string, Error> output = m_Session.Execute("uname -s");
    if( !output )
        return std::unexpected(output.error());
    return FromUname(*output);
}

OSType OSDetector::FromUname(std::string_view _uname_output) noexcept
{
    // the last character is a newline
    const std::string_view name = _uname_output.substr(0, _uname_output.empty() ? 0 : _uname_output.size() - 1);
    if( name == g_Linux )
        return OSType::Linux;
    if( name == g_MacOSX )
        return OSType::MacOSX;
    if( name == g_DragonFlyBSD || name == g_FreeBSD || name == g_OpenBSD || name == g_NetBSD )
        return OSType::xBSD;
    return OSType::Unknown;
}

} // namespace nc::vfs::sftp
