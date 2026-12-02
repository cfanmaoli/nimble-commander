// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Bootstrap/Actions.h>
#include <NimbleCommander/States/FilePanels/Actions/DefaultAction.h>
#include <NimbleCommander/States/FilePanels/CommandPalette.h>
#include <NimbleCommander/States/FilePanels/FinderReveal.h>
#include <NimbleCommander/States/FilePanels/PanelControllerActionsDispatcher.h>
#include <NimbleCommander/Core/ActionsShortcutsManager.h>
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <VFS/VFSListingInput.h>

#include <dirent.h>
#include <ranges>

using namespace nc::panel::command_palette;

#define PREFIX "nc::panel::command_palette "

TEST_CASE(PREFIX "The palette defaults to Cmd+P and Open With can be reassigned from Escape")
{
    [NSApplication sharedApplication];
    using nc::utility::ActionShortcut;
    namespace priority = nc::panel::view::BiddingPriority;
    nc::config::ConfigImpl config{"{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager manager{
        nc::bootstrap::g_ActionsTags, nc::bootstrap::g_DefaultActionShortcuts, config};
    const auto commands = manager.ActionTagsFromShortcut(ActionShortcut{"⌘p"});
    REQUIRE(commands);
    REQUIRE(commands->size() == 1);
    CHECK(manager.ActionFromTag(commands->front()) == "menu.command.command_palette");

    nc::panel::PanelActionsMap actions;
    actions[@selector(onOpenFileWithAppPicker:)] = std::make_unique<nc::panel::actions::PanelAction>();
    NCPanelControllerActionsDispatcher *const dispatcher =
        [[NCPanelControllerActionsDispatcher alloc] initWithController:nil
                                                            actionsMap:actions
                                               actionsShortcutsManager:manager];
    const auto event = [](NSString *_key, unsigned short _key_code, NSEventModifierFlags _modifiers) {
        return [NSEvent keyEventWithType:NSEventTypeKeyDown
                                location:NSZeroPoint
                           modifierFlags:_modifiers
                               timestamp:0
                            windowNumber:0
                                 context:nil
                              characters:_key
             charactersIgnoringModifiers:_key
                               isARepeat:NO
                                 keyCode:_key_code];
    };
    NSEvent *const escape = event(@"\x1b", 53, 0);
    NSEvent *const custom = event(@"o", 31, NSEventModifierFlagControl | NSEventModifierFlagOption);
    CHECK([dispatcher bidForHandlingKeyDown:escape forPanelView:nil] == priority::Low);
    CHECK([dispatcher bidForHandlingKeyDown:custom forPanelView:nil] == priority::Skip);
    REQUIRE(manager.SetShortcutOverride("panel.open_with_palette", ActionShortcut{"^⌥o"}));
    CHECK([dispatcher bidForHandlingKeyDown:escape forPanelView:nil] == priority::Skip);
    CHECK([dispatcher bidForHandlingKeyDown:custom forPanelView:nil] == priority::High);
}

// A target which reports its menu items as enabled or disabled
@interface NCCommandPaletteUTTarget : NSObject <NSMenuItemValidation>
@property(nonatomic) bool enable;
- (void)run:(id)_sender;
- (void)goToLocation:(id)_sender;
@end

@implementation NCCommandPaletteUTTarget
@synthesize enable;
- (void)run:(id) [[maybe_unused]] _sender
{
}
- (void)goToLocation:(id) [[maybe_unused]] _sender
{
}
- (BOOL)validateMenuItem:(NSMenuItem *) [[maybe_unused]] _item
{
    return self.enable;
}
@end

static std::vector<Candidate> CommandPaletteUTCandidates(std::initializer_list<std::pair<NSString *, NSString *>> _list)
{
    std::vector<Candidate> candidates;
    for( const auto &[title, path] : _list )
        candidates.emplace_back(title, path);
    return candidates;
}

