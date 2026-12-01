// Copyright (C) 2020-2023 Michael Kazakov. Subject to GNU General Public License version 3.
#include "SparkleShim.h"
#include <Sparkle/Sparkle.h>

SPUStandardUpdaterController *NCBootstrapSharedSUUpdaterInstance(void)
{
#ifdef __NC_VERSION_NONMAS__
    static SPUStandardUpdaterController *ctrl = nil;
    // Sparkle refuses to start, and shows an error at launch, without the EdDSA public key that
    // verifies updates. Until a build carries our key, leave the updater off; "Check for Updates..."
    // then stays disabled.
    NSString *const public_key = [NSBundle.mainBundle objectForInfoDictionaryKey:@"SUPublicEDKey"];
    if( !ctrl && public_key.length != 0 )
        ctrl = [[SPUStandardUpdaterController alloc] initWithUpdaterDelegate:nil userDriverDelegate:nil];
    return ctrl;
#else
    return nil;
#endif
}

SEL NCBootstrapSUUpdaterAction(void)
{
    return @selector(checkForUpdates:);
}
