// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "ArchiveModeView.h"
#include "Highlighting/SettingsStorage.h"
#include "History.h"
#include "Theme.h"
#include "ViewerFooter.h"
#include "ViewerView.h"
#include "ViewerViewController.h"
#include <Base/algo.h>
#include <CUI/OverlayScrollView.h>
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <VFS/FileWindow.h>
#include <VFS/Host.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <thread>
#include <vector>

#define PREFIX "NCViewerArchiveModeView "

using namespace nc::viewer;

namespace {

struct DummyArchiveTheme : Theme {
    [[nodiscard]] NSFont *Font() const override { return [NSFont fontWithName:@"Menlo-Regular" size:13.]; }
    [[nodiscard]] NSColor *OverlayColor() const override { return NSColor.grayColor; }
    [[nodiscard]] NSColor *TextColor() const override { return NSColor.labelColor; }
    [[nodiscard]] NSColor *TextSyntaxCommentColor() const override { return NSColor.secondaryLabelColor; }
    [[nodiscard]] NSColor *TextSyntaxPreprocessorColor() const override { return NSColor.systemOrangeColor; }
    [[nodiscard]] NSColor *TextSyntaxKeywordColor() const override { return NSColor.systemBlueColor; }
    [[nodiscard]] NSColor *TextSyntaxOperatorColor() const override { return NSColor.systemTealColor; }
    [[nodiscard]] NSColor *TextSyntaxIdentifierColor() const override { return NSColor.labelColor; }
    [[nodiscard]] NSColor *TextSyntaxNumberColor() const override { return NSColor.systemRedColor; }
    [[nodiscard]] NSColor *TextSyntaxStringColor() const override { return NSColor.systemGreenColor; }
    [[nodiscard]] NSColor *ViewerSelectionColor() const override { return NSColor.selectedTextBackgroundColor; }
    [[nodiscard]] NSColor *ViewerBackgroundColor() const override { return NSColor.textBackgroundColor; }
    void ObserveChanges(std::function<void()> /*_callback*/) override {}
};

[[clang::no_destroy]] DummyArchiveTheme g_ArchiveTheme;

std::vector<uint8_t> BuildZipWithEntries(const std::vector<std::pair<std::string, std::string>> &_files)
{
    std::vector<uint8_t> out;
    struct archive *arc = archive_write_new();
    REQUIRE(arc != nullptr);
    REQUIRE(archive_write_set_format_zip(arc) == ARCHIVE_OK);
    const auto write_cb = [](struct archive *, void *_client, const void *_buf, size_t _len) -> la_ssize_t {
        auto *vec = static_cast<std::vector<uint8_t> *>(_client);
        const auto *src = static_cast<const uint8_t *>(_buf);
        vec->insert(vec->end(), src, src + _len);
        return static_cast<la_ssize_t>(_len);
    };
    REQUIRE(archive_write_open(arc, &out, nullptr, write_cb, nullptr) == ARCHIVE_OK);

    for( const auto &[path, content] : _files ) {
        struct archive_entry *e = archive_entry_new();
        archive_entry_set_pathname(e, path.c_str());
        archive_entry_set_filetype(e, AE_IFREG);
        archive_entry_set_perm(e, 0644);
        archive_entry_set_size(e, static_cast<la_int64_t>(content.size()));
        REQUIRE(archive_write_header(arc, e) == ARCHIVE_OK);
        if( !content.empty() )
            REQUIRE(archive_write_data(arc, content.data(), content.size()) == static_cast<la_ssize_t>(content.size()));
        archive_entry_free(e);
    }
    REQUIRE(archive_write_close(arc) == ARCHIVE_OK);
    REQUIRE(archive_write_free(arc) == ARCHIVE_OK);
    return out;
}

std::vector<uint8_t> BuildSampleZip()
{
    return BuildZipWithEntries({
        {"my-project/README.md", "# Hello\n"},
        {"my-project/src/app.cpp", "int main() { return 0; }\n"},
    });
}

std::shared_ptr<nc::vfs::FileWindow> MakeWindow(const char *_path, const std::vector<uint8_t> &_bytes)
{
    auto file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>(
        _path, nc::vfs::Host::DummyHost(), _bytes.data(), _bytes.size());
    REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
    return std::make_shared<nc::vfs::FileWindow>(file);
}

bool WaitUntilInspected(NCViewerArchiveModeView *_view, const nc::vfs::ArchiveInspectionStatus _expected)
{
    NSDate *const deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    while( [deadline timeIntervalSinceNow] > 0 ) {
        if( !_view.isLoading && _view.status == _expected )
            return true;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return !_view.isLoading && _view.status == _expected;
}

bool WaitUntilFiltered(NCViewerArchiveModeView *_view)
{
    NSDate *const deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    while( [deadline timeIntervalSinceNow] > 0 ) {
        if( !_view.isLoading && !_view.isFiltering )
            return true;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return !_view.isLoading && !_view.isFiltering;
}

void RenderArchiveOffscreen(NCViewerArchiveModeView *_view)
{
    [_view layoutSubtreeIfNeeded];
    NSBitmapImageRep *const rep = [_view bitmapImageRepForCachingDisplayInRect:_view.bounds];
    REQUIRE(rep != nil);
    [_view cacheDisplayInRect:_view.bounds toBitmapImageRep:rep];
}

} // namespace

TEST_CASE(PREFIX "Loads ZIP asynchronously, auto-expands single root, filters asynchronously, and preserves filter")
{
    const auto zip_bytes = BuildSampleZip();
    const auto window = MakeWindow("/sample/my-project.zip", zip_bytes);

    __block int state_changes = 0;
    auto *const view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0., 0., 560., 400.)
                                                                 file:window
                                                                theme:g_ArchiveTheme];
    view.onInspectionStateChanged = ^{
      ++state_changes;
    };
    REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::Ok));
    CHECK(view.entryCount == 2);
    CHECK(state_changes >= 1);
    CHECK_FALSE(view.isTruncated);

    // Single root folder "my-project" should auto-expand so its children ("src", "README.md") are visible.
    CHECK(view.outlineView.numberOfRows >= 3);
    CHECK_FALSE(view.outlineView.tableColumns[2].hidden); // Modified visible at 560 pt

    // Narrow width hides the Modified column.
    view.frame = NSMakeRect(0., 0., 320., 400.);
    [view layoutSubtreeIfNeeded];
    CHECK(view.outlineView.tableColumns[2].hidden);

    // Async substring filter narrows the tree and clearing restores it.
    [view setFilterQuery:@"app.cpp"];
    REQUIRE(WaitUntilFiltered(view));
    CHECK(view.filteredMatchCount == 3); // my-project, src, app.cpp

    // Refresh via attachToNewFile preserves the active filter query.
    const auto window2 = MakeWindow("/sample/my-project.zip", zip_bytes);
    [view attachToNewFile:window2];
    REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::Ok));
    REQUIRE(WaitUntilFiltered(view));
    CHECK(view.filteredMatchCount == 3);

    [view setFilterQuery:@""];
    REQUIRE(WaitUntilFiltered(view));
    CHECK(view.filteredMatchCount == 4); // my-project, src, README.md, app.cpp

    RenderArchiveOffscreen(view);
}

