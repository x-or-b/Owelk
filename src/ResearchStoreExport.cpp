#include "PdfAccess.h"
#include "FileNames.h"
#include "UiText.h"
#include "ResearchStore.h"
#include "CitationStyle.h"

#include <QClipboard>
#include <QCryptographicHash>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QJsonObject>
#include <QMimeData>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QJsonDocument>
#include <QRegularExpression>
#include <QSaveFile>
#include <QSet>
#include <QSqlQuery>

// Plain files for use outside Owelk: Markdown for a paper's reading notes and for standalone notes,
// BibTeX for citing. Exports only write new files in the chosen folder; nothing in the library changes.
namespace {
QString safeName(const QString &text)
{
    auto name = text.simplified();
    name.replace(QRegularExpression("[\\\\/:*?\"<>|\\x00-\\x1f]"), "-");
    name = portableFileName(name.left(80));
    return name.isEmpty() ? ui("Untitled") : name;
}

// A name not yet taken in the folder ("Name.md", "Name 2.md", …).
QString freePath(const QString &folder, const QString &name, const QString &suffix)
{
    auto path = folder + "/" + name + suffix;
    for (int i = 2; QFileInfo::exists(path); ++i) path = folder + "/" + name + " " + QString::number(i) + suffix;
    return path;
}

bool writeText(const QString &path, const QString &text)
{
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly)) return false;
    file.write(text.toUtf8());
    return file.commit();
}

// owelk:// links mean nothing outside Owelk: keep their text.
QString plainLinks(QString markdown)
{
    static const QRegularExpression link("\\[([^\\]]*)\\]\\(owelk://[^)]*\\)");
    return markdown.replace(link, "\\1");
}

QString quoted(const QString &text)
{
    QStringList lines;
    for (const auto &line : text.trimmed().split('\n')) lines << "> " + line;
    return lines.join('\n');
}

QString bibEscape(QString text)
{
    text = text.simplified();
    for (const auto *special : {"\\", "{", "}"}) text.replace(special, QString("\\") + special);
    for (const auto *special : {"&", "%", "$", "#", "_"}) text.replace(special, QString("\\") + special);
    return text;
}

QString keyPart(const QString &text)
{
    auto ascii = text.normalized(QString::NormalizationForm_KD);
    ascii.remove(QRegularExpression("[^A-Za-z0-9]"));
    return ascii.toLower();
}
}

QString ResearchStore::exportPaperMarkdown(const QUrl &source, const QString &folder)
{
    const auto document = documentLinkId(source);
    const auto directory = QDir::fromNativeSeparators(folder);
    if (document.isEmpty() || !QDir().mkpath(directory)) {
        emit message(ui("Choose a folder to export to."));
        return {};
    }
    const auto details = documentDetails(source);
    const auto title = displayName(source);
    const auto base = safeName(title);
    const auto path = freePath(directory, base, ".md");
    const auto images = QFileInfo(path).completeBaseName() + " images";
    QStringList out{"# " + title, ""};
    QStringList meta;
    for (const auto *field : {"authors", "year"})
        if (!details.value(field).toString().isEmpty()) meta << details.value(field).toString();
    if (!details.value("doi").toString().isEmpty()) meta << "DOI " + details.value("doi").toString();
    if (!details.value("arxiv").toString().isEmpty()) meta << "arXiv " + details.value("arxiv").toString();
    if (!meta.isEmpty()) out << meta.join(" · ") << "";
    out << "File: " + localPath(source) << "";

    QSqlQuery marks(m_database);
    marks.prepare("SELECT page,kind,text,body,rectangles FROM highlights WHERE document_id=? AND deleted_at IS NULL "
                  "ORDER BY page,created_at");
    marks.addBindValue(document);
    QStringList highlights;
    QPdfDocument pdf; // Opened for the first marked region, whose picture goes next to the file.
    bool pdfTried = false, pdfRead = false;
    if (marks.exec())
        while (marks.next()) {
            const int pageIndex = marks.value(0).toInt();
            const auto page = "p. " + QString::number(pageIndex + 1);
            const auto kind = marks.value(1).toString(), text = marks.value(2).toString().simplified(),
                       body = marks.value(3).toString().trimmed();
            if (kind == "draw" || kind == "image") {
                highlights << "- " + page + " · " + (kind == "draw" ? "drawing" : "image")
                        + (body.isEmpty() ? "" : ": " + body);
                continue;
            }
            QString entry = "- " + page;
            if (kind == "area") entry += " · region";
            if (!text.isEmpty()) entry += " · “" + text + "”";
            if (kind == "text") entry += " · text box";
            highlights << entry;
            if (kind == "area") {
                if (!std::exchange(pdfTried, true))
                    pdfRead = PdfAccess::load(pdf, resolvedSource(source).toLocalFile()) == QPdfDocument::Error::None;
                const auto rects = QJsonDocument::fromJson(marks.value(4).toByteArray()).toVariant().toList();
                const auto r = rects.value(0).toMap();
                const auto picture = pdfRead
                    ? PdfAccess::renderRegion(pdf, pageIndex,
                          QRectF(r["x"].toDouble(), r["y"].toDouble(), r["width"].toDouble(), r["height"].toDouble()),
                          1200)
                    : QImage();
                const auto copy = images + "/" + page.mid(3) + "-" + QString::number(highlights.size()) + ".png";
                if (!picture.isNull() && QDir().mkpath(directory + "/" + images)
                    && picture.save(directory + "/" + copy, "PNG"))
                    highlights << "  ![" + page + "](" + QString(copy).replace(' ', "%20") + ")";
            }
            if (!body.isEmpty()) highlights << "  " + quoted(body).replace("\n", "\n  ");
        }
    if (!highlights.isEmpty()) out << "## Annotations" << "" << highlights << "";

    QStringList linked;
    for (const auto &value : backlinks("document", document)) {
        const auto link = value.toMap();
        if (link.value("kind") == "note") linked << "- " + link.value("title").toString();
    }
    if (!linked.isEmpty()) out << "## Linked notes" << "" << linked << "";

    if (!writeText(path, out.join('\n'))) {
        emit message(ui("Cannot write ") + QDir::toNativeSeparators(path));
        return {};
    }
    emit message(ui("Exported to ") + QDir::toNativeSeparators(path));
    return path;
}

