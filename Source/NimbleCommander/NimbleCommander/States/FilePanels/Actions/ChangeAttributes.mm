// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ChangeAttributes.h"
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <VFS/VFS.h>
#include "../PanelController.h"
#include <Panel/PanelData.h>
#include "../PanelView.h"
#include "../../MainWindowController.h"
#include <Operations/AttrsChangingDialog.h>
#include <Operations/AttrsChanging.h>
#include "Helpers.h"

namespace nc::panel::actions {

static const auto g_DeselectConfigFlag = "filePanel.general.deselectItemsAfterFileOperations";

ChangeAttributes::ChangeAttributes(nc::config::Config &_config) : m_Config(_config)
{
}

bool ChangeAttributes::Predicate(PanelController *_target) const
{
    // checks that there's an item or items to operate on, they have the same host and that host supports changing
    // attributes
    VFSHostPtr host;
    const nc::panel::data::Model &data = _target.data;
    if( data.Stats().selected_entries_amount == 0 ) {
        // Simplest form - nothing is selected, just get the focused item and check it
        const VFSListingItem item = _target.view.item;
        if( !item || item.IsDotDot() )
            return false;
        host = item.Host();
    }
    else if( data.Listing().HasCommonHost() ) {
        // There are selected items => need to check them, but the listing has the common host => get it from the
        // listing
        host = data.Listing().Host();
    }
    else {
        // The most expensive check - need to check each selected item
        for( const unsigned ind : data.SortedDirectoryEntries() ) {
            if( data.VolatileDataAtRawPosition(ind).is_selected() )
                if( const VFSListingItem e = data.EntryAtRawPosition(ind) ) {
                    if( host == nullptr ) {
                        host = e.Host();
                    }
                    else if( host != e.Host() ) {
                        return false; // Can't operate on a set of different hosts
                    }
                }
        }
    }
    if( !host )
        return false; // failsafe - something is wrong

    return [NCOpsAttrsChangingDialog canEditAnythingInHost:*host];
}

void ChangeAttributes::Perform(PanelController *_target, [[maybe_unused]] id _sender) const
{
    auto items = _target.selectedEntriesOrFocusedEntry;
    if( ![NCOpsAttrsChangingDialog canEditAnythingInItems:items] )
        return;

    const auto host = items.front().Host();
    const bool deselect = m_Config.GetBool(g_DeselectConfigFlag);
    __weak PanelController *weak_panel = _target;

    auto present = [weak_panel, deselect](
                       std::vector<VFSListingItem> _items, std::vector<VFSUser> _users, std::vector<VFSGroup> _groups) {
        PanelController *const target = weak_panel;
        if( target == nil )
            return;
        const auto sheet = [[NCOpsAttrsChangingDialog alloc] initWithItems:std::move(_items)
                                                                     users:std::move(_users)
                                                                    groups:std::move(_groups)];
        const auto handler = ^(NSModalResponse returnCode) {
          if( returnCode != NSModalResponseOK )
              return;
          PanelController *const cur = weak_panel;
          if( cur == nil )
              return;

          const auto op = std::make_shared<nc::ops::AttrsChanging>(sheet.command);
          op->ObserveUnticketed(nc::ops::Operation::NotifyAboutCompletion, [weak_panel] {
              dispatch_to_main_queue([weak_panel] {
                  if( PanelController *const pc = weak_panel )
                      [pc refreshPanel];
              });
          });

          if( deselect ) {
              const auto deselector = std::make_shared<const DeselectorViaOpNotification>(cur);
              op->SetItemStatusCallback(
                  [deselector](nc::ops::ItemStateReport _report) { deselector->Handle(_report); });
          }

          [cur.mainWindowController enqueueOperation:op];
        };

        [target.mainWindowController beginSheet:sheet.window completionHandler:handler];
    };

    if( host->IsNativeFS() ) {
        auto users = host->FetchUsers().value_or(std::vector<VFSUser>{});
        auto groups = host->FetchGroups().value_or(std::vector<VFSGroup>{});
        present(std::move(items), std::move(users), std::move(groups));
        return;
    }

    dispatch_to_background([items = std::move(items), host, present = std::move(present)]() mutable {
        auto users = host->FetchUsers().value_or(std::vector<VFSUser>{});
        auto groups = host->FetchGroups().value_or(std::vector<VFSGroup>{});
        dispatch_to_main_queue([items = std::move(items),
                                users = std::move(users),
                                groups = std::move(groups),
                                present = std::move(present)]() mutable {
            present(std::move(items), std::move(users), std::move(groups));
        });
    });
}

} // namespace nc::panel::actions
