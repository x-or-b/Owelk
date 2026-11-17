#include "LibrarySync.h"
#include "DocumentMerge.h"
#include "FileFingerprint.h"
#include "FileNames.h"
#include "UiText.h"
#include "WorkerConnection.h"
#include "FileCopy.h"

#include <QCoreApplication>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QFutureWatcher>
#include <QJsonArray>
#include <QMutex>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocale>
#include <QRegularExpression>
#include <QSet>
#include <QSqlError>
#include <QSqlQuery>
#include <QSqlRecord>
#include <QSysInfo>
#include <QUuid>
#include <QtConcurrent>
#include <algorithm>

namespace {
// A change file grows to about this size before the next one starts (a sync program uploads the
// whole file each time it changes).
constexpr qint64 segmentLimit = 256 * 1024;
const QString markerName = QStringLiteral("owelk-sync.json");
const QString nowMs = QStringLiteral("CAST((julianday('now')-2440587.5)*86400000 AS INTEGER)");

struct Table {
    QString name;
    QStringList keys;
};

// Every synced table with its primary key, parents first so a paper arrives before its annotations.
// Settings, relinks, drafts and the search caches stay on each computer.
const QList<Table> &tables()
{
    static const QList<Table> list{{"documents", {"id"}}, {"tags", {"id"}}, {"collections", {"id"}}, {"notes", {"id"}},
        {"highlights", {"id"}}, {"vocabulary", {"id"}}, {"recent_documents", {"document_id"}},
        {"reading_positions", {"document_id"}}, {"reading_days", {"device", "document_id", "day"}},
        {"collection_documents", {"collection_id", "document_id"}}, {"document_tags", {"document_id", "tag_id"}},
        {"links", {"from_kind", "from_id", "to_kind", "to_id"}}, {"ai_folders", {"id"}}, {"ai_threads", {"id"}},
        {"ai_messages", {"id"}}, {"ai_responses", {"id"}}, {"foryou_topics", {"id"}},
        {"foryou_follows", {"collection_id"}}, {"foryou_items", {"id"}}, {"foryou_meta", {"key"}},
        {"foryou_people", {"id"}}};
    return list;
}

int tableIndex(const QString &name)
{
    const auto &list = tables();
    for (int i = 0; i < list.size(); ++i)
        if (list[i].name == name) return i;
    return -1;
}

// What an ID column points at ("document", "tag" or nothing). When two computers added the same
// paper or tag under different IDs, only these columns are rewritten.
QString refersTo(const QString &table, const QString &column, const QVariantMap &values)
{
    if (column == "document_id" || (column == "id" && table == "documents")) return "document";
    if (column == "tag_id" || (column == "id" && table == "tags")) return "tag";
    if (table == "links" && (column == "from_id" || column == "to_id"))
        return values.value(column.chopped(2) + "kind").toString() == "document" ? "document" : QString();
    return {};
}

QString segmentName(int sequence)
{
    return QStringLiteral("%1.jsonl").arg(sequence, 8, 10, QLatin1Char('0'));
}

// Names from the folder become paths on this computer: an annotation image is a plain file name and a paper's
// file is named by its SHA-256, nothing else (no "../", no folders).
bool plainName(const QString &name)
{
    return !name.isEmpty() && !name.startsWith('.') && !name.contains('/') && !name.contains('\\')
        && !name.contains(':');
}

bool isSha256(const QString &text)
{
    static const QRegularExpression hex("^[0-9a-f]{64}$");
    return hex.match(text).hasMatch();
}

// A file the folder holds for a row: Papers/<SHA-256>.pdf or Files/annotations/<name>.
bool safeRemote(const QString &remote)
{
    if (remote.startsWith("Papers/") && remote.endsWith(".pdf")) return isSha256(remote.mid(7, remote.size() - 11));
    if (remote.startsWith("Files/ai-attachments/")) return plainName(remote.mid(21));
    return remote.startsWith("Files/annotations/") && plainName(remote.mid(18));
}

// Pictures attached to a chat question (its context's imageFiles, files in the AI attachments folder), by name.
QStringList chatPictures(const QString &contextJson)
{
    QStringList names;
    for (const auto &value : QJsonDocument::fromJson(contextJson.toUtf8()).object().value("imageFiles").toArray()) {
        const QUrl url(value.toString());
        const auto name = QFileInfo(url.isLocalFile() ? url.toLocalFile() : value.toString()).fileName();
        if (plainName(name)) names << name;
    }
    return names;
}

QJsonObject readJson(const QString &path)
{
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? QJsonDocument::fromJson(file.readAll()).object() : QJsonObject();
}

bool copyFile(const QString &from, const QString &to)
{
    const auto part = to + ".part";
    QFile::remove(part);
    return QDir().mkpath(QFileInfo(to).absolutePath()) && copyOrClone(from, part) && QFile::rename(part, to);
}

QString setting(QSqlDatabase &db, const QString &key)
{
    QSqlQuery query(db);
    query.prepare("SELECT value FROM settings WHERE key=?");
    query.addBindValue(key);
    return query.exec() && query.next() ? query.value(0).toString() : QString();
}

bool setSetting(QSqlDatabase &db, const QString &key, const QString &value)
{
    QSqlQuery query(db);
    query.prepare("INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)");
    query.addBindValue(key);
    query.addBindValue(value);
    return query.exec();
}

// This computer's ID in the folder. A data folder copied from another computer, or one restored from a backup
// (which forgets the ID), gets a new one: it must neither write as another computer nor pass over changes as if
// they were its own, and so reads every computer's changes (its own from before included) and catches up.
QString deviceId(QSqlDatabase &db)
{
    auto device = setting(db, "sync.device");
    const auto machine = QString::fromLatin1(QSysInfo::machineUniqueId());
    if (device.isEmpty() || (!machine.isEmpty() && setting(db, "sync.machine") != machine)) {
        device = QUuid::createUuid().toString(QUuid::WithoutBraces);
        setSetting(db, "sync.device", device);
        setSetting(db, "sync.machine", machine);
    }
    return device;
}

// Bookkeeping tables and the triggers that note changed rows. Installed when sync is first turned
// on and kept afterwards, so changes made while it is off still travel when it is turned on again.
bool installTracking(QSqlDatabase &db, QString *error)
{
    QStringList statements{
        "CREATE TABLE IF NOT EXISTS sync_dirty(tbl TEXT NOT NULL, key TEXT NOT NULL, time INTEGER NOT NULL, "
        "device TEXT, PRIMARY KEY(tbl,key))",
        "CREATE TABLE IF NOT EXISTS sync_rows(tbl TEXT NOT NULL, key TEXT NOT NULL, time INTEGER NOT NULL, "
        "device TEXT NOT NULL, PRIMARY KEY(tbl,key))",
        "CREATE TABLE IF NOT EXISTS sync_seen(device TEXT NOT NULL, file TEXT NOT NULL, size INTEGER NOT NULL, "
        "lines INTEGER NOT NULL, PRIMARY KEY(device,file))",
        "CREATE TABLE IF NOT EXISTS sync_alias(kind TEXT NOT NULL, from_id TEXT NOT NULL, to_id TEXT NOT NULL, "
        "PRIMARY KEY(kind,from_id))",
        "CREATE TABLE IF NOT EXISTS sync_pause(paused INTEGER)",
        "CREATE TABLE IF NOT EXISTS sync_files(local TEXT NOT NULL, remote TEXT NOT NULL, outgoing INTEGER NOT NULL, "
        "PRIMARY KEY(local,remote,outgoing))",
        // PDFs whose paper was deleted for good: the folder's copy goes once no paper uses it (see removeUnusedPapers).
        "CREATE TABLE IF NOT EXISTS sync_gone(sha256 TEXT PRIMARY KEY)",
        "CREATE TRIGGER IF NOT EXISTS sync_documents_gone AFTER DELETE ON documents WHEN NOT EXISTS(SELECT 1 FROM "
        "sync_pause) AND OLD.kind='pdf' AND length(OLD.sha256)=64 BEGIN INSERT OR IGNORE INTO sync_gone(sha256) "
        "VALUES(OLD.sha256); END"};
    // An upsert, not OR REPLACE: SQLite lets the conflict policy of the statement that fires a trigger override the
    // trigger's own, so an INSERT … ON CONFLICT DO UPDATE on a synced table (reading time, For You) turned OR REPLACE
    // into a plain INSERT, which failed on the key it notes twice (old and new) or that still waits to be sent: the
    // change itself was not saved (reading time stopped at its first minute of each day).
    const QString mark = "INSERT INTO sync_dirty(tbl,key,time,device) VALUES('%1',json_array(%2),%3,NULL) ON "
                         "CONFLICT(tbl,key) DO UPDATE SET time=excluded.time,device=NULL;";
    // Triggers made before note changes with OR REPLACE: made again.
    QStringList drops;
    for (const auto &table : tables())
        for (const auto *kind : {"insert", "update", "delete"}) {
            const auto name = QStringLiteral("sync_%1_%2").arg(table.name, kind);
            QSqlQuery old(db);
            old.prepare("SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?");
            old.addBindValue(name);
            if (old.exec() && old.next() && old.value(0).toString().contains("OR REPLACE INTO sync_dirty"))
                drops << "DROP TRIGGER " + name;
        }
    // A table added in a later version: its rows (written before it was tracked) travel once.
    QStringList untracked;
    for (const auto &table : tables()) {
        QSqlQuery known(db);
        known.prepare("SELECT 1 FROM sqlite_master WHERE type='trigger' AND name=?");
        known.addBindValue("sync_" + table.name + "_insert");
        if (known.exec() && !known.next()) untracked << table.name;
    }
    const bool firstTime = untracked.size() == tables().size();
    for (const auto &table : tables()) {
        QStringList fresh, old;
        for (const auto &key : table.keys) {
            fresh << "NEW." + key;
            old << "OLD." + key;
        }
        const auto head = QStringLiteral("CREATE TRIGGER IF NOT EXISTS sync_%1_%2 AFTER %3 ON %1 "
                                         "WHEN NOT EXISTS(SELECT 1 FROM sync_pause) BEGIN ")
                              .arg(table.name);
        const auto newRow = mark.arg(table.name, fresh.join(','), nowMs);
        const auto oldRow = mark.arg(table.name, old.join(','), nowMs);
        statements << head.arg("insert", "INSERT") + newRow + " END"
                   << head.arg("update", "UPDATE") + oldRow + newRow + " END"
                   << head.arg("delete", "DELETE") + oldRow + " END";
    }
    if (!firstTime)
        for (const auto &table : tables())
            if (untracked.contains(table.name))
                statements << QStringLiteral("INSERT OR IGNORE INTO sync_dirty(tbl,key,time,device) SELECT '%1',"
                                             "json_array(%2),%3,NULL FROM %1")
                                  .arg(table.name, table.keys.join(','), nowMs);
    for (const auto &statement : drops + statements) {
        QSqlQuery query(db);
        if (!query.exec(statement)) {
            *error = query.lastError().text();
            return false;
        }
    }
    return true;
}

// A new sync folder starts empty: every row is written out again, keeping the version it had.
bool markEverything(QSqlDatabase &db, QString *error)
{
    QSqlQuery clear(db);
    if (!clear.exec("DELETE FROM sync_seen")) {
        *error = clear.lastError().text();
        return false;
    }
    for (const auto &table : tables()) {
        QSqlQuery query(db);
        const auto sql
            = QStringLiteral("INSERT OR IGNORE INTO sync_dirty(tbl,key,time,device) "
                             "SELECT '%1',s.k,coalesce(r.time,%3),r.device FROM (SELECT json_array(%2) AS k FROM %1) s "
                             "LEFT JOIN sync_rows r ON r.tbl='%1' AND r.key=s.k")
                  .arg(table.name, table.keys.join(','), nowMs);
        if (!query.exec(sql)) {
            *error = query.lastError().text();
            return false;
        }
    }
    return true;
}

// One sync pass over a database connection on the current thread.
class Pass {
public:
    Pass(QSqlDatabase &db, const QString &data, const QString &papers, const QString &folder, const QString &device,
        std::shared_ptr<std::atomic_bool> cancel)
        : m_db(db), m_data(data), m_papers(papers), m_folder(folder), m_device(device), m_cancel(std::move(cancel))
    {
    }
    LibrarySync::Outcome outcome;
    std::shared_ptr<std::atomic<qint64>> holdForYouUntil; // see LibrarySync::holdNewForYou
    bool readAgainAfterUpdate();
    bool importChanges();
    bool exportChanges();
    void removeUnusedPapers();
    void sendMissingPapers();
    void sendMissingPictures();
    void removeUnusedPictures();
    void moveFiles();
    void shareCopiesOnce();

private:
    bool run(QSqlQuery &query, const QString &sql, const QVariantList &args = {})
    {
        query.prepare(sql);
        for (const auto &arg : args) query.addBindValue(arg);
        if (query.exec()) return true;
        outcome.error = query.lastError().text();
        return false;
    }
    bool run(const QString &sql, const QVariantList &args = {})
    {
        QSqlQuery query(m_db);
        return run(query, sql, args);
    }
    QString keyText(const QVariantList &values)
    {
        QSqlQuery query(m_db);
        QStringList marks(values.size(), "?");
        return run(query, "SELECT json_array(" + marks.join(',') + ")", values) && query.next()
            ? query.value(0).toString()
            : QString();
    }
    QStringList columns(const QString &table)
    {
        if (!m_columns.contains(table)) {
            QSqlQuery query(m_db);
            QStringList names;
            if (query.exec("PRAGMA table_info(" + table + ")"))
                while (query.next()) names << query.value(1).toString();
            m_columns.insert(table, names);
        }
        return m_columns.value(table);
    }
    QString where(const QStringList &keys) { return keys.join("=? AND ") + "=?"; }
    QString alias(const QString &kind, QString id) const
    {
        for (int hop = 0; hop < 8 && m_aliases.value(kind).contains(id); ++hop) id = m_aliases[kind].value(id);
        return id;
    }
    bool addAlias(const QString &kind, const QString &from, const QString &to)
    {
        m_aliases[kind].insert(from, to);
        return run("INSERT OR REPLACE INTO sync_alias(kind,from_id,to_id) VALUES(?,?,?)", {kind, from, to});
    }
    bool applyFile(const QString &device, const QString &file, qint64 size, const QList<QByteArray> &lines, int from);
    bool applyChange(const QJsonObject &change);
    QString naturalMatch(const QString &table, const QVariantMap &row);
    bool rekey(const QString &table, const QString &from, const QString &to);
    bool upsert(const QString &table, QVariantMap row, const QStringList &keys, const QVariantList &keyValues);
    QString localPaperPath(const QVariantMap &row);
    bool fetchPictures(const QVariantMap &row);
    bool writeSegments(const QByteArray &lines);

