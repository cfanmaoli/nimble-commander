// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "SettingsConfigBinder.h"
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <memory>
#include <vector>

@interface NCSettingsBoundEntry : NSObject <NSTextFieldDelegate>
- (void)onControlAction:(id)_sender;
- (void)disconnect;
@end

@implementation NCSettingsBoundEntry {
@public
    std::function<void()> m_SyncFromConfig;
    std::function<void()> m_WriteToConfig;
    nc::config::Token m_Token;
    __weak NSControl *m_Control;
    bool m_ContinuousText;
    bool m_UpdatingFromConfig;
}

- (void)dealloc
{
    [self disconnect];
}

- (void)disconnect
{
    m_Token = {};
    if( NSControl *const ctrl = m_Control ) {
        if( ctrl.target == self ) {
            ctrl.target = nil;
            ctrl.action = nil;
        }
        if( [ctrl isKindOfClass:NSTextField.class] && static_cast<NSTextField *>(ctrl).delegate == self )
            static_cast<NSTextField *>(ctrl).delegate = nil;
    }
    m_Control = nil;
}

- (void)syncNow
{
    if( !m_SyncFromConfig || m_Control == nil )
        return;
    m_UpdatingFromConfig = true;
    m_SyncFromConfig();
    m_UpdatingFromConfig = false;
}

