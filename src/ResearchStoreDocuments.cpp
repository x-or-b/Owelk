#include "ResearchStore.h"
#include "DocumentMerge.h"
#include "UiText.h"

#include <QDir>
#include "FileFingerprint.h"
#include "FileReveal.h"
#include "LibrarySync.h"
#include "PaperIndex.h"
#include "MetadataLookup.h"
#include "PaperMetadata.h"

#include <QDateTime>
#include <QFileInfo>
#include <QFutureWatcher>
#include <QRegularExpression>
#include <QSet>
#include <QSqlError>
#include <QSqlQuery>
#include <QTimer>
#include <QUuid>
#include <QtConcurrent>
#include <QThread>

namespace {
bool run(QSqlDatabase &db, const QString &sql, QString *error)
{
    QSqlQuery query(db);
    if (query.exec(sql)) return true;
    *error = query.lastError().text() + " (" + sql.left(80) + ")";
    return false;
}

// A null QString binds as SQL NULL; detail columns are NOT NULL and use '' for unknown.
QString text(const QString &value)
{
    return value.isNull() ? QStringLiteral("") : value;
}

int count(QSqlDatabase &db, const QString &table)
{
    QSqlQuery query(db);
    return query.exec("SELECT count(*) FROM " + table) && query.next() ? query.value(0).toInt() : -1;
}

// Replace a URL-keyed table with a document-keyed copy. Every row must survive the join.
bool rebuild(QSqlDatabase &db, const QString &table, const QString &create, const QString &copy, QString *error)
{
    const auto next = table + "_v3";
    if (!run(db, create.arg(next), error) || !run(db, copy.arg(next), error)) return false;
    if (count(db, table) != count(db, next)) {
        *error = ui("Upgrading %1 would lose rows. Nothing was changed.").arg(table);
        return false;
    }
    return run(db, "DROP TABLE " + table, error) && run(db, "ALTER TABLE " + next + " RENAME TO " + table, error);
}
}

