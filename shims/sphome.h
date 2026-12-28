// The folder the app keeps its files in: Documents/, Library/, and tmp/ under it hold the game data, the
// launcher's own files, and the logs, in the same layout on every platform. The launcher (apps/client) and the
// shims both read it here, so they can't disagree; the companion's Device.dataRoot and scripts/platform.sh's
// SP_DATA_ROOT are the same path from the Mac's side.
//
// It's the app's data container, except on an Apple TV. tvOS lets an app write only to Library/Caches and tmp
// (Apple's App Programming Guide for tvOS, "Local Storage for Your App Is Limited"), so there the same layout
// sits one level down, in Library/Caches/Slashplayed. tvOS may empty Library/Caches when it runs short of space
// and the app isn't running: what's lost then is fetched or made again, like after an install.
#ifndef SP_HOME_H
#define SP_HOME_H
#include <TargetConditionals.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

// Under the container, with its slash; "" where the container itself is the folder.
#if TARGET_OS_TV
#define SP_DATA_ROOT "/Library/Caches/Slashplayed"
#else
#define SP_DATA_ROOT ""
#endif

// What makes a folder. libspSystem sets its own before including this: a plain mkdir in there is its wrapper, which
// settles where the game's files are redirected to, and this runs before a game is picked (and from inside that).
#ifndef SP_HOME_MKDIR
#define SP_HOME_MKDIR(path) mkdir(path, 0755)
#endif

static inline const char *_Nonnull sp_home(void) {
#if TARGET_OS_TV
    // Made on first use: nothing else makes the folders the other platforms' containers come with. No lock: two
    // threads here at once write the same bytes, the first of them last, so a set one means a whole path.
    static char home[PATH_MAX];
    if (!__atomic_load_n(&home[0], __ATOMIC_ACQUIRE)) {
        const char *container = getenv("HOME");
        char path[PATH_MAX], sub[PATH_MAX];
        snprintf(path, sizeof path, "%s" SP_DATA_ROOT, container ? container : "");
        SP_HOME_MKDIR(path);
        const char *subs[] = {"Documents", "Library", "tmp"};
        for (int i = 0; i < 3; i++) {
            snprintf(sub, sizeof sub, "%s/%s", path, subs[i]);
            SP_HOME_MKDIR(sub);
        }
        memcpy(home + 1, path + 1, sizeof home - 1);
        __atomic_store_n(&home[0], path[0], __ATOMIC_RELEASE);
    }
    return home;
#else
    return getenv("HOME");
#endif
}

#ifdef __OBJC__
#import <Foundation/Foundation.h>
// The same for the launcher's Objective-C and Swift (spswift.h).
static inline NSString *_Nonnull sp_home_directory(void) {
#if TARGET_OS_TV
    return @(sp_home());
#else
    return NSHomeDirectory();
#endif
}
#endif
#endif