- (void)onControlAction:(id) [[maybe_unused]] _sender
{
    if( m_UpdatingFromConfig || !m_WriteToConfig )
        return;
    m_WriteToConfig();
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _obj
{
    if( !m_ContinuousText || m_UpdatingFromConfig || !m_WriteToConfig )
        return;
    m_WriteToConfig();
}

- (void)controlTextDidEndEditing:(NSNotification *) [[maybe_unused]] _obj
{
    if( m_UpdatingFromConfig || !m_WriteToConfig )
        return;
    m_WriteToConfig();
}

@end

@implementation NCSettingsBindBag {
    nc::config::Config *m_Config;
    NSMutableArray<NCSettingsBoundEntry *> *m_Entries;
}

- (instancetype)initWithConfig:(nc::config::Config &)_config
{
    self = [super init];
    if( self ) {
        m_Config = &_config;
        m_Entries = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc
{
    [self unbindAll];
}

- (void)unbindAll
{
    for( NCSettingsBoundEntry *entry in m_Entries )
        [entry disconnect];
    [m_Entries removeAllObjects];
}

- (void)registerEntry:(NCSettingsBoundEntry *)_entry forKey:(const std::string &)_key
{
    __weak NCSettingsBoundEntry *const weak_entry = _entry;
    _entry->m_Token = m_Config->Observe(_key, [weak_entry] {
        dispatch_to_main_queue([weak_entry] {
            if( NCSettingsBoundEntry *const strong = weak_entry )
                [strong syncNow];
        });
    });
    [m_Entries addObject:_entry];
    [_entry syncNow];
}

- (void)bindSwitch:(NSSwitch *)_control toBoolKey:(std::string)_key
{
    [self bindSwitch:_control toBoolKey:std::move(_key) onChange:{}];
}

- (void)bindSwitch:(NSSwitch *)_control toBoolKey:(std::string)_key onChange:(std::function<void(bool)>)_on_change
{
    NCSettingsBoundEntry *const entry = [[NCSettingsBoundEntry alloc] init];
    entry->m_Control = _control;
    _control.target = entry;
    _control.action = @selector(onControlAction:);

    auto *const cfg = m_Config;
    __weak NSSwitch *const weak_ctrl = _control;
    auto on_change = std::make_shared<std::function<void(bool)>>(std::move(_on_change));
    entry->m_SyncFromConfig = [cfg, key = _key, weak_ctrl, on_change] {
        if( NSSwitch *const ctrl = weak_ctrl ) {
            const bool val = cfg->GetBool(key);
            ctrl.state = val ? NSControlStateValueOn : NSControlStateValueOff;
            if( *on_change )
                (*on_change)(val);
        }
    };
    entry->m_WriteToConfig = [cfg, key = _key, weak_ctrl, on_change] {
        if( NSSwitch *const ctrl = weak_ctrl ) {
            const bool val = ctrl.state == NSControlStateValueOn;
            cfg->Set(key, val);
            if( *on_change )
                (*on_change)(val);
        }
    };
    [self registerEntry:entry forKey:_key];
}

- (void)bindPopUp:(NSPopUpButton *)_control toIntTagKey:(std::string)_key
{
    NCSettingsBoundEntry *const entry = [[NCSettingsBoundEntry alloc] init];
    entry->m_Control = _control;
    _control.target = entry;
    _control.action = @selector(onControlAction:);

    auto *const cfg = m_Config;
    __weak NSPopUpButton *const weak_ctrl = _control;
    entry->m_SyncFromConfig = [cfg, key = _key, weak_ctrl] {
        if( NSPopUpButton *const ctrl = weak_ctrl )
            [ctrl selectItemWithTag:cfg->GetInt(key)];
    };
    entry->m_WriteToConfig = [cfg, key = _key, weak_ctrl] {
        if( NSPopUpButton *const ctrl = weak_ctrl )
            cfg->Set(key, static_cast<int>(ctrl.selectedTag));
    };
    [self registerEntry:entry forKey:_key];
}

- (void)bindPopUp:(NSPopUpButton *)_control toIntIndexKey:(std::string)_key
{
    NCSettingsBoundEntry *const entry = [[NCSettingsBoundEntry alloc] init];
    entry->m_Control = _control;
    _control.target = entry;
    _control.action = @selector(onControlAction:);

    auto *const cfg = m_Config;
    __weak NSPopUpButton *const weak_ctrl = _control;
    entry->m_SyncFromConfig = [cfg, key = _key, weak_ctrl] {
        if( NSPopUpButton *const ctrl = weak_ctrl ) {
            const int idx = cfg->GetInt(key);
            if( idx >= 0 && idx < ctrl.numberOfItems )
                [ctrl selectItemAtIndex:idx];
        }
    };
    entry->m_WriteToConfig = [cfg, key = _key, weak_ctrl] {
        if( NSPopUpButton *const ctrl = weak_ctrl )
            if( const NSInteger idx = ctrl.indexOfSelectedItem; idx >= 0 )
                cfg->Set(key, static_cast<int>(idx));
    };
    [self registerEntry:entry forKey:_key];
}

- (void)bindPopUp:(NSPopUpButton *)_control
     toBoolTagKey:(std::string)_key
         inverted:(bool)_inverted
         onChange:(std::function<void(bool)>)_on_change
{
    NCSettingsBoundEntry *const entry = [[NCSettingsBoundEntry alloc] init];
    entry->m_Control = _control;
    _control.target = entry;
    _control.action = @selector(onControlAction:);

    auto *const cfg = m_Config;
    __weak NSPopUpButton *const weak_ctrl = _control;
    auto on_change = std::make_shared<std::function<void(bool)>>(std::move(_on_change));
    entry->m_SyncFromConfig = [cfg, key = _key, weak_ctrl, _inverted, on_change] {
        if( NSPopUpButton *const ctrl = weak_ctrl ) {
            const bool val = cfg->GetBool(key);
            const bool effective = _inverted ? !val : val;
            const NSInteger tag = effective ? 1 : 0;
            [ctrl selectItemWithTag:tag];
            if( *on_change )
                (*on_change)(val);
        }
    };
    entry->m_WriteToConfig = [cfg, key = _key, weak_ctrl, _inverted, on_change] {
        if( NSPopUpButton *const ctrl = weak_ctrl ) {
            const bool selected = ctrl.selectedTag != 0;
            const bool val = _inverted ? !selected : selected;
            cfg->Set(key, val);
            if( *on_change )
                (*on_change)(val);
        }
    };
    [self registerEntry:entry forKey:_key];
}

- (void)bindTextField:(NSTextField *)_control toStringKey:(std::string)_key continuous:(bool)_continuous
{
    NCSettingsBoundEntry *const entry = [[NCSettingsBoundEntry alloc] init];
    entry->m_Control = _control;
    entry->m_ContinuousText = _continuous;
    _control.delegate = entry;
    _control.target = entry;
    _control.action = @selector(onControlAction:);

    auto *const cfg = m_Config;
    __weak NSTextField *const weak_ctrl = _control;
    entry->m_SyncFromConfig = [cfg, key = _key, weak_ctrl] {
        if( NSTextField *const ctrl = weak_ctrl ) {
            NSString *const str = [NSString stringWithUTF8StdString:cfg->GetString(key)];
            if( ![ctrl.stringValue isEqualToString:str] )
                ctrl.stringValue = str;
        }
    };
    entry->m_WriteToConfig = [cfg, key = _key, weak_ctrl] {
        if( NSTextField *const ctrl = weak_ctrl ) {
            const std::string val = ctrl.stringValue.UTF8String ?: "";
            if( cfg->GetString(key) != val )
                cfg->Set(key, val);
        }
    };
    [self registerEntry:entry forKey:_key];
}

- (void)bindTextField:(NSTextField *)_control toIntKey:(std::string)_key min:(int)_min max:(int)_max
{
    NCSettingsBoundEntry *const entry = [[NCSettingsBoundEntry alloc] init];
    entry->m_Control = _control;
    entry->m_ContinuousText = false;
    _control.delegate = entry;
    _control.target = entry;
    _control.action = @selector(onControlAction:);

    auto *const cfg = m_Config;
    __weak NSTextField *const weak_ctrl = _control;
    entry->m_SyncFromConfig = [cfg, key = _key, weak_ctrl] {
        if( NSTextField *const ctrl = weak_ctrl ) {
            NSString *const str = [NSString stringWithFormat:@"%d", cfg->GetInt(key)];
            if( ![ctrl.stringValue isEqualToString:str] )
                ctrl.stringValue = str;
        }
    };
    entry->m_WriteToConfig = [cfg, key = _key, weak_ctrl, _min, _max] {
        if( NSTextField *const ctrl = weak_ctrl ) {
            const int clamped = std::clamp(ctrl.intValue, _min, _max);
            cfg->Set(key, clamped);
            NSString *const str = [NSString stringWithFormat:@"%d", clamped];
            if( ![ctrl.stringValue isEqualToString:str] )
                ctrl.stringValue = str;
        }
    };
    [self registerEntry:entry forKey:_key];
}

@end
