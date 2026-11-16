#include "FileCopy.h"

#include <QFile>
#include <QFileInfo>
#include <filesystem>
#include <system_error>

#if defined(Q_OS_DARWIN)
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>
#elif defined(Q_OS_LINUX)
#include <fcntl.h>
#include <linux/fs.h>
#include <sys/ioctl.h>
#include <unistd.h>
#endif

namespace {
bool clone(const QString &from, const QString &to)
{
#if defined(Q_OS_DARWIN)
    const auto target = QFile::encodeName(to);
    if (::clonefile(QFile::encodeName(from).constData(), target.constData(), CLONE_NOFOLLOW) != 0) return false;
    // A clone keeps the source's flags: a locked original would give a locked copy that cannot be renamed.
    return ::chflags(target.constData(), 0) == 0;
#elif defined(Q_OS_LINUX) && defined(FICLONE)
    const int source = ::open(QFile::encodeName(from).constData(), O_RDONLY | O_CLOEXEC);
    if (source < 0) return false;
    const int target = ::open(QFile::encodeName(to).constData(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    const bool ok = target >= 0 && ::ioctl(target, FICLONE, source) == 0;
    if (target >= 0) ::close(target);
    ::close(source);
    if (target >= 0 && !ok) QFile::remove(to);
    if (ok) QFile::setPermissions(to, QFile::permissions(from));
    return ok;
#else
    Q_UNUSED(from);
    Q_UNUSED(to);
    return false;
#endif
}
}

bool copyOrClone(const QString &from, const QString &to)
{
    return clone(from, to) || QFile::copy(from, to);
}

bool sameBytes(const QString &a, const QString &b)
{
    QFile left(a), right(b);
    if (left.size() != right.size() || !left.open(QIODevice::ReadOnly) || !right.open(QIODevice::ReadOnly))
        return false;
    while (!left.atEnd()) {
        const auto chunk = left.read(1 << 20);
        if (chunk.isEmpty() || chunk != right.read(chunk.size())) return false;
    }
    return true;
}

ShareResult shareIdentical(const QString &source, const QString &target)
{
    const QFileInfo before(target);
    if (!before.isFile() || QFileInfo(source).size() != before.size()) return ShareResult::Different;
    const auto part = target + ".share";
    QFile::remove(part);
    // Cloning first costs nothing, and on a disk that cannot clone nothing is read.
    if (!clone(source, part)) return ShareResult::CannotClone;
    std::error_code error;
    if (sameBytes(part, target)) {
        QFile::setPermissions(part, before.permissions());
        QFile file(part);
        if (file.open(QIODevice::ReadWrite)) {
            file.setFileTime(before.lastModified(), QFileDevice::FileModificationTime);
            file.close();
        }
        std::filesystem::rename(QFileInfo(part).filesystemFilePath(), before.filesystemFilePath(), error);
        if (!error) return ShareResult::Shared;
    }
    QFile::remove(part);
    return ShareResult::Different;
}