bool ResearchStore::adoptDocumentIds(QSqlDatabase &db, QString *error)
{
    if (!run(db,
            "CREATE TABLE documents (id TEXT PRIMARY KEY, url TEXT NOT NULL UNIQUE, added_at TEXT NOT NULL, "
            "title TEXT NOT NULL DEFAULT '', authors TEXT NOT NULL DEFAULT '', year TEXT NOT NULL DEFAULT '', "
            "doi TEXT NOT NULL DEFAULT '', arxiv TEXT NOT NULL DEFAULT '', "
            // '' not read yet, 'pdf' read from the file, 'user' edited and never overwritten.
            "metadata_origin TEXT NOT NULL DEFAULT '', metadata_sha256 TEXT NOT NULL DEFAULT '')",
            error))
        return false;
    QStringList urls;
    {
        QSqlQuery query(db);
        if (!query.exec("SELECT url FROM recent_documents UNION SELECT url FROM reading_positions "
                        "UNION SELECT url FROM workspace_documents UNION SELECT url FROM workspace_document_exclusions "
                        "UNION SELECT source FROM captures UNION SELECT source FROM highlights")) {
            *error = query.lastError().text();
            return false;
        }
        while (query.next()) urls.append(query.value(0).toString());
    }
    const auto now = QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs);
    for (const auto &url : urls) {
        QSqlQuery insert(db);
        insert.prepare("INSERT INTO documents(id,url,added_at) VALUES(?,?,?)");
        insert.addBindValue(QUuid::createUuid().toString(QUuid::WithoutBraces));
        insert.addBindValue(url);
        insert.addBindValue(now);
        if (!insert.exec()) {
            *error = insert.lastError().text();
            return false;
        }
    }
    const auto color = defaultAnnotationColor();
    return rebuild(db, "recent_documents",
               "CREATE TABLE %1 (document_id TEXT PRIMARY KEY REFERENCES documents(id), opened_at TEXT NOT NULL)",
               "INSERT INTO %1 SELECT d.id,r.opened_at FROM recent_documents r JOIN documents d ON d.url=r.url", error)
        && rebuild(db, "reading_positions",
            "CREATE TABLE %1 (document_id TEXT PRIMARY KEY REFERENCES documents(id), position TEXT NOT NULL)",
            "INSERT INTO %1 SELECT d.id,r.position FROM reading_positions r JOIN documents d ON d.url=r.url", error)
        && rebuild(db, "workspace_documents",
            "CREATE TABLE %1 (workspace_id TEXT NOT NULL, document_id TEXT NOT NULL REFERENCES documents(id), "
            "PRIMARY KEY(workspace_id,document_id))",
            "INSERT INTO %1 SELECT w.workspace_id,d.id FROM workspace_documents w JOIN documents d ON d.url=w.url",
            error)
        && rebuild(db, "workspace_document_exclusions",
            "CREATE TABLE %1 (workspace_id TEXT NOT NULL, document_id TEXT NOT NULL REFERENCES documents(id), "
            "PRIMARY KEY(workspace_id,document_id))",
            "INSERT INTO %1 SELECT w.workspace_id,d.id FROM workspace_document_exclusions w "
            "JOIN documents d ON d.url=w.url",
            error)
        && rebuild(db, "captures",
            "CREATE TABLE %1 (id TEXT PRIMARY KEY, document_id TEXT NOT NULL REFERENCES documents(id), "
            "sha256 TEXT NOT NULL, page INTEGER NOT NULL, x REAL NOT NULL, y REAL NOT NULL, "
            "width REAL NOT NULL, height REAL NOT NULL, image TEXT NOT NULL, created_at TEXT NOT NULL)",
            "INSERT INTO %1 SELECT c.id,d.id,c.sha256,c.page,c.x,c.y,c.width,c.height,c.image,c.created_at "
            "FROM captures c JOIN documents d ON d.url=c.source",
            error)
        && rebuild(db, "highlights",
            QStringLiteral(
                "CREATE TABLE %1 (id TEXT PRIMARY KEY, document_id TEXT NOT NULL REFERENCES documents(id), "
                "sha256 TEXT NOT NULL, page INTEGER NOT NULL, text TEXT NOT NULL, rectangles TEXT NOT NULL, "
                "start_index INTEGER NOT NULL, end_index INTEGER NOT NULL, created_at TEXT NOT NULL, deleted_at TEXT, "
                "color TEXT NOT NULL DEFAULT '%2', kind TEXT NOT NULL DEFAULT 'highlight', body TEXT NOT NULL DEFAULT "
                "'', "
                "image TEXT NOT NULL DEFAULT '', drawing TEXT NOT NULL DEFAULT '[]')")
                .arg("%1", color),
            "INSERT INTO %1 SELECT h.id,d.id,h.sha256,h.page,h.text,h.rectangles,h.start_index,h.end_index,"
            "h.created_at,h.deleted_at,h.color,h.kind,h.body,h.image,h.drawing FROM highlights h "
            "JOIN documents d ON d.url=h.source",
            error)
        && run(db, "CREATE INDEX highlights_document ON highlights(document_id)", error)
        && run(db, "CREATE INDEX highlights_live ON highlights(deleted_at, created_at)", error)
        && run(db, "CREATE INDEX captures_document ON captures(document_id)", error);
}

QString ResearchStore::findDocument(const QUrl &source) const
{
    const auto url = resolvedSource(source);
    if (!url.isLocalFile() && url.scheme() != "http" && url.scheme() != "https") return {};
    QSqlQuery query(m_database);
    query.prepare("SELECT id FROM documents WHERE url=?");
    query.addBindValue(url.toString());
    return query.exec() && query.next() ? query.value(0).toString() : QString();
}

QString ResearchStore::ensureDocument(const QUrl &source)
{
    const auto existing = findDocument(source);
    if (!existing.isEmpty()) return existing;
    const auto url = resolvedSource(source);
    if (!url.isLocalFile()) return {}; // Web pages are added explicitly by ensureWebDocument.
    const auto id = QUuid::createUuid().toString(QUuid::WithoutBraces);
    QSqlQuery query(m_database);
    query.prepare("INSERT INTO documents(id,url,added_at) VALUES(?,?,?)");
    query.addBindValue(id);
    query.addBindValue(url.toString());
    query.addBindValue(QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs));
    if (!query.exec()) return {};
    refreshMetadata(id, url, false);
    return id;
}