static std::vector<std::string> CommandPaletteUTRankedTitles(NSString *_query, std::span<const Candidate> _candidates)
{
    std::vector<std::string> titles;
    for( const size_t idx : Rank(_query, _candidates) ) {
        NSString *const title =
            [[NSString alloc] initWithCharacters:reinterpret_cast<const unichar *>(_candidates[idx].title.data())
                                          length:_candidates[idx].title.size()];
        titles.emplace_back(title.UTF8String);
    }
    return titles;
}

static std::vector<std::string> CommandPaletteUTPaths(const std::vector<MenuCommand> &_commands)
{
    std::vector<std::string> paths;
    for( const MenuCommand &command : _commands )
        paths.emplace_back(command.path.UTF8String);
    return paths;
}

TEST_CASE(PREFIX "FuzzyScore matches subsequences only")
{
    CHECK(FuzzyScore(u"", u"anything") == 0);
    CHECK(FuzzyScore(u"cpy", u"copy to...").has_value());
    CHECK(FuzzyScore(u"copy", u"copy").has_value());
    CHECK_FALSE(FuzzyScore(u"ypc", u"copy").has_value()); // wrong order
    CHECK_FALSE(FuzzyScore(u"copyy", u"copy").has_value());
    CHECK_FALSE(FuzzyScore(u"x", u"copy").has_value());
    CHECK_FALSE(FuzzyScore(u"a", u"").has_value());
}

TEST_CASE(PREFIX "The palette includes opted-in locations without including other menu payloads")
{
    [NSApplication sharedApplication];
    NCCommandPaletteUTTarget *const target = [[NCCommandPaletteUTTarget alloc] init];
    target.enable = true;
    NSMenu *const root = [[NSMenu alloc] initWithTitle:@"Menu Bar"];
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@"Go"];
    [root addItemWithTitle:@"Go" action:nil keyEquivalent:@""].submenu = menu;
    NSMenuItem *const location = [menu addItemWithTitle:@"Project" action:@selector(goToLocation:) keyEquivalent:@""];
    location.target = target;
    location.representedObject = @"/tmp/projects";
    NSMenuItem *const tool = [menu addItemWithTitle:@"External Tool" action:@selector(run:) keyEquivalent:@""];
    tool.target = target;
    tool.representedObject = @"tool";
    CHECK(CollectMenuCommands(root, {}).empty());
    const auto commands = CollectMenuCommands(root, { .location_action = @selector(goToLocation:) });
    REQUIRE(commands.size() == 1);
    CHECK(commands.front().item == location);
    CHECK(commands.front().enabled);
}

TEST_CASE(PREFIX "Reveal in Finder applies to real items in native listings")
{
    struct LocalHost : VFSHost {
        LocalHost() : VFSHost("", nullptr, "Finder eligibility test") {}
        bool IsNativeFS() const noexcept override { return true; }
    };
    const auto item = [](const VFSHostPtr &_host, std::string _name) {
        nc::vfs::ListingInput input;
        input.hosts[0] = _host;
        input.directories[0] = "/";
        input.filenames.emplace_back(std::move(_name));
        input.unix_modes.emplace_back(S_IFDIR | 0755);
        input.unix_types.emplace_back(DT_DIR);
        return VFSListingItem{VFSListing::Build(std::move(input)), 0};
    };
    const auto local = std::make_shared<LocalHost>();
    const auto folder = item(local, "project");
    const auto dotdot = item(local, "..");
    const auto remote = item(VFSHost::DummyHost(), "remote");
    CHECK(nc::panel::CanRevealInFinder(std::array{folder}));
    CHECK_FALSE(nc::panel::CanRevealInFinder(std::array{dotdot}));
    CHECK_FALSE(nc::panel::CanRevealInFinder(std::array{folder, remote}));
    CHECK_FALSE(nc::panel::CanRevealInFinder({}));
}

