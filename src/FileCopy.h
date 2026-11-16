#pragma once

#include <QString>

// Copies of PDFs and backup files. Where the file system can share blocks (APFS on macOS, Btrfs or XFS on Linux),
// a copy is a clone: it takes no extra space until one of the two changes, and changing one never changes the
// other. Elsewhere (ext4, NTFS, across disks) it is a plain copy, as before.

// Fails when `to` already exists.
bool copyOrClone(const QString &from, const QString &to);

bool sameBytes(const QString &a, const QString &b);

enum class ShareResult { Shared, Different, CannotClone };
// Makes `target` a clone of `source` when both hold the same bytes, keeping target's name, permissions and
// modification time. Target is left as it was unless the result is Shared.
ShareResult shareIdentical(const QString &source, const QString &target);