QUrl ResearchStore::chatAttachment(const QUrl &file, bool sameBytes)
{
    const auto url = resolvedSource(file);
    const QFileInfo info(url.toLocalFile());
    if (!url.isLocalFile() || !info.isFile() || info.suffix().compare("pdf", Qt::CaseInsensitive)
        || !findDocument(url).isEmpty())
        return url;
    // The same PDF already in the Library (Owelk's own copy of it, say): that paper.
    if (sameBytes) {
        const auto hash = FileFingerprint::sha256(url.toLocalFile());
        QSqlQuery same(m_database);
        same.prepare("SELECT url FROM documents WHERE sha256=? AND kind='pdf' AND removed_at IS NULL LIMIT 1");
        same.addBindValue(hash);
        if (!hash.isEmpty() && same.exec() && same.next()) return QUrl(same.value(0).toString());
        // A paper added a moment ago has no fingerprint saved yet (its details are still being read): its file's, once
        // known (as in adoptFile; nothing is read again here).
        QSqlQuery pending(m_database);
        if (!hash.isEmpty()
            && pending.exec("SELECT url FROM documents WHERE sha256='' AND kind='pdf' AND removed_at IS NULL"))
            while (pending.next()) {
                const QUrl other(pending.value(0).toString());
                if (other.isLocalFile() && FileFingerprint::knownSha256(other.toLocalFile()) == hash) return other;
            }
    }
    // Otherwise the chat's own attachment: a document, so its pages and the answer's citations open, kept out of
    // the Library (its list, Owelk's copies, the shared folder's PDFs, search) until Add to Library.
    const auto id = QUuid::createUuid().toString(QUuid::WithoutBraces);
    const auto now = QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs);
    QSqlQuery query(m_database);
    query.prepare("INSERT INTO documents(id,url,added_at,removed_at,chat_only) VALUES(?,?,?,?,1)");
    query.addBindValue(id);
    query.addBindValue(url.toString());
    query.addBindValue(now);
    query.addBindValue(now);
    if (!query.exec()) return url;
    refreshMetadata(id, url, false);
    return url;
}

QStringList ResearchStore::unusedChatAttachments() const
{
    // In use while any chat has it (one in the Trash too), an answer or a note points at it, or the reader marked,
    // linked or saved a word from it (Words): only what nothing has any more can go.
    QStringList ids;
    QSqlQuery query(m_database);
    if (!query.exec("SELECT d.id FROM documents d WHERE d.chat_only=1 AND d.removed_at IS NOT NULL AND NOT EXISTS("
                    "SELECT 1 FROM links l WHERE (l.to_kind='document' AND l.to_id=d.id) OR (l.from_kind='document' "
                    "AND l.from_id=d.id)) AND NOT EXISTS(SELECT 1 FROM ai_threads t WHERE t.source=d.url) AND NOT "
                    "EXISTS(SELECT 1 FROM highlights h WHERE h.document_id=d.id AND h.deleted_at IS NULL) AND NOT "
                    "EXISTS(SELECT 1 FROM collection_documents c WHERE c.document_id=d.id) AND NOT EXISTS(SELECT 1 "
                    "FROM document_tags g WHERE g.document_id=d.id) AND NOT EXISTS(SELECT 1 FROM vocabulary v WHERE "
                    "v.document_id=d.id AND v.removed_at IS NULL)"))
        return {};
    while (query.next()) {
        const auto id = query.value(0).toString();
        // Cited by an answer or a note (owelk://document/<id>), looked for one by one.
        QSqlQuery cited(m_database);
        cited.prepare("SELECT 1 FROM ai_messages WHERE instr(content,?)>0 UNION ALL SELECT 1 FROM notes WHERE "
                      "instr(body,?)>0 LIMIT 1");
        const auto link = "owelk://document/" + id;
        cited.addBindValue(link);
        cited.addBindValue(link);
        if (!cited.exec()) return {}; // Cannot tell: nothing goes.
        if (!cited.next()) ids << id;
    }
    return ids;
}

QVariantMap ResearchStore::chatAttachmentCleanup() const
{
    QStringList names;
    qint64 bytes = 0;
    for (const auto &id : unusedChatAttachments()) {
        QSqlQuery query(m_database);
        query.prepare("SELECT url FROM documents WHERE id=?");
        query.addBindValue(id);
        if (!query.exec() || !query.next()) continue;
        const QUrl url(query.value(0).toString());
        names << displayName(url);
        // Only the copies Owelk keeps count (the reader's own files stay).
        if (url.toLocalFile().startsWith(m_directory + "/chat-files/")) bytes += QFileInfo(url.toLocalFile()).size();
    }
    return {{"count", int(names.size())}, {"names", names}, {"bytes", bytes}};
}

