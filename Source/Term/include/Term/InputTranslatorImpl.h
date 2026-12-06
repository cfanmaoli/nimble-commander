// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <span>
#include <Cocoa/Cocoa.h>
#include <ghostty/vt.h>
#include "InputTranslator.h"

namespace nc::term {

class InputTranslatorImpl : public InputTranslator
{
public:
    InputTranslatorImpl();
    InputTranslatorImpl(const InputTranslatorImpl &) = delete;
    InputTranslatorImpl &operator=(const InputTranslatorImpl &) = delete;
    ~InputTranslatorImpl() override;

    void SetOuput(Output _output) override;
    void AttachToTerminal(Terminal *_terminal) override;
    void ProcessKeyDown(NSEvent *_event) override;
    void ProcessKeyUp(NSEvent *_event) override;
    void ProcessTextInput(NSString *_str) override;
    void ProcessMouseEvent(MouseEvent _event) override;
    void ProcessPixelMouseEvent(PixelMouseEvent _event) override;
    void ProcessPaste(std::string_view _utf8) override;
    void ProcessFocus(bool _focused) override;
    void ProcessAlternateScroll(int _delta_lines) override;
    void SetApplicationCursorKeys(bool _enabled) override;
    void SetBracketedPaste(bool _bracketed) override;
    void SetMouseReportingMode(MouseReportingMode _mode) override;

private:
    void ProcessKeyEvent(NSEvent *_event, GhosttyKeyAction _action);
    void Emit(std::string_view _bytes);

    Output m_Output;
    Terminal *m_Terminal = nullptr;
    GhosttyKeyEncoder m_KeyEncoder = nullptr;
    GhosttyMouseEncoder m_MouseEncoder = nullptr;
    bool m_ApplicationCursorKeys = false;
    bool m_BracketedPaste = false;
    MouseReportingMode m_ReportingMode = MouseReportingMode::Normal;
};

} // namespace nc::term
