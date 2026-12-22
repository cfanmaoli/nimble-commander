// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS.h>
#include <Utility/UTI.h>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace nc::core {

class LauchServicesHandlers
{
public:
    static constexpr size_t kDeduplicateThreshold = 32;

    LauchServicesHandlers();
    LauchServicesHandlers(const VFSListingItem &_item, const nc::utility::UTIDB &_uti_db);
    LauchServicesHandlers(std::string_view _item_path, VFSHost &_host, const nc::utility::UTIDB &_uti_db);
    LauchServicesHandlers(const std::vector<LauchServicesHandlers> &_handlers_to_merge);

    // Selects representative items when _items.size() > kDeduplicateThreshold by deduplicating on
    // (is_dir, host_is_native, ascii_lowercase_extension) so huge selections avoid thousands of
    // redundant LaunchServices IPC calls.
    static std::vector<size_t> SelectRepresentativeItemIndices(std::span<const VFSListingItem> _items);
    static std::vector<size_t> SelectRepresentativePathIndices(std::span<const std::string> _paths);

    // Queries only the default handler for an item, avoiding full URLsForApplicationsToOpenURL enumeration.
    [[nodiscard]] static std::string
    DefaultHandlerPathForItem(std::string_view _item_path, VFSHost &_host, const nc::utility::UTIDB &_uti_db);

    [[nodiscard]] const std::vector<std::string> &HandlersPaths() const noexcept;
    [[nodiscard]] const std::string &DefaultHandlerPath() const noexcept; // may be empty after merge
    [[nodiscard]] const std::string &CommonUTI() const noexcept;          // may be empty after merge

private:
    std::vector<std::string> m_Paths;
    std::string m_UTI;
    std::string m_DefaultHandlerPath;
};

class LaunchServiceHandler
{
public:
    LaunchServiceHandler(const std::string &_handler_path); // may throw on fetch error

    [[nodiscard]] const std::string &Path() const noexcept;
    [[nodiscard]] NSString *Name() const noexcept;
    [[nodiscard]] NSImage *Icon() const noexcept;
    [[nodiscard]] NSString *Version() const noexcept;
    [[nodiscard]] NSString *Identifier() const noexcept;

    [[nodiscard]] bool SetAsDefaultHandlerForUTI(const std::string &_uti) const;

private:
    std::string m_Path;
    NSString *m_AppName;
    NSImage *m_AppIcon;
    NSString *m_AppVersion;
    NSString *m_AppID;
};

} // namespace nc::core
