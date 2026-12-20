// Copyright (C) 2019-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Internal.h"
#include <Base/CommonPaths.h>
#include <cassert>
#include <filesystem>

namespace nc::viewer {

NSBundle *Bundle() noexcept
{
    static NSBundle *const bundle = []() -> NSBundle * {
        const std::filesystem::path base = nc::base::CommonPaths::AppBundle();
        const std::filesystem::path base_dir = base.has_filename() ? base : base.parent_path();
        const std::filesystem::path candidates[] = {
            base / "Contents/Resources/ViewerResources.bundle",
            base / "ViewerResources.bundle",
            base_dir.parent_path() / "ViewerResources.bundle",
        };
        for( const auto &path : candidates ) {
            if( std::filesystem::is_directory(path) ) {
                NSString *const ns_path = [NSString stringWithUTF8String:path.c_str()];
                if( NSBundle *const found = [NSBundle bundleWithPath:ns_path] )
                    return found;
            }
        }
        return nil;
    }();
    assert(bundle != nil);
    return bundle;
}

NSString *NSLocalizedString(NSString *_key, [[maybe_unused]] const char *_comment) noexcept
{
    if( NSBundle *const bundle = Bundle() )
        return [bundle localizedStringForKey:_key value:@"" table:@"Localizable"];
    return _key;
}

} // namespace nc::viewer
