// Copyright (C) 2014-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <sys/stat.h>
#include <atomic>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <optional>
#include <variant>
#include <ankerl/unordered_dense.h>
#include <Base/spinlock.h>

#ifdef __OBJC__
#include <Foundation/Foundation.h>
#endif

namespace nc::vfs::native {

/**
 * Presumably should be used only on directories.
 */
class DisplayNamesCache
{
public:
    struct IO;
    static IO &DefaultIO();

    DisplayNamesCache(IO &_io = DefaultIO());

    static DisplayNamesCache &Instance();

    // nullopt string means that there's no dispay string for this
    std::optional<std::string_view> DisplayName(std::string_view _path);
    std::optional<std::string_view> DisplayName(const struct stat &_st, std::string_view _path);
    std::optional<std::string_view> DisplayName(ino_t _ino, dev_t _dev, std::string_view _path);

private:
    struct Filename {
        std::string_view fs_filename;
        const std::string *display_filename = nullptr; // nullptr means that there's no display name for this item
    };
    struct InFlightKey {
        dev_t dev = 0;
        ino_t ino = 0;
        const std::string *fs_filename = nullptr;
        bool operator==(const InFlightKey &) const noexcept = default;
    };
    struct InFlightKeyHash {
        size_t operator()(const InFlightKey &_k) const noexcept
        {
            const ankerl::unordered_dense::hash<uint64_t> hasher{};
            size_t h = hasher(static_cast<uint64_t>(_k.dev));
            h ^= hasher(static_cast<uint64_t>(_k.ino)) + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2);
            h ^= hasher(reinterpret_cast<uintptr_t>(_k.fs_filename)) + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2);
            return h;
        }
    };
    struct InFlightEntry {
        std::mutex mutex;
        std::condition_variable cv;
        bool done = false;
        const std::string *result = nullptr;
    };
    using InodeFilenames = std::variant<Filename, std::vector<Filename>>;
    using Inodes = ankerl::unordered_dense::map<ino_t, InodeFilenames>;
    using Devices = ankerl::unordered_dense::map<dev_t, Inodes>;

    std::optional<std::string_view> FastLookup(ino_t _ino, dev_t _dev, std::string_view _path) noexcept;
    std::optional<std::string_view> Fast_Unlocked(ino_t _ino, dev_t _dev, std::string_view _path) const noexcept;
    const std::string *Slow_Locked(std::string_view _path) const;
    void Commit_Locked(ino_t _ino, dev_t _dev, std::string_view _path, const std::string *_dispay_name);
    static const std::string *Internalize(std::string_view _string) noexcept;

    std::atomic_int m_Readers{0};
    spinlock m_ReadLock;
    spinlock m_WriteLock;
    Devices m_Devices;
    std::mutex m_InFlightLock;
    ankerl::unordered_dense::map<InFlightKey, std::shared_ptr<InFlightEntry>, InFlightKeyHash> m_InFlight;
    IO &m_IO;
};

#ifdef __OBJC__
// Support for testability with mocks
struct DisplayNamesCache::IO {
    virtual ~IO();
    virtual NSString *DisplayNameAtPath(NSString *_path);
    virtual int Stat(const char *_path, struct stat *_st);
};
#endif

} // namespace nc::vfs::native