TEST_CASE(PREFIX "FuzzyScore prefers prefixes, word starts and consecutive characters")
{
    // A prefix beats the same letters in the middle of a word
    CHECK(*FuzzyScore(u"re", u"refresh") > *FuzzyScore(u"re", u"compare folders"));
    // Consecutive characters beat scattered ones
    CHECK(*FuzzyScore(u"cop", u"copy to...") > *FuzzyScore(u"cop", u"compress..."));
    // Word starts beat letters inside words
    CHECK(*FuzzyScore(u"in", u"copy item name") > *FuzzyScore(u"in", u"find next"));
}

TEST_CASE(PREFIX "Matching is case-, diacritic- and whitespace-insensitive")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"Copy To...", @"Command › Copy To..."},
        {@"Café Menu", @"Help › Café Menu"},
    });
    CHECK(CommandPaletteUTRankedTitles(@"COPY", candidates) == std::vector<std::string>{"copy to..."});
    CHECK(CommandPaletteUTRankedTitles(@"copy to", candidates) == std::vector<std::string>{"copy to..."});
    CHECK(CommandPaletteUTRankedTitles(@"  copy\tto ", candidates) == std::vector<std::string>{"copy to..."});
    CHECK(CommandPaletteUTRankedTitles(@"cafe", candidates) == std::vector<std::string>{"cafe menu"});
    CHECK(CommandPaletteUTRankedTitles(@"CAFÉ", candidates) == std::vector<std::string>{"cafe menu"});
}

TEST_CASE(PREFIX "Rank puts the best matches first")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"Compress...", @"Command › Compress..."},
        {@"Close Window", @"File › Close Window"},
        {@"Copy Item Name", @"Command › Copy Item Name"},
        {@"Copy To...", @"Command › Copy To..."},
    });
    // Both "Copy" items match equally well, the shorter title goes first, "Compress" needs a gap
    CHECK(CommandPaletteUTRankedTitles(@"cop", candidates) ==
          std::vector<std::string>{"copy to...", "copy item name", "compress..."});
}

TEST_CASE(PREFIX "Rank prefers word starts over letters inside words")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"Find Next", @"File › Find Next"},
        {@"Copy Item Name", @"Command › Copy Item Name"},
    });
    CHECK(CommandPaletteUTRankedTitles(@"in", candidates) == std::vector<std::string>{"copy item name", "find next"});
}

TEST_CASE(PREFIX "Rank matches the menu path when the title alone doesn't match")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"By Name", @"View › Sorting › By Name"},
        {@"Swap Panels", @"View › Swap Panels"},
        {@"New Window", @"File › New Window"},
    });
    CHECK(CommandPaletteUTRankedTitles(@"sorting name", candidates) == std::vector<std::string>{"by name"});
    // A match within the title beats a match that needs the menu path
    CHECK(CommandPaletteUTRankedTitles(@"new", candidates) == std::vector<std::string>{"new window"});
    CHECK(CommandPaletteUTRankedTitles(@"window", candidates) == std::vector<std::string>{"new window"});
    const auto view = CommandPaletteUTRankedTitles(@"view", candidates);
    CHECK(view == std::vector<std::string>{"by name", "swap panels"});
}

TEST_CASE(PREFIX "Rank gives a match within the title a bonus over a match that needs the menu path")
{
    // Without the bonus, "sort" at a word start in the path of "By Name" would beat "sort" inside a word of the title
    // "Resort Items"
    const auto candidates = CommandPaletteUTCandidates({
        {@"By Name", @"View › Sorting › By Name"},
        {@"Resort Items", @"Edit › Resort Items"},
    });
    CHECK(CommandPaletteUTRankedTitles(@"sort", candidates) == std::vector<std::string>{"resort items", "by name"});
    CHECK(*CandidateScore(u"sort", candidates[1]) > *CandidateScore(u"sort", candidates[0]));
}

TEST_CASE(PREFIX "IsBlankQuery")
{
    CHECK(IsBlankQuery(@""));
    CHECK(IsBlankQuery(@" "));
    CHECK(IsBlankQuery(@" \t\n "));
    CHECK_FALSE(IsBlankQuery(@" a"));
    CHECK_FALSE(IsBlankQuery(@"."));
}

