// Copyright (C) 2014-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <sys/dirent.h>
#include <VFS/VFS.h>
#include <VFS/VFSListingInput.h>
#include "PanelData.h"
#include "PanelDataEntriesComparator.h"
#include "PanelDataItemVolatileData.h"
#include "PanelDataSelection.h"
#include <Utility/FileMask.h>
#include <memory>
#include <set>
#include "Tests.h"

#define PREFIX "PanelData "

namespace {

using namespace nc;
using namespace nc::base;
using namespace nc::panel;
using namespace nc::panel::data;

VFSListingPtr ProduceDummyListing(const std::vector<std::string> &_filenames)
{
    vfs::ListingInput l;

    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";

    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();

    for( auto &i : _filenames ) {
        l.filenames.emplace_back(i);
        l.unix_modes.emplace_back(0);
        l.unix_types.emplace_back(0);
    }

    return VFSListing::Build(std::move(l));
}

// raw filename, display name (an empty display name means "no localized name")
VFSListingPtr ProduceDummyListingWithDisplayNames(const std::vector<std::tuple<std::string, std::string>> &_entries)
{
    vfs::ListingInput l;

    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";

    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();

    l.display_filenames.reset(variable_container<>::type::sparse);
    for( size_t i = 0; i != _entries.size(); ++i ) {
        l.filenames.emplace_back(std::get<0>(_entries[i]));
        l.unix_modes.emplace_back(0);
        l.unix_types.emplace_back(0);
        if( !std::get<1>(_entries[i]).empty() )
            l.display_filenames.insert(static_cast<unsigned>(i), std::get<1>(_entries[i]));
    }

    return VFSListing::Build(std::move(l));
}

// filename, is_directory
VFSListingPtr ProduceDummyListing(const std::vector<std::tuple<std::string, bool>> &_entries)
{
    vfs::ListingInput l;

    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";

    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();

    for( auto &i : _entries ) {
        const auto &filename = std::get<0>(i);
        const auto is_directory = std::get<1>(i);
        l.filenames.emplace_back(filename);
        l.unix_modes.emplace_back(is_directory ? (S_IRUSR | S_IWUSR | S_IFDIR) : (S_IRUSR | S_IWUSR | S_IFREG));
        l.unix_types.emplace_back(is_directory ? DT_DIR : DT_REG);
    }
    return VFSListing::Build(std::move(l));
}

// directory, filename, size
VFSListingPtr ProduceNonUniformDummyListing(const std::vector<std::tuple<std::string, std::string, size_t>> &_entries)
{
    vfs::ListingInput l;
    l.directories.reset(variable_container<>::type::dense);
    l.hosts.reset(variable_container<>::type::dense);
    for( size_t i = 0; i < _entries.size(); ++i ) {
        l.directories.insert(i, std::get<0>(_entries[i]));
        l.hosts.insert(i, VFSHost::DummyHost());
        l.filenames.emplace_back(std::get<1>(_entries[i]));
        l.unix_modes.emplace_back(0);
        l.unix_types.emplace_back(0);
        l.sizes.insert(i, std::get<2>(_entries[i]));
    }
    return VFSListing::Build(std::move(l));
}

TEST_CASE(PREFIX "Empty model")
{
    const Model model;
    CHECK(model.IsLoaded() == false);
    CHECK(model.Listing().Count() == 0);
    CHECK(model.RawEntriesCount() == 0);
}

TEST_CASE(PREFIX "Load")
{
    const auto listing = ProduceDummyListing(std::vector<std::tuple<std::string, bool>>{
        {"..", true}, {"file1", false}, {"File2", false}, {"file3", false}, {"Dir1", true}, {"dir2", true}});
    Model model;
    model.Load(listing, Model::PanelType::Directory);

    CHECK(model.IsLoaded() == true);
    CHECK(&model.Listing() == listing.get());
    CHECK(model.ListingPtr() == listing);
    CHECK(model.RawEntriesCount() == 6);
    CHECK(model.SortedEntriesCount() == 6);
}

TEST_CASE(PREFIX "RawIndicesForName")
{
    SECTION("Filled")
    {
        const auto listing = ProduceDummyListing(std::vector<std::string>{"a", "b", "c", "a", "A", "b", "a", "c", "a"});
        Model model;
        model.Load(listing, Model::PanelType::Directory);
        {
            const auto inds = model.RawIndicesForName("a");
            CHECK(std::set<unsigned>(inds.begin(), inds.end()) == std::set<unsigned>{0, 3, 6, 8});
        }
        {
            const auto inds = model.RawIndicesForName("c");
            CHECK(std::set<unsigned>(inds.begin(), inds.end()) == std::set<unsigned>{2, 7});
        }

        {
            const auto inds = model.RawIndicesForName("A");
            CHECK(std::set<unsigned>(inds.begin(), inds.end()) == std::set<unsigned>{4});
        }
        {
            const auto inds = model.RawIndicesForName("nope");
            CHECK(inds.empty());
        }
    }
    SECTION("Empty")
    {
        const Model model;
        CHECK(model.RawIndicesForName("a").empty());
    }
}

TEST_CASE(PREFIX "SortedIndexForRawIndex")
{
    SECTION("Empty")
    {
        const Model model;
        CHECK(model.SortedIndexForRawIndex(-1) == -1);
        CHECK(model.SortedIndexForRawIndex(0) == -1);
    }
    SECTION("Filled, no hard filtering")
    {
        const auto listing = ProduceDummyListing(std::vector<std::string>{"a", "b", "c", "a", "A", "b", "a", "c", "a"});
        data::SortMode sorting;
        sorting.sort = data::SortMode::SortByName;

        Model model;
        model.SetSortMode(sorting);
        model.Load(listing, Model::PanelType::Directory);

        CHECK(model.SortedIndexForRawIndex(-1) == -1);
        CHECK(model.SortedIndexForRawIndex(0) == 0);
        CHECK(model.SortedIndexForRawIndex(1) == 5);
        CHECK(model.SortedIndexForRawIndex(2) == 7);
        CHECK(model.SortedIndexForRawIndex(3) == 1);
        CHECK(model.SortedIndexForRawIndex(4) == 2);
        CHECK(model.SortedIndexForRawIndex(5) == 6);
        CHECK(model.SortedIndexForRawIndex(6) == 3);
        CHECK(model.SortedIndexForRawIndex(7) == 8);
        CHECK(model.SortedIndexForRawIndex(8) == 4);
        CHECK(model.SortedIndexForRawIndex(9) == -1);
    }
    SECTION("Filled, hard filtering")
    {
        const auto listing = ProduceDummyListing(std::vector<std::string>{"a", "b", "c", "a", "A", "b", "a", "c", "a"});
        data::SortMode sorting;
        sorting.sort = data::SortMode::SortByName;

        data::TextualFilter textual_filter;
        textual_filter.text = @"a";
        textual_filter.type = data::TextualFilter::Anywhere;

        data::HardFilter filter;
        filter.text = textual_filter;

        Model model;
        model.SetSortMode(sorting);
        model.SetHardFiltering(filter);
        model.Load(listing, Model::PanelType::Directory);

        CHECK(model.SortedIndexForRawIndex(-1) == -1);
        CHECK(model.SortedIndexForRawIndex(0) == 0);
        CHECK(model.SortedIndexForRawIndex(1) == -1);
        CHECK(model.SortedIndexForRawIndex(2) == -1);
        CHECK(model.SortedIndexForRawIndex(3) == 1);
        CHECK(model.SortedIndexForRawIndex(4) == 2);
        CHECK(model.SortedIndexForRawIndex(5) == -1);
        CHECK(model.SortedIndexForRawIndex(6) == 3);
        CHECK(model.SortedIndexForRawIndex(7) == -1);
        CHECK(model.SortedIndexForRawIndex(8) == 4);
        CHECK(model.SortedIndexForRawIndex(9) == -1);
    }
}

TEST_CASE(PREFIX "SortPositionOfEntry")
{
    const auto l1 = ProduceDummyListing(std::vector<std::string>{"c", "b", "a"});
    const auto l2 = ProduceDummyListing(std::vector<std::string>{"c", "b", "a"});
    data::SortMode sorting;
    sorting.sort = data::SortMode::SortByName;

    // first no filtering, sort by name
    Model model;
    model.SetSortMode(sorting);
    model.Load(l1, Model::PanelType::Directory);
    CHECK(model.SortPositionOfEntry(l1->Item(0)) == 2);
    CHECK(model.SortPositionOfEntry(l1->Item(1)) == 1);
    CHECK(model.SortPositionOfEntry(l1->Item(2)) == 0);
    CHECK(model.SortPositionOfEntry(l2->Item(0)) == -1);
    CHECK(model.SortPositionOfEntry(l2->Item(1)) == -1);
    CHECK(model.SortPositionOfEntry(l2->Item(2)) == -1);

    // then check with hard filtering
    data::TextualFilter textual_filter;
    textual_filter.text = @"b";
    data::HardFilter filter;
    filter.text = textual_filter;
    model.SetHardFiltering(filter);
    CHECK(model.SortPositionOfEntry(l1->Item(0)) == -1);
    CHECK(model.SortPositionOfEntry(l1->Item(1)) == 0);
    CHECK(model.SortPositionOfEntry(l1->Item(2)) == -1);
    CHECK(model.SortPositionOfEntry(l2->Item(0)) == -1);
    CHECK(model.SortPositionOfEntry(l2->Item(1)) == -1);
    CHECK(model.SortPositionOfEntry(l2->Item(2)) == -1);
}

TEST_CASE(PREFIX "Basic")
{
    const auto strings = std::vector<std::string>{"..",
                                                  "some filename",
                                                  "another filename",
                                                  reinterpret_cast<const char *>(u8"even written with какие-то буквы")};
    const auto listing = ProduceDummyListing(strings);

    data::Model data;
    data.Load(listing, data::Model::PanelType::Directory);

    // testing raw C sorting facility
    for( unsigned i = 0; i < listing->Count(); ++i )
        CHECK(data.RawIndexForName(listing->Filename(i)) == static_cast<int>(i));

    // testing basic sorting (direct by filename)
    auto sorting = data.SortMode();
    sorting.sort = data::SortMode::SortByName;
    data.SetSortMode(sorting);

    CHECK(data.SortedIndexForName(listing->Filename(0)) == 0);
    CHECK(data.SortedIndexForName(listing->Filename(2)) == 1);
    CHECK(data.SortedIndexForName(listing->Filename(3)) == 2);
    CHECK(data.SortedIndexForName(listing->Filename(1)) == 3);
}

TEST_CASE(PREFIX "SortingWithCases")
{
    const auto strings = std::vector<std::string>{reinterpret_cast<const char *>(u8"аааа"),
                                                  reinterpret_cast<const char *>(u8"бббб"),
                                                  reinterpret_cast<const char *>(u8"АААА"),
                                                  reinterpret_cast<const char *>(u8"ББББ")};
    const auto listing = ProduceDummyListing(strings);

    data::Model data;
    auto sorting = data.SortMode();
    sorting.sort = data::SortMode::SortByName;
    data.SetSortMode(sorting);
    data.Load(listing, data::Model::PanelType::Directory);

    CHECK(data.SortedIndexForName(listing->Item(0).FilenameC()) == 0);
    CHECK(data.SortedIndexForName(listing->Item(2).FilenameC()) == 1);
    CHECK(data.SortedIndexForName(listing->Item(1).FilenameC()) == 2);
    CHECK(data.SortedIndexForName(listing->Item(3).FilenameC()) == 3);

    sorting.collation = data::SortMode::Collation::CaseSensitive;
    data.SetSortMode(sorting);
    CHECK(data.SortedIndexForName(listing->Item(2).FilenameC()) == 0);
    CHECK(data.SortedIndexForName(listing->Item(3).FilenameC()) == 1);
    CHECK(data.SortedIndexForName(listing->Item(0).FilenameC()) == 2);
    CHECK(data.SortedIndexForName(listing->Item(1).FilenameC()) == 3);
}

TEST_CASE(PREFIX "HardFiltering")
{
    // just my home dir below
    const auto strings = std::vector<std::string>{"..",
                                                  ".cache",
                                                  reinterpret_cast<const char *>(u8"АААА"),
                                                  reinterpret_cast<const char *>(u8"ББББ"),
                                                  ".config",
                                                  ".cups",
                                                  ".dropbox",
                                                  ".dvdcss",
                                                  ".local",
                                                  ".mplayer",
                                                  ".ssh",
                                                  ".subversion",
                                                  ".Trash",
                                                  "Applications",
                                                  "Another app",
                                                  "Another app number two",
                                                  "Applications (Parallels)",
                                                  reinterpret_cast<const char *>(u8"что-то на русском языке"),
                                                  reinterpret_cast<const char *>(u8"ЕЩЕ РУССКИЙ ЯЗЫК"),
                                                  "Desktop",
                                                  "Documents",
                                                  "Downloads",
                                                  "Dropbox",
                                                  "Games",
                                                  "Library",
                                                  "Movies",
                                                  "Music",
                                                  "Pictures",
                                                  "Public"};
    const auto listing = ProduceDummyListing(strings);

    const auto &empty_listing = VFSListing::EmptyListing();

    const auto almost_empty_listing =
        ProduceDummyListing(std::vector<std::string>{reinterpret_cast<const char *>(u8"какой-то файл")});

    data::Model data;
    auto sorting = data.SortMode();
    sorting.sort = data::SortMode::SortByName;
    data.SetSortMode(sorting);

    auto filtering = data.HardFiltering();
    filtering.show_hidden = true;
    data.SetHardFiltering(filtering);

    data.Load(listing, data::Model::PanelType::Directory);
    CHECK(data.SortedIndexForName("..") == 0);
    CHECK(data.SortedIndexForName(".Trash") >= 0);
    CHECK(data.SortedIndexForName("Games") >= 0);

    filtering.show_hidden = false;
    data.SetHardFiltering(filtering);
    CHECK(data.SortedIndexForName("..") == 0);
    CHECK(data.SortedIndexForName(".Trash") < 0);
    CHECK(data.SortedIndexForName("Games") >= 0);

    filtering.text.type = data::TextualFilter::Anywhere;
    filtering.text.text = @"D";
    data.SetHardFiltering(filtering);

    CHECK(data.SortedIndexForName("..") == 0);
    CHECK(data.SortedIndexForName(".Trash") < 0);
    CHECK(data.SortedIndexForName("Games") < 0);
    CHECK(data.SortedIndexForName("Desktop") >= 0);

    filtering.text.text = @"a very long-long filtering string that will never leave any file even "
                          @"с другим языком внутри";
    data.SetHardFiltering(filtering);
    CHECK(data.SortedIndexForName("..") == 0);
    CHECK(data.SortedIndexForName("Desktop") < 0);
    CHECK(data.SortedDirectoryEntries().size() == 1);

    // now test what will happen on empty listing
    data.Load(empty_listing, data::Model::PanelType::Directory);
    CHECK(data.SortedIndexForName("..") < 0);

    // now test what will happen on almost empty listing (will became empty after filtering)
    data.Load(almost_empty_listing, data::Model::PanelType::Directory);
    CHECK(data.SortedIndexForName("..") < 0);

    // now more comples situations
    filtering.text.text = @"IC";
    data.SetHardFiltering(filtering);
    const auto count = listing->Count();
    data.Load(listing, data::Model::PanelType::Directory);
    CHECK(data.SortedIndexForName("..") == 0);
    CHECK(data.SortedIndexForName("Music") >= 0);
    CHECK(data.SortedIndexForName("Pictures") >= 0);
    CHECK(data.SortedIndexForName("Public") >= 0);
    CHECK(data.SortedDirectoryEntries().size() == 6);

    filtering.text.text = @"русск";
    data.SetHardFiltering(filtering);
    CHECK(data.SortedIndexForName("..") == 0);
    CHECK(data.SortedIndexForName("Pictures") < 0);
    CHECK(data.SortedIndexForName("Public") < 0);
    CHECK(data.SortedIndexForName(@"что-то на русском языке".fileSystemRepresentation) >= 0);
    CHECK(data.SortedIndexForName(reinterpret_cast<const char *>(u8"ЕЩЕ РУССКИЙ ЯЗЫК")) >= 0);

    filtering.text.type = data::TextualFilter::Beginning;
    filtering.text.text = @"APP";
    data.SetHardFiltering(filtering);
    CHECK(data.SortedIndexForName("..") == 0);
    CHECK(data.SortedIndexForName("Pictures") < 0);
    CHECK(data.SortedIndexForName("Public") < 0);
    CHECK(data.SortedIndexForName("Applications") > 0);
    CHECK(data.SortedIndexForName("Applications (Parallels)") > 0);
    CHECK(data.SortedIndexForName("Another app") < 0);
    CHECK(data.SortedIndexForName("Another app number two") < 0);

    // test buggy filtering with @"" string
    filtering.text.type = data::TextualFilter::Beginning;
    filtering.text.text = @"";
    filtering.show_hidden = true;
    data.SetHardFiltering(filtering);
    CHECK(data.SortedIndexForName("..") == 0);
    CHECK(data.SortedDirectoryEntries().size() == count);
}

TEST_CASE(PREFIX "HardFiltering, edge case - emply panel")
{
    const auto strings = std::vector<std::string>{"aaa", "bbb"};
    const auto listing = ProduceDummyListing(strings);

    data::Model data;
    auto sorting = data.SortMode();
    sorting.sort = data::SortMode::SortByName;
    data.SetSortMode(sorting);

    auto filtering = data.HardFiltering();
    filtering.show_hidden = true;
    data.SetHardFiltering(filtering);

    data.Load(listing, data::Model::PanelType::Directory);
    CHECK(data.SortedIndexForName("aaa") == 0);
    CHECK(data.SortedIndexForName("bbb") == 1);

    filtering.text.text = @"nonsense";
    data.SetHardFiltering(filtering);
    CHECK(data.SortedEntriesCount() == 0);
    CHECK(data.SortedIndexForName("aaa") == -1);
    CHECK(data.SortedIndexForName("bbb") == -1);
}

TEST_CASE(PREFIX "SelectionWithExtension")
{
    data::Model data;
    const data::SelectionBuilder selector{data, true};
    const data::SelectionBuilder selector_w_dirs{data, false};

    const auto bin_listing = ProduceDummyListing(std::vector<std::string>{
        "..",   "[",     "bash", "cat",  "chmod",    "cp",        "csh", "dash",      "date", "dd",
        "df",   "echo",  "ed",   "expr", "hostname", "kill",      "ksh", "launchctl", "link", "ln",
        "ls",   "mkdir", "mv",   "pax",  "ps",       "pwd",       "rm",  "rmdir",     "sh",   "sleep",
        "stty", "sync",  "tcsh", "test", "unlink",   "wait4path", "zsh"});
    data.Load(bin_listing, data::Model::PanelType::Directory);
    data.CustomFlagsSelectSorted(selector.SelectionByExtension("", true));
    CHECK(data.Stats().selected_entries_amount == 36);

    const auto man1_listing = ProduceDummyListing(std::vector<std::string>{"..",
                                                                           "gzexe.1",
                                                                           "splain5.28.1",
                                                                           "hpmdiagnose.1",
                                                                           "perl5142delta.1",
                                                                           "perlfaq.1",
                                                                           "bundle-platform.1",
                                                                           "env.1",
                                                                           "head.1",
                                                                           "cpan5.18.1",
                                                                           "perlembed5.28.1",
                                                                           "gzip.1",
                                                                           "unvis.1",
                                                                           "unzipsfx.1",
                                                                           "perlxstypemap5.18.1",
                                                                           "assetutil.1",
                                                                           "ipcs.1",
                                                                           "perlmodlib5.28.1",
                                                                           "dapptrace.1m",
                                                                           "quota.1"});
    data.Load(man1_listing, data::Model::PanelType::Directory);
    data.CustomFlagsSelectSorted(selector.SelectionByExtension("1", true));
    CHECK(data.Stats().selected_entries_amount == 18);

    const auto servs_listing =
        ProduceDummyListing(std::vector<std::tuple<std::string, bool>>{{"..", true},
                                                                       {".disk_label", false},
                                                                       {".disk_label_2x", false},
                                                                       {"AOS.bundle", true},
                                                                       {"APFSUserAgent", false},
                                                                       {"AVB Audio Configuration.app", true},
                                                                       {"AddPrinter.app", true},
                                                                       {"AddressBookUrlForwarder.app", true},
                                                                       {"AirPlayUIAgent.app", true},
                                                                       {"AirPort Base Station Agent.app", true},
                                                                       {"AppleFileServer.app", true},
                                                                       {"AppleScript Utility.app", true},
                                                                       {"ApplicationFirewall.bundle", true},
                                                                       {"Applications", true},
                                                                       {"Automator Installer.app", true},
                                                                       {"Bluetooth Setup Assistant.app", true},
                                                                       {"BluetoothUIServer.app", true},
                                                                       {"BridgeRestoreVersion.plist", false}});
    data.Load(servs_listing, data::Model::PanelType::Directory);
    data.CustomFlagsSelectSorted(selector.SelectionByExtension("app", true));
    CHECK(data.Stats().selected_entries_amount == 0);

    data.Load(servs_listing, data::Model::PanelType::Directory);
    data.CustomFlagsSelectSorted(selector_w_dirs.SelectionByExtension("app", true));
    CHECK(data.Stats().selected_entries_amount == 10);

    data.Load(servs_listing, data::Model::PanelType::Directory);
    data.CustomFlagsSelectSorted(selector_w_dirs.SelectionByExtension("App", true));
    CHECK(data.Stats().selected_entries_amount == 10);

    data.Load(servs_listing, data::Model::PanelType::Directory);
    data.CustomFlagsSelectSorted(selector_w_dirs.SelectionByExtension("ApP", true));
    CHECK(data.Stats().selected_entries_amount == 10);

    data.Load(servs_listing, data::Model::PanelType::Directory);
    data.CustomFlagsSelectSorted(selector_w_dirs.SelectionByExtension("APP", true));
    CHECK(data.Stats().selected_entries_amount == 10);
}

TEST_CASE(PREFIX "DirectorySorting")
{
    const std::vector<std::tuple<std::string, bool>> entries = {
        {{"Alpha.2", true}, {"Bravo.1", true}, {"Charlie.3", true}}};
    const auto listing = ProduceDummyListing(entries);

    data::Model data;
    data.Load(listing, data::Model::PanelType::Directory);

    data::SortMode sorting;
    sorting.sort = data::SortMode::SortByExt;
    data.SetSortMode(sorting);
    CHECK(data.EntryAtSortPosition(0).Filename() == "Bravo.1");
    CHECK(data.EntryAtSortPosition(1).Filename() == "Alpha.2");
    CHECK(data.EntryAtSortPosition(2).Filename() == "Charlie.3");

    sorting.extensionless_dirs = true;
    data.SetSortMode(sorting);
    CHECK(data.EntryAtSortPosition(0).Filename() == "Alpha.2");
    CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo.1");
    CHECK(data.EntryAtSortPosition(2).Filename() == "Charlie.3");

    sorting = data::SortMode{};
    sorting.sort = data::SortMode::SortByExtRev;
    data.SetSortMode(sorting);
    CHECK(data.EntryAtSortPosition(0).Filename() == "Charlie.3");
    CHECK(data.EntryAtSortPosition(1).Filename() == "Alpha.2");
    CHECK(data.EntryAtSortPosition(2).Filename() == "Bravo.1");

    sorting.extensionless_dirs = true;
    data.SetSortMode(sorting);
    CHECK(data.EntryAtSortPosition(0).Filename() == "Charlie.3");
    CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo.1");
    CHECK(data.EntryAtSortPosition(2).Filename() == "Alpha.2");
}

TEST_CASE(PREFIX "SetCalculatedSizeForDirectory")
{
    const std::vector<std::tuple<std::string, bool>> entries = {{{"Alpha", true}, {"Bravo", true}, {"Charlie", true}}};
    const auto listing = ProduceDummyListing(entries);

    data::Model data;
    data.Load(listing, data::Model::PanelType::Directory);

    auto sorting = data::SortMode{};
    sorting.sort = data::SortMode::SortBySize;
    data.SetSortMode(sorting);
    CHECK(data.EntryAtSortPosition(0).Filename() == "Alpha");
    CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo");
    CHECK(data.EntryAtSortPosition(2).Filename() == "Charlie");
    CHECK(data.VolatileDataAtRawPosition(0).size == ItemVolatileData::invalid_size);
    CHECK(data.VolatileDataAtRawPosition(1).size == ItemVolatileData::invalid_size);
    CHECK(data.VolatileDataAtRawPosition(2).size == ItemVolatileData::invalid_size);

    SECTION("Valid")
    {
        CHECK(data.SetCalculatedSizeForDirectory("Bravo", "/", 10));
        CHECK(data.VolatileDataAtRawPosition(1).size == 10);
        CHECK(data.EntryAtSortPosition(0).Filename() == "Alpha");
        CHECK(data.EntryAtSortPosition(1).Filename() == "Charlie");
        CHECK(data.EntryAtSortPosition(2).Filename() == "Bravo");

        CHECK(data.SetCalculatedSizeForDirectory("Alpha", "/", 20));
        CHECK(data.VolatileDataAtRawPosition(0).size == 20);
        CHECK(data.EntryAtSortPosition(0).Filename() == "Charlie");
        CHECK(data.EntryAtSortPosition(1).Filename() == "Alpha");
        CHECK(data.EntryAtSortPosition(2).Filename() == "Bravo");

        CHECK(data.SetCalculatedSizeForDirectory("Charlie", "/", 30));
        CHECK(data.VolatileDataAtRawPosition(2).size == 30);
        CHECK(data.EntryAtSortPosition(0).Filename() == "Charlie");
        CHECK(data.EntryAtSortPosition(1).Filename() == "Alpha");
        CHECK(data.EntryAtSortPosition(2).Filename() == "Bravo");
    }
    SECTION("Invalid ")
    {
        CHECK(data.SetCalculatedSizeForDirectory("Blah-Blah", "/", 10) == false);
        CHECK(data.SetCalculatedSizeForDirectory({}, "/", 10) == false);
        CHECK(data.SetCalculatedSizeForDirectory("Alpha", {}, 10) == false);
        CHECK(data.SetCalculatedSizeForDirectory("Charlie", "/", ItemVolatileData::invalid_size) == false);
    }
}

TEST_CASE(PREFIX "SetCalculatedSizesForDirectories")
{
    const std::vector<std::tuple<std::string, bool>> entries = {{{"Alpha", true}, {"Bravo", true}, {"Charlie", true}}};
    const auto listing = ProduceDummyListing(entries);

    data::Model data;
    data.Load(listing, data::Model::PanelType::Directory);

    auto sorting = data::SortMode{};
    sorting.sort = data::SortMode::SortBySize;
    data.SetSortMode(sorting);
    CHECK(data.EntryAtSortPosition(0).Filename() == "Alpha");
    CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo");
    CHECK(data.EntryAtSortPosition(2).Filename() == "Charlie");
    CHECK(data.VolatileDataAtRawPosition(0).size == ItemVolatileData::invalid_size);
    CHECK(data.VolatileDataAtRawPosition(1).size == ItemVolatileData::invalid_size);
    CHECK(data.VolatileDataAtRawPosition(2).size == ItemVolatileData::invalid_size);

    SECTION("Empty")
    {
        CHECK(data.SetCalculatedSizesForDirectories({}, {}, {}) == 0);
        CHECK(data.EntryAtSortPosition(0).Filename() == "Alpha");
        CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo");
        CHECK(data.EntryAtSortPosition(2).Filename() == "Charlie");
        CHECK(data.VolatileDataAtRawPosition(0).size == ItemVolatileData::invalid_size);
        CHECK(data.VolatileDataAtRawPosition(1).size == ItemVolatileData::invalid_size);
        CHECK(data.VolatileDataAtRawPosition(2).size == ItemVolatileData::invalid_size);
    }
    SECTION("Valid")
    {
        SECTION("1 element")
        {
            const std::string_view filenames[1] = {"Alpha"};
            const std::string_view directories[1] = {"/"};
            const uint64_t sizes[1] = {10};
            CHECK(data.SetCalculatedSizesForDirectories(filenames, directories, sizes) == 1);
            CHECK(data.EntryAtSortPosition(0).Filename() == "Bravo");
            CHECK(data.EntryAtSortPosition(1).Filename() == "Charlie");
            CHECK(data.EntryAtSortPosition(2).Filename() == "Alpha");
            CHECK(data.VolatileDataAtRawPosition(0).size == 10);
            CHECK(data.VolatileDataAtRawPosition(1).size == ItemVolatileData::invalid_size);
            CHECK(data.VolatileDataAtRawPosition(2).size == ItemVolatileData::invalid_size);
        }
        SECTION("3 elements")
        {
            const std::string_view filenames[] = {"Alpha", "Bravo", "Charlie"};
            const std::string_view directories[] = {"/", "/", "/"};
            const uint64_t sizes[] = {10, 20, 30};
            CHECK(data.SetCalculatedSizesForDirectories(filenames, directories, sizes) == 3);
            CHECK(data.EntryAtSortPosition(0).Filename() == "Charlie");
            CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo");
            CHECK(data.EntryAtSortPosition(2).Filename() == "Alpha");
            CHECK(data.VolatileDataAtRawPosition(0).size == 10);
            CHECK(data.VolatileDataAtRawPosition(1).size == 20);
            CHECK(data.VolatileDataAtRawPosition(2).size == 30);
        }
    }
    SECTION("Invalid")
    {
        SECTION("Wrong elements number")
        {
            const std::string_view filenames[] = {"Alpha", "Bravo"};
            const std::string_view directories[] = {"/", "/", "/"};
            const uint64_t sizes[] = {10, 20, 30};
            CHECK(data.SetCalculatedSizesForDirectories(filenames, directories, sizes) == 0);
            CHECK(data.EntryAtSortPosition(0).Filename() == "Alpha");
            CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo");
            CHECK(data.EntryAtSortPosition(2).Filename() == "Charlie");
            CHECK(data.VolatileDataAtRawPosition(0).size == ItemVolatileData::invalid_size);
            CHECK(data.VolatileDataAtRawPosition(1).size == ItemVolatileData::invalid_size);
            CHECK(data.VolatileDataAtRawPosition(2).size == ItemVolatileData::invalid_size);
        }
        SECTION("Non-existing elements")
        {
            const std::string_view filenames[] = {"Alpha", "Bravo", "Charlie1"};
            const std::string_view directories[] = {"/", "/", "/"};
            const uint64_t sizes[] = {10, 20, 30};
            CHECK(data.SetCalculatedSizesForDirectories(filenames, directories, sizes) == 2);
            CHECK(data.EntryAtSortPosition(0).Filename() == "Charlie");
            CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo");
            CHECK(data.EntryAtSortPosition(2).Filename() == "Alpha");
            CHECK(data.VolatileDataAtRawPosition(0).size == 10);
            CHECK(data.VolatileDataAtRawPosition(1).size == 20);
            CHECK(data.VolatileDataAtRawPosition(2).size == ItemVolatileData::invalid_size);
        }
    }
    SECTION("Valid, raw indices")
    {
        SECTION("1 element")
        {
            const unsigned indices[1] = {0};
            const uint64_t sizes[1] = {10};
            CHECK(data.SetCalculatedSizesForDirectories(indices, sizes) == 1);
            CHECK(data.EntryAtSortPosition(0).Filename() == "Bravo");
            CHECK(data.EntryAtSortPosition(1).Filename() == "Charlie");
            CHECK(data.EntryAtSortPosition(2).Filename() == "Alpha");
            CHECK(data.VolatileDataAtRawPosition(0).size == 10);
            CHECK(data.VolatileDataAtRawPosition(1).size == ItemVolatileData::invalid_size);
            CHECK(data.VolatileDataAtRawPosition(2).size == ItemVolatileData::invalid_size);
        }
        SECTION("3 elements")
        {
            const unsigned indices[3] = {0, 1, 2};
            const uint64_t sizes[] = {10, 20, 30};
            CHECK(data.SetCalculatedSizesForDirectories(indices, sizes) == 3);
            CHECK(data.EntryAtSortPosition(0).Filename() == "Charlie");
            CHECK(data.EntryAtSortPosition(1).Filename() == "Bravo");
            CHECK(data.EntryAtSortPosition(2).Filename() == "Alpha");
            CHECK(data.VolatileDataAtRawPosition(0).size == 10);
            CHECK(data.VolatileDataAtRawPosition(1).size == 20);
            CHECK(data.VolatileDataAtRawPosition(2).size == 30);
        }
    }
}

TEST_CASE(PREFIX "ReLoad a temporary listing")
{
    const VFSListingPtr l1 = ProduceNonUniformDummyListing({{"/D1/", "meow.txt", 10}, {"/D2/", "bark.txt", 20}});
    CHECK(l1->IsUniform() == false);

    data::Model data;
    data.Load(l1, data::Model::PanelType::Temporary);
    data.CustomFlagsSelectSorted(0, true);
    data.CustomFlagsSelectSorted(1, true);

    SECTION("Same items, Different order, updated size")
    {
        const VFSListingPtr l2 = ProduceNonUniformDummyListing({{"/D2/", "bark.txt", 21}, {"/D1/", "meow.txt", 11}});
        data.ReLoad(l2);
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("bark.txt")).Size() == 21);
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("bark.txt")).Directory() == "/D2/");
        CHECK(data.VolatileDataAtSortPosition(data.SortedIndexForName("bark.txt")).is_selected());
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("meow.txt")).Size() == 11);
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("meow.txt")).Directory() == "/D1/");
        CHECK(data.VolatileDataAtSortPosition(data.SortedIndexForName("meow.txt")).is_selected());
    }
