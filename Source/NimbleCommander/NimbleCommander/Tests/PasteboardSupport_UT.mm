// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/States/FilePanels/Helpers/Pasteboard.h>
#include <Cocoa/Cocoa.h>
#include <atomic>
#include <chrono>
#include <filesystem>
#include <string>
#include <sys/stat.h>
#include <vector>

#define PREFIX "nc::panel::PasteboardSupport "

using nc::panel::PasteboardSupport;
using namespace std::literals;

// Behaves like the apps which put empty placeholders onto the pasteboard and provide the actual contents only when
// asked for a coordinated read, e.g. the clipboard of RDP clients.
@interface NCPasteboardSupportUTPlaceholder : NSObject <NSFilePresenter>
- (instancetype)initWithURL:(NSURL *)_url contents:(NSData *)_contents;
@property(nonatomic) dispatch_semaphore_t gate;     // if set, the contents is provided only after it's signalled
@property(nonatomic) dispatch_semaphore_t provided; // if set, it's signalled once the contents is provided
@property(nonatomic, readonly) bool entered;        // true once relinquishPresentedItemToReader: has been entered
@end

@implementation NCPasteboardSupportUTPlaceholder {
    NSURL *m_URL;
    NSData *m_Contents;
    NSOperationQueue *m_Queue;
    std::atomic<bool> m_Entered;
}
@synthesize gate;
@synthesize provided;

- (bool)entered
{
    return m_Entered.load(std::memory_order_acquire);
}

- (instancetype)initWithURL:(NSURL *)_url contents:(NSData *)_contents
{
    self = [super init];
    if( self ) {
        m_URL = _url;
        m_Contents = _contents;
        m_Queue = [[NSOperationQueue alloc] init];
        m_Queue.maxConcurrentOperationCount = 1;
    }
    return self;
}

- (NSURL *)presentedItemURL
{
    return m_URL;
}

- (NSOperationQueue *)presentedItemOperationQueue
{
    return m_Queue;
}

- (void)relinquishPresentedItemToReader:(void (^)(void (^_Nullable)()))_reader
{
    m_Entered.store(true, std::memory_order_release);
    if( self.gate != nil )
        dispatch_semaphore_wait(self.gate, DISPATCH_TIME_FOREVER);
    [m_Contents writeToURL:m_URL atomically:false];
    _reader(nil);
    if( self.provided != nil )
        dispatch_semaphore_signal(self.provided);
}
@end

namespace {

NSURL *URLFor(const std::filesystem::path &_path)
{
    return [NSURL fileURLWithFileSystemRepresentation:_path.c_str()
                                          isDirectory:std::filesystem::is_directory(_path)
                                        relativeToURL:nil];
}

NCPasteboardSupportUTPlaceholder *MakePlaceholder(const std::filesystem::path &_path, NSData *_contents)
{
    [NSData.data writeToURL:URLFor(_path) atomically:false];
    NCPasteboardSupportUTPlaceholder *const placeholder =
        [[NCPasteboardSupportUTPlaceholder alloc] initWithURL:URLFor(_path) contents:_contents];
    [NSFileCoordinator addFilePresenter:placeholder];
    return placeholder;
}

} // namespace

TEST_CASE(PREFIX "CoordinateReading lets the presenters fill the placeholders before reading them")
{
    const TempTestDir dir;
    NSData *const contents = [@"Hello, World!" dataUsingEncoding:NSUTF8StringEncoding];
    NSArray *const placeholders = @[
        MakePlaceholder(dir.directory / "first.txt", contents),
        MakePlaceholder(dir.directory / "second.txt", contents)
    ];

    const bool done = PasteboardSupport::CoordinateReading(
        @[URLFor(dir.directory / "first.txt"), URLFor(dir.directory / "second.txt")], [] { return false; });
    for( NCPasteboardSupportUTPlaceholder *const placeholder in placeholders )
        [NSFileCoordinator removeFilePresenter:placeholder];

    CHECK(done);
    CHECK(std::filesystem::file_size(dir.directory / "first.txt") == contents.length);
    CHECK(std::filesystem::file_size(dir.directory / "second.txt") == contents.length);
}

TEST_CASE(PREFIX "CoordinateReading finds the placeholders inside the directories")
{
    const TempTestDir dir;
    const auto folder = dir.directory / "folder";
    std::filesystem::create_directories(folder / "subfolder");
    NSData *const contents = [@"Hello, World!" dataUsingEncoding:NSUTF8StringEncoding];
    std::vector<std::filesystem::path> paths;
    NSMutableArray *const placeholders = [NSMutableArray array];
    for( int i = 0; i < 20; ++i ) {
        paths.emplace_back((i % 2 == 0 ? folder : folder / "subfolder") / std::to_string(i));
        [placeholders addObject:MakePlaceholder(paths.back(), contents)];
    }

    const bool done = PasteboardSupport::CoordinateReading(@[URLFor(folder)], [] { return false; });
    for( NCPasteboardSupportUTPlaceholder *const placeholder in placeholders )
        [NSFileCoordinator removeFilePresenter:placeholder];

    CHECK(done);
    for( const auto &path : paths )
        CHECK(std::filesystem::file_size(path) == contents.length);
}