    QSqlDatabase &m_db;
    QString m_data, m_papers, m_folder, m_device;
    std::shared_ptr<std::atomic_bool> m_cancel;
    QHash<QString, QStringList> m_columns;
    QHash<QString, QHash<QString, QString>> m_aliases;
    QStringList m_removedPapers;
};

// Once Owelk here is updated (its schema changed), every computer's changes are read again: tables and columns
// this computer did not know when it first read them were passed over, and are filled in now.
bool Pass::readAgainAfterUpdate()
{
    QSqlQuery version(m_db);
    if (!run(version, "PRAGMA user_version") || !version.next()) return false;
    const auto schema = version.value(0).toString();
    version.finish();
    if (setting(m_db, "sync.schema") == schema) return true;
    return run("DELETE FROM sync_seen")
        && run("INSERT OR REPLACE INTO settings(key,value) VALUES('sync.schema',?)", {schema});
}

bool Pass::importChanges()
{
    QSqlQuery aliases(m_db);
    if (!run(aliases, "SELECT kind,from_id,to_id FROM sync_alias")) return false;
    while (aliases.next())
        m_aliases[aliases.value(0).toString()].insert(aliases.value(1).toString(), aliases.value(2).toString());
    const auto devices = QDir(m_folder + "/devices").entryInfoList(QDir::Dirs | QDir::NoDotAndDotDot, QDir::Name);
    for (const auto &device : devices) {
        const auto id = device.fileName();
        if (id == m_device) continue;
        const auto about = readJson(device.filePath() + "/device.json");
        outcome.computers << about.value("name").toString(id.left(8));
        QHash<QString, QPair<qint64, int>> seen;
        QSqlQuery query(m_db);
        if (!run(query, "SELECT file,size,lines FROM sync_seen WHERE device=?", {id})) return false;
        while (query.next())
            seen.insert(query.value(0).toString(), {query.value(1).toLongLong(), query.value(2).toInt()});
        for (const auto &file : QDir(device.filePath()).entryInfoList({"*.jsonl"}, QDir::Files, QDir::Name)) {
            const auto known = seen.value(file.fileName(), {-1, 0});
            if (known.first == file.size()) continue;
            QFile input(file.filePath());
            if (!input.open(QIODevice::ReadOnly)) continue; // Still arriving; read on the next pass.
            const auto data = input.readAll();
            auto lines = data.split('\n');
            lines.removeLast(); // An unfinished last line waits for the rest of the file.
            const int from = known.second <= lines.size() ? known.second : 0;
            if (!applyFile(id, file.fileName(), data.size(), lines, from)) return false;
            if (m_cancel->load()) return true; // Owelk is quitting; the rest is read next time.
        }
    }
    return true;
}

bool Pass::applyFile(const QString &device, const QString &file, qint64 size, const QList<QByteArray> &lines, int from)
{
    m_removedPapers.clear();
    const auto abort = [&] {
        m_db.rollback();
        return false;
    };
    // Rows written here came from elsewhere: the triggers stay quiet. The pause lives only inside a transaction,
    // so a crash can never leave this computer's own changes untracked.
    const auto begin = [&] {
        if (m_db.transaction()) return run("INSERT INTO sync_pause(paused) VALUES(1)") || abort();
        outcome.error = m_db.lastError().text();
        return false;
    };
    // A long file (a first sync) is saved every few hundred changes: the library stays free for edits here in
    // between, and a pass stopped part-way (Owelk quitting) goes on from there next time. Until the file is done
    // it is recorded with no size, so the next pass reads it again from the line it reached.
    const auto save = [&](int reached) {
        if (!run("DELETE FROM sync_pause")
            || !run("INSERT OR REPLACE INTO sync_seen(device,file,size,lines) VALUES(?,?,?,?)",
                {device, file, reached == lines.size() ? size : -1, reached}))
            return abort();
        if (!m_db.commit()) {
            outcome.error = m_db.lastError().text();
            return abort();
        }
        for (const auto &path : std::as_const(m_removedPapers)) QFile::moveToTrash(path);
        m_removedPapers.clear();
        return true;
    };
    static const int chunk
        = qEnvironmentVariableIntValue("OWELK_SYNC_CHUNK") > 0 ? qEnvironmentVariableIntValue("OWELK_SYNC_CHUNK") : 200;
    if (!begin()) return false;
    for (int i = from; i < lines.size(); ++i) {
        if (i > from && (i - from) % chunk == 0) {
            if (!save(i)) return false;
            if (m_cancel->load()) return true;
            if (!begin()) return false;
        }
        const auto change = QJsonDocument::fromJson(lines[i]).object();
        if (change.isEmpty()) continue; // A damaged line is skipped, not retried forever.
        // So is a change this computer cannot apply (a clash it cannot resolve): it is counted and the rest of the
        // file still arrives. That one row may differ here until it changes again; nothing else waits behind it.
        const auto aliases = m_aliases;
        const auto removed = m_removedPapers.size(), sources = outcome.newSources.size();
        const auto touched = outcome.tables;
        const auto received = outcome.received;
        if (!run("SAVEPOINT change")) return abort();
        if (applyChange(change)) {
            if (!run("RELEASE change")) return abort();
            continue;
        }
        qWarning("Owelk sync: skipped a change to %s: %s", qPrintable(change.value("t").toString()),
            qPrintable(outcome.error));
        outcome.error.clear();
        if (!run("ROLLBACK TO change") || !run("RELEASE change")) return abort();
        m_aliases = aliases;
        m_removedPapers.resize(removed);
        outcome.newSources.resize(sources);
        outcome.tables = touched;
        outcome.received = received;
        ++outcome.skipped;
    }
    return save(int(lines.size()));
}

bool Pass::applyChange(const QJsonObject &change)
{
    const auto table = change.value("t").toString();
    const int index = tableIndex(table);
    if (index < 0) return true; // A table from a newer Owelk.
    const auto &keys = tables()[index].keys;
    const auto keyArray = change.value("k").toArray();
    if (keyArray.size() != keys.size()) return true;
    const bool removal = !change.value("r").isObject();
    auto row = change.value("r").toObject().toVariantMap();
    QVariantMap keyMap;
    for (int i = 0; i < keys.size(); ++i) keyMap.insert(keys[i], keyArray[i].toVariant());
    // A paper's own folder of AI chats is named after the paper's ID ("document:<id>").
    const auto paperFolder = [this](const QVariant &value) {
        const auto text = value.toString();
        return text.startsWith("document:") ? QVariant("document:" + alias("document", text.mid(9))) : value;
    };
    if (removal) {
        // A paper or tag merged into another one here: its removal is that merge, not a deletion.
        for (const auto &key : keys) {
            const auto kind = refersTo(table, key, keyMap);
            if (!kind.isEmpty() && alias(kind, keyMap[key].toString()) != keyMap[key].toString()) return true;
        }
        if (table == "ai_folders" && paperFolder(keyMap["id"]) != keyMap["id"]) return true;
    } else {
        for (auto it = row.begin(); it != row.end(); ++it) {
            const auto kind = refersTo(table, it.key(), row);
            if (!kind.isEmpty()) it.value() = alias(kind, it.value().toString());
        }
        if (table == "ai_folders" && row.contains("id")) row["id"] = paperFolder(row["id"]);
        if (table == "ai_threads" && row.contains("folder_id")) row["folder_id"] = paperFolder(row["folder_id"]);
        for (const auto &key : keys) keyMap[key] = row.value(key);
    }
    QVariantList keyValues;
    for (const auto &key : keys) keyValues << keyMap[key];
    QSqlQuery existing(m_db);
    if (!run(existing, "SELECT 1 FROM " + table + " WHERE " + where(keys), keyValues)) return false;
    const bool present = existing.next();
    existing.finish();
    // The same paper (same bytes) or tag (same name) added on two computers: both keep the smaller ID.
    if (!removal && !present && (table == "documents" || table == "tags")) {
        const auto match = naturalMatch(table, row);
        const auto id = row.value("id").toString();
        if (!match.isEmpty()) {
            if (match < id) return addAlias(table == "documents" ? "document" : "tag", id, match);
            if (!rekey(table, match, id)) return false;
        }
    }
    const auto key = keyText(keyValues);
    const qint64 time = change.value("v").toInteger();
    const auto device = change.value("d").toString();
    QSqlQuery version(m_db);
    if (!run(version,
            "SELECT time,device FROM sync_rows WHERE tbl=? AND key=? UNION ALL "
            "SELECT time,coalesce(device,?) FROM sync_dirty WHERE tbl=? AND key=?",
            {table, key, m_device, table, key}))
        return false;
    while (version.next()) {
        const auto localTime = version.value(0).toLongLong();
        // The same version again (logs read again) is applied again: it may carry columns passed over before.
        if (localTime > time || (localTime == time && version.value(1).toString() > device)) return true;
    }
    version.finish();
    if (removal) {
        if (table == "documents") {
            // A paper deleted for good elsewhere: the copy Owelk keeps here goes to the system Trash too.
            QSqlQuery url(m_db);
            if (run(url, "SELECT url,sha256,kind FROM documents WHERE id=?", keyValues) && url.next()) {
                const auto path = QUrl(url.value(0).toString()).toLocalFile();
                if (path.startsWith(m_papers + "/") || path.startsWith(m_data + "/chat-files/"))
                    m_removedPapers << path;
                // The folder's copy of its PDF is looked at too: the computer that deleted it may have found it
                // still in use, or a copy may have come back before this computer heard.
                const auto sha = url.value(1).toString();
                if (url.value(2).toString() == "pdf" && isSha256(sha)
                    && !run("INSERT OR IGNORE INTO sync_gone(sha256) VALUES(?)", {sha}))
                    return false;
            }
        }
        if (!run("DELETE FROM " + table + " WHERE " + where(keys), keyValues)) return false;
    } else if (!upsert(table, row, keys, keyValues)) {
        return false;
    }
    outcome.tables.insert(table);
    ++outcome.received;
    return run("INSERT OR REPLACE INTO sync_rows(tbl,key,time,device) VALUES(?,?,?,?)", {table, key, time, device})
        && run("DELETE FROM sync_dirty WHERE tbl=? AND key=?", {table, key});
}

QString Pass::naturalMatch(const QString &table, const QVariantMap &row)
{
    QSqlQuery query(m_db);
    const auto id = row.value("id").toString();
    bool ok = false;
    if (table == "tags") {
        ok = run(query, "SELECT id FROM tags WHERE name=? COLLATE NOCASE AND id<>?", {row.value("name"), id});
    } else if (row.value("kind").toString() == "web") {
        ok = run(query, "SELECT id FROM documents WHERE url=? AND id<>?", {row.value("url"), id});
    } else {
        const auto sha = row.value("sha256").toString();
        // A chat attachment from another computer stays its own (hidden) document: matched with a Library paper
        // here, it would take that paper out of the Library.
        if (sha.isEmpty() || row.value("chat_only").toInt() == 1) return {};
        ok = run(query,
            "SELECT id FROM documents WHERE sha256=? AND kind='pdf' AND id<>? ORDER BY removed_at IS NOT NULL,id LIMIT "
            "1",
            {sha, id});
    }
    return ok && query.next() ? query.value(0).toString() : QString();
}

bool Pass::rekey(const QString &table, const QString &from, const QString &to)
{
    // References move with the triggers on, so the other computers hear about them.
    if (!run("DELETE FROM sync_pause")) return false;
    QList<QPair<QString, QVariantList>> statements;
    // Annotations moved onto the merged paper keep (just past) their version time instead of taking now:
    // the move is no edit of theirs, so an edit made meanwhile on another computer, read in the same
    // pass, still wins. Rows with a local change not sent yet keep that change's time.
    if (table == "documents"
        && (!run("CREATE TEMP TABLE IF NOT EXISTS sync_moved(key TEXT PRIMARY KEY)") || !run("DELETE FROM sync_moved")
            || !run("INSERT INTO sync_moved SELECT json_array(id) FROM highlights WHERE document_id=? AND "
                    "json_array(id) NOT IN (SELECT key FROM sync_dirty WHERE tbl='highlights')",
                {from})))
        return false;
    if (table == "documents") {
        for (const auto *child : {"recent_documents", "reading_positions"})
            statements.append(
                {QStringLiteral("UPDATE OR REPLACE %1 SET document_id=? WHERE document_id=?").arg(child), {to, from}});
        // Time read moves with the paper, as annotations do. A computer's day already there under the merged paper is
        // the same reading come by another way (that computer's own row, or its move announced from elsewhere):
        // the larger stays, never the two added up.
        statements.append({"INSERT INTO reading_days(device,document_id,day,seconds) SELECT device,?,day,seconds FROM "
                           "reading_days WHERE document_id=? ON CONFLICT(device,document_id,day) DO UPDATE SET "
                           "seconds=max(seconds,excluded.seconds)",
            {to, from}});
        statements.append({"DELETE FROM reading_days WHERE document_id=?", {from}});
        statements += movePaperReferences(from, to);
    } else {
        statements.append({"UPDATE OR REPLACE document_tags SET tag_id=? WHERE tag_id=?", {to, from}});
    }
    for (const auto &[sql, args] : std::as_const(statements))
        if (!run(sql, args)) return false;
    if (table == "documents"
        && !run("UPDATE sync_dirty SET time=(SELECT r.time+1 FROM sync_rows r WHERE r.tbl='highlights' AND "
                "r.key=sync_dirty.key) WHERE tbl='highlights' AND key IN (SELECT key FROM sync_moved) AND "
                "EXISTS(SELECT 1 FROM sync_rows r WHERE r.tbl='highlights' AND r.key=sync_dirty.key)"))
        return false;
    // The row itself takes the incoming ID quietly; the old ID is announced as gone.
    if (!run("INSERT INTO sync_pause(paused) VALUES(1)") || !run("UPDATE " + table + " SET id=? WHERE id=?", {to, from})
        || !run("INSERT OR REPLACE INTO sync_dirty(tbl,key,time,device) VALUES(?,?," + nowMs + ",NULL)",
            {table, keyText({from})}))
        return false;
    if (table == "documents") {
        QSqlQuery url(m_db);
        if (run(url, "SELECT url FROM documents WHERE id=?", {to}) && url.next())
            outcome.newSources << url.value(0).toString(); // The search cache takes the new ID.
    }
    outcome.tables.insert(table);
    return addAlias(table == "documents" ? "document" : "tag", from, to);
}

bool Pass::upsert(const QString &table, QVariantMap row, const QStringList &keys, const QVariantList &keyValues)
{
    if (table == "ai_threads" && row.contains("_source_document")) {
        QSqlQuery url(m_db);
        if (run(url, "SELECT url FROM documents WHERE id=?",
                {alias("document", row.value("_source_document").toString())})
            && url.next())
            row["source"] = url.value(0);
    }
    QStringList fields;
    for (const auto &column : columns(table))
        if (row.contains(column)) fields << column;
    QSqlQuery existing(m_db);
    if (!run(existing, "SELECT 1 FROM " + table + " WHERE " + where(keys), keyValues)) return false;
    const bool present = existing.next();
    existing.finish();
    QVariantList values;
    if (present) {
        // A paper's file location belongs to each computer.
        QStringList assignments;
        for (const auto &field : fields) {
            if (keys.contains(field) || (table == "documents" && field == "url")) continue;
            assignments << field + "=?";
            values << row.value(field);
        }
        // A paper (or a chat's attachment) that arrived before its file was fingerprinted is fetched once the
        // fingerprint is known.
        if (table == "documents" && row.value("kind").toString() != "web" && isSha256(row.value("sha256").toString())
            && (row.value("removed_at").isNull() || row.value("chat_only").toInt() == 1)) {
            QSqlQuery url(m_db);
            if (!run(url, "SELECT url FROM documents WHERE " + where(keys), keyValues)) return false;
            const auto path = url.next() ? QUrl(url.value(0).toString()).toLocalFile() : QString();
            if ((path.startsWith(m_papers + "/") || path.startsWith(m_data + "/chat-files/"))
                && !QFileInfo::exists(path)
                && !run("INSERT OR IGNORE INTO sync_files(local,remote,outgoing) VALUES(?,?,0)",
                    {path, "Papers/" + row.value("sha256").toString() + ".pdf"}))
                return false;
        }
        if (table == "ai_messages" && !fetchPictures(row)) return false;
        if (assignments.isEmpty()) return true;
        return run("UPDATE " + table + " SET " + assignments.join(',') + " WHERE " + where(keys), values + keyValues);
    }
    if (table == "documents" && row.value("kind").toString() != "web") {
        const auto path = localPaperPath(row);
        row["url"] = QUrl::fromLocalFile(path).toString();
        const auto sha = row.value("sha256").toString();
        // Papers taken out of the Library are listed without their file (only Library papers and chats' attachments
        // are sent).
        if (isSha256(sha) && (row.value("removed_at").isNull() || row.value("chat_only").toInt() == 1)
            && !run("INSERT OR IGNORE INTO sync_files(local,remote,outgoing) VALUES(?,?,0)",
                {path, "Papers/" + sha + ".pdf"}))
            return false;
    }
    const auto image = row.value("image").toString();
    if (table == "ai_messages" && !fetchPictures(row)) return false;
    if (plainName(image) && table == "highlights") {
        if (!run("INSERT OR IGNORE INTO sync_files(local,remote,outgoing) VALUES(?,?,0)",
                {m_data + "/annotations/" + image, "Files/annotations/" + image}))
            return false;
    }
    for (const auto &field : fields) values << row.value(field);
    QStringList marks(fields.size(), "?");
    return run("INSERT INTO " + table + "(" + fields.join(',') + ") VALUES(" + marks.join(',') + ")", values);
}

// Papers from other computers are copied into the store's PDF folder, under their file name.
bool Pass::fetchPictures(const QVariantMap &row)
{
    // A chat question's pictures come into this computer's AI attachments folder under their own names.
    for (const auto &name : chatPictures(row.value("context_json").toString()))
        if (!QFileInfo::exists(m_data + "/ai-attachments/" + name)
            && !run("INSERT OR IGNORE INTO sync_files(local,remote,outgoing) VALUES(?,?,0)",
                {m_data + "/ai-attachments/" + name, "Files/ai-attachments/" + name}))
            return false;
    return true;
}

QString Pass::localPaperPath(const QVariantMap &row)
{
    const auto sha = row.value("sha256").toString();
    // Named on another system: a name this one accepts (a "?" from a Mac would stop it on Windows).
    auto name = portableFileName(QUrl(row.value("url").toString()).fileName());
    if (name.isEmpty() || name.startsWith('.'))
        name = (sha.isEmpty() ? row.value("id").toString() : sha.left(16)) + ".pdf";
    // A chat's attachment is kept apart from the Library's PDFs.
    const auto folder = row.value("chat_only").toInt() == 1 ? m_data + "/chat-files/" : m_papers + "/";
    // Not a name a paper here uses or used before (a redirect): a file there would become that paper.
    const auto taken = [&](const QString &path) {
        QSqlQuery query(m_db);
        const auto url = QUrl::fromLocalFile(path).toString();
        return QFileInfo::exists(path)
            || (run(query, "SELECT 1 FROM documents WHERE url=? UNION ALL SELECT 1 FROM source_relinks WHERE old_url=?",
                    {url, url})
                && query.next());
    };
    auto path = folder + name;
    if (taken(path)) {
        const auto base = QFileInfo(name).completeBaseName();
        path = folder + base + " " + (sha.isEmpty() ? row.value("id").toString() : sha).left(8) + ".pdf";
        if (taken(path)) path = folder + base + " " + row.value("id").toString() + ".pdf";
    }
    return path;
}

bool Pass::exportChanges()
{
    struct Dirty {
        QString table, key, device;
        qint64 time;
    };
    QList<Dirty> dirty;
    {
        QSqlQuery query(m_db);
        if (!run(query, "SELECT tbl,key,time,device FROM sync_dirty")) return false;
        while (query.next())
            dirty.append({query.value(0).toString(), query.value(1).toString(),
                query.value(3).isNull() ? m_device : query.value(3).toString(), query.value(2).toLongLong()});
    }
    if (dirty.isEmpty()) return true;
    std::stable_sort(dirty.begin(), dirty.end(), [](const Dirty &a, const Dirty &b) {
        return std::pair(tableIndex(a.table), a.time) < std::pair(tableIndex(b.table), b.time);
    });
    QByteArray lines;
    QList<Dirty> written;
    const bool holdForYou = holdForYouUntil && holdForYouUntil->load() > QDateTime::currentMSecsSinceEpoch();
    for (const auto &change : std::as_const(dirty)) {
        const int index = tableIndex(change.table);
        const auto keyArray = QJsonDocument::fromJson(change.key.toUtf8()).array();
        if (index < 0 || keyArray.size() != tables()[index].keys.size()) {
            written << change;
            continue;
        }
        const auto &keys = tables()[index].keys;
        QVariantList keyValues;
        for (const auto &value : keyArray) keyValues << value.toVariant();
        QSqlQuery query(m_db);
        if (!run(query, "SELECT * FROM " + change.table + " WHERE " + where(keys), keyValues)) return false;
        QJsonValue row = QJsonValue::Null;
        if (query.next()) {
            QJsonObject object;
            const auto record = query.record();
            for (int i = 0; i < record.count(); ++i)
                object.insert(record.fieldName(i),
                    query.value(i).isNull() ? QJsonValue(QJsonValue::Null) : QJsonValue::fromVariant(query.value(i)));
            const auto text = [&](const char *name) { return object.value(name).toString(); };
            // Being scored here: it stays marked and goes out once, with its score.
            if (holdForYou && change.table == "foryou_items" && text("state") == "new" && text("why").isEmpty())
                continue;
            if (change.table == "ai_threads" && QUrl(text("source")).isLocalFile()) {
                QSqlQuery paper(m_db);
                if (run(paper, "SELECT id FROM documents WHERE url=?", {text("source")}) && paper.next())
                    object.insert("_source_document", paper.value(0).toString());
            }
            // Files the row needs go to the folder after the rows (the other computer waits for them).
            QList<QPair<QString, QString>> files;
            if (change.table == "documents" && text("kind") == "pdf"
                && (object.value("removed_at").isNull() || object.value("chat_only").toInt() == 1)
                && isSha256(text("sha256"))) {
                files.append({QUrl(text("url")).toLocalFile(), "Papers/" + text("sha256") + ".pdf"});
            } else if (change.table == "highlights" && plainName(text("image"))) {
                files.append({m_data + "/annotations/" + text("image"), "Files/annotations/" + text("image")});
            } else if (change.table == "ai_messages") {
                for (const auto &name : chatPictures(text("context_json")))
                    files.append({m_data + "/ai-attachments/" + name, "Files/ai-attachments/" + name});
            }
            for (const auto &[local, remote] : std::as_const(files))
                if (!local.isEmpty() && QFileInfo::exists(local) && !QFileInfo::exists(m_folder + "/" + remote)
                    && !run("INSERT OR IGNORE INTO sync_files(local,remote,outgoing) VALUES(?,?,1)", {local, remote}))
                    return false;
            row = object;
        }
        written << change;
        lines += QJsonDocument(QJsonObject{{"t", change.table}, {"k", keyArray}, {"v", change.time},
                                   {"d", change.device}, {"r", row}})
                     .toJson(QJsonDocument::Compact)
            + '\n';
    }
    if (!lines.isEmpty() && !writeSegments(lines)) return false;
    // Rows changed again while this pass ran keep their newer mark.
    if (!m_db.transaction()) {
        outcome.error = m_db.lastError().text();
        return false;
    }
    for (const auto &change : std::as_const(written)) {
        if (!run("INSERT OR REPLACE INTO sync_rows(tbl,key,time,device) VALUES(?,?,?,?)",
                {change.table, change.key, change.time, change.device})
            || !run(
                "DELETE FROM sync_dirty WHERE tbl=? AND key=? AND time=?", {change.table, change.key, change.time})) {
            m_db.rollback();
            return false;
        }
    }
    if (!m_db.commit()) {
        outcome.error = m_db.lastError().text();
        m_db.rollback();
        return false;
    }
    outcome.sent += written.size();
    return true;
}

// Before copies were clones, each PDF kept by Owelk was on this computer twice: in the papers folder and in the sync
// folder. Once, where the disk can clone (see FileCopy.h), the papers folder's copy becomes a clone of the sync
// folder's identical one. Only Owelk's own papers folder is touched, never a PDF the reader keeps elsewhere.
void Pass::shareCopiesOnce()
{
    if (m_papers.isEmpty() || setting(m_db, "sync.sharedCopies") == "1") return;
    const auto papers = QDir(m_papers).absolutePath() + "/";
    QList<std::pair<QString, QString>> copies;
    {
        QSqlQuery query(m_db);
        if (!run(query, "SELECT DISTINCT url,sha256 FROM documents WHERE kind='pdf' AND length(sha256)=64")) return;
        while (query.next()) {
            const auto local = QFileInfo(QUrl(query.value(0).toString()).toLocalFile()).absoluteFilePath();
            const auto shared = m_folder + "/Papers/" + query.value(1).toString() + ".pdf";
            if (local.startsWith(papers) && QFileInfo::exists(local) && QFileInfo::exists(shared))
                copies.append({shared, local});
        }
    }
    for (const auto &[shared, local] : std::as_const(copies)) {
        if (m_cancel->load()) return; // Quitting: the rest next time.
        if (shareIdentical(shared, local) == ShareResult::CannotClone) break; // This disk cannot: plain copies stay.
    }
    setSetting(m_db, "sync.sharedCopies", "1");
}

bool Pass::writeSegments(const QByteArray &lines)
{
    const auto folder = m_folder + "/devices/" + m_device;
    if (!QDir().mkpath(folder)) {
        outcome.error = ui("Cannot write to the sync folder.");
        return false;
    }
    if (!QFileInfo::exists(folder + "/device.json")) {
        QFile about(folder + "/device.json");
        if (about.open(QIODevice::WriteOnly))
            about.write(QJsonDocument(
                QJsonObject{{"name", QSysInfo::machineHostName()}, {"system", QSysInfo::prettyProductName()}})
                    .toJson());
    }
    const auto existing = QDir(folder).entryList({"*.jsonl"}, QDir::Files, QDir::Name);
    int sequence = existing.isEmpty() ? 1 : QFileInfo(existing.last()).baseName().toInt();
    if (!existing.isEmpty()) {
        // Continue the last file only if it ends with a whole line.
        QFile last(folder + "/" + existing.last());
        bool whole = false;
        if (last.size() < segmentLimit && last.open(QIODevice::ReadOnly)) {
            whole = last.size() == 0 || (last.seek(last.size() - 1) && last.read(1) == "\n");
            last.close();
        }
        if (!whole) ++sequence;
    }
    qsizetype start = 0;
    while (start < lines.size()) {
        QFile file(folder + "/" + segmentName(sequence));
        if (!file.open(QIODevice::Append)) {
            outcome.error = ui("Cannot write to the sync folder.");
            return false;
        }
        // Whole lines up to the size limit (at least one line per file).
        qsizetype end = start;
        while (end < lines.size()) {
            const auto next = lines.indexOf('\n', end) + 1;
            if (end > start && file.size() + (next - start) > segmentLimit) break;
            end = next;
        }
        if (file.write(lines.mid(start, end - start)) != end - start || !file.flush()) {
            outcome.error = ui("Cannot write to the sync folder.");
            return false;
        }
        start = end;
        if (start < lines.size()) ++sequence;
    }
    return true;
}

// A paper deleted for good (here, or on another computer and heard of here) whose PDF no paper here uses any more,
// in the Library or its Trash: the folder's copy goes, and the sync program takes it off the other computers. Each
// computer keeps its own copy until it deletes the paper itself (then to the system Trash). Only the PDFs of deleted
// papers are looked at, so a PDF that arrives before its paper's row is left alone.
void Pass::removeUnusedPapers()
{
    QStringList gone;
    {
        QSqlQuery query(m_db);
        if (!run(query, "SELECT sha256 FROM sync_gone")) return;
        while (query.next()) gone << query.value(0).toString();
    }
    for (const auto &sha : std::as_const(gone)) {
        if (m_cancel->load()) return;
        QSqlQuery used(m_db);
        if (!run(used,
                "SELECT 1 FROM documents WHERE sha256=? AND kind='pdf' AND (removed_at IS NULL OR trashed_at IS NOT "
                "NULL OR chat_only=1) LIMIT 1",
                {sha}))
            return;
        if (!used.next()) {
            const auto remote = "Papers/" + sha + ".pdf";
            const auto path = m_folder + "/" + remote;
            if (QFileInfo::exists(path) && !QFile::remove(path)) continue; // Tried again on the next pass.
            if (!run("DELETE FROM sync_files WHERE remote=?", {remote})) return;
        }
        if (!run("DELETE FROM sync_gone WHERE sha256=?", {sha})) return;
    }
}

// A Library paper's PDF missing from the folder goes there again from the copy here: one computer may have taken it
// away (its last paper deleted there) before this computer's change for the same PDF arrived.
void Pass::sendMissingPapers()
{
    const auto names = QDir(m_folder + "/Papers").entryList({"*.pdf"}, QDir::Files);
    const QSet<QString> present(names.cbegin(), names.cend());
    QList<QPair<QString, QString>> missing;
    {
        QSqlQuery query(m_db);
        if (!run(query,
                "SELECT url,sha256 FROM documents WHERE kind='pdf' AND (removed_at IS NULL OR chat_only=1) AND "
                "length(sha256)=64"))
            return;
        while (query.next()) {
            const auto sha = query.value(1).toString();
            if (!isSha256(sha) || present.contains(sha + ".pdf")) continue;
            const auto local = QUrl(query.value(0).toString()).toLocalFile();
            if (!local.isEmpty() && QFileInfo::exists(local)) missing.append({local, "Papers/" + sha + ".pdf"});
        }
    }
    for (const auto &[local, remote] : std::as_const(missing))
        if (!run("INSERT OR IGNORE INTO sync_files(local,remote,outgoing) VALUES(?,?,1)", {local, remote})) return;
}

// A chat's picture missing from the folder goes there from the copy here (chats from before pictures were synced,
// or a computer that joined later), so every computer that has the chat can show it.
void Pass::sendMissingPictures()
{
    const auto names = QDir(m_folder + "/Files/ai-attachments").entryList(QDir::Files);
    const QSet<QString> present(names.cbegin(), names.cend());
    QStringList missing;
    {
        QSqlQuery query(m_db);
        if (!run(query,
                "SELECT context_json FROM ai_messages WHERE role='user' AND context_json LIKE "
                "'%ai-attachments%'"))
            return;
        while (query.next())
            for (const auto &name : chatPictures(query.value(0).toString()))
                if (!present.contains(name) && QFileInfo::exists(m_data + "/ai-attachments/" + name)) missing << name;
    }
    for (const auto &name : std::as_const(missing))
        if (!run("INSERT OR IGNORE INTO sync_files(local,remote,outgoing) VALUES(?,?,1)",
                {m_data + "/ai-attachments/" + name, "Files/ai-attachments/" + name}))
            return;
}

// Asked for (Settings › Library › Clean Up): the folder's chat pictures that no chat here has. Only ones a day old or
// more: a picture of a chat whose row has not reached this computer yet is newer than that.
void Pass::removeUnusedPictures()
{
    const auto cutoff = QDateTime::currentDateTime().addDays(-1);
    for (const auto &file : QDir(m_folder + "/Files/ai-attachments").entryInfoList(QDir::Files)) {
        if (m_cancel->load()) return;
        if (!plainName(file.fileName()) || file.lastModified() > cutoff) continue;
        QSqlQuery used(m_db);
        if (!run(used, "SELECT 1 FROM ai_messages WHERE instr(context_json,?)>0 LIMIT 1", {file.fileName()})) return;
        if (used.next()) continue;
        used.finish();
        if (QFile::remove(file.absoluteFilePath()))
            run("DELETE FROM sync_files WHERE remote=?", {"Files/ai-attachments/" + file.fileName()});
    }
}

void Pass::moveFiles()
{
    struct Item {
        QString local, remote;
        bool outgoing;
    };
    QList<Item> items;
    {
        QSqlQuery query(m_db);
        if (!run(query, "SELECT local,remote,outgoing FROM sync_files")) return;
        while (query.next())
            items.append({query.value(0).toString(), query.value(1).toString(), query.value(2).toBool()});
    }
    for (const auto &item : std::as_const(items)) {
        if (m_cancel->load()) return;
        if (!safeRemote(item.remote)) {
            run("DELETE FROM sync_files WHERE local=? AND remote=? AND outgoing=?",
                {item.local, item.remote, item.outgoing});
            continue;
        }
        const auto remote = m_folder + "/" + item.remote;
        auto local = item.local;
        bool done = true;
        if (item.outgoing) {
            if (!QFileInfo::exists(remote) && QFileInfo::exists(item.local)) done = copyFile(item.local, remote);
        } else {
            // Another file took this paper's name before the paper arrived: the paper gets a name of its own and
            // that file stays as it is.
            const auto sha = QFileInfo(item.remote).completeBaseName();
            if (QFileInfo::exists(local) && item.remote.startsWith("Papers/")
                && FileFingerprint::sha256(local) != sha) {
                const auto own
                    = localPaperPath({{"sha256", sha}, {"id", sha}, {"url", QUrl::fromLocalFile(local).toString()}});
                if (!run("UPDATE documents SET url=? WHERE url=?",
                        {QUrl::fromLocalFile(own).toString(), QUrl::fromLocalFile(local).toString()})
                    || !run("UPDATE sync_files SET local=? WHERE local=? AND remote=? AND outgoing=0",
                        {own, local, item.remote}))
                    continue;
                local = own;
            }
            if (!QFileInfo::exists(local)) {
                if (!QFileInfo::exists(remote)) {
                    // Not here yet: the sync program is still bringing it. A chat's picture is not waited for (the
                    // computer that has it sends it when it next syncs; one it no longer has never comes).
                    if (!item.remote.startsWith("Files/ai-attachments/")) ++outcome.waiting;
                    continue;
                }
                done = copyFile(remote, local);
                if (done && item.remote.startsWith("Papers/"))
                    outcome.newSources << QUrl::fromLocalFile(local).toString();
            }
        }
        if (done)
            run("DELETE FROM sync_files WHERE local=? AND remote=? AND outgoing=?",
                {local, item.remote, item.outgoing});
    }
}

bool markerMatches(const QString &folder, const QString &library)
{
    return !library.isEmpty() && readJson(folder + "/" + markerName).value("library").toString() == library;
}

LibrarySync::Outcome runPass(const QString &data, const QString &papers, const QString &folder, const QString &device,
    const QString &library, std::shared_ptr<std::atomic_bool> cancel, bool exportOnly,
    std::shared_ptr<std::atomic<qint64>> holdForYouUntil, std::shared_ptr<std::atomic_bool> cleanPictures)
{
    if (!markerMatches(folder, library)) {
        LibrarySync::Outcome outcome;
        outcome.error = ui(
            "The sync folder is not available. Check that its sync program (Google Drive, Dropbox, …) is running.");
        return outcome;
    }
    WorkerConnection connection(data + "/owelk.sqlite3");
    Pass pass(connection.db, data, papers, folder, device, std::move(cancel));
    pass.holdForYouUntil = std::move(holdForYouUntil);
    if (!connection.db.isOpen()) {
        pass.outcome.error = connection.db.lastError().text();
        return pass.outcome;
    }
    // Changes made here still go out when those from elsewhere cannot all be read in (the error is shown).
    if (!exportOnly && pass.readAgainAfterUpdate()) pass.importChanges();
    if (!pass.exportChanges()) return pass.outcome;
    if (!exportOnly) {
        pass.removeUnusedPapers();
        pass.sendMissingPapers();
        // Once per session: reading every question's context goes past its (possibly very long) text.
        static QMutex picturesLock;
        static QSet<QString> picturesSent;
        bool pictures = false;
        {
            QMutexLocker lock(&picturesLock);
            pictures = !picturesSent.contains(data);
            picturesSent.insert(data);
        }
        if (pictures) pass.sendMissingPictures();
        if (cleanPictures && cleanPictures->exchange(false)) pass.removeUnusedPictures();
        pass.moveFiles();
        pass.shareCopiesOnce();
    }
    return pass.outcome;
}
} // namespace

