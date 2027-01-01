// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ThemePersistence.h"
#include <cctype>
#include <charconv>
#include <cmath>
#include <cstdlib>
#include <xlocale.h>
#include <Utility/HexadecimalColor.h>
#include <Utility/FontExtras.h>
#include <Panel/UI/PanelViewPresentationItemsColoringFilterPersistence.h>
#include <Config/Json.h>

namespace nc {

std::optional<unsigned> ThemePersistence::ParseUInt(const Value &_val)
{
    if( !_val.IsString() )
        return std::nullopt;

    const char *const str = _val.GetString();
    const size_t len = _val.GetStringLength();
    unsigned result = 0;

    if( auto [ptr, ec] = std::from_chars(str, str + len, result); ec == std::errc{} )
        return result;

    return std::nullopt;
}

std::optional<unsigned> ThemePersistence::ExtractUInt(const Value &_doc, const char *_path)
{
    const auto cr = _doc.FindMember(_path);
    if( cr == _doc.MemberEnd() )
        return std::nullopt;
    return ParseUInt(cr->value);
}

std::optional<double> ThemePersistence::ParseDouble(const Value &_val)
{
    if( !_val.IsString() )
        return std::nullopt;

    const char *const str = _val.GetString();
    char *end = nullptr;
    // Theme files always use a dot as the decimal separator, whatever the user's locale: the app switches the C
    // locale to the system one at startup, and std::strtod would then stop at the dot in e.g. German.
    static const locale_t c_locale = newlocale(LC_NUMERIC_MASK, "C", nullptr);
    const double result = strtod_l(str, &end, c_locale);
    if( end == str || !std::isfinite(result) )
        return std::nullopt;
    while( *end != '\0' && std::isspace(static_cast<unsigned char>(*end)) )
        ++end;
    if( *end != '\0' )
        return std::nullopt;

    return result;
}

std::optional<double> ThemePersistence::ExtractDouble(const Value &_doc, const char *_path)
{
    const auto cr = _doc.FindMember(_path);
    if( cr == _doc.MemberEnd() )
        return std::nullopt;
    return ParseDouble(cr->value);
}

NSColor *ThemePersistence::ParseColor(const Value &_val)
{
    if( !_val.IsString() )
        return nil;
    return [NSColor colorWithHexString:_val.GetString()];
}

NSColor *ThemePersistence::ExtractColor(const Value &_doc, const char *_path)
{
    const auto cr = _doc.FindMember(_path);
    if( cr == _doc.MemberEnd() )
        return nil;
    return ParseColor(cr->value);
}

NSFont *ThemePersistence::ParseFont(const Value &_val)
{
    if( !_val.IsString() )
        return nil;
    return [NSFont fontWithStringDescription:[NSString stringWithUTF8String:_val.GetString()]];
}

NSFont *ThemePersistence::ExtractFont(const Value &_doc, const char *_path)
{
    const auto cr = _doc.FindMember(_path);
    if( cr == _doc.MemberEnd() )
        return nil;
    return ParseFont(cr->value);
}

std::vector<nc::panel::PresentationItemsColoringRule> ThemePersistence::ExtractRules(const Value &_doc,
                                                                                     const char *_path)
{
    std::vector<nc::panel::PresentationItemsColoringRule> r;
    auto cr = &_doc.FindMember(_path)->value;
    if( cr->IsArray() )
        for( auto i = cr->Begin(), e = cr->End(); i != e; ++i ) {
            r.emplace_back(nc::panel::PresentationItemsColoringRulePersistence::FromJSON(*i));
        }
    return r;
}

ThemePersistence::Value ThemePersistence::EncodeUInt(unsigned _value)
{
    return Value{fmt::format("{}", _value)};
}

ThemePersistence::Value ThemePersistence::EncodeColor(NSColor *_color)
{
    return Value{[_color toHexStdString]};
}

ThemePersistence::Value ThemePersistence::EncodeFont(NSFont *_font)
{
    return Value{[_font toStringDescription].UTF8String};
}

ThemePersistence::Value
ThemePersistence::EncodeRules(const std::vector<nc::panel::PresentationItemsColoringRule> &_rules)
{
    Value cr(nc::config::kArrayType);
    cr.Reserve(_rules.size());
    for( const auto &r : _rules )
        cr.PushBack(nc::panel::PresentationItemsColoringRulePersistence::ToJSON(r));
    return cr;
}

ThemePersistence::Value ThemePersistence::EncodeAppearance(ThemeAppearance _appearance)
{
    const auto v = _appearance == ThemeAppearance::Dark ? "dark" : "aqua";
    return Value{v};
}

ThemeAppearance ThemePersistence::ParseAppearance(const Value &_val)
{
    if( !_val.IsString() )
        return ThemeAppearance::Light;

    const std::string_view val = _val.StringView();
    if( val == "aqua" || val == "light" )
        return ThemeAppearance::Light;
    if( val == "dark" )
        return ThemeAppearance::Dark;
    // vibrant light some day maybe
    return ThemeAppearance::Light;
}

ThemeAppearance ThemePersistence::ExtractAppearance(const Value &_doc, const char *_path)
{
    const auto cr = _doc.FindMember(_path);
    if( cr == _doc.MemberEnd() )
        return ThemeAppearance::Light;
    return ParseAppearance(cr->value);
}

} // namespace nc
