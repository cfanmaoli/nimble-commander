// Copyright (C) 2019 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/ExtensionsWhitelistImpl.h>
#include <Utility/UTIImpl.h>
#include "Tests.h"

#define PREFIX "ExtensionsWhitelistImpl "

TEST_CASE(PREFIX "tests")
{
    const nc::utility::UTIDBImpl uti_db;
    const nc::vfsicon::ExtensionsWhitelistImpl whitelist(uti_db, {"public.image", "public.movie"});
    CHECK(whitelist.AllowExtension("jpg"));
    CHECK(whitelist.AllowExtension("png"));
    CHECK(whitelist.AllowExtension("tiff"));
    CHECK(whitelist.AllowExtension("mov"));
    CHECK(whitelist.AllowExtension("avi"));

    CHECK(not whitelist.AllowExtension("cpp"));
    CHECK(not whitelist.AllowExtension("mm"));
    CHECK(not whitelist.AllowExtension(""));
    CHECK(not whitelist.AllowExtension("txt"));
}

TEST_CASE(PREFIX "heterogeneous lookup normalizes ASCII case and handles long extensions")
{
    struct CountingUTIDB final : nc::utility::UTIDB {
        mutable int uti_calls = 0;
        std::string UTIForExtension(std::string_view _extension) const override
        {
            ++uti_calls;
            if( _extension == "jpg" )
                return "public.jpeg";
            if( _extension.size() > 64 && _extension.starts_with("longimg") )
                return "public.jpeg";
            return "public.data";
        }
        bool IsDeclaredUTI(std::string_view) const override { return true; }
        bool IsDynamicUTI(std::string_view) const override { return false; }
        bool ConformsTo(std::string_view _uti, std::string_view _conforms_to) const override
        {
            return _uti == "public.jpeg" && _conforms_to == "public.image";
        }
    };

    const CountingUTIDB uti_db;
    const nc::vfsicon::ExtensionsWhitelistImpl whitelist(uti_db, {"public.image"});

    CHECK(whitelist.AllowExtension("jpg"));
    CHECK(whitelist.AllowExtension("JPG"));
    CHECK(whitelist.AllowExtension("JpG"));
    CHECK(uti_db.uti_calls == 1);

    const std::string long_upper = "LONGIMG" + std::string(80, 'A');
    const std::string long_lower = "longimg" + std::string(80, 'a');
    CHECK(whitelist.AllowExtension(long_upper));
    CHECK(whitelist.AllowExtension(long_lower));
    CHECK(uti_db.uti_calls == 2);
}