LibrarySync::LibrarySync(const QString &dataDirectory, QObject *parent) : QObject(parent), m_directory(dataDirectory)
{
    m_pool.setMaxThreadCount(1);
    m_timer.setInterval(30000);
    connect(&m_timer, &QTimer::timeout, this, &LibrarySync::syncNow);
}

LibrarySync::~LibrarySync()
{
    m_cancel->store(true);
    m_pool.waitForDone();
}

void LibrarySync::start()
{
    WorkerConnection db(m_directory + "/owelk.sqlite3");
    m_folder = setting(db.db, "sync.folder");
    m_library = setting(db.db, "sync.library");
    if (m_folder.isEmpty()) return;
    m_device = deviceId(db.db);
    QString error;
    if (!installTracking(db.db, &error)) m_status = error;
    m_timer.start();
    QTimer::singleShot(2000, this, &LibrarySync::syncNow);
    emit changed();
}

QString LibrarySync::setFolder(const QUrl &chosen)
{
    auto path = chosen.isLocalFile() ? chosen.toLocalFile() : chosen.toString();
    if (path.isEmpty() || !QFileInfo(path).isDir()) return ui("Choose a folder.");
    path = QDir(path).absolutePath();
    // Owelk always keeps its files in an "Owelk" folder inside the chosen one (choosing that folder
    // itself, or an existing sync folder, works too), so any drive folder gives the same place.
    if (!QFileInfo::exists(path + "/" + markerName) && QFileInfo(path).fileName() != "Owelk") path += "/Owelk";
    if (!QDir().mkpath(path)) return ui("Owelk cannot write to this folder.");
    auto library = readJson(path + "/" + markerName).value("library").toString();
    if (library.isEmpty()) {
        library = QUuid::createUuid().toString(QUuid::WithoutBraces);
        QFile marker(path + "/" + markerName);
        if (!marker.open(QIODevice::WriteOnly)
            || marker.write(QJsonDocument(QJsonObject{{"app", "Owelk"}, {"library", library},
                                              {"created", QDateTime::currentDateTimeUtc().toString(Qt::ISODate)}})
                       .toJson())
                <= 0)
            return ui("Owelk cannot write to this folder.");
    }
    m_cancel->store(true);
    m_pool.waitForDone();
    m_cancel = std::make_shared<std::atomic_bool>(false);
    WorkerConnection db(m_directory + "/owelk.sqlite3");
    QString error;
    if (!installTracking(db.db, &error)) return error;
    m_device = deviceId(db.db);
    if (library != m_library && !markEverything(db.db, &error)) return error;
    if (!setSetting(db.db, "sync.folder", path) || !setSetting(db.db, "sync.library", library))
        return ui("Cannot save the sync folder.");
    m_folder = path;
    m_library = library;
    m_status.clear();
    m_timer.start();
    emit changed();
    syncNow();
    return {};
}