TEST_CASE(PREFIX "Rank puts disabled commands after enabled ones")
{
    std::vector<Candidate> candidates;
    candidates.emplace_back(@"Copy", @"Edit › Copy", false);
    candidates.emplace_back(@"Copy Item Name", @"Command › Copy Item Name", true);
    CHECK(CommandPaletteUTRankedTitles(@"copy", candidates) == std::vector<std::string>{"copy item name", "copy"});
}

TEST_CASE(PREFIX "Rank keeps the menu order for an empty query and for ties")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"Gamma", @"Edit › Gamma"},
        {@"Beta", @"File › Beta"},
        {@"Alfa", @"File › Alfa"},
    });
    CHECK(Rank(@"", candidates) == std::vector<size_t>{0, 1, 2});
    CHECK(Rank(@"   ", candidates) == std::vector<size_t>{0, 1, 2});
    const auto twins = CommandPaletteUTCandidates({
        {@"Open", @"File › Open"},
        {@"Open", @"Go › Open"},
    });
    CHECK(Rank(@"open", twins) == std::vector<size_t>{0, 1});
}

TEST_CASE(PREFIX "RecentCommands")
{
    RecentCommands recent{3};
    CHECK(recent.Keys().empty());
    recent.Add("a");
    recent.Add("b");
    recent.Add("a"); // moves to the front instead of duplicating
    CHECK(std::ranges::equal(recent.Keys(), std::vector<std::string>{"a", "b"}));
    recent.Add("c");
    recent.Add("d"); // drops the oldest one
    CHECK(std::ranges::equal(recent.Keys(), std::vector<std::string>{"d", "c", "a"}));
}

TEST_CASE(PREFIX "OrderForEmptyQuery puts the recently used commands first")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"New Window", @"File › New Window"},
        {@"Copy", @"Edit › Copy"},
        {@"Paste", @"Edit › Paste"},
        {@"Refresh", @"View › Refresh"},
    });
    RecentCommands recent;
    SECTION("Nothing used yet")
    {
        const auto order = OrderForEmptyQuery(candidates, recent);
        CHECK(order.recent.empty());
        CHECK(order.others == std::vector<size_t>{0, 1, 2, 3});
    }
    SECTION("Some used, one of them is not in the menu anymore")
    {
        recent.Add("Edit › Paste");
        recent.Add("Gone › Command");
        recent.Add("View › Refresh");
        const auto order = OrderForEmptyQuery(candidates, recent);
        CHECK(order.recent == std::vector<size_t>{3, 2});
        CHECK(order.others == std::vector<size_t>{0, 1});
    }
}

TEST_CASE(PREFIX "OrderForEmptyQuery leaves disabled recently used commands in menu order")
{
    std::vector<Candidate> candidates;
    candidates.emplace_back(@"New Window", @"File › New Window", true);
    candidates.emplace_back(@"Paste", @"Edit › Paste", false);
    candidates.emplace_back(@"Refresh", @"View › Refresh", true);
    RecentCommands recent;
    recent.Add("View › Refresh");
    recent.Add("Edit › Paste");
    const auto order = OrderForEmptyQuery(candidates, recent);
    CHECK(order.recent == std::vector<size_t>{2});
    CHECK(order.others == std::vector<size_t>{0, 1});
}

TEST_CASE(PREFIX "Recently used commands are found by their tag after their title has changed")
{
    RecentCommands recent;
    {
        std::vector<Candidate> before;
        before.emplace_back(@"Show Hidden Files", @"View › Show Hidden Files", true, "tag:13020");
        before.emplace_back(@"Refresh", @"View › Refresh", true);
        CHECK(before[0].key == "tag:13020");
        CHECK(before[1].key == "View › Refresh"); // no key given, the path is used
        recent.Add(before[0].key);
    }
    std::vector<Candidate> after;
    after.emplace_back(@"Refresh", @"View › Refresh", true);
    after.emplace_back(@"Hide Hidden Files", @"View › Hide Hidden Files", true, "tag:13020");
    const auto order = OrderForEmptyQuery(after, recent);
    CHECK(order.recent == std::vector<size_t>{1});
    CHECK(order.others == std::vector<size_t>{0});
}

