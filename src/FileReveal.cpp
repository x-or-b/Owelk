#include "FileReveal.h"

#include <QDesktopServices>
#include <QFileInfo>
#include <QUrl>

#ifdef Q_OS_MACOS
// FileRevealMac.mm
bool revealInFinder(const QString &path);
#elif defined(Q_OS_WIN)
#include <QDir>
#include <qt_windows.h>
#include <shlobj.h>
#elif defined(OWELK_HAVE_DBUS)
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusPendingCallWatcher>
#endif

namespace {
std::function<void(const QString &)> &handler()
{
    static std::function<void(const QString &)> current;
    return current;
}

void openFolder(const QString &folder)
{
    QDesktopServices::openUrl(QUrl::fromLocalFile(folder));
}

#ifdef Q_OS_WIN
// The shell's own call: Explorer reuses a window already showing the folder and selects the file (explorer
// /select, opens a new window each time and needs quoting QProcess does not give it).
bool revealInExplorer(const QString &path)
{
    const auto native = QDir::toNativeSeparators(path);
    const HRESULT com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    bool shown = false;
    if (PIDLIST_ABSOLUTE item = ILCreateFromPathW(reinterpret_cast<LPCWSTR>(native.utf16()))) {
        shown = SUCCEEDED(SHOpenFolderAndSelectItems(item, 0, nullptr, 0));
        ILFree(item);
    }
    if (SUCCEEDED(com)) CoUninitialize();
    return shown;
}
#elif defined(OWELK_HAVE_DBUS)
// Asked without waiting (starting the file manager can take a moment); no file manager answering, or an error,
// opens the folder.
void revealInFileManager(const QString &path, const QString &folder)
{
    auto bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) return openFolder(folder);
    auto call = QDBusMessage::createMethodCall("org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
        "org.freedesktop.FileManager1", "ShowItems");
    call << QStringList{QString::fromLatin1(QUrl::fromLocalFile(path).toEncoded())} << QString();
    auto *watcher = new QDBusPendingCallWatcher(bus.asyncCall(call));
    QObject::connect(watcher, &QDBusPendingCallWatcher::finished, watcher, [folder](QDBusPendingCallWatcher *done) {
        if (done->isError()) openFolder(folder);
        done->deleteLater();
    });
}
#endif
}

void FileReveal::reveal(const QString &path)
{
    const QFileInfo file(path);
    if (!file.exists()) {
        auto folder = file.absolutePath();
        while (!QFileInfo(folder).isDir()) {
            const auto parent = QFileInfo(folder).absolutePath();
            if (parent == folder) return;
            folder = parent;
        }
        return openFolder(folder);
    }
    const auto absolute = file.absoluteFilePath();
    if (handler()) return handler()(absolute);
#ifdef Q_OS_MACOS
    if (!revealInFinder(absolute)) openFolder(file.absolutePath());
#elif defined(Q_OS_WIN)
    if (!revealInExplorer(absolute)) openFolder(file.absolutePath());
#elif defined(OWELK_HAVE_DBUS)
    revealInFileManager(absolute, file.absolutePath());
#else
    openFolder(file.absolutePath());
#endif
}

void FileReveal::setHandler(std::function<void(const QString &path)> next)
{
    handler() = std::move(next);
}