void LibrarySync::turnOff()
{
    m_timer.stop();
    m_cancel->store(true);
    m_pool.waitForDone();
    m_cancel = std::make_shared<std::atomic_bool>(false);
    WorkerConnection db(m_directory + "/owelk.sqlite3");
    setSetting(db.db, "sync.folder", QString());
    m_folder.clear();
    m_status.clear();
    m_computers.clear();
    emit changed();
}

void LibrarySync::syncNow()
{
    if (m_folder.isEmpty()) return;
    if (m_running) {
        m_again = true;
        return;
    }
    m_running = true;
    emit changed();
    auto *watcher = new QFutureWatcher<Outcome>(this);
    connect(watcher, &QFutureWatcher<Outcome>::finished, this, [this, watcher] {
        watcher->deleteLater();
        finished(watcher->result());
    });
    watcher->setFuture(QtConcurrent::run(&m_pool, runPass, m_directory, m_papers, m_folder, m_device, m_library,
        m_cancel, false, m_holdForYouUntil, m_cleanPictures));
}

LibrarySync::Outcome LibrarySync::syncBlocking()
{
    // A pass already started in the background reports first.
    while (m_running) {
        m_pool.waitForDone();
        QCoreApplication::processEvents();
    }
    const auto outcome = runPass(
        m_directory, m_papers, m_folder, m_device, m_library, m_cancel, false, m_holdForYouUntil, m_cleanPictures);
    m_running = true;
    finished(outcome);
    return outcome;
}

