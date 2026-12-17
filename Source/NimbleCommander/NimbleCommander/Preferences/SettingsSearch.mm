// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "SettingsSearch.h"
#include "SettingsModernUI.h"
#include <algorithm>

@implementation NCSettingsSearchMatch {
    NSString *m_PaneIdentifier;
    NSString *m_PaneTitle;
    NSString *m_SectionTitle;
    NSString *m_Title;
    NSString *m_Subtitle;
    __weak NSView *m_TargetView;
    NSInteger m_Score;
}

@synthesize paneIdentifier = m_PaneIdentifier;
@synthesize paneTitle = m_PaneTitle;
@synthesize sectionTitle = m_SectionTitle;
@synthesize title = m_Title;
@synthesize subtitle = m_Subtitle;
@synthesize targetView = m_TargetView;
@synthesize score = m_Score;

- (instancetype)initWithPaneIdentifier:(NSString *)_pane_id
                             paneTitle:(NSString *)_pane_title
                          sectionTitle:(NSString *)_section_title
                                 title:(NSString *)_title
                              subtitle:(NSString *)_subtitle
                            targetView:(nullable NSView *)_target_view
                                 score:(NSInteger)_score
{
    self = [super init];
    if( self ) {
        m_PaneIdentifier = [_pane_id copy];
        m_PaneTitle = [_pane_title copy];
        m_SectionTitle = [_section_title copy];
        m_Title = [_title copy];
        m_Subtitle = [_subtitle copy];
        m_TargetView = _target_view;
        m_Score = _score;
    }
    return self;
}

@end

@interface NCSettingsSearchEntry : NSObject
@property(nonatomic, copy) NSString *paneIdentifier;
@property(nonatomic, copy) NSString *paneTitle;
@property(nonatomic, copy) NSString *sectionTitle;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *keywords;
@property(nonatomic, weak, nullable) NSView *targetView;
@end

@implementation NCSettingsSearchEntry
@synthesize paneIdentifier;
@synthesize paneTitle;
@synthesize sectionTitle;
@synthesize title;
@synthesize keywords;
@synthesize targetView;
@end