TEST_CASE(PREFIX "RecentKeys uses unique non-zero tags and the menu path otherwise")
{
    const auto command = [](NSString *_path, NSInteger _tag) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:@"Item" action:@selector(run:) keyEquivalent:@""];
        item.tag = _tag;
        return MenuCommand{.item = item, .path = _path, .enabled = true};
    };
    const std::vector<MenuCommand> commands = {
        command(@"View › Show Hidden Files", 13'020),
        command(@"File › Untagged", 0),
        command(@"Go › Twin A", 77),
        command(@"Go › Twin B", 77),
    };
    CHECK(RecentKeys(commands) ==
          std::vector<std::string>{"tag:13020", "File › Untagged", "Go › Twin A", "Go › Twin B"});
    CHECK(RecentKeys({}).empty());
}

TEST_CASE(PREFIX "CollectMenuCommands")
{
    [NSApplication sharedApplication];
    NCCommandPaletteUTTarget *const enabled_target = [[NCCommandPaletteUTTarget alloc] init];
    enabled_target.enable = true;
    NCCommandPaletteUTTarget *const disabled_target = [[NCCommandPaletteUTTarget alloc] init];
    disabled_target.enable = false;

    const auto add = [](NSMenu *_menu, NSString *_title, id _target) -> NSMenuItem * {
        NSMenuItem *const item = [_menu addItemWithTitle:_title action:@selector(run:) keyEquivalent:@""];
        item.target = _target;
        return item;
    };
    const auto add_submenu = [](NSMenu *_menu, NSString *_title) -> NSMenu * {
        NSMenuItem *const holder = [_menu addItemWithTitle:_title action:nil keyEquivalent:@""];
        NSMenu *const submenu = [[NSMenu alloc] initWithTitle:_title];
        holder.submenu = submenu;
        return submenu;
    };

    NSMenu *const root = [[NSMenu alloc] initWithTitle:@"Main"];
    NSMenu *const file = add_submenu(root, @"File");
    add(file, @"New Window", enabled_target);
    [file addItem:NSMenuItem.separatorItem];
    add(file, @"Print", disabled_target);
    add(file, @"Hidden", enabled_target).hidden = true;
    add(file, @"Alternate", enabled_target).alternate = true;
    [file addItemWithTitle:@"No Action" action:nil keyEquivalent:@""];
    add(file, @"", enabled_target); // no title
    add(file, @"Palette", enabled_target);
    add(file, @"With View", enabled_target).view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
    NSMenu *const links = add_submenu(file, @"Links");
    add(links, @"Create Link", enabled_target);
    NSMenu *const open_with = add_submenu(file, @"Open With");
    add(open_with, @"Some App", enabled_target);
    NSMenu *const empty = add_submenu(file, @"Empty");
    (void)empty;

    NSMenu *const go = add_submenu(root, @"Go");
    add(go, @"Home", enabled_target);
    add(go, @"A Favorite", enabled_target).representedObject = @"/some/path";
    NSMenu *const hidden_submenu = add_submenu(go, @"Hidden Submenu");
    add(hidden_submenu, @"Inside Hidden", enabled_target);
    [go itemWithTitle:@"Hidden Submenu"].hidden = true;

    NSMenu *const window = add_submenu(root, @"Window");
    add(window, @"Minimize", enabled_target);
    NSWindow *const some_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 10, 10)
                                                              styleMask:NSWindowStyleMaskBorderless
                                                                backing:NSBackingStoreBuffered
                                                                  defer:true];
    some_window.releasedWhenClosed = false;
    NSMenuItem *const window_item = [window addItemWithTitle:@"Some Window"
                                                      action:@selector(makeKeyAndOrderFront:)
                                               keyEquivalent:@""];
    window_item.target = some_window;

    NSMenuItem *const palette_item = [file itemWithTitle:@"Palette"];
    NSMenu *const excluded_menus[] = {open_with};
    NSMenuItem *const excluded_items[] = {palette_item};
    const auto commands =
        CollectMenuCommands(root, CollectOptions{.excluded_menus = excluded_menus, .excluded_items = excluded_items});

    CHECK(CommandPaletteUTPaths(commands) == std::vector<std::string>{"File › New Window",
                                                                      "File › Print",
                                                                      "File › Alternate",
                                                                      "File › Links › Create Link",
                                                                      "Go › Home",
                                                                      "Window › Minimize"});
    REQUIRE(commands.size() == 6);
    CHECK(commands[0].item == [file itemWithTitle:@"New Window"]);
    CHECK(commands[0].enabled);
    CHECK_FALSE(commands[1].enabled); // validated against its target
    CHECK(commands[3].enabled);

    SECTION("Validation can be turned off")
    {
        [file itemWithTitle:@"Print"].enabled = true;
        file.autoenablesItems = false;
        const auto unvalidated = CollectMenuCommands(root, CollectOptions{.validate = false});
        const auto print = std::ranges::find_if(
            unvalidated, [](const MenuCommand &_c) { return [_c.path isEqualToString:@"File › Print"]; });
        REQUIRE(print != unvalidated.end());
        CHECK(print->enabled);
    }
    SECTION("Excluding a submenu's holder item drops the submenu's items")
    {
        NSMenuItem *const links_holder = [file itemWithTitle:@"Links"];
        NSMenuItem *const excluded_holders[] = {links_holder};
        const auto without_links = CollectMenuCommands(root, CollectOptions{.excluded_items = excluded_holders});
        CHECK(std::ranges::none_of(without_links, [](const MenuCommand &_c) {
            return [_c.path isEqualToString:@"File › Links › Create Link"];
        }));
        CHECK(std::ranges::any_of(
            without_links, [](const MenuCommand &_c) { return [_c.path isEqualToString:@"File › New Window"]; }));
    }
    SECTION("The whole menu can be excluded")
    {
        NSMenu *const excluded_root[] = {root};
        CHECK(CollectMenuCommands(root, CollectOptions{.excluded_menus = excluded_root}).empty());
    }
}