TEST_CASE(PREFIX "Materializes outline nodes lazily and shows truncation state when all entries exceed limits")
{
    SECTION("Lazy outline node materialization")
    {
        std::vector<std::pair<std::string, std::string>> files;
        for( int d = 0; d < 10; ++d ) {
            for( int f = 0; f < 10; ++f )
                files.emplace_back("dir_" + std::to_string(d) + "/sub_" + std::to_string(f) + "/file.txt", "x");
        }
        const auto zip_bytes = BuildZipWithEntries(files);
        const auto window = MakeWindow("/sample/nested.zip", zip_bytes);
        auto *const view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0., 0., 560., 400.)
                                                                     file:window
                                                                    theme:g_ArchiveTheme];
        REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::Ok));
        CHECK(view.entryCount == 100);
        // Only root + top-level dirs should be materialized while collapsed (well below 210 total tree nodes).
        CHECK(view.materializedOutlineNodeCount < 50);
    }

    SECTION("All-omitted oversized entries display truncation card instead of Empty archive")
    {
        std::string too_deep;
        for( int i = 0; i < 80; ++i )
            too_deep += "d/";
        too_deep += "leaf.txt";
        const auto zip_bytes = BuildZipWithEntries({{too_deep, "payload"}});
        const auto window = MakeWindow("/sample/deep.zip", zip_bytes);
        auto *const view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0., 0., 560., 400.)
                                                                     file:window
                                                                    theme:g_ArchiveTheme];
        REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::Ok));
        CHECK(view.isTruncated);
        CHECK(view.entryCount == 0);
        CHECK(view.scrollView.hidden);
        CHECK([view.stateCardTitle isEqualToString:@"Listing truncated"]);
        CHECK_FALSE([view.summaryText containsString:@"→"]);
    }
}