int ResearchStore::cleanUpChatAttachments()
{
    int removed = 0;
    for (const auto &id : unusedChatAttachments()) {
        QSqlQuery row(m_database);
        row.prepare("SELECT url FROM documents WHERE id=? AND chat_only=1");
        row.addBindValue(id);
        if (!row.exec() || !row.next()) continue;
        const QUrl url(row.value(0).toString());
        row.finish();
        if (!m_database.transaction()) continue;
        bool ok = true;
        for (const auto *table : {"highlights", "recent_documents", "reading_positions", "reading_days"}) {
            QSqlQuery query(m_database);
            query.prepare(QStringLiteral("DELETE FROM %1 WHERE document_id=?").arg(table));
            query.addBindValue(id);
            ok = ok && query.exec();
        }
        // Its record goes on every computer; the shared folder's PDF once nothing uses it (sync).
        QSqlQuery remove(m_database);
        remove.prepare("DELETE FROM documents WHERE id=? AND chat_only=1");
        remove.addBindValue(id);
        ok = ok && remove.exec();
        if (!ok || !m_database.commit()) {
            m_database.rollback();
            continue;
        }
        // Only a copy Owelk keeps (sync brought it here); a file the reader attached from their folders stays.
        if (url.toLocalFile().startsWith(m_directory + "/chat-files/")) QFile::moveToTrash(url.toLocalFile());
        ++removed;
    }
    // The shared folder's pictures no chat has any more go on the next pass.
    m_sync->cleanUpPictures();
    m_sync->syncNow();
    emit message(
        removed ? QString(ui("Removed %1 unused chat attachments.")).arg(removed) : ui("No unused chat attachments."));
    return removed;
}

bool ResearchStore::keepInLibrary(const QUrl &source)
{
    const auto document = chatOnly(source) ? findDocument(source) : QString();
    if (document.isEmpty()) return false;
    QSqlQuery query(m_database);
    query.prepare("UPDATE documents SET removed_at=NULL,trashed_at=NULL,chat_only=0 WHERE id=?");
    query.addBindValue(document);
    if (!query.exec()) return false;
    announceDocumentsChanged();
    return true;
}

bool ResearchStore::chatOnly(const QUrl &source) const
{
    const auto url = resolvedSource(source);
    if (!url.isLocalFile()) return false;
    QSqlQuery query(m_database);
    query.prepare("SELECT 1 FROM documents WHERE url=? AND chat_only=1 AND removed_at IS NOT NULL");
    query.addBindValue(url.toString());
    return query.exec() && query.next();
}

QString ResearchStore::ensureWebDocument(const QUrl &page, const QString &title)
{
    if (page.scheme() != "http" && page.scheme() != "https") return {};
    auto id = findDocument(page);
    QSqlQuery query(m_database);
    if (id.isEmpty()) {
        id = QUuid::createUuid().toString(QUuid::WithoutBraces);
        query.prepare("INSERT INTO documents(id,url,added_at,kind,metadata_origin) VALUES(?,?,?,'web','web')");
        query.addBindValue(id);
        query.addBindValue(page.toString());
        query.addBindValue(QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs));
        if (!query.exec()) return {};
    }
    // The page title is its name; user-edited details win.
    const auto name = title.simplified().left(300);
    if (!name.isEmpty()) {
        query.prepare("UPDATE documents SET title=? WHERE id=? AND metadata_origin<>'user'");
        query.addBindValue(name);
        query.addBindValue(id);
        if (query.exec() && query.numRowsAffected() == 1) rememberTitle(page, name);
    }
    return id;
}

void ResearchStore::loadDocumentNames()
{
    m_titles.clear();
    m_nameParts = fileNameParts();
    QSqlQuery query(m_database);
    query.exec("SELECT url,title,authors,year,arxiv,kind FROM documents WHERE title<>''");
    while (query.next()) {
        const auto title = query.value(1).toString();
        m_titles.insert(query.value(0).toString(),
            query.value(5).toString() == "web"
                ? title
                : PaperMetadataText::paperName(
                      {title, query.value(2).toString(), query.value(3).toString(), "", query.value(4).toString()},
                      m_nameParts));
    }
}