void LibrarySync::finish()
{
    m_timer.stop();
    if (m_folder.isEmpty()) return;
    m_cancel->store(true);
    m_pool.waitForDone();
    // Nothing waits any longer: papers For You is still scoring go out without their score.
    runPass(m_directory, m_papers, m_folder, m_device, m_library, m_cancel, true, nullptr, nullptr);
    m_folder.clear();
}

void LibrarySync::holdNewForYou(bool on)
{
    const bool held = m_holdForYouUntil->exchange(on ? QDateTime::currentMSecsSinceEpoch() + 10 * 60 * 1000 : 0) > 0;
    if (held && !on) syncNow();
}

void LibrarySync::finished(const Outcome &outcome)
{
    m_running = false;
    m_computers = outcome.computers;
    if (!outcome.error.isEmpty())
        m_status = outcome.error;
    else
        m_status = ui("Synced at ") + QLocale().toString(QTime::currentTime(), QLocale::ShortFormat)
            + (outcome.waiting ? ui(" · waiting for %1 files from the folder").arg(outcome.waiting) : QString())
            + (outcome.skipped ? ui(" · %1 changes from other computers could not be applied").arg(outcome.skipped)
                               : QString());
    emit changed();
    if (outcome.received || !outcome.newSources.isEmpty()) emit received(outcome.tables, outcome.newSources);
    if (m_again) {
        m_again = false;
        syncNow();
    }
}