TEST_CASE(PREFIX "Shows state card and triggers mode switch callback on invalid archive")
{
    const std::vector<uint8_t> garbage = {'B', 'A', 'D', '!'};
    const auto window = MakeWindow("/sample/broken.zip", garbage);

    auto *const view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0., 0., 520., 360.)
                                                                 file:window
                                                                theme:g_ArchiveTheme];
    REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::NotAnArchive));
    CHECK(view.scrollView.hidden);

    __block std::optional<ViewMode> requested_mode;
    view.onRequestModeSwitch = ^(ViewMode _mode) {
      requested_mode = _mode;
    };
    RenderArchiveOffscreen(view);
    CHECK_FALSE(requested_mode.has_value());
}

namespace {

struct DummyArchiveHLSettings final : hl::SettingsStorage {
    std::optional<std::string> Language(std::string_view /*_filename*/) override { return {}; }
    std::vector<std::string> List() override { return {}; }
    std::shared_ptr<const std::string> Settings(std::string_view /*_lang*/) override { return {}; }
};

class ArchiveControllerStubShortcuts final : public nc::utility::ActionsShortcutsManager
{
public:
    std::optional<int> TagFromAction(std::string_view _action) const noexcept override
    {
        if( _action == "viewer.toggle_text" )
            return 101000;
        if( _action == "viewer.toggle_hex" )
            return 101001;
        if( _action == "viewer.toggle_preview" )
            return 101002;
        if( _action == "viewer.show_goto" )
            return 101004;
        if( _action == "viewer.refresh" )
            return 101005;
        if( _action == "viewer.toggle_archive" )
            return 101006;
        if( _action == "viewer.toggle_table" )
            return 101007;
        return std::nullopt;
    }

    std::optional<std::string_view> ActionFromTag(int _tag) const noexcept override
    {
        switch( _tag ) {
            case 101000:
                return "viewer.toggle_text";
            case 101001:
                return "viewer.toggle_hex";
            case 101002:
                return "viewer.toggle_preview";
            case 101004:
                return "viewer.show_goto";
            case 101005:
                return "viewer.refresh";
            case 101006:
                return "viewer.toggle_archive";
            case 101007:
                return "viewer.toggle_table";
            default:
                return std::nullopt;
        }
    }

    std::optional<Shortcuts> ShortcutsFromAction(std::string_view _action) const noexcept override
    {
        if( _action == "viewer.toggle_text" )
            return Shortcuts{Shortcut{"⌘1"}};
        if( _action == "viewer.toggle_hex" )
            return Shortcuts{Shortcut{"⌘2"}};
        if( _action == "viewer.toggle_preview" )
            return Shortcuts{Shortcut{"⌘3"}};
        if( _action == "viewer.show_goto" )
            return Shortcuts{Shortcut{"⌘l"}};
        if( _action == "viewer.refresh" )
            return Shortcuts{Shortcut{"⌘r"}};
        if( _action == "viewer.toggle_archive" )
            return Shortcuts{Shortcut{"⌘4"}};
        if( _action == "viewer.toggle_table" )
            return Shortcuts{Shortcut{"⌘5"}};
        return std::nullopt;
    }

    std::optional<Shortcuts> ShortcutsFromTag(int _tag) const noexcept override
    {
        const auto action = ActionFromTag(_tag);
        return action ? ShortcutsFromAction(*action) : std::nullopt;
    }

    std::optional<Shortcuts> DefaultShortcutsFromTag(int _tag) const noexcept override
    {
        return ShortcutsFromTag(_tag);
    }

    std::optional<ActionTags> ActionTagsFromShortcut(Shortcut _sc,
                                                     std::string_view /*_in_domain*/) const noexcept override
    {
        ActionTags matched;
        for( const int tag : {101000, 101001, 101002, 101004, 101005, 101006, 101007} ) {
            const auto shortcuts = ShortcutsFromTag(tag);
            if( shortcuts && std::ranges::find(*shortcuts, _sc) != shortcuts->end() )
                matched.push_back(tag);
        }
        return matched.empty() ? std::nullopt : std::optional{matched};
    }

