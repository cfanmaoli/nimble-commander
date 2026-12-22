// Copyright (C) 2014-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ExternalEditorState.h"
#include "../../../NimbleCommander/States/MainWindowController.h"
#include <Term/SingleTask.h>
#include <Term/Terminal.h>
#include <Term/View.h>
#include <Term/ScrollView.h>
#include <Term/InputTranslatorImpl.h>
#include "SettingsAdaptor.h"
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <atomic>

using namespace nc;
using namespace nc::term;

@implementation NCTermExternalEditorState {
    std::unique_ptr<SingleTask> m_Task;
    std::unique_ptr<InputTranslator> m_InputTranslator;
    NCTermScrollView *m_TermScrollView;
    std::filesystem::path m_BinaryPath;
    std::string m_Params;
    std::string m_FileTitle;
    NSLayoutConstraint *m_TopLayoutConstraint;
    std::string m_Title;
    std::atomic_bool m_PendingOutputRefresh;
}

- (id)initWithFrameAndParams:(NSRect)frameRect
                      binary:(const std::filesystem::path &)_binary_path
                      params:(const std::string &)_params
                   fileTitle:(const std::string &)_file_title
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_BinaryPath = _binary_path;
        m_Params = _params;
        m_FileTitle = _file_title;
        m_PendingOutputRefresh = false;

        m_TermScrollView = [[NCTermScrollView alloc] initWithFrame:self.bounds
                                                       attachToTop:true
                                                          settings:term::TerminalSettings()];
        m_TermScrollView.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:m_TermScrollView];
        const auto views = NSDictionaryOfVariableBindings(m_TermScrollView);
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(==0)-[m_TermScrollView]-(==0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(==0@250)-[m_TermScrollView]-(==0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];

        __weak NCTermExternalEditorState *weak_self = self;

        m_Task = std::make_unique<SingleTask>();

        m_InputTranslator = std::make_unique<InputTranslatorImpl>();
        m_InputTranslator->SetOuput([weak_self](std::span<const std::byte> _bytes) {
            if( NCTermExternalEditorState *const me = weak_self; me != nil && me->m_Task )
                me->m_Task->WriteChildInput(static_cast<const void *>(_bytes.data()), _bytes.size());
        });

        auto &terminal = m_TermScrollView.terminal;
        terminal.SetOnOutput([weak_self](std::span<const std::byte> _bytes) {
            if( NCTermExternalEditorState *const me = weak_self; me != nil && me->m_Task )
                me->m_Task->WriteChildInput(static_cast<const void *>(_bytes.data()), _bytes.size());
        });
        terminal.SetOnBell([] { dispatch_to_main_queue([] { NSBeep(); }); });
        terminal.SetOnTitleChanged([weak_self](const std::string &_title) {
            dispatch_to_main_queue([weak_self, _title] {
                if( NCTermExternalEditorState *const me = weak_self ) {
                    me->m_Title = _title;
                    [me updateTitle];
                }
            });
        });
        terminal.SetOnRenderHoldChanged([weak_self](bool _held) {
            if( !_held ) {
                NCTermExternalEditorState *const target = weak_self;
                if( target != nil && !target->m_PendingOutputRefresh.exchange(true, std::memory_order_acq_rel) ) {
                    dispatch_to_main_queue([weak_self] {
                        if( NCTermExternalEditorState *const me = weak_self ) {
                            me->m_PendingOutputRefresh.store(false, std::memory_order_release);
                            [me->m_TermScrollView.view.fpsDrawer invalidate];
                            [me->m_TermScrollView.view adjustSizes:false];
                        }
                    });
                }
            }
        });

        [m_TermScrollView.view AttachToInputTranslator:m_InputTranslator.get()];
        m_TermScrollView.onScreenResized = [weak_self](int _sx, int _sy) {
            if( NCTermExternalEditorState *const me = weak_self )
                me->m_Task->ResizeWindow(_sx, _sy);
        };

        m_Task->SetOnChildOutput([weak_self](const void *_d, size_t _sz) {
            if( NCTermExternalEditorState *const strongself = weak_self ) {
                auto &term = strongself->m_TermScrollView.terminal;
                term.Feed({static_cast<const std::byte *>(_d), _sz});
                if( !term.IsRenderHeld() &&
                    !strongself->m_PendingOutputRefresh.exchange(true, std::memory_order_acq_rel) ) {
                    dispatch_to_main_queue([weak_self] {
                        if( NCTermExternalEditorState *const me = weak_self ) {
                            me->m_PendingOutputRefresh.store(false, std::memory_order_release);
                            [me->m_TermScrollView.view.fpsDrawer invalidate];
                            [me->m_TermScrollView.view adjustSizes:false];
                        }
                    });
                }
            }
        });
        m_Task->SetOnChildDied([weak_self] {
            dispatch_to_main_queue([=] {
                if( const auto strongself = weak_self )
                    [static_cast<NCMainWindowController *>(strongself.window.delegate) ResignAsWindowState:strongself];
            });
        });
    }
    return self;
}