void ResearchStore::rememberPaperName(const QUrl &url)
{
    QSqlQuery query(m_database);
    query.prepare("SELECT title,authors,year,arxiv,kind FROM documents WHERE url=?");
    query.addBindValue(url.toString());
    if (!query.exec() || !query.next()) return;
    const auto title = query.value(0).toString();
    rememberTitle(url,
        query.value(4).toString() == "web"
            ? title
            : PaperMetadataText::paperName(
                  {title, query.value(1).toString(), query.value(2).toString(), "", query.value(3).toString()},
                  m_nameParts));
}

void ResearchStore::rememberTitle(const QUrl &url, const QString &title)
{
    if (title.isEmpty())
        m_titles.remove(url.toString());
    else
        m_titles.insert(url.toString(), title);
}

QString ResearchStore::localPath(const QUrl &url) const
{
    return url.isLocalFile() ? QDir::toNativeSeparators(url.toLocalFile()) : url.toString();
}

QUrl ResearchStore::fileUrl(const QString &path) const
{
    return QUrl::fromLocalFile(QDir::fromNativeSeparators(path));
}

void ResearchStore::showInFolder(const QUrl &source) const
{
    const auto url = resolvedSource(source);
    if (url.isLocalFile()) FileReveal::reveal(url.toLocalFile());
}

QString ResearchStore::displayName(const QUrl &source) const
{
    const auto url = resolvedSource(source);
    const auto title = m_titles.value(url.toString());
    if (!title.isEmpty()) return title;
    return url.isLocalFile() ? fileName(url) : url.host() + url.path();
}

QVariantMap ResearchStore::documentDetails(const QUrl &source) const
{
    const auto url = resolvedSource(source);
    QSqlQuery query(m_database);
    query.prepare(
        "SELECT title,authors,year,doi,arxiv,metadata_origin,reading_state,favorite FROM documents WHERE url=?");
    query.addBindValue(url.toString());
    QVariantMap details{{"source", url}, {"fileName", fileName(url)}};
    if (!query.exec() || !query.next()) return details;
    details.insert({{"title", query.value(0)}, {"authors", query.value(1)}, {"year", query.value(2)},
        {"doi", query.value(3)}, {"arxiv", query.value(4)}, {"origin", query.value(5)},
        {"readingState", query.value(6)}, {"favorite", query.value(7).toBool()}, {"readSeconds", readingSeconds(url)}});
    return details;
}

bool ResearchStore::updateDocumentDetails(const QUrl &source, const QVariantMap &input)
{
    const auto value = [&](const char *key) { return input.value(key).toString().simplified(); };
    const auto title = value("title"), authors = value("authors"), year = value("year"), doi = value("doi"),
               arxiv = value("arxiv");
    static const QRegularExpression yearFormat("^(\\d{4})?$");
    if (title.size() > 300 || authors.size() > 1000 || doi.size() > 200 || arxiv.size() > 40
        || !yearFormat.match(year).hasMatch()) {
        emit message(ui("Check the details: title up to 300 characters, year as four digits."));
        return false;
    }
    const auto id = ensureDocument(source);
    QSqlQuery query(m_database);
    query.prepare("UPDATE documents SET title=?,authors=?,year=?,doi=?,arxiv=?,metadata_origin='user' WHERE id=?");
    for (const auto &field : {title, authors, year, doi, arxiv}) query.addBindValue(text(field));
    query.addBindValue(id);
    if (id.isEmpty() || !query.exec() || query.numRowsAffected() != 1) {
        emit message(ui("Cannot save paper details."));
        return false;
    }
    rememberPaperName(resolvedSource(source));
    announceDocumentsChanged();
    return true;
}

namespace {
const auto missingWhere = QStringLiteral(
    "url LIKE 'file:%' AND removed_at IS NULL AND (trim(title)='' OR trim(authors)='' OR trim(year)='')");
}

QVariantMap ResearchStore::missingDetails() const
{
    QSqlQuery query(m_database);
    if (!query.exec("SELECT count(*),coalesce(sum(doi<>'' OR arxiv<>''),0) FROM documents WHERE " + missingWhere)
        || !query.next())
        return {{"count", 0}, {"lookable", 0}};
    return {{"count", query.value(0).toInt()}, {"lookable", query.value(1).toInt()}};
}