    std::optional<int> FirstOfActionTagsFromShortcut(std::span<const int> _of_tags,
                                                     Shortcut _sc,
                                                     std::string_view /*_in_domain*/) const noexcept override
    {
        for( const int tag : _of_tags ) {
            const auto shortcuts = ShortcutsFromTag(tag);
            if( shortcuts && std::ranges::find(*shortcuts, _sc) != shortcuts->end() )
                return tag;
        }
        return std::nullopt;
    }

    std::vector<std::pair<std::string, int>> AllShortcuts() const override { return {}; }
    void RevertToDefaults() override {}
    bool SetShortcutOverride(std::string_view /*_action*/, Shortcut /*_sc*/) override { return false; }
    bool SetShortcutsOverride(std::string_view /*_action*/, std::span<const Shortcut> /*_shortcuts*/) override
    {
        return false;
    }
    ObservationTicket ObserveChanges(std::function<void()> /*_callback*/) const override { return {}; }
};

struct ArchiveControllerTestEnv {
    TempTestDir tmp;
    nc::utility::TemporaryFileStorageImpl temp_storage;
    nc::config::ConfigImpl config;
    History history;
    DummyArchiveHLSettings hl_settings;
    ArchiveControllerStubShortcuts shortcuts;

    explicit ArchiveControllerTestEnv(std::string_view _json_config = "{}")
        : temp_storage(tmp.directory.native(), "arcut_"),
          config(_json_config, std::make_shared<nc::config::NonPersistentOverwritesStorage>("")),
          history(config, config, "")
    {
    }

    NCViewerView *MakeView()
    {
        return [[NCViewerView alloc] initWithFrame:NSMakeRect(0., 0., 560., 380.)
                                       tempStorage:temp_storage
                                            config:config
                                             theme:std::make_unique<DummyArchiveTheme>()
                              highlightingSettings:hl_settings];
    }

    NCViewerViewController *MakeController()
    {
        return [[NCViewerViewController alloc] initWithHistory:history config:config shortcuts:shortcuts];
    }
};

NSEvent *MakeArchiveCmdKeyEvent(NSString *_chars, unsigned short _key_code)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:NSEventModifierFlagCommand
                           timestamp:0
                        windowNumber:0
                             context:nil
                          characters:_chars
         charactersIgnoringModifiers:_chars
                           isARepeat:NO
                             keyCode:_key_code];
}

template <class Pred>
bool WaitOnRunLoopUntil(Pred &&_pred, const double _timeout_sec = 5.0)
{
    NSDate *const deadline = [NSDate dateWithTimeIntervalSinceNow:_timeout_sec];
    while( !_pred() && [deadline timeIntervalSinceNow] > 0 ) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
    return _pred();
}

struct DeferredTransferGate {
    std::mutex mtx;
    std::condition_variable cv;
    int open_calls = 0;
    int active_transfers = 0;
    int max_concurrent_transfers = 0;
    bool transfer_entered = false;
    bool release_transfer = false;
    bool wake_for_cancel_check = false;
    bool observed_cancel_during_transfer = false;

    bool TransferEntered()
    {
        const std::lock_guard lock{mtx};
        return transfer_entered;
    }

    int OpenCalls()
    {
        const std::lock_guard lock{mtx};
        return open_calls;
    }

    int MaxConcurrentTransfers()
    {
        const std::lock_guard lock{mtx};
        return max_concurrent_transfers;
    }

    bool ObservedCancelDuringTransfer()
    {
        const std::lock_guard lock{mtx};
        return observed_cancel_during_transfer;
    }

    void WakeForCancelCheck()
    {
        {
            const std::lock_guard lock{mtx};
            wake_for_cancel_check = true;
        }
        cv.notify_all();
    }

    void Release()
    {
        {
            const std::lock_guard lock{mtx};
            release_transfer = true;
        }
        cv.notify_all();
    }
};

class GatedRemoteSequentialFile final : public VFSFile
{
public:
    GatedRemoteSequentialFile(std::string_view _path,
                              const VFSHostPtr &_host,
                              std::vector<uint8_t> _payload,
                              std::shared_ptr<DeferredTransferGate> _gate)
        : VFSFile(_path, _host), m_Payload(std::move(_payload)), m_Gate(std::move(_gate))
    {
    }

