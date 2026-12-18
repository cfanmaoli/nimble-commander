// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <catch2/catch_all.hpp>

int main(int argc, char *argv[])
{
    const int result = Catch::Session().run(argc, argv);
    return result;
}
