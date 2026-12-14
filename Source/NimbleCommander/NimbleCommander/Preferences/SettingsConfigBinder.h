// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <Config/Config.h>
#include <functional>
#include <string>

NS_ASSUME_NONNULL_BEGIN

// Lightweight two-way binder connecting AppKit controls directly to nc::config::Config.
// Eliminates Cocoa Bindings / NSValueTransformer / XIB ObjectID coupling, and keeps UI controls
// automatically synchronized on external config changes (such as "Reset to defaults").
@interface NCSettingsBindBag : NSObject

- (instancetype)initWithConfig:(nc::config::Config &)_config;

- (void)bindSwitch:(NSSwitch *)_control toBoolKey:(std::string)_key;
- (void)bindSwitch:(NSSwitch *)_control toBoolKey:(std::string)_key onChange:(std::function<void(bool)>)_on_change;

- (void)bindPopUp:(NSPopUpButton *)_control toIntTagKey:(std::string)_key;
- (void)bindPopUp:(NSPopUpButton *)_control toIntIndexKey:(std::string)_key;
- (void)bindPopUp:(NSPopUpButton *)_control
     toBoolTagKey:(std::string)_key
         inverted:(bool)_inverted
         onChange:(std::function<void(bool)>)_on_change;

- (void)bindTextField:(NSTextField *)_control toStringKey:(std::string)_key continuous:(bool)_continuous;
- (void)bindTextField:(NSTextField *)_control toIntKey:(std::string)_key min:(int)_min max:(int)_max;

- (void)unbindAll;

@end

NS_ASSUME_NONNULL_END