#if 0
    SECTION("One added")
    {
        // currently can only remove items
        VFSListingPtr l2 = ProduceNonUniformDummyListing(
            {{"/D2/", "bark.txt", 21}, {"/D1/", "meow.txt", 11}, {"/D1/", "hiss.txt", 55}});
        data.ReLoad(l2);
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("bark.txt")).Size() == 21);
        CHECK(data.VolatileDataAtSortPosition(data.SortedIndexForName("bark.txt")).is_selected());
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("meow.txt")).Size() == 11);
        CHECK(data.VolatileDataAtSortPosition(data.SortedIndexForName("meow.txt")).is_selected());
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("hiss.txt")).Size() == 55);
        CHECK(data.VolatileDataAtSortPosition(data.SortedIndexForName("hiss")).is_selected() == false);
    }
#endif
    SECTION("One removed, updated size")
    {
        const VFSListingPtr l2 = ProduceNonUniformDummyListing({{"/D2/", "bark.txt", 21}});
        data.ReLoad(l2);
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("bark.txt")).Size() == 21);
        CHECK(data.EntryAtSortPosition(data.SortedIndexForName("bark.txt")).Directory() == "/D2/");
        CHECK(data.VolatileDataAtSortPosition(data.SortedIndexForName("bark.txt")).is_selected());
        CHECK(data.SortedIndexForName("meow.txt") == -1);
    }
    SECTION("Both removed")
    {
        const VFSListingPtr l2 = ProduceNonUniformDummyListing({});
        data.ReLoad(l2);
        CHECK(data.SortedIndexForName("bark.txt") == -1);
        CHECK(data.SortedIndexForName("meow.txt") == -1);
    }
}

