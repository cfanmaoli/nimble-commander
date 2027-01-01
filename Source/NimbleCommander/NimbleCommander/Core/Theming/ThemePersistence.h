// Copyright (C) 2017-2022 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Config/Json_fwd.h>
#include <Panel/UI/PanelViewPresentationItemsColoringFilter.h>

#include "Theme.h"

namespace nc {

struct ThemePersistence {
    using Value = nc::config::Value;

    /**
     * May return nil;
     */
    static NSColor *ExtractColor(const Value &_doc, const char *_path);
    static NSColor *ParseColor(const Value &_val);
    static Value EncodeColor(NSColor *_color);

    /**
     * May return nil;
     */
    static NSFont *ExtractFont(const Value &_doc, const char *_path);
    static NSFont *ParseFont(const Value &_val);
    static Value EncodeFont(NSFont *_font);

    using ColoringRulesT = std::vector<nc::panel::PresentationItemsColoringRule>;
    static ColoringRulesT ExtractRules(const Value &_doc, const char *_path);
    static Value EncodeRules(const ColoringRulesT &_rules);

    static ThemeAppearance ExtractAppearance(const Value &_doc, const char *_path);
    static ThemeAppearance ParseAppearance(const Value &_val);
    static Value EncodeAppearance(ThemeAppearance _appearance);

    static std::optional<unsigned> ExtractUInt(const Value &_doc, const char *_path);
    static std::optional<unsigned> ParseUInt(const Value &_val);
    static std::optional<double> ExtractDouble(const Value &_doc, const char *_path);
    static std::optional<double> ParseDouble(const Value &_val);
    static Value EncodeUInt(unsigned _value);
};

} // namespace nc
