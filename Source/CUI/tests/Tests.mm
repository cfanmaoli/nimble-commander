// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <Cocoa/Cocoa.h>
#include <catch2/catch_all.hpp>

int main(int argc, char *argv[])
{
    @autoreleasepool {
        NSApplicationLoad();
        return Catch::Session().run(argc, argv);
    }
}