TEST_CASE("PrepareLoad and InstallLoad produce the same state as Load")
{
    const VFSListingPtr listing = ProduceDummyListing({"banana", "apple", "cherry", "date"});

    Model directly;
    directly.Load(listing, Model::PanelType::Directory);

    Model prepared;
    auto state = Model::PrepareLoad(
        listing, Model::PanelType::Directory, directly.SortMode(), directly.HardFiltering(), directly.SoftFiltering());
    prepared.InstallLoad(std::move(state));

    REQUIRE(directly.RawEntriesCount() == prepared.RawEntriesCount());
    REQUIRE(directly.SortedEntriesCount() == prepared.SortedEntriesCount());
    CHECK(directly.Stats().total_entries_amount == prepared.Stats().total_entries_amount);

    for( int i = 0; i != directly.SortedEntriesCount(); ++i ) {
        CHECK(directly.EntryAtSortPosition(i).Filename() == prepared.EntryAtSortPosition(i).Filename());
        CHECK(directly.RawIndexForSortIndex(i) == prepared.RawIndexForSortIndex(i));
    }

    // the lookups still work
    CHECK(prepared.SortedIndexForName("apple") >= 0);
    CHECK(prepared.SortedIndexForName("kiwi") == -1);
}

TEST_CASE(PREFIX "incomplete state is cleared by a new load")
{
    Model model;
    CHECK_FALSE(model.IsIncomplete());
    model.SetIncomplete(true);
    CHECK(model.IsIncomplete());

    model.Load(ProduceDummyListing({"a"}), Model::PanelType::Directory);
    CHECK_FALSE(model.IsIncomplete());
}