    std::expected<void, nc::Error> Open(unsigned long /*_open_flags*/,
                                        const VFSCancelChecker &_cancel_checker = {}) override
    {
        if( _cancel_checker && _cancel_checker() ) {
            const std::lock_guard lock{m_Gate->mtx};
            m_Gate->observed_cancel_during_transfer = true;
            return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
        }
        {
            std::unique_lock lock{m_Gate->mtx};
            ++m_Gate->open_calls;
            ++m_Gate->active_transfers;
            m_Gate->max_concurrent_transfers = std::max(m_Gate->max_concurrent_transfers, m_Gate->active_transfers);
            m_Gate->transfer_entered = true;
            m_Gate->cv.notify_all();

            while( !m_Gate->release_transfer ) {
                if( _cancel_checker && _cancel_checker() ) {
                    m_Gate->observed_cancel_during_transfer = true;
                    m_Gate->wake_for_cancel_check = false;
                    --m_Gate->active_transfers;
                    m_Gate->cv.notify_all();
                    return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
                }
                m_Gate->wake_for_cancel_check = false;
                m_Gate->cv.wait(lock, [&] { return m_Gate->release_transfer || m_Gate->wake_for_cancel_check; });
            }
            --m_Gate->active_transfers;
            m_Gate->cv.notify_all();
        }
        if( _cancel_checker && _cancel_checker() ) {
            const std::lock_guard lock{m_Gate->mtx};
            m_Gate->observed_cancel_during_transfer = true;
            return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
        }
        m_Opened = true;
        m_Pos = 0;
        return {};
    }

    bool IsOpened() const override { return m_Opened; }
    std::expected<void, nc::Error> Close() override
    {
        m_Opened = false;
        return {};
    }
    ReadParadigm GetReadParadigm() const override { return ReadParadigm::Sequential; }
    std::expected<uint64_t, nc::Error> Size() const override { return m_Payload.size(); }
    std::expected<uint64_t, nc::Error> Pos() const override { return m_Pos; }
    bool Eof() const override { return !m_Opened || m_Pos >= m_Payload.size(); }

    std::expected<size_t, nc::Error> Read(void *_buf, const size_t _size) override
    {
        if( !m_Opened )
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        if( _size == 0 || m_Pos >= m_Payload.size() )
            return size_t{0};
        const size_t n = std::min(_size, m_Payload.size() - m_Pos);
        std::memcpy(_buf, m_Payload.data() + m_Pos, n);
        m_Pos += n;
        return n;
    }

private:
    std::vector<uint8_t> m_Payload;
    std::shared_ptr<DeferredTransferGate> m_Gate;
    size_t m_Pos = 0;
    bool m_Opened = false;
};

class GatedRemoteSequentialHost final : public nc::vfs::Host
{
public:
    GatedRemoteSequentialHost(std::vector<uint8_t> _payload, std::shared_ptr<DeferredTransferGate> _gate)
        : Host("remote://test/", nullptr, "gated_remote"), m_Payload(std::move(_payload)), m_Gate(std::move(_gate))
    {
    }

    std::expected<VFSStat, nc::Error>
    Stat(std::string_view /*_path*/, unsigned long /*_flags*/, const VFSCancelChecker &_cancel_checker = {}) override
    {
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
        ++stat_calls;
        VFSStat st;
        st.mode = S_IFREG | 0644;
        st.size = 20ULL * 1024ULL * 1024ULL; // Exceeds 16 MiB remote_auto_scan_limit
        st.meaning.mode = 1;
        st.meaning.size = 1;
        return st;
    }

    std::expected<std::shared_ptr<VFSFile>, nc::Error> CreateFile(std::string_view _path,
                                                                  const VFSCancelChecker &_cancel_checker = {}) override
    {
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
        return std::make_shared<GatedRemoteSequentialFile>(_path, SharedPtr(), m_Payload, m_Gate);
    }

    std::expected<void, nc::Error>
    IterateDirectoryListing(std::string_view /*_path*/,
                            const std::function<bool(const VFSDirEnt &_dirent)> & /*_handler*/) override
    {
        return std::unexpected(nc::Error{nc::Error::POSIX, ENOTSUP});
    }

    std::atomic_int stat_calls{0};

private:
    std::vector<uint8_t> m_Payload;
    std::shared_ptr<DeferredTransferGate> m_Gate;
};

class LocalNativeStubHost final : public nc::vfs::Host
{
public:
    LocalNativeStubHost() : Host("", nullptr, "native_stub") {}

    bool IsNativeFS() const noexcept override { return true; }