void ResearchStore::fillMissingDetails()
{
    if (fillingDetails()) return;
    QSqlQuery query(m_database);
    query.exec("SELECT id,url,doi,arxiv FROM documents WHERE " + missingWhere
        + " AND (doi<>'' OR arxiv<>'') ORDER BY added_at");
    while (query.next())
        m_fillQueue.append(
            {{"id", query.value(0)}, {"url", query.value(1)}, {"doi", query.value(2)}, {"arxiv", query.value(3)}});
    if (m_fillQueue.isEmpty()) return;
    m_fillTotal = int(m_fillQueue.size());
    m_fillDone = m_fillFilled = m_fillFailures = 0;
    startTask("fillDetails", QString(ui("Looking up details %1/%2")).arg(0).arg(m_fillTotal), m_fillTotal);
    emit fillingDetailsChanged();
    fillNextDetails();
}

void ResearchStore::fillNextDetails()
{
    if (m_fillQueue.isEmpty() || m_fillRequest >= 0) return;
    const auto next = m_fillQueue.first();
    m_fillAfterArxiv = !next.value("arxiv").toString().isEmpty();
    m_fillRequest
        = static_cast<MetadataLookup *>(m_lookup)->lookup({{"doi", next.value("doi")}, {"arxiv", next.value("arxiv")}});
}

void ResearchStore::detailsLookedUp(int request, const QVariantMap &details, const QString &error)
{
    if (request != m_fillRequest || m_fillQueue.isEmpty()) return;
    m_fillRequest = -1;
    const auto paper = m_fillQueue.takeFirst();
    ++m_fillDone;
    // A failed request (not a paper that was not found): offline, or the service down.
    m_fillFailures = error.startsWith("Lookup failed") ? m_fillFailures + 1 : 0;
    if (!details.isEmpty()) {
        const auto value = [&](const char *key, qsizetype most) {
            const auto found = details.value(key).toString().simplified();
            return text(found.size() <= most ? found : QString());
        };
        auto year = value("year", 4);
        if (!QRegularExpression("^\\d{4}$").match(year).hasMatch()) year = "";
        const auto title = value("title", 300), authors = value("authors", 1000);
        QSqlQuery query(m_database);
        // Only what is empty; the details are the reader's from now on, as after Look up and Save.
        query.prepare("UPDATE documents SET title=CASE WHEN trim(title)='' THEN ? ELSE title END,"
                      "authors=CASE WHEN trim(authors)='' THEN ? ELSE authors END,"
                      "year=CASE WHEN trim(year)='' THEN ? ELSE year END,"
                      "doi=CASE WHEN doi='' THEN ? ELSE doi END,arxiv=CASE WHEN arxiv='' THEN ? ELSE arxiv END,"
                      "metadata_origin='user' WHERE id=? AND removed_at IS NULL AND ((trim(title)='' AND ?<>'') OR "
                      "(trim(authors)='' AND ?<>'') OR (trim(year)='' AND ?<>''))");
        for (const auto &field : {title, authors, year, value("doi", 200), value("arxiv", 40)})
            query.addBindValue(field);
        query.addBindValue(paper.value("id"));
        for (const auto &field : {title, authors, year}) query.addBindValue(field);
        if (query.exec() && query.numRowsAffected() == 1) {
            ++m_fillFilled;
            rememberPaperName(resolvedSource(QUrl(paper.value("url").toString())));
            announceDocumentsChanged();
        }
    }
    progressTask("fillDetails", m_fillDone, m_fillTotal,
        QString(ui("Looking up details %1/%2")).arg(m_fillDone).arg(m_fillTotal));
    if (m_fillFailures >= 3) {
        endFillingDetails(ui("Cannot reach arXiv or Crossref. Try again later."));
        return;
    }
    if (m_fillQueue.isEmpty()) {
        endFillingDetails({});
        return;
    }
    QTimer::singleShot(m_fillAfterArxiv ? 3 * detailsPauseMs : detailsPauseMs, this, &ResearchStore::fillNextDetails);
}

void ResearchStore::stopFillingDetails()
{
    if (!fillingDetails()) return;
    endFillingDetails({});
}