TEST_CASE(PREFIX "Quick-search highlights live next to the volatile data")
{
    const VFSListingPtr l1 = ProduceDummyListing({"box.txt", "xbox.txt"});
    Model data;
    data.Load(l1, Model::PanelType::Directory);

    CHECK(data.HighlightForSortPosition(0).empty());

    const std::array<QuickSearchHighlight::Range, 1> ranges = {QuickSearchHighlight::Range{.offset = 0, .length = 3}};
    const auto raw_indices = data.RawIndicesForName("box.txt");
    REQUIRE(!raw_indices.empty());
    const unsigned box_raw = raw_indices.front();
    data.SetHighlightForRawIndex(box_raw, QuickSearchHighlight(ranges));

    const auto hl = data.HighlightForSortPosition(data.SortedIndexForName("box.txt"));
    CHECK(!hl.empty());
    const auto unpacked = hl.unpack();
    REQUIRE(unpacked.count == 1);
    CHECK(unpacked.segments[0].offset == 0);
    CHECK(unpacked.segments[0].length == 3);

    // both lookups address the same entry
    CHECK(data.HighlightForRawIndex(box_raw).unpack().count == 1);
    CHECK(data.HighlightForRawIndex((box_raw + 1) % data.RawEntriesCount()).empty());
    // and a re-sort without an active filter drops the highlights
    data.SetSortMode(SortMode{.sort = SortMode::SortByNameRev});
    CHECK(data.HighlightForSortPosition(data.SortedIndexForName("box.txt")).empty());
}
TEST_CASE("ApplyPatchedListing")
{
    const VFSListingPtr l1 = ProduceDummyListing({"a", "b", "c", "d"});
    Model data;
    data.Load(l1, Model::PanelType::Directory);

    // select 'c' so that we can check that the volatile data survives the patch
    const int c_pos = data.SortedIndexForName("c");
    REQUIRE(c_pos >= 0);
    data.CustomFlagsSelectSorted(c_pos, true);

    // the new listing drops 'b' (old raw index 1) and appends 'ab' at the end
    const VFSListingPtr l2 = ProduceDummyListing({"a", "c", "d", "ab"});
    const std::vector<unsigned> removed = {1};
    data.ApplyPatchedListing(l2, removed, 1);

    CHECK(data.RawEntriesCount() == 4);
    CHECK(data.SortedEntriesCount() == 4);
    CHECK(data.Stats().total_entries_amount == 4);

    // the names are still all there and 'b' is gone
    CHECK(data.SortedIndexForName("a") >= 0);
    CHECK(data.SortedIndexForName("ab") >= 0);
    CHECK(data.SortedIndexForName("c") >= 0);
    CHECK(data.SortedIndexForName("d") >= 0);
    CHECK(data.SortedIndexForName("b") == -1);

    // the sort order is 'a', 'ab', 'c', 'd'
    REQUIRE(data.SortedIndexForName("a") != -1);
    CHECK(data.SortedIndexForName("a") < data.SortedIndexForName("ab"));
    CHECK(data.SortedIndexForName("ab") < data.SortedIndexForName("c"));
    CHECK(data.SortedIndexForName("c") < data.SortedIndexForName("d"));

    // 'c' is still selected
    const int new_c_pos = data.SortedIndexForName("c");
    REQUIRE(new_c_pos >= 0);
    CHECK(data.VolatileDataAtSortPosition(new_c_pos).is_selected());
    // and the entry that has just appeared is not
    const int ab_pos = data.SortedIndexForName("ab");
    REQUIRE(ab_pos >= 0);
    CHECK(!data.VolatileDataAtSortPosition(ab_pos).is_selected());
}

TEST_CASE("ApplyPatchedListing with an addition only")
{
    const VFSListingPtr l1 = ProduceDummyListing({"a", "c"});
    Model data;
    data.Load(l1, Model::PanelType::Directory);

    const VFSListingPtr l2 = ProduceDummyListing({"a", "c", "b"});
    data.ApplyPatchedListing(l2, {}, 1);

    CHECK(data.RawEntriesCount() == 3);
    CHECK(data.SortedIndexForName("a") < data.SortedIndexForName("b"));
    CHECK(data.SortedIndexForName("b") < data.SortedIndexForName("c"));
}