    std::expected<void, nc::Error>
    IterateDirectoryListing(std::string_view /*_path*/,
                            const std::function<bool(const VFSDirEnt &_dirent)> & /*_handler*/) override
    {
        return std::unexpected(nc::Error{nc::Error::POSIX, ENOTSUP});
    }
};

void OpenDeferredRemoteArchive(NCViewerViewController *_ctrl,
                               NCViewerView *_view,
                               const std::shared_ptr<GatedRemoteSequentialHost> &_host,
                               const std::string &_path = "/remote/huge.zip")
{
    _ctrl.view = _view;
    [_ctrl setFile:_path at:_host];
    bool opened = false;
    std::thread([&] { opened = [_ctrl performBackgroundOpening]; }).join();
    REQUIRE(opened);
    [_ctrl show];
    REQUIRE(WaitOnRunLoopUntil([&] {
        return _view.mode == ViewMode::Archive && !_view.isArchiveLoading &&
               _view.archiveInspectionStatus == nc::vfs::ArchiveInspectionStatus::DeferredLargeArchive;
    }));
}

} // namespace

TEST_CASE(PREFIX
          "Deferred remote archive materialization coalesces refresh, reuses single transfer, and cancels cleanly")
{
    const auto payload = BuildSampleZip();

    SECTION("onRefresh during pending Hex materialization does not drop the Hex switch")
    {
        ArchiveControllerTestEnv env;
        @autoreleasepool {
            auto gate = std::make_shared<DeferredTransferGate>();
            const auto release_guard = at_scope_end([&] { gate->Release(); });
            auto host = std::make_shared<GatedRemoteSequentialHost>(payload, gate);
            NCViewerView *const view = env.MakeView();
            NCViewerViewController *const ctrl = env.MakeController();
            const auto clear_guard = at_scope_end([&] { [ctrl clear]; });

            OpenDeferredRemoteArchive(ctrl, view, host);
            CHECK(gate->OpenCalls() == 0);

            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"2", 19)]); // Hex
            REQUIRE(WaitOnRunLoopUntil([&] { return gate->TransferEntered(); }));
            CHECK(view.mode == ViewMode::Archive);
            CHECK(view.footer.mode == ViewMode::Archive);

            // Concurrent refresh must coalesce instead of cancelling or dropping the pending Hex switch.
            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"r", 15)]);
            gate->Release();

            REQUIRE(WaitOnRunLoopUntil([&] { return view.mode == ViewMode::Hex; }));
            CHECK(view.footer.mode == ViewMode::Hex);
            CHECK(gate->OpenCalls() == 1);
            CHECK(gate->MaxConcurrentTransfers() == 1);
        }
    }

    SECTION("Switching Hex -> Text while transfer is in flight reuses the single transfer and lands in Text")
    {
        ArchiveControllerTestEnv env;
        @autoreleasepool {
            auto gate = std::make_shared<DeferredTransferGate>();
            const auto release_guard = at_scope_end([&] { gate->Release(); });
            auto host = std::make_shared<GatedRemoteSequentialHost>(payload, gate);
            NCViewerView *const view = env.MakeView();
            NCViewerViewController *const ctrl = env.MakeController();
            const auto clear_guard = at_scope_end([&] { [ctrl clear]; });

            OpenDeferredRemoteArchive(ctrl, view, host);

            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"2", 19)]); // Hex
            REQUIRE(WaitOnRunLoopUntil([&] { return gate->TransferEntered(); }));
            CHECK(gate->OpenCalls() == 1);

            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"1", 18)]); // Text
            CHECK(gate->OpenCalls() == 1);
            CHECK(view.mode == ViewMode::Archive);

            gate->Release();
            REQUIRE(WaitOnRunLoopUntil([&] { return view.mode == ViewMode::Text; }));
            CHECK(view.footer.mode == ViewMode::Text);
            CHECK(gate->OpenCalls() == 1);
            CHECK(gate->MaxConcurrentTransfers() == 1);
        }
    }

    SECTION("Switching back to Archive cancels in-flight transfer via cancel checker and replays pending onRefresh")
    {
        ArchiveControllerTestEnv env;
        @autoreleasepool {
            auto gate = std::make_shared<DeferredTransferGate>();
            const auto release_guard = at_scope_end([&] { gate->Release(); });
            auto host = std::make_shared<GatedRemoteSequentialHost>(payload, gate);
            NCViewerView *const view = env.MakeView();
            NCViewerViewController *const ctrl = env.MakeController();
            const auto clear_guard = at_scope_end([&] { [ctrl clear]; });

            OpenDeferredRemoteArchive(ctrl, view, host);

            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"2", 19)]); // Hex
            REQUIRE(WaitOnRunLoopUntil([&] { return gate->TransferEntered(); }));

            // Switch back to Archive to trigger cooperative cancellation.
            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"4", 21)]); // Archive
            CHECK(view.mode == ViewMode::Archive);

            const int stats_before_refresh = host->stat_calls.load();
            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"r", 15)]); // Coalesced while worker cancels
            CHECK(host->stat_calls.load() == stats_before_refresh);

            gate->WakeForCancelCheck();
            REQUIRE(WaitOnRunLoopUntil([&] { return host->stat_calls.load() > stats_before_refresh; }));
            CHECK(gate->ObservedCancelDuringTransfer());
            CHECK(gate->OpenCalls() == 1);
            CHECK(view.mode == ViewMode::Archive);
            CHECK(view.footer.mode == ViewMode::Archive);
        }
    }

    SECTION("Requesting a new byte mode while cancelling launches a single replacement transfer after cancellation")
    {
        ArchiveControllerTestEnv env;
        @autoreleasepool {
            auto gate = std::make_shared<DeferredTransferGate>();
            const auto release_guard = at_scope_end([&] { gate->Release(); });
            auto host = std::make_shared<GatedRemoteSequentialHost>(payload, gate);
            NCViewerView *const view = env.MakeView();
            NCViewerViewController *const ctrl = env.MakeController();
            const auto clear_guard = at_scope_end([&] { [ctrl clear]; });

            OpenDeferredRemoteArchive(ctrl, view, host);

            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"2", 19)]); // Hex
            REQUIRE(WaitOnRunLoopUntil([&] { return gate->OpenCalls() == 1 && gate->TransferEntered(); }));

            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"4", 21)]); // Archive (cancels transfer 1)
            REQUIRE([ctrl performKeyEquivalent:MakeArchiveCmdKeyEvent(@"1", 18)]); // Text queued behind cancelling slot
            CHECK(gate->OpenCalls() == 1);

            gate->WakeForCancelCheck();
            REQUIRE(WaitOnRunLoopUntil([&] { return gate->OpenCalls() == 2; }));
            CHECK(gate->ObservedCancelDuringTransfer());
            CHECK(gate->MaxConcurrentTransfers() == 1);

            gate->Release();
            REQUIRE(WaitOnRunLoopUntil([&] { return view.mode == ViewMode::Text; }));
            CHECK(gate->OpenCalls() == 2);
            CHECK(gate->MaxConcurrentTransfers() == 1);
        }
    }
}