TEST_CASE(PREFIX "ShortcutTitle")
{
    static const std::pair<const char *, int> actions[] = {
        {"menu.command.copy_file_name", 15'030},
        {"menu.command.link_edit", 15'210},
    };
    static const std::pair<const char *, const char *> shortcuts[] = {
        {"menu.command.copy_file_name", "⇧⌘c"},
        {"menu.command.link_edit", ""},
    };
    nc::config::ConfigImpl config{R"({"hotkeyOverrides_v1": {}})",
                                  std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    const nc::core::ActionsShortcutsManager manager{actions, shortcuts, config};

    NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:@"Item" action:nil keyEquivalent:@""];
    SECTION("Known tag uses the shortcuts manager, not the stale key equivalent")
    {
        item.tag = 15'030;
        item.keyEquivalent = @"x";
        item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⇧⌘C"]);
    }
    SECTION("Known tag without a shortcut")
    {
        item.tag = 15'210;
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@""]);
    }
    SECTION("Unknown tag falls back to the key equivalent, an uppercase letter implies Shift")
    {
        item.tag = 0;
        item.keyEquivalent = @"Z";
        item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⇧⌘Z"]);
        CHECK([ShortcutTitle(item, nullptr) isEqualToString:@"⇧⌘Z"]);
    }
    SECTION("Backspace and Forward Delete key equivalents are shown as these keys")
    {
        item.tag = 0;
        item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        item.keyEquivalent = @"\u0008"; // NSBackspaceCharacter, what Backspace is set as
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⌘⌫"]);
        item.keyEquivalent = @"\u007f"; // NSDeleteCharacter, what Forward Delete is set as
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⌘⌦"]);
    }
    SECTION("No key equivalent")
    {
        item.tag = 0;
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@""]);
    }
}

#undef PREFIX