TEST_CASE("ApplyAppendedListing keeps the order, the selection and the statistics")
{
    const VFSListingPtr l1 = ProduceDummyListing({"b", "d", "f"});
    Model data;
    data.Load(l1, Model::PanelType::Directory);
    data.SetSortMode(SortMode{.sort = SortMode::SortByNameRev});

    const int d_pos = data.SortedIndexForName("d");
    REQUIRE(d_pos >= 0);
    data.CustomFlagsSelectSorted(d_pos, true);

    const VFSListingPtr l2 = ProduceDummyListing({"b", "d", "f", "a", "c", "e", "g"});
    data.ApplyPatchedListing(l2, {}, 4);

    CHECK(data.RawEntriesCount() == 7);
    CHECK(data.SortedEntriesCount() == 7);
    CHECK(data.Stats().total_entries_amount == 7);

    // the custom sort order is reverse-alphabetical and the appended entries are merged into it
    std::vector<std::string> order;
    for( int i = 0; i != data.SortedEntriesCount(); ++i )
        order.emplace_back(data.EntryAtSortPosition(i).Filename());
    CHECK(order == std::vector<std::string>{"g", "f", "e", "d", "c", "b", "a"});

    // the selection survives the append, the new entries are not selected
    const int new_d_pos = data.SortedIndexForName("d");
    REQUIRE(new_d_pos >= 0);
    CHECK(data.VolatileDataAtSortPosition(new_d_pos).is_selected());
    for( const char *name : {"a", "c", "e", "g"} ) {
        const int pos = data.SortedIndexForName(name);
        REQUIRE(pos >= 0);
        CHECK(!data.VolatileDataAtSortPosition(pos).is_selected());
    }
    for( const char *name : {"a", "b", "c", "d", "e", "f", "g"} )
        CHECK(data.RawIndexForName(name) >= 0);
}
TEST_CASE("ApplyAppendedListing survives an append that the filter hides")
{
    const VFSListingPtr l1 = ProduceDummyListing({"..", "a", "c"});
    Model data;
    data.Load(l1, Model::PanelType::Directory);
    data.SetHardFiltering(HardFilter{.show_hidden = false});

    // A hidden file appears next to the '..' entry - it is filtered out of the display order, so
    // there is nothing to merge there. This used to pass a past-the-end iterator to inplace_merge.
    const VFSListingPtr l2 = ProduceDummyListing({"..", "a", "c", ".hidden"});
    data.ApplyPatchedListing(l2, {}, 1);

    CHECK(data.RawEntriesCount() == 4);
    CHECK(data.SortedEntriesCount() == 3); // '..', 'a', 'c' - the hidden one is not shown
    CHECK(data.RawIndexForName(".hidden") >= 0);
    CHECK(data.SortedIndexForName(".hidden") == -1);
    REQUIRE(data.SortedEntriesCount() == 3);
    CHECK(data.EntryAtSortPosition(0).Filename() == "..");
    CHECK(data.EntryAtSortPosition(1).Filename() == "a");
    CHECK(data.EntryAtSortPosition(2).Filename() == "c");
}

TEST_CASE("ApplyAppendedListing keeps the dot-dot at the top of the display order")
{
    const VFSListingPtr l1 = ProduceDummyListing({"..", "a", "c"});
    Model data;
    data.Load(l1, Model::PanelType::Directory);

    const VFSListingPtr l2 = ProduceDummyListing({"..", "a", "c", "b", "d"});
    data.ApplyPatchedListing(l2, {}, 2);

    REQUIRE(data.SortedEntriesCount() == 5);
    std::vector<std::string> order;
    for( int i = 0; i != data.SortedEntriesCount(); ++i )
        order.emplace_back(data.EntryAtSortPosition(i).Filename());
    CHECK(order == std::vector<std::string>{"..", "a", "b", "c", "d"});
}

TEST_CASE("ApplyAppendedListing merges appended entries with the case-insensitive order")
{
    // The default sort mode folds case, while the name order used for lookups is byte-wise. The
    // appended run must not be assumed to be in display order.
    const VFSListingPtr l1 = ProduceDummyListing({"c"});
    Model data;
    data.Load(l1, Model::PanelType::Directory);

    const VFSListingPtr l2 = ProduceDummyListing({"c", "B", "a"});
    data.ApplyPatchedListing(l2, {}, 2);

    std::vector<std::string> order;
    for( int i = 0; i != data.SortedEntriesCount(); ++i )
        order.emplace_back(data.EntryAtSortPosition(i).Filename());
    CHECK(order == std::vector<std::string>{"a", "B", "c"});
}

TEST_CASE("ApplyAppendedListing sorts the appended run with the display comparator")
{
    // The comparator orders by the localized display name when there is one, while the lookup order
    // is built from the raw filenames - the appended run must be sorted by the comparator itself.
    // "z" carries the display name "aaa" and "a" carries "zzz", so the raw order and the display
    // order are the opposite of each other.
    Model data;
    data.SetSortMode(
        SortMode{.sort = SortMode::SortByName, .sep_dirs = false, .collation = SortMode::Collation::CaseSensitive});
    data.Load(ProduceDummyListingWithDisplayNames({{"m", "m"}}), Model::PanelType::Directory);

    const VFSListingPtr l2 = ProduceDummyListingWithDisplayNames({{"m", "m"}, {"z", "aaa"}, {"a", "zzz"}});
    data.ApplyPatchedListing(l2, {}, 2);

    REQUIRE(data.SortedEntriesCount() == 3);
    CHECK(data.EntryAtSortPosition(0).Filename() == "z"); // shows "aaa"
    CHECK(data.EntryAtSortPosition(1).Filename() == "m"); // shows "m"
    CHECK(data.EntryAtSortPosition(2).Filename() == "a"); // shows "zzz"
}

TEST_CASE("ApplyAppendedListing merges appended entries with the folders-first order")
{
    const VFSListingPtr l1 = ProduceDummyListing(std::vector<std::tuple<std::string, bool>>{{"m.txt", false}});
    Model data;
    data.Load(l1, Model::PanelType::Directory);

    // In byte order "a.txt" precedes "z_dir", but a folder is displayed before files.
    const VFSListingPtr l2 = ProduceDummyListing(
        std::vector<std::tuple<std::string, bool>>{{"m.txt", false}, {"a.txt", false}, {"z_dir", true}});
    data.ApplyPatchedListing(l2, {}, 2);

    std::vector<std::string> order;
    for( int i = 0; i != data.SortedEntriesCount(); ++i )
        order.emplace_back(data.EntryAtSortPosition(i).Filename());
    CHECK(order == std::vector<std::string>{"z_dir", "a.txt", "m.txt"});
}

TEST_CASE("PrepareAppend and TryInstallPreparedAppend match ApplyAppendedListing and guard state changes")
{
    const SortMode sort_mode{.sort = SortMode::SortByName, .sep_dirs = true, .collation = SortMode::Collation::Natural};
    const VFSListingPtr chunk1 = ProduceDummyListing(
        std::vector<std::tuple<std::string, bool>>{{"..", true}, {"file10.txt", false}, {"dir_b", true}});
    auto prepared_load =
        Model::PrepareLoad(chunk1, Model::PanelType::Directory, sort_mode, HardFilter{}, TextualFilter::NoFilter());
    auto append_state = Model::MakeAppendState(prepared_load, sort_mode);

    Model streamed;
    streamed.SetSortMode(sort_mode);
    streamed.InstallLoad(std::move(prepared_load));

    // Select an entry on the main-thread model while the background append is being prepared.
    const int file10_pos = streamed.SortedIndexForName("file10.txt");
    REQUIRE(file10_pos >= 0);
    streamed.CustomFlagsSelectSorted(file10_pos, true);

    const VFSListingPtr chunk2 = ProduceDummyListing(
        std::vector<std::tuple<std::string, bool>>{{"file2.txt", false}, {"dir_a", true}, {"file1.txt", false}});
    const VFSListingPtr patched = VFSListing::ProducePatchedListing(*chunk1, {}, {chunk2});
    REQUIRE(patched != nullptr);

    auto prepared_append = Model::PrepareAppend(patched, chunk2->Count(), append_state);
    const bool installed = streamed.TryInstallPreparedAppend(std::move(prepared_append));
    REQUIRE(installed);
    streamed.__InvariantCheck();

    std::vector<std::string> order;
    for( int i = 0; i != streamed.SortedEntriesCount(); ++i )
        order.emplace_back(streamed.EntryAtSortPosition(i).Filename());
    CHECK(order == std::vector<std::string>{"..", "dir_a", "dir_b", "file1.txt", "file2.txt", "file10.txt"});

    // Live selection on the retained entry is preserved.
    const int new_file10_pos = streamed.SortedIndexForName("file10.txt");
    REQUIRE(new_file10_pos >= 0);
    CHECK(streamed.VolatileDataAtSortPosition(new_file10_pos).is_selected());

    // Changing sort mode invalidates a stale PreparedAppend so caller can fall back cleanly.
    const VFSListingPtr chunk3 = ProduceDummyListing(std::vector<std::tuple<std::string, bool>>{{"file3.txt", false}});
    const VFSListingPtr patched2 = VFSListing::ProducePatchedListing(*patched, {}, {chunk3});
    REQUIRE(patched2 != nullptr);
    auto stale_append = Model::PrepareAppend(patched2, chunk3->Count(), append_state);
    streamed.SetSortMode(SortMode{.sort = SortMode::SortByNameRev});
    const bool stale_installed = streamed.TryInstallPreparedAppend(std::move(stale_append));
    CHECK_FALSE(stale_installed);
}

TEST_CASE("SortByModTime preserves ordering across pre-1901 and post-2038 timestamps")
{
    nc::vfs::ListingInput input;
    input.hosts.insert(0, TestEnv().vfs_native);
    input.directories.insert(0, "/dir/");
    input.filenames = {"f_2038", "f_2050", "f_1890", "f_2040"};
    input.unix_modes = {S_IFREG | 0644, S_IFREG | 0644, S_IFREG | 0644, S_IFREG | 0644};
    input.unix_types = {DT_REG, DT_REG, DT_REG, DT_REG};
    input.mtimes.reset(nc::base::variable_container<>::type::dense);
    input.mtimes.resize(4);
    input.mtimes[0] = static_cast<time_t>(std::numeric_limits<int32_t>::max());
    input.mtimes[1] = 2'524'608'000LL;  // 2050
    input.mtimes[2] = -2'524'521'600LL; // 1890
    input.mtimes[3] = 2'208'988'800LL;  // 2040
    const VFSListingPtr listing = VFSListing::Build(std::move(input));
    REQUIRE(listing != nullptr);

    Model data;
    data.SetSortMode(SortMode{.sort = SortMode::SortByModTime});
    data.Load(listing, Model::PanelType::Directory);

    std::vector<std::string> desc;
    for( int i = 0; i != data.SortedEntriesCount(); ++i )
        desc.emplace_back(data.EntryAtSortPosition(i).Filename());
    CHECK(desc == std::vector<std::string>{"f_2050", "f_2040", "f_2038", "f_1890"});

    data.SetSortMode(SortMode{.sort = SortMode::SortByModTimeRev});
    std::vector<std::string> asc;
    for( int i = 0; i != data.SortedEntriesCount(); ++i )
        asc.emplace_back(data.EntryAtSortPosition(i).Filename());
    CHECK(asc == std::vector<std::string>{"f_1890", "f_2038", "f_2040", "f_2050"});
}