int ResearchStore::exportNotesMarkdown(const QString &folder)
{
    const auto directory = QDir::fromNativeSeparators(folder);
    if (!QDir().mkpath(directory)) return 0;
    QSqlQuery query(m_database);
    query.exec("SELECT title,body FROM notes WHERE deleted_at IS NULL ORDER BY updated_at DESC");
    int written = 0;
    while (query.next()) {
        const auto title = query.value(0).toString();
        const auto body = plainLinks(query.value(1).toString());
        const auto text = (title.isEmpty() ? QString() : "# " + title + "\n\n") + body;
        written += writeText(freePath(directory, safeName(title), ".md"), text);
    }
    emit message(ui("Exported %1 notes to %2").arg(written).arg(QDir::toNativeSeparators(directory)));
    return written;
}

QString ResearchStore::bibtex(const QVariantList &sources) const
{
    QStringList entries;
    QSet<QString> keys;
    for (const auto &value : sources) {
        const QUrl source(value.toString());
        const auto details = documentDetails(source);
        const auto title = displayName(source);
        const auto authors = details.value("authors").toString();
        const auto year = details.value("year").toString();
        const auto doi = details.value("doi").toString(), arxiv = details.value("arxiv").toString();
        // Key: first author's family name, year, first long word of the title (unique in this file).
        const auto first = authors.section(',', 0, 0).simplified();
        auto key = keyPart(first.section(' ', -1)) + year;
        for (const auto &word : title.split(' ', Qt::SkipEmptyParts))
            if (keyPart(word).size() > 3) {
                key += keyPart(word);
                break;
            }
        if (key.isEmpty()) key = "paper";
        auto unique = key;
        for (char suffix = 'a'; keys.contains(unique) && suffix <= 'z'; ++suffix) unique = key + suffix;
        keys.insert(unique);
        QStringList fields{"  title = {" + bibEscape(title) + "}"};
        if (!authors.isEmpty()) {
            QStringList names;
            for (const auto &name : authors.split(',', Qt::SkipEmptyParts)) names << bibEscape(name);
            fields << "  author = {" + names.join(" and ") + "}";
        }
        if (!year.isEmpty()) fields << "  year = {" + bibEscape(year) + "}";
        if (!doi.isEmpty()) fields << "  doi = {" + bibEscape(doi) + "}";
        if (!arxiv.isEmpty())
            fields << "  eprint = {" + bibEscape(arxiv) + "}" << "  archivePrefix = {arXiv}"
                   << "  url = {https://arxiv.org/abs/" + arxiv + "}";
        // A DOI usually means a published article; an arXiv-only paper is a preprint.
        const auto type = !doi.isEmpty() ? QStringLiteral("article") : QStringLiteral("misc");
        entries << "@" + type + "{" + unique + ",\n" + fields.join(",\n") + "\n}";
    }
    return entries.join("\n\n") + (entries.isEmpty() ? "" : "\n");
}