TEST_CASE(PREFIX "CoordinateReading stops waiting once cancelled")
{
    const TempTestDir dir;
    NCPasteboardSupportUTPlaceholder *const placeholder =
        MakePlaceholder(dir.directory / "file.txt", [@"Hello, World!" dataUsingEncoding:NSUTF8StringEncoding]);
    placeholder.gate = dispatch_semaphore_create(0);
    placeholder.provided = dispatch_semaphore_create(0);

    const auto started = std::chrono::steady_clock::now();
    const bool done = PasteboardSupport::CoordinateReading(@[URLFor(dir.directory / "file.txt")],
                                                           [placeholder] { return placeholder.entered; });
    const auto elapsed = std::chrono::steady_clock::now() - started;

    dispatch_semaphore_signal(placeholder.gate);
    const auto provided = dispatch_semaphore_wait(
        placeholder.provided, dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(10 * NSEC_PER_SEC)));
    [NSFileCoordinator removeFilePresenter:placeholder];

    CHECK_FALSE(done);
    CHECK(elapsed < 5s);
    CHECK(provided == 0);
}

TEST_CASE(PREFIX "CoordinateReading does not skip sibling subfolders after symlinks")
{
    const TempTestDir dir;
    const auto folder = dir.directory / "folder";
    const auto outside = dir.directory / "outside";
    std::filesystem::create_directories(folder);
    std::filesystem::create_directories(outside);

    NSData *const contents = [@"Hello, World!" dataUsingEncoding:NSUTF8StringEncoding];
    REQUIRE([contents writeToURL:URLFor(outside / "file.txt") atomically:false]);

    NSMutableArray<NCPasteboardSupportUTPlaceholder *> *const presenters = [NSMutableArray array];
    const auto outside_placeholder = outside / "target.txt";
    [presenters addObject:MakePlaceholder(outside_placeholder, contents)];

    std::filesystem::create_symlink(outside / "file.txt", folder / "link0");
    std::filesystem::create_directory_symlink(outside, folder / "link1");
    std::filesystem::create_symlink(outside / "file.txt", folder / "link2");
    std::filesystem::create_directory_symlink(outside, folder / "link3");

    std::vector<std::filesystem::path> placeholder_paths;
    for( int i = 0; i < 6; ++i ) {
        const auto sub = folder / ("d" + std::to_string(i));
        std::filesystem::create_directories(sub);
        const auto placeholder_path = sub / "p.txt";
        [presenters addObject:MakePlaceholder(placeholder_path, contents)];
        placeholder_paths.push_back(placeholder_path);
    }

    const bool done = PasteboardSupport::CoordinateReading(@[URLFor(folder)], [] { return false; });
    for( NCPasteboardSupportUTPlaceholder *const presenter in presenters )
        [NSFileCoordinator removeFilePresenter:presenter];

    CHECK(done);
    for( const auto &path : placeholder_paths ) {
        CAPTURE(path.string());
        CHECK(std::filesystem::file_size(path) == contents.length);
    }
    CHECK(std::filesystem::file_size(outside_placeholder) == 0);
}

TEST_CASE(PREFIX "CoordinateReading skips unreadable nested folders and vanished entries while hydrating siblings")
{
    const TempTestDir dir;
    const auto folder = dir.directory / "folder";
    const auto unreadable = folder / "a_unreadable";
    const auto sibling = folder / "b_sibling";
    std::filesystem::create_directories(unreadable);
    std::filesystem::create_directories(sibling);

    NSData *const contents = [@"Hello, World!" dataUsingEncoding:NSUTF8StringEncoding];
    const auto sibling_placeholder = sibling / "p.txt";
    NCPasteboardSupportUTPlaceholder *const presenter = MakePlaceholder(sibling_placeholder, contents);

    REQUIRE(::chmod(unreadable.c_str(), 0000) == 0);
    struct RestorePermissions {
        std::filesystem::path path;
        ~RestorePermissions() { ::chmod(path.c_str(), 0755); }
    } restore_guard{unreadable};

    const auto missing = dir.directory / "does_not_exist.txt";
    NSURL *const missing_url = [NSURL fileURLWithPath:@(missing.c_str()) isDirectory:NO];

    const bool done = PasteboardSupport::CoordinateReading(@[missing_url, URLFor(folder)], [] { return false; });
    [NSFileCoordinator removeFilePresenter:presenter];

    CHECK(done);
    CHECK(std::filesystem::file_size(sibling_placeholder) == contents.length);
}
