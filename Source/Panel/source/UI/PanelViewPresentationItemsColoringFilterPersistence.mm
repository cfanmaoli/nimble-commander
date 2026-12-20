// Copyright (C) 2018-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UI/PanelViewPresentationItemsColoringFilterPersistence.h"
#include <Utility/HexadecimalColor.h>
#include <Config/Json.h>

namespace nc::panel {

static base::tribool to_tribool(const config::Value &_val)
{
    using base::indeterminate;
    switch( _val.GetType() ) {
        case config::kTrueType:
            return true;
        case config::kFalseType:
            return false;
        default:
            return indeterminate;
    }
}

static config::Value to_json(base::tribool _b)
{
    using base::indeterminate;
    if( indeterminate(_b) )
        return config::Value(config::kNullType);
    if( _b )
        return config::Value(config::kTrueType);
    else
        return config::Value(config::kFalseType);
}

static NSColor *ColorFromJSON(const config::Value &_v)
{
    return [NSColor colorWithHexString:_v.IsString() ? _v.GetString() : ""];
}

config::Value PresentationItemsColoringFilterPersitence::ToJSON(const PresentationItemsColoringFilter &_filter)
{
    using base::indeterminate;
    config::Value v(config::kObjectType);
    if( !_filter.mask.Mask().empty() )
        v.AddMember("mask", config::Value(_filter.mask.Mask()));
    if( !indeterminate(_filter.executable) )
        v.AddMember("executable", to_json(_filter.executable));
    if( !indeterminate(_filter.hidden) )
        v.AddMember("hidden", to_json(_filter.hidden));
    if( !indeterminate(_filter.directory) )
        v.AddMember("directory", to_json(_filter.directory));
    if( !indeterminate(_filter.symlink) )
        v.AddMember("symlink", to_json(_filter.symlink));
    if( !indeterminate(_filter.reg) )
        v.AddMember("reg", to_json(_filter.reg));
    if( !indeterminate(_filter.selected) )
        v.AddMember("selected", to_json(_filter.selected));
    return v;
}

PresentationItemsColoringFilter PresentationItemsColoringFilterPersitence::FromJSON(const config::Value &_v)
{
    PresentationItemsColoringFilter f;

    if( _v.GetType() != config::kObjectType )
        return f;

    if( _v.HasMember("mask") && _v["mask"].IsString() ) {
        auto &m = _v["mask"];
        if( m.IsString() )
            f.mask = nc::utility::FileMask(m.GetString());
    }

    if( _v.HasMember("executable") )
        f.executable = to_tribool(_v["executable"]);
    if( _v.HasMember("hidden") )
        f.hidden = to_tribool(_v["hidden"]);
    if( _v.HasMember("directory") )
        f.directory = to_tribool(_v["directory"]);
    if( _v.HasMember("symlink") )
        f.symlink = to_tribool(_v["symlink"]);
    if( _v.HasMember("reg") )
        f.reg = to_tribool(_v["reg"]);
    if( _v.HasMember("selected") )
        f.selected = to_tribool(_v["selected"]);
    return f;
}

config::Value PresentationItemsColoringRulePersistence::ToJSON(const PresentationItemsColoringRule &_rule)
{
    using Value = config::Value;
    Value v(config::kObjectType);
    v.AddMember("name", Value(_rule.name));
    v.AddMember("regular", Value(_rule.regular.toHexStdString));
    v.AddMember("focused", Value(_rule.focused.toHexStdString));
    auto f = PresentationItemsColoringFilterPersitence::ToJSON(_rule.filter);
    if( !f.ObjectEmpty() )
        v.AddMember("filter", std::move(f));
    return v;
}

PresentationItemsColoringRule PresentationItemsColoringRulePersistence::FromJSON(const config::Value &_v)
{
    PresentationItemsColoringRule f;

    if( _v.GetType() != config::kObjectType )
        return f;

    if( _v.HasMember("filter") )
        f.filter = PresentationItemsColoringFilterPersitence::FromJSON(_v["filter"]);
    if( _v.HasMember("name") && _v["name"].IsString() )
        f.name = _v["name"].GetString();
    if( _v.HasMember("regular") )
        f.regular = ColorFromJSON(_v["regular"]);
    if( _v.HasMember("focused") )
        f.focused = ColorFromJSON(_v["focused"]);

    return f;
}

} // namespace nc::panel