namespace {

NSString *TrimTitle(NSString *_raw)
{
    if( _raw == nil )
        return @"";
    NSString *s = [_raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    while( [s hasSuffix:@":"] || [s hasSuffix:@"："] )
        s = [[s substringToIndex:s.length - 1]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return s;
}

NSString *FoldText(NSString *_text)
{
    if( _text.length == 0 )
        return @"";
    return [[_text stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch locale:nil]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

NSString *CollectControlKeywords(NSView *_view)
{
    if( _view == nil )
        return @"";
    NSMutableArray<NSString *> *const parts = [NSMutableArray array];
    if( [_view isKindOfClass:NSPopUpButton.class] ) {
        for( NSMenuItem *item in static_cast<NSPopUpButton *>(_view).itemArray ) {
            if( item.title.length > 0 )
                [parts addObject:item.title];
        }
    }
    else if( [_view isKindOfClass:NSButton.class] ) {
        NSString *const t = TrimTitle(static_cast<NSButton *>(_view).title);
        if( t.length > 0 )
            [parts addObject:t];
    }
    else if( [_view isKindOfClass:NSSegmentedControl.class] ) {
        NSSegmentedControl *const seg = static_cast<NSSegmentedControl *>(_view);
        for( NSInteger i = 0; i < seg.segmentCount; ++i ) {
            NSString *const lbl = [seg labelForSegment:i];
            if( lbl.length > 0 )
                [parts addObject:lbl];
        }
    }
    else {
        for( NSView *sub in _view.subviews ) {
            NSString *const sub_kw = CollectControlKeywords(sub);
            if( sub_kw.length > 0 )
                [parts addObject:sub_kw];
        }
    }
    return [parts componentsJoinedByString:@" "];
}

void WalkView(NSView *_view,
              NSString *_pane_id,
              NSString *_pane_title,
              NSString *__strong *_current_section,
              NSMutableArray<NCSettingsSearchEntry *> *_out)
{
    if( _view == nil || _view.isHidden )
        return;

    if( [_view isKindOfClass:NCSettingsSectionHeader.class] ) {
        *_current_section = TrimTitle(static_cast<NSTextField *>(_view).stringValue);
        return;
    }

    if( [_view isKindOfClass:NCSettingsRow.class] ) {
        NCSettingsRow *const row = static_cast<NCSettingsRow *>(_view);
        NSString *const title = TrimTitle(row.titleLabel.stringValue);
        if( title.length > 0 ) {
            NSMutableArray<NSString *> *const kw = [NSMutableArray array];
            if( row.subtitleLabel.stringValue.length > 0 )
                [kw addObject:row.subtitleLabel.stringValue];
            NSString *const trailing_kw = CollectControlKeywords(row.trailingView);
            if( trailing_kw.length > 0 )
                [kw addObject:trailing_kw];
            if( row.trailingView.toolTip.length > 0 )
                [kw addObject:row.trailingView.toolTip];

            NCSettingsSearchEntry *const entry = [[NCSettingsSearchEntry alloc] init];
            entry.paneIdentifier = _pane_id;
            entry.paneTitle = _pane_title;
            entry.sectionTitle = *_current_section ?: @"";
            entry.title = title;
            entry.keywords = [kw componentsJoinedByString:@" "];
            entry.targetView = row;
            [_out addObject:entry];
        }
        return;
    }

    if( [_view isKindOfClass:NCSettingsCaptionLabel.class] || [_view isKindOfClass:NCSettingsPageHeaderView.class] )
        return;

    if( [_view isKindOfClass:NSButton.class] ) {
        NSButton *const btn = static_cast<NSButton *>(_view);
        NSString *const title = TrimTitle(btn.title);
        if( title.length >= 2 && ![title isEqualToString:@"..."] ) {
            NCSettingsSearchEntry *const entry = [[NCSettingsSearchEntry alloc] init];
            entry.paneIdentifier = _pane_id;
            entry.paneTitle = _pane_title;
            entry.sectionTitle = *_current_section ?: @"";
            entry.title = title;
            entry.keywords = btn.toolTip ?: @"";
            entry.targetView = btn;
            [_out addObject:entry];
        }
        return;
    }

    if( [_view isKindOfClass:NSTableView.class] ) {
        NSTableView *const tv = static_cast<NSTableView *>(_view);
        for( NSTableColumn *col in tv.tableColumns ) {
            NSString *const title = TrimTitle(col.title);
            if( title.length >= 2 ) {
                NCSettingsSearchEntry *const entry = [[NCSettingsSearchEntry alloc] init];
                entry.paneIdentifier = _pane_id;
                entry.paneTitle = _pane_title;
                entry.sectionTitle = *_current_section ?: @"";
                entry.title = title;
                entry.keywords = @"";
                entry.targetView = tv;
                [_out addObject:entry];
            }
        }
        return;
    }

    if( [_view isKindOfClass:NSTextField.class] ) {
        NSTextField *const tf = static_cast<NSTextField *>(_view);
        if( !tf.isEditable ) {
            NSString *const title = TrimTitle(tf.stringValue);
            if( title.length >= 2 ) {
                NCSettingsSearchEntry *const entry = [[NCSettingsSearchEntry alloc] init];
                entry.paneIdentifier = _pane_id;
                entry.paneTitle = _pane_title;
                entry.sectionTitle = *_current_section ?: @"";
                entry.title = title;
                entry.keywords = tf.toolTip ?: @"";
                entry.targetView = tf;
                [_out addObject:entry];
            }
        }
        return;
    }

    for( NSView *sub in _view.subviews )
        WalkView(sub, _pane_id, _pane_title, _current_section, _out);
}

} // namespace

@implementation NCSettingsSearchIndex {
    NSMutableArray<NCSettingsSearchEntry *> *m_Entries;
}

- (instancetype)init
{
    self = [super init];
    if( self )
        m_Entries = [NSMutableArray array];
    return self;
}

- (void)reset
{
    [m_Entries removeAllObjects];
}

- (void)indexPaneWithIdentifier:(NSString *)_identifier title:(NSString *)_title rootView:(NSView *)_root_view
{
    // Always add an entry for the pane itself so searching a pane name jumps directly to it.
    NCSettingsSearchEntry *const pane_entry = [[NCSettingsSearchEntry alloc] init];
    pane_entry.paneIdentifier = _identifier;
    pane_entry.paneTitle = _title;
    pane_entry.sectionTitle = @"";
    pane_entry.title = _title;
    pane_entry.keywords = @"";
    pane_entry.targetView = nil;
    [m_Entries addObject:pane_entry];

    NSString *section = @"";
    WalkView(_root_view, _identifier, _title, &section, m_Entries);
}

- (NSArray<NCSettingsSearchMatch *> *)matchesForQuery:(NSString *)_query
{
    NSString *const folded = FoldText(_query);
    if( folded.length == 0 )
        return @[];

    NSArray<NSString *> *const raw_tokens =
        [folded componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSString *> *const tokens = [NSMutableArray arrayWithCapacity:raw_tokens.count];
    for( NSString *tok in raw_tokens )
        if( tok.length > 0 )
            [tokens addObject:tok];
    if( tokens.count == 0 )
        return @[];

    NSMutableArray<NCSettingsSearchMatch *> *const results = [NSMutableArray array];
    NSMutableSet<NSString *> *const dedup = [NSMutableSet set];

    for( NCSettingsSearchEntry *entry in m_Entries ) {
        NSString *const f_title = FoldText(entry.title);
        NSString *const f_section = FoldText(entry.sectionTitle);
        NSString *const f_pane = FoldText(entry.paneTitle);
        NSString *const f_kw = FoldText(entry.keywords);
        NSString *const combined = [NSString stringWithFormat:@"%@ %@ %@ %@", f_title, f_section, f_pane, f_kw];

        bool all_matched = true;
        NSInteger score = 0;
        for( NSString *tok in tokens ) {
            if( [f_title rangeOfString:tok].location != NSNotFound ) {
                score += [f_title hasPrefix:tok] ? 120 : 80;
            }
            else if( [f_section rangeOfString:tok].location != NSNotFound ) {
                score += 45;
            }
            else if( [f_pane rangeOfString:tok].location != NSNotFound ) {
                score += 35;
            }
            else if( [f_kw rangeOfString:tok].location != NSNotFound ) {
                score += 20;
            }
            else if( [combined rangeOfString:tok].location != NSNotFound ) {
                score += 10;
            }
            else {
                all_matched = false;
                break;
            }
        }
        if( !all_matched )
            continue;
        if( [f_title isEqualToString:folded] )
            score += 200;
        else if( [f_title hasPrefix:folded] )
            score += 80;

        NSString *const dedup_key =
            [NSString stringWithFormat:@"%@|%@|%@", entry.paneIdentifier, entry.sectionTitle, entry.title];
        if( [dedup containsObject:dedup_key] )
            continue;
        [dedup addObject:dedup_key];

        NSString *const subtitle = entry.sectionTitle.length > 0
                                       ? [NSString stringWithFormat:@"%@ › %@", entry.paneTitle, entry.sectionTitle]
                                       : entry.paneTitle;

        [results addObject:[[NCSettingsSearchMatch alloc] initWithPaneIdentifier:entry.paneIdentifier
                                                                       paneTitle:entry.paneTitle
                                                                    sectionTitle:entry.sectionTitle
                                                                           title:entry.title
                                                                        subtitle:subtitle
                                                                      targetView:entry.targetView
                                                                           score:score]];
    }

    [results sortUsingComparator:^NSComparisonResult(NCSettingsSearchMatch *_a, NCSettingsSearchMatch *_b) {
      if( _a.score != _b.score )
          return _a.score > _b.score ? NSOrderedAscending : NSOrderedDescending;
      return [_a.title localizedCaseInsensitiveCompare:_b.title];
    }];

    if( results.count > 40 )
        [results removeObjectsInRange:NSMakeRange(40, results.count - 40)];
    return results;
}

@end