TEST_CASE(PREFIX "InstallLoad preserves custom_sort_mode and live user selection mutated during PrepareReload")
{
    const VFSListingPtr l1 = ProduceDummyListing({"alpha", "beta", "gamma"});
    Model model;
    model.Load(l1, Model::PanelType::Directory);

    // 1. InstallLoad commits PreparedLoad's custom_sort_mode
    SortMode rev_sort{.sort = SortMode::SortByNameRev};
    auto prepared_rev = Model::PrepareLoad(l1, Model::PanelType::Directory, rev_sort, {}, {});
    model.InstallLoad(std::move(prepared_rev));
    CHECK(model.SortMode() == rev_sort);
    CHECK(model.EntryAtSortPosition(0).Filename() == "gamma");

    // 2. Snapshot taken before user selects "beta" on main thread; PrepareReload runs off-thread;
    // InstallLoad overlays the live selection instead of clobbering it with the stale snapshot.
    auto snapshot = model.SnapshotForReload();
    const int beta_pos = model.SortedIndexForName("beta");
    REQUIRE(beta_pos >= 0);
    model.CustomFlagsSelectSorted(beta_pos, true);
    REQUIRE(model.Stats().selected_entries_amount == 1);

    const VFSListingPtr l2 = ProduceDummyListing({"alpha", "beta", "gamma", "delta"});
    auto reloaded = Model::PrepareReload(l2, std::move(snapshot));
    model.InstallLoad(std::move(reloaded));

    const int new_beta_pos = model.SortedIndexForName("beta");
    REQUIRE(new_beta_pos >= 0);
    CHECK(model.VolatileDataAtSortPosition(new_beta_pos).is_selected());
    CHECK(model.Stats().selected_entries_amount == 1);

    // 3. Sort mode changed on main thread while PrepareReload was running -> newer sort mode survives.
    auto snapshot2 = model.SnapshotForReload();
    SortMode asc_sort{.sort = SortMode::SortByName};
    model.SetSortMode(asc_sort);
    auto reloaded2 = Model::PrepareReload(l2, std::move(snapshot2));
    model.InstallLoad(std::move(reloaded2));
    CHECK(model.SortMode() == asc_sort);
    CHECK(model.EntryAtSortPosition(0).Filename() == "alpha");
}

TEST_CASE(PREFIX "SetCalculatedSizeForDirectory updates selected bytes incrementally when not sorted by size")
{
    const VFSListingPtr listing =
        ProduceDummyListing(std::vector<std::tuple<std::string, bool>>{{"dir_a", true}, {"file.txt", false}});
    Model model;
    model.SetSortMode(SortMode{.sort = SortMode::SortByName});
    model.Load(listing, Model::PanelType::Directory);

    const int dir_pos = model.SortedIndexForName("dir_a");
    REQUIRE(dir_pos >= 0);
    model.CustomFlagsSelectSorted(dir_pos, true);
    CHECK(model.Stats().bytes_in_selected_entries == 0);

    REQUIRE(model.SetCalculatedSizeForDirectory("dir_a", "/", 12345));
    CHECK(model.Stats().bytes_in_selected_entries == 12345);

    REQUIRE(model.SetCalculatedSizeForDirectory("dir_a", "/", 20000));
    CHECK(model.Stats().bytes_in_selected_entries == 20000);
}

TEST_CASE(PREFIX
          "SetCalculatedSizeForDirectory tracks selected bytes after ApplyPatchedListing and TryInstallPreparedAppend")
{
    const SortMode sort_mode{.sort = SortMode::SortByName, .sep_dirs = true};
    const VFSListingPtr chunk1 = ProduceDummyListing(std::vector<std::tuple<std::string, bool>>{{"file.txt", false}});
    const VFSListingPtr chunk2 =
        ProduceDummyListing(std::vector<std::tuple<std::string, bool>>{{"dir_appended", true}});
    const VFSListingPtr patched = VFSListing::ProducePatchedListing(*chunk1, {}, {chunk2});
    REQUIRE(patched != nullptr);

    SECTION("ApplyPatchedListing")
    {
        Model model;
        model.SetSortMode(sort_mode);
        model.Load(chunk1, Model::PanelType::Directory);
        model.ApplyPatchedListing(patched, {}, chunk2->Count());

        const int dir_pos = model.SortedIndexForName("dir_appended");
        REQUIRE(dir_pos >= 0);
        model.CustomFlagsSelectSorted(dir_pos, true);
        REQUIRE(model.SetCalculatedSizeForDirectory("dir_appended", "/", 54321));
        CHECK(model.Stats().bytes_in_selected_entries == 54321);
    }

    SECTION("TryInstallPreparedAppend")
    {
        auto prepared_load =
            Model::PrepareLoad(chunk1, Model::PanelType::Directory, sort_mode, HardFilter{}, TextualFilter::NoFilter());
        auto append_state = Model::MakeAppendState(prepared_load, sort_mode);
        Model model;
        model.SetSortMode(sort_mode);
        model.InstallLoad(std::move(prepared_load));

        auto prepared_append = Model::PrepareAppend(patched, chunk2->Count(), append_state);
        const bool installed = model.TryInstallPreparedAppend(std::move(prepared_append));
        REQUIRE(installed);

        const int dir_pos = model.SortedIndexForName("dir_appended");
        REQUIRE(dir_pos >= 0);
        model.CustomFlagsSelectSorted(dir_pos, true);
        REQUIRE(model.SetCalculatedSizeForDirectory("dir_appended", "/", 98765));
        CHECK(model.Stats().bytes_in_selected_entries == 98765);
    }
}

TEST_CASE(PREFIX "InstallLoad preserves live selection when HardFiltering changed to show hidden during PrepareReload")
{
    const VFSListingPtr l1 = ProduceDummyListing({"visible.txt", ".hidden.txt"});
    Model model;
    model.SetHardFiltering(HardFilter{.show_hidden = false});
    model.Load(l1, Model::PanelType::Directory);
    REQUIRE(model.SortedIndexForName(".hidden.txt") == -1);

    auto snapshot = model.SnapshotForReload();
    model.SetHardFiltering(HardFilter{.show_hidden = true});
    const int hidden_pos = model.SortedIndexForName(".hidden.txt");
    REQUIRE(hidden_pos >= 0);
    model.CustomFlagsSelectSorted(hidden_pos, true);
    REQUIRE(model.Stats().selected_entries_amount == 1);

    const VFSListingPtr l2 = ProduceDummyListing({"visible.txt", ".hidden.txt", "extra.txt"});
    auto reloaded = Model::PrepareReload(l2, std::move(snapshot));
    model.InstallLoad(std::move(reloaded));

    const int new_hidden_pos = model.SortedIndexForName(".hidden.txt");
    REQUIRE(new_hidden_pos >= 0);
    CHECK(model.VolatileDataAtSortPosition(new_hidden_pos).is_selected());
    CHECK(model.Stats().selected_entries_amount == 1);
}