- (NSView *)windowStateContentView
{
    return self;
}

- (NSToolbar *)windowStateToolbar
{
    return nil;
}

- (void)windowStateDidBecomeAssigned
{
    m_TopLayoutConstraint = [NSLayoutConstraint constraintWithItem:m_TermScrollView
                                                         attribute:NSLayoutAttributeTop
                                                         relatedBy:NSLayoutRelationEqual
                                                            toItem:self.window.contentLayoutGuide
                                                         attribute:NSLayoutAttributeTop
                                                        multiplier:1
                                                          constant:0];
    m_TopLayoutConstraint.active = true;
    [self layoutSubtreeIfNeeded];

    m_Task->Launch(
        m_BinaryPath.c_str(), m_Params.c_str(), m_TermScrollView.terminal.Width(), m_TermScrollView.terminal.Height());

    [self.window makeFirstResponder:m_TermScrollView.view];
    [self updateTitle];
}

- (void)dealloc
{
    [self teardownTerminal];
}

- (void)teardownTerminal
{
    if( m_Task )
        m_Task->Terminate();
    if( m_InputTranslator )
        m_InputTranslator->SetOuput({});
    if( m_TermScrollView ) {
        [m_TermScrollView.view AttachToInputTranslator:nullptr];
        m_TermScrollView.onScreenResized = nil;
        auto &terminal = m_TermScrollView.terminal;
        terminal.SetOnOutput({});
        terminal.SetOnBell({});
        terminal.SetOnTitleChanged({});
        terminal.SetOnRenderHoldChanged({});
    }
}

- (void)windowStateDidResign
{
    m_TopLayoutConstraint.active = false;
    [self teardownTerminal];
}

- (void)windowStateWillClose
{
    [self teardownTerminal];
}

- (void)updateTitle
{
    //    auto lock = m_TermScrollView.screen.AcquireLock();
    ////    NSString *title = [NSString stringWithUTF8StdString:m_TermScrollView.screen.Title()];
    //    NSString *title = @"";
    //
    //    if(title.length == 0)
    //        title = [NSString stringWithFormat:@"%@ - %@",
    //                 [NSString stringWithUTF8StdString:m_Task->TaskBinaryName()],
    //                 [NSString stringWithUTF8StdString:m_FileTitle]];
    //
    //    dispatch_or_run_in_main_queue([=]{
    //        self.window.title = title;
    //    });
    const auto &screen_title = m_Title;
    const auto title = [NSString
        stringWithUTF8StdString:screen_title.empty() ? (m_Task->TaskBinaryName() + " - " + m_FileTitle) : screen_title];
    dispatch_or_run_in_main_queue([=] { self.window.title = title; });
}

- (bool)windowStateShouldClose:(NCMainWindowController *) [[maybe_unused]] _sender
{
    return false;
}

@end
