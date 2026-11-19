#import <AppKit/AppKit.h>

#include <QString>

// Finder in front with the file selected, in a window already showing its folder when there is one.
bool revealInFinder(const QString &path)
{
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:path.toNSString()];
        if (!url) return false;
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
        return true;
    }
}