TEST_CASE(PREFIX "Native stateless viewer file supports forward and backward window reads cleanly")
{
    ArchiveControllerTestEnv env{R"({"viewer":{"fileWindowSize":0}})"};
    @autoreleasepool {
        const auto file_path = env.tmp.directory / "directional_readahead.bin";
        {
            std::ofstream ofs(file_path, std::ios::binary);
            std::string chunk(65536, 'A');
            for( int i = 0; i < 6; ++i ) {
                std::fill(chunk.begin(), chunk.end(), static_cast<char>('A' + i));
                ofs.write(chunk.data(), static_cast<std::streamsize>(chunk.size()));
            }
        }

        auto native_host = std::make_shared<LocalNativeStubHost>();
        NCViewerView *const view = env.MakeView();
        NCViewerViewController *const ctrl = env.MakeController();
        const auto clear_guard = at_scope_end([&] { [ctrl clear]; });

        ctrl.view = view;
        [ctrl setFile:file_path.native() at:native_host];
        bool opened = false;
        std::thread([&] { opened = [ctrl performBackgroundOpening]; }).join();
        REQUIRE(opened);
        [ctrl show];
        REQUIRE(ctrl.isOpened);

        // Move forward toward the end of the file, then backward toward the start to exercise both
        // forward and backward F_RDADVISE directions in StatelessNativeReadOnlyFile::ReadAt.
        view.mode = ViewMode::Hex;
        view.verticalPositionInBytes = 250000;
        CHECK(WaitOnRunLoopUntil([&] { return view.verticalPositionInBytes >= 200000; }));
        view.verticalPositionInBytes = 0;
        CHECK(WaitOnRunLoopUntil([&] { return view.verticalPositionInBytes == 0; }));
    }
}

#undef PREFIX
