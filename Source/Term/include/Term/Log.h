// Copyright (C) 2020-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Base/SpdlogFacade.h>
#include <cstddef>
#include <span>
#include <string>

namespace nc::term {

class Log : public base::SpdlogFacade<Log>
{
    static nc::base::SpdLogger m_Logger;
    friend SpdlogFacade;
};

std::string FormatRawInput(std::span<const std::byte> _input);

} // namespace nc::term
