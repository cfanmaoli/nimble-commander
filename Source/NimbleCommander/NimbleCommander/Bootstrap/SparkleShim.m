// Copyright (C) 2020-2023 Michael Kazakov. Subject to GNU General Public License version 3.
#include "SparkleShim.h"
#import <Cocoa/Cocoa.h>
#include <Sparkle/Sparkle.h>

#ifdef __NC_VERSION_NONMAS__

@interface NCSparkleUpdaterProxy : NSObject <NSMenuItemValidation>
- (SPUStandardUpdaterController *)ensureUpdater;
- (IBAction)checkForUpdates:(id)sender;
@end

@implementation NCSparkleUpdaterProxy {
    SPUStandardUpdaterController *m_Controller;
}

+ (instancetype)sharedIfConfigured
{
    static NCSparkleUpdaterProxy *proxy = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      // Sparkle refuses to start, and shows an error at launch, without the EdDSA public key that
      // verifies updates. Until a build carries our key, leave the updater off; "Check for Updates..."
      // then stays disabled.
      NSString *const public_key = [NSBundle.mainBundle objectForInfoDictionaryKey:@"SUPublicEDKey"];
      if( public_key.length != 0 )
          proxy = [[NCSparkleUpdaterProxy alloc] init];
    });
    return proxy;
}

- (SPUStandardUpdaterController *)ensureUpdater
{
    if( !m_Controller )
        m_Controller = [[SPUStandardUpdaterController alloc] initWithUpdaterDelegate:nil userDriverDelegate:nil];
    return m_Controller;
}

- (IBAction)checkForUpdates:(id)sender
{
    [[self ensureUpdater] checkForUpdates:sender];
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem
{
    if( m_Controller && [m_Controller respondsToSelector:@selector(validateMenuItem:)] )
        return [(id<NSMenuItemValidation>)m_Controller validateMenuItem:menuItem];
    return YES;
}

@end

#endif

SPUStandardUpdaterController *NCBootstrapSharedSUUpdaterInstance(void)
{
#ifdef __NC_VERSION_NONMAS__
    return [[NCSparkleUpdaterProxy sharedIfConfigured] ensureUpdater];
#else
    return nil;
#endif
}

id NCBootstrapSUUpdaterMenuTarget(void)
{
#ifdef __NC_VERSION_NONMAS__
    return [NCSparkleUpdaterProxy sharedIfConfigured];
#else
    return nil;
#endif
}

SEL NCBootstrapSUUpdaterAction(void)
{
    return @selector(checkForUpdates:);
}

void NCBootstrapStartSUUpdaterIfNeeded(void)
{
#ifdef __NC_VERSION_NONMAS__
    (void)[[NCSparkleUpdaterProxy sharedIfConfigured] ensureUpdater];
#endif
}