void ResearchStore::endFillingDetails(const QString &note)
{
    m_fillQueue.clear();
    m_fillRequest = -1;
    finishTask("fillDetails");
    emit fillingDetailsChanged();
    emit message(note.isEmpty()
            ? QString(ui("Filled in the details of %1 of %2 papers.")).arg(m_fillFilled).arg(m_fillDone)
            : note);
}

void ResearchStore::resetDocumentDetails(const QUrl &source)
{
    const auto id = findDocument(source);
    if (id.isEmpty()) return;
    QSqlQuery query(m_database);
    query.prepare("UPDATE documents SET metadata_origin='',metadata_sha256='' WHERE id=?");
    query.addBindValue(id);
    if (query.exec()) refreshMetadata(id, resolvedSource(source), true);
}

void ResearchStore::refreshMetadata(const QString &id, const QUrl &url, bool force, bool checkDuplicate)
{
    if (id.isEmpty() || !url.isLocalFile()) return;
    if (checkDuplicate) m_duplicateChecks.insert(id);
    if (m_metadataPending.contains(id)) return;
    QSqlQuery query(m_database);
    query.prepare("SELECT metadata_origin,metadata_sha256 FROM documents WHERE id=?");
    query.addBindValue(id);
    if (!query.exec() || !query.next()) return;
    const bool userDetails = query.value(0).toString() == "user";
    const auto known = query.value(0).toString() == "pdf" && !force ? query.value(1).toString() : QString();
    m_metadataPending.insert(id);
    struct Result {
        QString hash;
        bool extracted = false;
        PaperMetadata metadata;
    };
    auto *watcher = new QFutureWatcher<Result>(this);
    connect(watcher, &QFutureWatcher<Result>::finished, this, [this, watcher, id, url] {
        const auto result = watcher->result();
        watcher->deleteLater();
        m_metadataPending.remove(id);
        const bool duplicateCheck = m_duplicateChecks.remove(id);
        if (result.hash.isEmpty()) return;
        // The file hash identifies duplicates; it is kept current even for user-edited details.
        QSqlQuery hash(m_database);
        hash.prepare("UPDATE documents SET sha256=? WHERE id=? AND url=?");
        hash.addBindValue(result.hash);
        hash.addBindValue(id);
        hash.addBindValue(url.toString());
        hash.exec();
        if (result.extracted) {
            const auto &m = result.metadata;
            QSqlQuery update(m_database);
            // The URL guard drops results for a document relinked while it was being read; user edits always win.
            update.prepare("UPDATE documents SET title=?,authors=?,year=?,doi=?,arxiv=?,metadata_origin='pdf',"
                           "metadata_sha256=? WHERE id=? AND url=? AND metadata_origin<>'user'");
            for (const auto &field : {m.title, m.authors, m.year, m.doi, m.arxiv, result.hash})
                update.addBindValue(text(field));
            update.addBindValue(id);
            update.addBindValue(url.toString());
            if (update.exec() && update.numRowsAffected() == 1) {
                rememberPaperName(url);
                announceDocumentsChanged();
            }
        }
        if (duplicateCheck) reportDuplicate(id, url, result.hash);
    });
    watcher->setFuture(
        QtConcurrent::run(&m_metadataWorkers, [url, known, userDetails, busy = m_index->readerBusyFlag()] {
            // Reading comes first: PDF work shares one lock with the viewer, so wait while it zooms or redraws.
            for (int waited = 0; busy->load() && waited < 250; ++waited) QThread::msleep(20);
            Result result;
            result.hash = FileFingerprint::sha256(url.toLocalFile());
            // Same bytes as last time, or details the user owns: keep them without reopening the PDF.
            if (result.hash.isEmpty() || userDetails || result.hash == known) return result;
            result.metadata = extractPaperMetadata(url.toLocalFile());
            result.extracted = true;
            return result;
        }));
}

void ResearchStore::reportDuplicate(const QString &id, const QUrl &url, const QString &hash)
{
    QSqlQuery query(m_database);
    query.prepare("SELECT d.url FROM documents d WHERE d.sha256=? AND d.id<>? AND "
                  "(SELECT duplicate_ack FROM documents WHERE id=?)<>? ORDER BY d.added_at");
    query.addBindValue(hash);
    query.addBindValue(id);
    query.addBindValue(id);
    query.addBindValue(hash);
    if (!query.exec()) return;
    while (query.next()) {
        const QUrl other(query.value(0).toString());
        // Only an existing copy is a useful alternative; a moved original is handled by relinking.
        if (other.isLocalFile() && QFileInfo(other.toLocalFile()).isFile()) {
            emit duplicateFound(url, other, displayName(other));
            return;
        }
    }
}