void ResearchStore::copyCitations(const QVariantList &sources, const QString &style)
{
    const int request = ++m_copyCitationRequest;
    struct Paper {
        QJsonObject csl;
        bool complete = false;
    };
    auto papers = std::make_shared<QList<Paper>>();
    auto waiting = std::make_shared<int>(0);
    const auto finish = [this, request, papers, style] {
        if (request != m_copyCitationRequest) return; // A newer copy replaced this one.
        QList<CitationStyle::Entry> entries;
        int incomplete = 0;
        for (const auto &paper : std::as_const(*papers)) {
            entries << CitationStyle::format(paper.csl, style);
            incomplete += paper.complete ? 0 : 1;
        }
        if (entries.isEmpty()) return;
        const auto copied = CitationStyle::list(entries, style);
        auto *mime = new QMimeData;
        mime->setText(copied.text);
        mime->setHtml("<meta charset=\"utf-8\">" + copied.html); // Curly quotes and dashes stay as they are.
        QGuiApplication::clipboard()->setMimeData(mime);
        auto note = entries.size() == 1 ? ui("Citation copied.") : ui("%1 citations copied.").arg(entries.size());
        if (incomplete > 0)
            note += ' '
                + ui("%1 without journal or conference: no DOI, or doi.org could not be reached.").arg(incomplete);
        emit message(note);
        emit citationsCopied(copied.text, incomplete);
    };
    const auto base = setting("citations.doiUrl", "https://doi.org");
    for (const auto &value : sources) {
        const QUrl source(value.toString());
        auto details = documentDetails(source);
        // Untitled in the Library (or not in it): the name it is shown by, as in BibTeX.
        if (details.value("title").toString().trimmed().isEmpty()) details.insert("title", displayName(source));
        const auto csl = CitationStyle::fromDetails(details);
        papers->append({csl, CitationStyle::complete(csl)});
        auto doi = csl.value("DOI").toString();
        if (doi.isEmpty() && csl.contains("_arxiv")) doi = "10.48550/arXiv." + csl.value("_arxiv").toString();
        if (doi.isEmpty()) continue;
        const int index = int(papers->size()) - 1;
        const auto cachePath = m_directory + "/csl/"
            + QCryptographicHash::hash(doi.toLower().toUtf8(), QCryptographicHash::Sha1).toHex() + ".json";
        QFile cached(cachePath);
        if (cached.open(QIODevice::ReadOnly)) {
            const auto saved = QJsonDocument::fromJson(cached.readAll()).object();
            if (CitationStyle::usable(saved)) {
                (*papers)[index] = {saved, CitationStyle::complete(saved)};
                continue;
            }
        }
        if (!m_citationNetwork) m_citationNetwork = new QNetworkAccessManager(this);
        QNetworkRequest call(QUrl(base + "/" + QString::fromUtf8(QUrl::toPercentEncoding(doi, "/:;()<>[]"))));
        call.setRawHeader("Accept", "application/vnd.citationstyles.csl+json");
        call.setHeader(QNetworkRequest::UserAgentHeader, "Owelk/0.1 (local research reader)");
        call.setTransferTimeout(15000);
        ++*waiting;
        auto *reply = m_citationNetwork->get(call);
        connect(reply, &QNetworkReply::finished, this, [reply, papers, waiting, index, cachePath, finish, this] {
            reply->deleteLater();
            const auto body = reply->readAll();
            const auto answer = QJsonDocument::fromJson(body).object();
            // Kept when it is a real answer; anything else leaves the Library's details.
            if (reply->error() == QNetworkReply::NoError && CitationStyle::usable(answer)) {
                (*papers)[index] = {answer, CitationStyle::complete(answer)};
                QDir().mkpath(m_directory + "/csl");
                QSaveFile file(cachePath);
                if (file.open(QIODevice::WriteOnly)) {
                    file.write(body);
                    file.commit();
                }
            }
            if (--*waiting == 0) finish();
        });
    }
    if (*waiting == 0) finish();
}

bool ResearchStore::exportBibTeX(const QVariantList &sources, const QString &file)
{
    const auto path = QDir::fromNativeSeparators(file);
    const bool ok = !sources.isEmpty() && writeText(path, bibtex(sources));
    emit message(ok ? ui("Exported %1 entries to %2").arg(sources.size()).arg(QDir::toNativeSeparators(path))
                    : ui("Cannot write the BibTeX file."));
    return ok;
}