TEST_CASE(PREFIX "PreparePatch and InstallPreparedPatch match ApplyPatchedListing and reconcile live mutations")
{
    auto make_sized_listing = [](const std::vector<std::tuple<std::string, bool, uint64_t>> &_entries) {
        vfs::ListingInput l;
        l.directories.reset(variable_container<>::type::common);
        l.directories[0] = "/";
        l.hosts.reset(variable_container<>::type::common);
        l.hosts[0] = VFSHost::DummyHost();
        l.sizes.reset(variable_container<>::type::dense);
        for( size_t i = 0; i != _entries.size(); ++i ) {
            const auto &[name, is_dir, sz] = _entries[i];
            l.filenames.emplace_back(name);
            l.unix_modes.emplace_back(is_dir ? (S_IRUSR | S_IWUSR | S_IFDIR) : (S_IRUSR | S_IWUSR | S_IFREG));
            l.unix_types.emplace_back(is_dir ? DT_DIR : DT_REG);
            l.sizes.insert(static_cast<unsigned>(i), is_dir ? std::numeric_limits<uint64_t>::max() : sz);
        }
        return VFSListing::Build(std::move(l));
    };

    const VFSListingPtr l1 = make_sized_listing({{"..", true, 0},
                                                 {"alpha.txt", false, 100},
                                                 {"beta.txt", false, 200},
                                                 {"gamma.txt", false, 300},
                                                 {"dir_a", true, 0}});
    const VFSListingPtr l2 = make_sized_listing({{"..", true, 0},
                                                 {"alpha.txt", false, 100},
                                                 {"gamma.txt", false, 300},
                                                 {"dir_a", true, 0},
                                                 {"delta.txt", false, 450},
                                                 {".hidden.txt", false, 50}});
    const std::vector<unsigned> removed = {2}; // drop beta.txt

    SECTION("Matches ApplyPatchedListing with soft filtering and stats")
    {
        Model sync_model;
        Model async_model;
        const SortMode sort_mode{.sort = SortMode::SortByName, .sep_dirs = true};
        const HardFilter hard{.show_hidden = false};
        TextualFilter soft;
        soft.text = @"ta";
        soft.type = TextualFilter::Anywhere;

        for( Model *m : {&sync_model, &async_model} ) {
            m->SetSortMode(sort_mode);
            m->SetHardFiltering(hard);
            m->Load(l1, Model::PanelType::Directory);
            m->SetSoftFiltering(soft);
            // Select both beta.txt (will be removed) and gamma.txt (survives).
            m->CustomFlagsSelectSorted(m->SortedIndexForName("beta.txt"), true);
            m->CustomFlagsSelectSorted(m->SortedIndexForName("gamma.txt"), true);
        }

        sync_model.ApplyPatchedListing(l2, removed, 2);

        auto snap = async_model.SnapshotForPatch();
        auto prepared = Model::PreparePatch(l2, removed, 2, std::move(snap));
        const bool installed = async_model.InstallPreparedPatch(std::move(prepared));
        REQUIRE(installed);
        async_model.__InvariantCheck();

        CHECK(async_model.Stats() == sync_model.Stats());
        CHECK(async_model.Stats().raw_reg_files_amount == 4);     // alpha, gamma, delta, .hidden
        CHECK(async_model.Stats().bytes_in_raw_reg_files == 900); // 100 + 300 + 450 + 50
        CHECK(async_model.Stats().selected_entries_amount == 1);  // gamma survived, beta removed
        CHECK(async_model.Stats().bytes_in_selected_entries == 300);
        CHECK(async_model.SortedDirectoryEntries() == sync_model.SortedDirectoryEntries());
        CHECK(async_model.EntriesBySoftFiltering() == sync_model.EntriesBySoftFiltering());
        CHECK(async_model.SortedIndexForName(".hidden.txt") == -1);
        CHECK(async_model.SortedIndexForName("delta.txt") >= 0);
        for( int i = 0; i != async_model.SortedEntriesCount(); ++i )
            CHECK(async_model.HighlightForSortPosition(i) == sync_model.HighlightForSortPosition(i));
    }

    SECTION("Rejects stale base listing without mutating model")
    {
        Model model;
        model.Load(l1, Model::PanelType::Directory);
        auto snap = model.SnapshotForPatch();
        auto prepared = Model::PreparePatch(l2, removed, 2, std::move(snap));

        const VFSListingPtr unrelated = make_sized_listing({{"other.txt", false, 10}});
        model.Load(unrelated, Model::PanelType::Directory);

        const bool installed = model.InstallPreparedPatch(std::move(prepared));
        CHECK_FALSE(installed);
        CHECK(model.RawEntriesCount() == 1);
        CHECK(model.SortedIndexForName("other.txt") == 0);
    }

    SECTION("Preserves live selection, calculated sizes, and sort mode mutated during PreparePatch")
    {
        Model model;
        model.SetSortMode(SortMode{.sort = SortMode::SortBySize, .sep_dirs = false});
        model.Load(l1, Model::PanelType::Directory);

        auto snap = model.SnapshotForPatch();
        // Mutate selection and directory size on main thread while PreparePatch runs off-thread.
        model.CustomFlagsSelectSorted(model.SortedIndexForName("alpha.txt"), true);
        model.CustomFlagsSelectSorted(model.SortedIndexForName("dir_a"), true);
        REQUIRE(model.SetCalculatedSizeForDirectory("dir_a", "/", 500));

        auto prepared = Model::PreparePatch(l2, removed, 2, std::move(snap));
        const bool installed = model.InstallPreparedPatch(std::move(prepared));
        REQUIRE(installed);
        model.__InvariantCheck();

        CHECK(model.VolatileDataAtSortPosition(model.SortedIndexForName("alpha.txt")).is_selected());
        CHECK(model.VolatileDataAtSortPosition(model.SortedIndexForName("dir_a")).is_selected());
        CHECK(model.VolatileDataAtSortPosition(model.SortedIndexForName("dir_a")).size == 500);
        CHECK(model.Stats().selected_entries_amount == 2);
        CHECK(model.Stats().selected_dirs_amount == 1);
        CHECK(model.Stats().selected_reg_amount == 1);
        CHECK(model.Stats().bytes_in_selected_entries == 600);
        // Sorted by descending size: "..", dir_a(500), delta(450), gamma(300), alpha(100), .hidden(50)
        CHECK(model.EntryAtSortPosition(0).Filename() == "..");
        CHECK(model.EntryAtSortPosition(1).Filename() == "dir_a");
        CHECK(model.EntryAtSortPosition(2).Filename() == "delta.txt");
    }

    SECTION("Preserves live sort mode and hard filter changed during PreparePatch")
    {
        Model model;
        model.SetSortMode(SortMode{.sort = SortMode::SortByName, .sep_dirs = false});
        model.Load(l1, Model::PanelType::Directory);
        auto snap = model.SnapshotForPatch();

        model.SetSortMode(SortMode{.sort = SortMode::SortByNameRev, .sep_dirs = false});
        model.SetHardFiltering(HardFilter{.show_hidden = false});

        auto prepared = Model::PreparePatch(l2, removed, 2, std::move(snap));
        const bool installed = model.InstallPreparedPatch(std::move(prepared));
        REQUIRE(installed);
        model.__InvariantCheck();

        CHECK(model.SortMode().sort == SortMode::SortByNameRev);
        CHECK(model.SortedIndexForName(".hidden.txt") == -1);
        CHECK(model.EntryAtSortPosition(0).Filename() == "..");
        CHECK(model.EntryAtSortPosition(1).Filename() == "gamma.txt");
    }

    SECTION("Preserves live icon slots and drag highlights mutated during PreparePatch")
    {
        Model model;
        model.Load(l1, Model::PanelType::Directory);
        auto snap = model.SnapshotForPatch();

        // Simulate main-thread icon registration and drag highlight while PreparePatch runs off-thread.
        const int alpha_pos = model.SortedIndexForName("alpha.txt");
        const int dir_pos = model.SortedIndexForName("dir_a");
        REQUIRE(alpha_pos >= 0);
        REQUIRE(dir_pos >= 0);
        model.VolatileDataAtSortPosition(alpha_pos).icon = 42;
        model.VolatileDataAtSortPosition(dir_pos).icon = 99;
        model.VolatileDataAtSortPosition(dir_pos).toggle_highlight(true);

        auto prepared = Model::PreparePatch(l2, removed, 2, std::move(snap));
        const bool installed = model.InstallPreparedPatch(std::move(prepared));
        REQUIRE(installed);
        model.__InvariantCheck();

        CHECK(model.VolatileDataAtSortPosition(model.SortedIndexForName("alpha.txt")).icon == 42);
        CHECK(model.VolatileDataAtSortPosition(model.SortedIndexForName("dir_a")).icon == 99);
        CHECK(model.VolatileDataAtSortPosition(model.SortedIndexForName("dir_a")).is_highlighted());
    }
}

TEST_CASE(PREFIX "SetSortMode preserves cached stats and filtering without re-filtering")
{
    vfs::ListingInput l;
    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";
    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();
    l.sizes.reset(variable_container<>::type::dense);

    const std::vector<std::tuple<std::string, bool, uint64_t>> items = {
        {"..", true, 0},
        {"dir_z", true, 0},
        {"file_b.txt", false, 300},
        {"file_a.log", false, 100},
        {".hidden.txt", false, 500},
    };
    for( size_t i = 0; i != items.size(); ++i ) {
        const auto &[name, is_dir, sz] = items[i];
        l.filenames.emplace_back(name);
        l.unix_modes.emplace_back(is_dir ? (S_IRUSR | S_IWUSR | S_IFDIR) : (S_IRUSR | S_IWUSR | S_IFREG));
        l.unix_types.emplace_back(is_dir ? DT_DIR : DT_REG);
        l.sizes.insert(static_cast<unsigned>(i), is_dir ? std::numeric_limits<uint64_t>::max() : sz);
    }

    Model model;
    model.SetHardFiltering(HardFilter{.show_hidden = false});
    model.Load(VFSListing::Build(std::move(l)), Model::PanelType::Directory);
    model.CustomFlagsSelectSorted(model.SortedIndexForName("file_b.txt"), true);

    TextualFilter soft;
    soft.text = @"file_a";
    soft.type = TextualFilter::Anywhere;
    soft.ignore_dot_dot = false;
    model.SetSoftFiltering(soft);

    const Statistics expected_stats = model.Stats();
    CHECK(expected_stats.raw_reg_files_amount == 3);
    CHECK(expected_stats.bytes_in_raw_reg_files == 900);
    CHECK(expected_stats.selected_entries_amount == 1);
    CHECK(expected_stats.bytes_in_selected_entries == 300);

    model.SetSortMode(SortMode{.sort = SortMode::SortBySize, .sep_dirs = false});
    CHECK(model.Stats() == expected_stats);
    CHECK(model.SortedIndexForName(".hidden.txt") == -1);
    REQUIRE(model.SoftFilteredCount() == 1);
    CHECK(model.EntryAtSortPosition(model.SortIndexForSoftFiltered(0)).Filename() == "file_a.log");

    // Soft-only ClearTextFiltering clears soft indices & highlights while keeping sorted order and stats.
    CHECK(model.ClearTextFiltering());
    CHECK(model.EntriesBySoftFiltering().empty());
    CHECK(model.HighlightForSortPosition(model.SortedIndexForName("file_a.log")).empty());
    CHECK(model.Stats() == expected_stats);
    CHECK(model.SortedIndexForName(".hidden.txt") == -1);
    CHECK_FALSE(model.ClearTextFiltering());
}

TEST_CASE(PREFIX "CustomFlagsSelectSorted updates statistics incrementally and accurately")
{
    vfs::ListingInput l;
    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";
    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();
    l.sizes.reset(variable_container<>::type::dense);

    const std::vector<std::tuple<std::string, bool, uint64_t>> items = {
        {"..", true, 0},
        {"dir1", true, 0},
        {"dir2", true, 0},
        {"f1.txt", false, 100},
        {"f2.txt", false, 250},
        {"f3.txt", false, 400},
    };
    for( size_t i = 0; i != items.size(); ++i ) {
        const auto &[name, is_dir, sz] = items[i];
        l.filenames.emplace_back(name);
        l.unix_modes.emplace_back(is_dir ? (S_IRUSR | S_IWUSR | S_IFDIR) : (S_IRUSR | S_IWUSR | S_IFREG));
        l.unix_types.emplace_back(is_dir ? DT_DIR : DT_REG);
        l.sizes.insert(static_cast<unsigned>(i), is_dir ? std::numeric_limits<uint64_t>::max() : sz);
    }

    Model model;
    model.SetSortMode(SortMode{.sort = SortMode::SortByName, .sep_dirs = true});
    model.Load(VFSListing::Build(std::move(l)), Model::PanelType::Directory);
    REQUIRE(model.SetCalculatedSizeForDirectory("dir1", "/", 1000));

    // Order: [0]="..", [1]="dir1"(1000), [2]="dir2"(uncalc), [3]="f1"(100), [4]="f2"(250), [5]="f3"(400)
    const std::vector<bool> mask1 = {true, true, true, true, false, true}; // ".." must remain unselected
    CHECK(model.CustomFlagsSelectSorted(mask1));
    CHECK(model.Stats().selected_entries_amount == 4);
    CHECK(model.Stats().selected_dirs_amount == 2);
    CHECK(model.Stats().selected_reg_amount == 2);
    CHECK(model.Stats().bytes_in_selected_entries == 1500);

    // Repeating same mask reports no change.
    CHECK_FALSE(model.CustomFlagsSelectSorted(mask1));

    // Partial-length mask only updates the prefix; tail ("f3") remains selected.
    const std::vector<bool> partial = {false, false, true, false, true};
    CHECK(model.CustomFlagsSelectSorted(partial));
    CHECK(model.Stats().selected_entries_amount == 3); // dir2, f2, f3
    CHECK(model.Stats().selected_dirs_amount == 1);
    CHECK(model.Stats().selected_reg_amount == 2);
    CHECK(model.Stats().bytes_in_selected_entries == 650);
}