// Answered for this file version: none of its copies asks about the others again (the one opened next would
// otherwise offer the one just answered for); a changed file is checked again.
bool ResearchStore::answerDuplicates(const QString &id)
{
    QSqlQuery query(m_database);
    query.prepare("UPDATE documents SET duplicate_ack=sha256 WHERE sha256<>'' AND "
                  "sha256=(SELECT sha256 FROM documents WHERE id=?)");
    query.addBindValue(id);
    return query.exec() && query.numRowsAffected() > 0;
}

bool ResearchStore::keepDuplicate(const QUrl &source)
{
    return answerDuplicates(findDocument(source));
}

bool ResearchStore::useExistingCopy(const QUrl &duplicate, const QUrl &existing)
{
    // Before the copy kept is checked again (its check ends later, in the event loop).
    answerDuplicates(findDocument(duplicate));
    if (!rememberDocument(existing)) return false;
    const auto id = findDocument(duplicate);
    QSqlQuery query(m_database);
    query.prepare("DELETE FROM recent_documents WHERE document_id=?");
    query.addBindValue(id);
    query.exec();
    // An extra entry with nothing of its own also leaves the Library (hidden, like Remove from
    // Library: its file stays and opening it again brings it back).
    // Its Collections, tags, links and AI chats go to the copy kept, so nothing filed under it is lost.
    query.prepare("SELECT EXISTS(SELECT 1 FROM highlights WHERE document_id=? AND deleted_at IS NULL)");
    query.addBindValue(id);
    const auto kept = findDocument(existing);
    if (!id.isEmpty() && id != kept && query.exec() && query.next() && !query.value(0).toBool()) {
        query.finish();
        bool moved = m_database.transaction();
        for (const auto &[sql, args] : movePaperReferences(id, kept)) {
            if (!moved) break;
            QSqlQuery move(m_database);
            move.prepare(sql);
            for (const auto &arg : args) move.addBindValue(arg);
            moved = move.exec();
        }
        if (!moved || !m_database.commit()) {
            m_database.rollback();
            return false;
        }
        removeFromLibrary({duplicate});
    }
    emit recentDocumentsChanged();
    emit homeChanged();
    return true;
}

bool ResearchStore::setReadingState(const QUrl &source, const QString &state)
{
    if (!QStringList{"unread", "reading", "read"}.contains(state)) return false;
    const auto id = ensureDocument(source);
    QSqlQuery before(m_database);
    before.prepare("SELECT reading_state FROM documents WHERE id=?");
    before.addBindValue(id);
    const bool wasRead = before.exec() && before.next() && before.value(0).toString() == "read";
    QSqlQuery query(m_database);
    query.prepare("UPDATE documents SET reading_state=? WHERE id=?");
    query.addBindValue(state);
    query.addBindValue(id);
    if (!query.exec() || query.numRowsAffected() != 1) return false;
    announceDocumentsChanged();
    if (state == "read" && !wasRead) emit markedRead(source);
    return true;
}

bool ResearchStore::setFavorite(const QUrl &source, bool favorite)
{
    QSqlQuery query(m_database);
    query.prepare("UPDATE documents SET favorite=? WHERE id=?");
    query.addBindValue(favorite ? 1 : 0);
    query.addBindValue(ensureDocument(source));
    if (!query.exec() || query.numRowsAffected() != 1) return false;
    announceDocumentsChanged();
    return true;
}

void ResearchStore::announceDocumentsChanged()
{
    m_suggestions.clear(); // Memberships or papers changed: suggestions are worked out again.
    // Startup extraction finishes many documents in a row; refresh lists once per burst.
    if (m_documentsChangePending) return;
    m_documentsChangePending = true;
    QTimer::singleShot(50, this, [this] {
        m_documentsChangePending = false;
        ++m_documentsRevision;
        emit documentsChanged();
        emit recentDocumentsChanged();
        emit homeChanged();
    });
}
