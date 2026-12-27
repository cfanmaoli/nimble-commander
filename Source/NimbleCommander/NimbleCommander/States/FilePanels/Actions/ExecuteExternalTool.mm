// Copyright (C) 2018-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ExecuteExternalTool.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include "../MainWindowFilePanelState.h"
#include <NimbleCommander/States/MainWindowController.h>
#include <NimbleCommander/Core/AnyHolder.h>
#include <NimbleCommander/Core/Alert.h>
#include <Panel/ExternalTools.h>
#include "../ExternalToolParameterValueSheetController.h"
#include <Utility/ObjCpp.h>
#include <Base/debug.h>
#include <Base/dispatch_cpp.h>

namespace nc::panel::actions {

struct ExecuteExternalTool::Payload {
    Payload(const ExternalTool &_tool, const ExternalToolExecution::Context &_ctx, MainWindowFilePanelState *_target);
    ExternalTool tool;
    ExternalToolExecution exec;
    MainWindowFilePanelState *target;
};

ExecuteExternalTool::Payload::Payload(const ExternalTool &_tool,
                                      const ExternalToolExecution::Context &_ctx,
                                      MainWindowFilePanelState *_target)
    : tool(_tool), exec(_ctx, tool), target(_target)
{
}

ExecuteExternalTool::ExecuteExternalTool(nc::utility::TemporaryFileStorage &_temp_storage)
    : m_TempFileStorage{_temp_storage}
{
}

void ExecuteExternalTool::Perform(MainWindowFilePanelState *_target, id _sender) const
{
    if( [_sender respondsToSelector:@selector(representedObject)] ) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wstrict-selector-match"
        const id rep_obj = [_sender representedObject];
#pragma clang diagnostic pop
        if( const auto any_holder = objc_cast<AnyHolder>(rep_obj) )
            if( auto tool = std::any_cast<std::shared_ptr<const ExternalTool>>(&any_holder.any) )
                if( tool->get() )
                    Execute(*tool->get(), _target);
    }
}

void ExecuteExternalTool::Execute(const ExternalTool &_tool, MainWindowFilePanelState *_target) const
{
    dispatch_assert_main_queue();

    // do nothing for invalid tools
    if( _tool.m_ExecutablePath.empty() )
        return;

    ExternalToolExecution::Context ctx;
    ctx.left_data = &_target.leftPanelController.data;
    ctx.left_cursor_pos = _target.leftPanelController.view.curpos;
    ctx.right_data = &_target.rightPanelController.data;
    ctx.right_cursor_pos = _target.rightPanelController.view.curpos;
    ctx.focus = _target.activePanelController == _target.leftPanelController ? ExternalToolExecution::PanelFocus::left
                                                                             : ExternalToolExecution::PanelFocus::right;
    ctx.temp_storage = &m_TempFileStorage;
    const auto payload = std::make_shared<Payload>(_tool, ctx, _target);

    if( payload->exec.RequiresUserInput() ) {
        const auto prompts = payload->exec.UserInputPrompts();

        const auto sheet = [[ExternalToolParameterValueSheetController alloc]
            initWithValueNames:std::vector<std::string>{prompts.begin(), prompts.end()}
                      toolName:_tool.m_Title];
        [sheet beginSheetForWindow:_target.window
                 completionHandler:^(NSModalResponse returnCode) {
                   if( returnCode == NSModalResponseOK ) {
                       payload->exec.CommitUserInput(sheet.values);
                       RunExtTool(payload);
                   }
                 }];
    }
    else {
        RunExtTool(payload);
    }
}

void ExecuteExternalTool::RunExtTool(std::shared_ptr<Payload> _payload)
{
    assert(_payload);
    dispatch_assert_main_queue();

    const auto startup_mode = _payload->exec.DeduceStartupMode();
    if( startup_mode == ExternalTool::StartupMode::RunInTerminal ) {
        // TODO: error handling
        if( base::AmISandboxed() )
            return;
        const auto path = _payload->exec.ExecutablePath();
        const auto args = _payload->exec.BuildArguments();
        [_payload->target requestTerminalExecutionWithFullPath:path andArguments:args];
    }
    else if( startup_mode == ExternalTool::StartupMode::RunDeatached ) {
        // Build arguments synchronously on the main thread while panel models are valid, and pass
        // only value-copied data to the background queue (never data::Model* or NSView*).
        ExternalTool tool = _payload->tool;
        std::vector<std::string> args = _payload->exec.BuildArguments();
        dispatch_to_background([tool = std::move(tool), args = std::move(args)]() mutable {
            const std::expected<pid_t, std::string> result =
                ExternalToolExecution::StartDetached(tool, std::move(args));
            if( !result.has_value() ) {
                const std::string title = tool.m_Title;
                const std::string &err = result.error();
                dispatch_to_main_queue([title, err] {
                    NCAlert *const alert = [[NCAlert alloc] init];
                    alert.alertStyle = NSAlertStyleWarning;
                    alert.messageText = [NSString
                        localizedStringWithFormat:NSLocalizedString(
                                                      @"Unable to run the external tool \"%s\"",
                                                      "Message text alerting the inability to run an external tool"),
                                                  title.c_str()];
                    alert.informativeText = [NSString stringWithUTF8String:err.c_str()];
                    [alert runModal];
                });
            }
        });
    }
}

} // namespace nc::panel::actions