TEST_CASE(PREFIX "Parallel SelectionByMask, hard/soft filtering, and PreparePatch on 12,000 entries")
{
    constexpr unsigned kCount = 12'000;
    vfs::ListingInput l;
    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";
    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();
    l.sizes.reset(variable_container<>::type::dense);
    l.filenames.reserve(kCount);
    l.unix_modes.reserve(kCount);
    l.unix_types.reserve(kCount);

    for( unsigned i = 0; i != kCount; ++i ) {
        const bool is_dir = (i % 10 == 0);
        l.filenames.push_back(is_dir ? ("dir_" + std::to_string(i))
                                     : ("file_" + std::to_string(i) + ((i % 3 == 0) ? ".log" : ".txt")));
        l.unix_modes.push_back(is_dir ? (S_IRUSR | S_IWUSR | S_IFDIR) : (S_IRUSR | S_IWUSR | S_IFREG));
        l.unix_types.push_back(is_dir ? DT_DIR : DT_REG);
        l.sizes.insert(i, is_dir ? std::numeric_limits<uint64_t>::max() : static_cast<uint64_t>(i));
    }

    Model model;
    model.SetSortMode(SortMode{.sort = SortMode::SortByName, .sep_dirs = true});
    model.Load(VFSListing::Build(std::move(l)), Model::PanelType::Directory);

    const utility::FileMask log_mask("*.log", utility::FileMask::Type::Mask);
    const SelectionBuilder selector{model, true};
    const std::vector<bool> sel = selector.SelectionByMask(log_mask, true);
    REQUIRE(sel.size() == kCount);
    CHECK(model.CustomFlagsSelectSorted(sel));

    unsigned expected_logs = 0;
    for( unsigned i = 0; i != kCount; ++i ) {
        if( (i % 10 != 0) && (i % 3 == 0) )
            ++expected_logs;
    }
    CHECK(model.Stats().selected_entries_amount == static_cast<int32_t>(expected_logs));
    CHECK(model.Stats().selected_dirs_amount == 0);
    CHECK(model.Stats().selected_reg_amount == static_cast<int32_t>(expected_logs));

    // Exercise chunked parallel soft filtering & fast soft clear on 12,000 entries.
    TextualFilter soft;
    soft.text = @".log";
    soft.type = TextualFilter::Ending;
    model.SetSoftFiltering(soft);
    CHECK(model.SoftFilteredCount() == static_cast<int>(expected_logs));
    CHECK(model.ClearTextFiltering());
    CHECK(model.EntriesBySoftFiltering().empty());
    CHECK(model.SoftFilteredCount() == static_cast<int>(kCount));
}

TEST_CASE(PREFIX "Hard-text-filter highlights survive ApplyPatchedListing, PreparePatch, ApplyAppendedListing, and "
                 "PrepareAppend")
{
    HardFilter hard;
    hard.show_hidden = true;
    hard.text.text = @"foo";
    hard.text.type = TextualFilter::Anywhere;
    hard.text.hightlight_results = true;
    hard.text.clear_on_new_listing = false;

    const SortMode sort_mode{.sort = SortMode::SortByName, .sep_dirs = true};

    const VFSListingPtr l1 = ProduceDummyListing({"..", "alpha_foo.txt", "drop_foo.txt", "nope.txt", "mid_foo.log"});
    // Patch with removal (drop "drop_foo.txt" at raw index 2) and appends ("new_foo.md", "other.bin", "foo_end.txt").
    const VFSListingPtr l2_patched = ProduceDummyListing(
        {"..", "alpha_foo.txt", "nope.txt", "mid_foo.log", "new_foo.md", "other.bin", "foo_end.txt"});
    const std::vector<unsigned> removed = {2};

    Model expected_patched;
    expected_patched.SetSortMode(sort_mode);
    expected_patched.SetHardFiltering(hard);
    expected_patched.Load(l2_patched, Model::PanelType::Directory);
    REQUIRE(expected_patched.SortedEntriesCount() == 5); // "..", alpha_foo, foo_end, mid_foo, new_foo

    auto check_highlights_match = [](const Model &_actual, const Model &_expected) {
        REQUIRE(_actual.SortedEntriesCount() == _expected.SortedEntriesCount());
        REQUIRE(_actual.SortedDirectoryEntries() == _expected.SortedDirectoryEntries());
        for( int i = 0; i != _expected.SortedEntriesCount(); ++i ) {
            const auto actual_hl = _actual.HighlightForSortPosition(i);
            const auto expected_hl = _expected.HighlightForSortPosition(i);
            CHECK(actual_hl == expected_hl);
            if( !_expected.EntryAtSortPosition(i).IsDotDot() )
                CHECK_FALSE(actual_hl.empty());
        }
    };

    SECTION("ApplyPatchedListing with removals and appends")
    {
        Model model;
        model.SetSortMode(sort_mode);
        model.SetHardFiltering(hard);
        model.Load(l1, Model::PanelType::Directory);

        model.ApplyPatchedListing(l2_patched, removed, 3);
        model.__InvariantCheck();
        check_highlights_match(model, expected_patched);
    }

    SECTION("PreparePatch and InstallPreparedPatch with removals and appends")
    {
        Model model;
        model.SetSortMode(sort_mode);
        model.SetHardFiltering(hard);
        model.Load(l1, Model::PanelType::Directory);

        auto snap = model.SnapshotForPatch();
        auto prepared = Model::PreparePatch(l2_patched, removed, 3, std::move(snap));
        const bool installed = model.InstallPreparedPatch(std::move(prepared));
        REQUIRE(installed);
        model.__InvariantCheck();
        check_highlights_match(model, expected_patched);
    }

    const VFSListingPtr chunk1 = ProduceDummyListing({"..", "nope_a.txt", "alpha_foo.txt"});
    const VFSListingPtr chunk2 = ProduceDummyListing({"beta_foo.txt", "nope_b.txt"});
    const VFSListingPtr chunk3 = ProduceDummyListing({"foo_gamma.txt"});
    const VFSListingPtr l_app12 = VFSListing::ProducePatchedListing(*chunk1, {}, {chunk2});
    REQUIRE(l_app12 != nullptr);
    const VFSListingPtr l_app123 = VFSListing::ProducePatchedListing(*l_app12, {}, {chunk3});
    REQUIRE(l_app123 != nullptr);

    Model expected_appended;
    expected_appended.SetSortMode(sort_mode);
    expected_appended.SetHardFiltering(hard);
    expected_appended.Load(l_app123, Model::PanelType::Directory);
    REQUIRE(expected_appended.SortedEntriesCount() == 4); // "..", alpha_foo, beta_foo, foo_gamma

    SECTION("ApplyAppendedListing preserves surviving and appended hard-text highlights")
    {
        Model model;
        model.SetSortMode(sort_mode);
        model.SetHardFiltering(hard);
        model.Load(chunk1, Model::PanelType::Directory);

        model.ApplyAppendedListing(l_app12, chunk2->Count());
        model.ApplyAppendedListing(l_app123, chunk3->Count());
        model.__InvariantCheck();
        check_highlights_match(model, expected_appended);
    }

    SECTION("PrepareAppend and TryInstallPreparedAppend across multiple chunks")
    {
        auto prepared_load =
            Model::PrepareLoad(chunk1, Model::PanelType::Directory, sort_mode, hard, TextualFilter::NoFilter());
        auto append_state = Model::MakeAppendState(prepared_load, sort_mode);

        Model model;
        model.SetSortMode(sort_mode);
        model.InstallLoad(std::move(prepared_load));

        auto prep2 = Model::PrepareAppend(l_app12, chunk2->Count(), append_state);
        const bool installed2 = model.TryInstallPreparedAppend(std::move(prep2));
        REQUIRE(installed2);

        auto prep3 = Model::PrepareAppend(l_app123, chunk3->Count(), append_state);
        const bool installed3 = model.TryInstallPreparedAppend(std::move(prep3));
        REQUIRE(installed3);

        model.__InvariantCheck();
        check_highlights_match(model, expected_appended);
    }

    SECTION("PrepareAppend starting from a first chunk with zero hard-text matches")
    {
        const VFSListingPtr empty_match_c1 = ProduceDummyListing({"..", "nope_1.txt", "nope_2.txt"});
        const VFSListingPtr match_c2 = ProduceDummyListing({"found_foo.txt", "nope_3.txt"});
        const VFSListingPtr combined = VFSListing::ProducePatchedListing(*empty_match_c1, {}, {match_c2});
        REQUIRE(combined != nullptr);

        auto prepared_load =
            Model::PrepareLoad(empty_match_c1, Model::PanelType::Directory, sort_mode, hard, TextualFilter::NoFilter());
        auto append_state = Model::MakeAppendState(prepared_load, sort_mode);

        Model model;
        model.SetSortMode(sort_mode);
        model.InstallLoad(std::move(prepared_load));
        REQUIRE(model.SortedEntriesCount() == 1); // only ".."

        auto prep2 = Model::PrepareAppend(combined, match_c2->Count(), append_state);
        const bool installed2 = model.TryInstallPreparedAppend(std::move(prep2));
        REQUIRE(installed2);

        Model expected;
        expected.SetSortMode(sort_mode);
        expected.SetHardFiltering(hard);
        expected.Load(combined, Model::PanelType::Directory);
        check_highlights_match(model, expected);
    }
}

TEST_CASE(PREFIX "InstallLoad clears clear_on_new_listing QuickSearch filter when preserve_current_view_state is set")
{
    const VFSListingPtr dir_a = ProduceDummyListing({"..", "sub_1.txt", "other_a.txt"});
    const VFSListingPtr dir_b = ProduceDummyListing({"..", "alpha.txt", "beta.txt", "sub_2.txt"});

    Model model;
    model.Load(dir_a, Model::PanelType::Directory);

    HardFilter hard;
    hard.text.text = @"sub";
    hard.text.clear_on_new_listing = true;
    hard.text.hightlight_results = true;
    model.SetHardFiltering(hard);
    REQUIRE(model.SortedEntriesCount() == 2); // "..", "sub_1.txt"

    auto prepared = Model::PrepareLoad(
        dir_b, Model::PanelType::Directory, model.SortMode(), model.HardFiltering(), model.SoftFiltering());
    prepared.preserve_current_view_state = true;
    model.InstallLoad(std::move(prepared));
    model.__InvariantCheck();

    CHECK(model.HardFiltering().text.text == nil);
    CHECK(model.SortedEntriesCount() == 4);
    CHECK(model.SortedIndexForName("alpha.txt") >= 0);
    CHECK(model.SortedIndexForName("beta.txt") >= 0);
}

TEST_CASE(PREFIX "SetSoftFiltering clears stale highlights when hightlight_results flips false")
{
    const VFSListingPtr listing = ProduceDummyListing({"..", "alpha.txt", "beta.txt"});
    Model model;
    model.Load(listing, Model::PanelType::Directory);

    TextualFilter soft;
    soft.text = @"alp";
    soft.hightlight_results = true;
    model.SetSoftFiltering(soft);
    const int alpha_pos = model.SortedIndexForName("alpha.txt");
    REQUIRE(alpha_pos >= 0);
    CHECK_FALSE(model.HighlightForSortPosition(alpha_pos).empty());

    soft.text = @"bet";
    soft.hightlight_results = false;
    model.SetSoftFiltering(soft);
    CHECK(model.HighlightForSortPosition(alpha_pos).empty());
    CHECK(model.HighlightForSortPosition(model.SortedIndexForName("beta.txt")).empty());
}

} // namespace

#undef PREFIX
