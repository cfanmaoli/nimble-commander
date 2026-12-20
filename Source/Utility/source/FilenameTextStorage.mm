// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <Utility/FilenameTextStorage.h>
#include <Utility/FilenameTextNavigation.h>
#include <Utility/ObjCpp.h>

@interface NCFilenameTextStorage ()
@property(nonatomic, strong) NSMutableAttributedString *backingStore;
@property(nonatomic, strong) NSMutableDictionary *attributes;
@end

@implementation NCFilenameTextStorage

@synthesize backingStore;
@synthesize attributes;

- (instancetype)init
{
    self = [super init];
    if( self ) {
        self.backingStore = [NSMutableAttributedString new];
        self.attributes = [@{} mutableCopy];
    }
    return self;
}

- (NSString *)string
{
    return self.backingStore.string;
}

- (NSDictionary *)attributesAtIndex:(NSUInteger)location effectiveRange:(NSRangePointer)range
{
    return [self.backingStore attributesAtIndex:location effectiveRange:range];
}

- (void)replaceCharactersInRange:(NSRange)range withString:(NSString *)str
{
    [self beginEditing];
    [self.backingStore replaceCharactersInRange:range withString:str];
    [self edited:NSTextStorageEditedCharacters
                 range:range
        changeInLength:static_cast<NSInteger>(str.length) - static_cast<NSInteger>(range.length)];
    [self endEditing];
}

- (void)setAttributes:(NSDictionary *)attrs range:(NSRange)range
{
    [self beginEditing];
    [self.backingStore setAttributes:attrs range:range];
    [self edited:NSTextStorageEditedAttributes range:range changeInLength:0];
    [self endEditing];
}

- (NSUInteger)nextWordFromIndex:(NSUInteger)location forward:(BOOL)isForward
{
    if( isForward )
        return nc::utility::FilenameTextNavigation::NavigateToNextWord(self.string, location);
    else
        return nc::utility::FilenameTextNavigation::NavigateToPreviousWord(self.string, location);
}

@end

@implementation NCFilenameTextCell {
    NSTextView *m_FieldEditor;
    bool m_IsBuilding;
}

- (NSTextView *)fieldEditorForView:(NSView *)aControlView
{
    if( !m_FieldEditor ) {
        if( m_IsBuilding )
            return nil;
        m_IsBuilding = true;

        const auto default_fe = [aControlView.window fieldEditor:true forObject:aControlView];
        if( !nc::objc_cast<NSTextView>(default_fe) )
            return nil;

        const auto archived_fe = [NSKeyedArchiver archivedDataWithRootObject:default_fe
                                                       requiringSecureCoding:false
                                                                       error:nil];
        const id copied_fe =
            [NSKeyedUnarchiver unarchivedObjectOfClass:NSTextView.class fromData:archived_fe error:nil];
        m_FieldEditor = nc::objc_cast<NSTextView>(copied_fe);
        [m_FieldEditor.layoutManager replaceTextStorage:[[NCFilenameTextStorage alloc] init]];
    }
    return m_FieldEditor;
}

@end
