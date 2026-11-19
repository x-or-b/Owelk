#pragma once

#include <QString>
#include <functional>

// A file shown selected in the system's file manager: Finder, File Explorer, or on Linux the desktop's own
// (org.freedesktop.FileManager1, which Files, Dolphin, Nemo, Caja and Thunar answer). When the file is gone its
// folder opens instead (the nearest one still there), and so does the folder when the file manager cannot select.
namespace FileReveal {
void reveal(const QString &path);
// Tests take the files here instead of the file manager; an empty function gives them back to it.
void setHandler(std::function<void(const QString &path)> handler);
}
