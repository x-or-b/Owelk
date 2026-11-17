#include "PdfAccess.h"
#include "UiText.h"
#include "ResearchStore.h"
#include "AnnotationImage.h"
#include "FileFingerprint.h"
#include "ReferenceFinder.h"
#include "SelectionGeometry.h"
#include <algorithm>
#include <QDateTime>
#include <QFile>
#include <QDir>
#include <QFileInfo>
#include <QImageReader>
#include <QPdfDocument>
#include <QRegularExpression>
#include <QSaveFile>
#include <QUuid>
#include <cmath>
#include <QFutureWatcher>
#include <QJsonDocument>
#include <QSqlQuery>
#include <QSqlError>
#include <QtConcurrent>

namespace {
QString fingerprint(const QUrl &source)
{
    return source.isLocalFile() ? FileFingerprint::sha256(source.toLocalFile()) : QString();
}
}

int ResearchStore::loadHighlights(const QUrl &source)
{
    const int request = ++m_highlightRequest;
    QVariantList rows;
    QSqlQuery query(m_database);
    query.prepare(
        "SELECT id,page,text,rectangles,sha256,color,kind,body,image,drawing,font_size,ai_origin FROM highlights "
        "WHERE "
        "document_id=? "
        "AND deleted_at IS NULL ORDER BY created_at,id");
    query.addBindValue(findDocument(source));
    const bool queried = query.exec();
    while (queried && query.next())
        rows.append(QVariantMap{{"id", query.value(0)}, {"page", query.value(1)}, {"text", query.value(2)},
            {"rectangles", QJsonDocument::fromJson(query.value(3).toByteArray()).toVariant()},
            {"sha256", query.value(4)}, {"color", query.value(5)}, {"kind", query.value(6)}, {"body", query.value(7)},
            {"image",
                query.value(8).toString().isEmpty()
                        || QFileInfo(query.value(8).toString()).fileName() != query.value(8).toString()
                    ? QUrl()
                    : QUrl::fromLocalFile(m_directory + "/annotations/" + query.value(8).toString())},
            {"drawing", QJsonDocument::fromJson(query.value(9).toByteArray()).toVariant()},
            {"fontSize", query.value(10).toDouble()}, {"aiOrigin", query.value(11)}});
    auto *watcher = new QFutureWatcher<QString>(this);
    connect(watcher, &QFutureWatcher<QString>::finished, this, [this, watcher, source, request, rows, queried] {
        const auto hash = watcher->result();
        watcher->deleteLater();
        QVariantList verified;
        int hidden = 0;
        for (const auto &row : rows) {
            if (!hash.isEmpty() && row.toMap()["sha256"].toString() == hash)
                verified.append(row);
            else
                ++hidden;
        }
        emit highlightsLoaded(request, source, verified,
            !queried ? ui("Cannot load highlights.")
                : hidden
                ? (hash.isEmpty() ? ui("Annotations are hidden: the PDF file cannot be read.")
                          : hidden == 1
                          ? ui("1 annotation made on another copy of this PDF is hidden.")
                          : QString(ui("%1 annotations made on another copy of this PDF are hidden.")).arg(hidden))
                : QString(),
            hash, hash.isEmpty() ? 0 : hidden);
    });
    watcher->setFuture(QtConcurrent::run(&m_verifiers, [source] { return fingerprint(source); }));
    return request;
}

QVariantMap ResearchStore::adoptAnnotations(const QUrl &source, bool removeMisfits)
{
    const auto url = resolvedSource(source);
    const auto hash = fingerprint(url);
    const auto document = findDocument(source);
    QPdfDocument pdf;
    if (hash.isEmpty() || document.isEmpty() || PdfAccess::load(pdf, url.toLocalFile()) != QPdfDocument::Error::None)
        return {{"error", ui("The PDF cannot be read.")}};
    QSqlQuery query(m_database);
    query.prepare("SELECT id,page,text FROM highlights WHERE document_id=? AND deleted_at IS NULL AND sha256<>?");
    query.addBindValue(document);
    query.addBindValue(hash);
    if (!query.exec()) return {{"error", query.lastError().text()}};
    // One fits when its page is here and its marked words are on that page (spacing, line breaks and
    // hyphenation aside; however short the words).
    const auto bare
        = [](QString text) { return text.remove(QRegularExpression("[\\s\\x{00AD}\\x{0002}\\x{FFFE}-]")).toLower(); };
    QHash<int, QString> pages;
    QStringList fit, misfit;
    while (query.next()) {
        const int page = query.value(1).toInt();
        const auto words = bare(query.value(2).toString());
        bool ok = page >= 0 && page < pdf.pageCount();
        if (ok && !words.isEmpty()) {
            if (!pages.contains(page)) pages.insert(page, bare(pdf.getAllText(page).text()));
            ok = pages[page].contains(words);
        }
        (ok ? fit : misfit) << query.value(0).toString();
    }
    query.finish();
    const QVariantMap counts{{"moved", int(fit.size())}, {"misfits", int(misfit.size())}};
    // Ones that do not fit are deleted only when the reader agreed; until then nothing changes.
    if (!misfit.isEmpty() && !removeMisfits) return counts;
    if (!m_database.transaction()) return {{"error", m_database.lastError().text()}};
    const auto now = QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs);
    bool ok = true;
    for (const auto &id : std::as_const(fit)) {
        QSqlQuery update(m_database);
        update.prepare("UPDATE highlights SET sha256=? WHERE id=?");
        update.addBindValue(hash);
        update.addBindValue(id);
        ok = ok && update.exec();
    }
    for (const auto &id : std::as_const(misfit)) {
        QSqlQuery remove(m_database);
        remove.prepare("UPDATE highlights SET deleted_at=? WHERE id=?");
        remove.addBindValue(now);
        remove.addBindValue(id);
        ok = ok && remove.exec();
    }
    if (!ok || !m_database.commit()) {
        m_database.rollback();
        return {{"error", ui("Cannot update the annotations.")}};
    }
    emit highlightsChanged();
    emit homeChanged();
    if (!misfit.isEmpty())
        emit message(QString(ui("Deleted %1 annotation%2 that did not fit this copy."))
                .arg(misfit.size())
                .arg(misfit.size() == 1 ? "" : "s"));
    return counts;
}

bool ResearchStore::updateHighlight(const QString &id, const QString &color, const QString &body)
{
    if (body.size() > 10000 || !annotationColors().contains(color)) return false;
    const auto before = annotationState(id);
    QSqlQuery query(m_database);
    query.prepare("UPDATE highlights SET color=?,body=? WHERE id=? AND deleted_at IS NULL");
    query.addBindValue(color);
    query.addBindValue(body.isNull() ? QStringLiteral("") : body);
    query.addBindValue(id);
    if (!query.exec() || query.numRowsAffected() != 1) {
        emit message(ui("Cannot update annotation."));
        return false;
    }
    recordAnnotation(id, before, "");
    emit highlightsChanged();
    emit homeChanged();
    return true;
}

QSize ResearchStore::annotationImageSize(const QUrl &image) const
{
    return readAnnotationImage(image, nullptr).size();
}

void ResearchStore::saveAnnotation(const QUrl &source, int page, const QVariantMap &input)
{
    auto fail = [this](const QString &error) {
        emit message(error);
        emit annotationFinished(false, "");
    };
    const auto kind = input.value("kind").toString(), body = input.value("body").toString();
    const auto color = input.value("color", defaultAnnotationColor()).toString();
    // Pen strokes come one after another while the previous ones are still being kept: they wait for nothing.
    if (m_relinking || (busy() && kind != "draw") || !source.isLocalFile() || page < 0) {
        fail(ui("Wait for the current operation and choose a PDF page."));
        return;
    }
    // An area marks a region (a figure, a table, an equation); its comment is optional.
    if (!QStringList{"comment", "text", "image", "draw", "area"}.contains(kind) || body.size() > 10000
        || ((kind == "comment" || kind == "text") && body.trimmed().isEmpty()) || !annotationColors().contains(color)) {
        fail(ui("Invalid annotation content or color."));
        return;
    }
    const auto rects = input.value("rectangles").toList();
    if (rects.size() != 1) {
        fail(ui("Choose an annotation area on the page."));
        return;
    }
    const auto r = rects[0].toMap();
    const QRectF rect(
        r.value("x").toDouble(), r.value("y").toDouble(), r.value("width").toDouble(), r.value("height").toDouble());
    if (!std::isfinite(rect.x() + rect.y() + rect.width() + rect.height()) || rect.isEmpty() || rect.x() < 0
        || rect.y() < 0 || rect.right() > 1.00001 || rect.bottom() > 1.00001) {
        fail(ui("Annotation coordinates must stay inside the page."));
        return;
    }
    // A text box's font size in PDF points; 0 keeps the default.
    const double fontSize = input.value("fontSize").toDouble();
    if (!std::isfinite(fontSize) || fontSize < 0 || fontSize > 96) {
        fail(ui("Choose a font size up to 96 pt."));
        return;
    }
    const auto points = input.value("drawing").toList();
    if (kind == "draw" && (points.size() < 2 || points.size() > 5000)) {
        fail(ui("Draw a stroke of up to 5,000 points."));
        return;
    }
    for (const auto &p : points) {
        const auto m = p.toMap();
        const double x = m.value("x").toDouble(), y = m.value("y").toDouble();
        if (!std::isfinite(x + y) || x < 0 || x > 1 || y < 0 || y > 1) {
            fail(ui("Invalid drawing coordinates."));
            return;
        }
    }
    const auto document = ensureDocument(source);
    if (document.isEmpty()) {
        fail(ui("Cannot record the source document. Check storage and permissions."));
        return;
    }
    QString id = input.value("id").toString(), expected = input.value("sha256").toString(), oldImage;
    const bool editing = !id.isEmpty();
    if (editing) {
        QSqlQuery old(m_database);
        old.prepare(
            "SELECT sha256,image FROM highlights WHERE id=? AND document_id=? AND kind=? AND start_index=-1 AND "
            "deleted_at IS NULL");
        old.addBindValue(id);
        old.addBindValue(document);
        old.addBindValue(kind);
        if (!old.exec() || !old.next()) {
            fail(ui("This annotation cannot be edited here."));
            return;
        }
        expected = old.value(0).toString();
        oldImage = old.value(1).toString();
    } else
        id = QUuid::createUuid().toString(QUuid::WithoutBraces);
    const auto before = editing ? annotationState(id) : QVariantMap{};
    if (expected.isEmpty()) {
        fail(ui("Wait for PDF source verification to finish."));
        return;
    }
    const QUrl imageSource(input.value("imageSource").toString());
    const QString assetDirectory = m_directory + "/annotations";
    struct Result {
        QString error, asset, newPath, caption;
    };
    ++m_pending;
    emit busyChanged();
    auto *watcher = new QFutureWatcher<Result>(this);
    connect(watcher, &QFutureWatcher<Result>::finished, this, [=, this] {
        const auto result = watcher->result();
        watcher->deleteLater();
        --m_pending;
        emit busyChanged();
        auto reject = [&](const QString &error) {
            if (!result.newPath.isEmpty()) QFile::remove(result.newPath); // Only the fresh, task-owned asset.
            fail(error);
        };
        if (!result.error.isEmpty()) {
            reject(result.error);
            return;
        }
        QSqlQuery save(m_database);
        if (editing)
            save.prepare(
                "UPDATE highlights SET rectangles=?,body=?,color=?,image=?,drawing=?,font_size=? WHERE id=? AND "
                "document_id=? AND deleted_at IS NULL");
        else
            save.prepare(
                "INSERT INTO "
                "highlights(rectangles,body,color,image,drawing,font_size,id,document_id,sha256,page,kind,text,"
                "start_index,end_index,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,-1,-1,?)");
        save.addBindValue(QString::fromUtf8(QJsonDocument::fromVariant(rects).toJson(QJsonDocument::Compact)));
        save.addBindValue(body.isNull() ? QStringLiteral("") : body);
        save.addBindValue(color);
        save.addBindValue(result.asset.isNull() ? QStringLiteral("") : result.asset);
        save.addBindValue(QString::fromUtf8(QJsonDocument::fromVariant(points).toJson(QJsonDocument::Compact)));
        save.addBindValue(fontSize);
        save.addBindValue(id);
        save.addBindValue(document);
        if (!editing) {
            save.addBindValue(expected);
            save.addBindValue(page);
            save.addBindValue(kind);
            save.addBindValue(result.caption.isNull() ? QStringLiteral("") : result.caption);
            save.addBindValue(QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs));
        }
        if (!save.exec() || save.numRowsAffected() != 1) {
            reject(ui("Cannot save annotation. The previous version was kept."));
            return;
        }
        recordAnnotation(id, before, "");
        if (!editing) startReading(document, true);
        emit highlightsChanged();
        emit homeChanged();
        emit annotationSaved(id);
        emit annotationFinished(true, id);
    });
    watcher->setFuture(QtConcurrent::run(&m_workers, [=] {
        Result result;
        result.asset = oldImage;
        if (fingerprint(source) != expected) {
            result.error = ui("The PDF changed. Reopen it before adding annotations.");
            return result;
        }
        QPdfDocument pdf;
        if (PdfAccess::load(pdf, source.toLocalFile()) != QPdfDocument::Error::None || page >= pdf.pageCount()) {
            result.error = ui("Cannot read this PDF page.");
            return result;
        }
        if (kind == "image" && !imageSource.isEmpty()) {
            const auto pixels = readAnnotationImage(imageSource, &result.error);
            if (pixels.isNull()) return result;
            if (pixels.isNull() || !QDir().mkpath(assetDirectory)) {
                result.error = ui("Cannot read or store this image.");
                return result;
            }
            result.asset = QUuid::createUuid().toString(QUuid::WithoutBraces) + ".png";
            result.newPath = assetDirectory + "/" + result.asset;
            QSaveFile output(result.newPath);
            if (!output.open(QIODevice::WriteOnly) || !pixels.save(&output, "PNG") || !output.commit()) {
                result.error = ui("Cannot save annotation image.");
                return result;
            }
        }
        if (kind == "image" && result.asset.isEmpty()) result.error = ui("Choose an image first.");
        // A marked figure or table is found (and searched) by its caption.
        if (kind == "area" && !editing) result.caption = figureCaption(pdf, page, rect);
        if (fingerprint(source) != expected) result.error = ui("The PDF changed while saving. Nothing was attached.");
        return result;
    }));
}

int ResearchStore::eraseAnnotations(const QStringList &ids, const QString &label)
{
    HistoryStep step;
    QString document;
    const auto now = QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs);
    for (const auto &id : ids) {
        const auto before = annotationState(id);
        if (before.isEmpty() || !before.value("deleted").toString().isEmpty()) continue;
        // One paper's marks: the history is kept per paper.
        if (!document.isEmpty() && before.value("document").toString() != document) continue;
        QSqlQuery query(m_database);
        query.prepare("UPDATE highlights SET deleted_at=? WHERE id=? AND deleted_at IS NULL");
        query.addBindValue(now);
        query.addBindValue(id);
        if (!query.exec() || query.numRowsAffected() != 1) continue;
        const auto after = annotationState(id);
        document = before.value("document").toString();
        if (step.id.isEmpty()) {
            step.id = id;
            step.before = before;
            step.after = after;
        } else {
            step.more.append(QVariantMap{{"id", id}, {"before", before}, {"after", after}});
        }
    }
    if (step.id.isEmpty()) return 0;
    const int erased = int(step.more.size()) + 1;
    step.label = label;
    pushHistory(document, step);
    emit highlightsChanged();
    emit homeChanged();
    return erased;
}

bool ResearchStore::removeHighlight(const QString &id)
{
    const auto before = annotationState(id);
    QSqlQuery query(m_database);
    query.prepare("UPDATE highlights SET deleted_at=? WHERE id=? AND deleted_at IS NULL");
    query.addBindValue(QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs));
    query.addBindValue(id);
    if (!query.exec() || query.numRowsAffected() != 1) {
        emit message(ui("Cannot remove this highlight."));
        return false;
    }
    recordAnnotation(id, before, "Remove " + before.value("kind").toString());
    emit highlightsChanged();
    emit homeChanged();
    emit message(ui("Highlight removed. The source PDF was kept."));
    return true;
}

// AI marks: a reading guide an answer proposed, found on the page and kept as highlights with comments that
// remember the answer they came from (ai_origin "threadId/messageId").
namespace {
// Text folded for finding a quote a model copied: letters and digits only, lower case, ligatures spelled out, so
// spacing, line breaks, hyphenation, dashes, quotation marks and punctuation do not matter. `at` maps each folded
// character back to its place in the text.
QString foldForQuote(const QString &text, QList<qsizetype> *at)
{
    QString folded;
    folded.reserve(text.size());
    for (qsizetype i = 0; i < text.size(); ++i) {
        const auto c = text[i];
        QString part;
        switch (c.unicode()) {
        case 0xfb00:
            part = QStringLiteral("ff");
            break;
        case 0xfb01:
            part = QStringLiteral("fi");
            break;
        case 0xfb02:
            part = QStringLiteral("fl");
            break;
        case 0xfb03:
            part = QStringLiteral("ffi");
            break;
        case 0xfb04:
            part = QStringLiteral("ffl");
            break;
        case 0xfb05:
        case 0xfb06:
            part = QStringLiteral("st");
            break;
        default:
            if (c.isLetterOrNumber()) part = c.toLower();
        }
        for (const auto p : std::as_const(part)) {
            folded += p;
            if (at) *at << i;
        }
    }
    return folded;
}

struct FoldedPage {
    QString text;
    QList<qsizetype> at;
};

struct QuoteSpot {
    int page = -1;
    qsizetype start = 0, length = 0;
};

// The whole quote, exactly once, on the page given (or the page before or after: a model may be a page off).
// Twice on a page, or too short to tell apart, is not found.
QuoteSpot findQuote(QPdfDocument &pdf, int page, const QString &quote, QHash<int, FoldedPage> &pages)
{
    const auto needle = foldForQuote(quote, nullptr);
    if (needle.size() < 12) return {};
    for (const int p : {page, page - 1, page + 1}) {
        if (p < 0 || p >= pdf.pageCount()) continue;
        if (!pages.contains(p)) {
            FoldedPage folded;
            folded.text = foldForQuote(pdf.getAllText(p).text(), &folded.at);
            pages.insert(p, folded);
        }
        const auto &folded = pages[p];
        const auto found = folded.text.indexOf(needle);
        if (found < 0) continue;
        if (folded.text.indexOf(needle, found + 1) >= 0) return {};
        const auto start = folded.at[found];
        return {p, start, folded.at[found + needle.size() - 1] + 1 - start};
    }
    return {};
}

// kind: highlight (tint the words), comment (outline them, with the comment), text (a short label in the margin beside
// them) or region (outline a figure or table, named by figure).
struct AiMarkWanted {
    int page = 0;
    QString kind, quote, figure, color, body;
};

struct AiMarkSpot {
    QString status = QStringLiteral("missing"), kind, text;
    int page = -1, start = -1, end = -1;
    QVariantList rectangles;
    double fontSize = 0;
};

// "Fig. 3", "Figure 3" and "figure 3" are one label; "Table II" stays as it is written.
QString figureKey(QString label)
{
    label = label.toLower().simplified();
    label.replace(QRegularExpression(QStringLiteral("^(?:figure|figs?\\.?)\\s*")), QStringLiteral("figure "));
    return label.remove(QRegularExpression(QStringLiteral("[\\s.:]")));
}

// Where a short label goes beside its words (PDF points): in the page margin on their side, or the other side when
// that one is too narrow; empty when neither margin can hold it.
QRectF marginBox(const QVariantList &lines, const QRectF &words, const QSizeF &size, const QString &label, double font)
{
    double left = size.width(), right = 0;
    for (const auto &value : lines) {
        const auto r = value.toRectF();
        if (r.width() < 30) continue; // A page number or a stray mark is not the text column.
        left = std::min(left, r.left());
        right = std::max(right, r.right());
    }
    if (right <= left) return {};
    const double gap = 4, edge = size.width() * 0.02;
    const QRectF leftSpace(edge, 0, left - gap - edge, size.height());
    const QRectF rightSpace(right + gap, 0, size.width() - edge - right - gap, size.height());
    const bool leftFirst = words.center().x() < size.width() / 2;
    auto space = leftFirst ? leftSpace : rightSpace;
    if (space.width() < 36) space = leftFirst ? rightSpace : leftSpace;
    if (space.width() < 36) return {};
    const double width = std::min(space.width(), 150.0);
    const double perLine = std::max(1.0, width / (font * 0.52));
    const double height = (std::ceil(label.size() / perLine) + 1) * font * 1.35 + 4;
    // Close to the text column, level with the words.
    const double x = space.left() <= edge + 0.5 ? space.right() - width : space.left();
    const double y = std::clamp(words.top() - 1, edge, size.height() - edge - height);
    return QRectF(x, y, width, height);
}

struct AiMarksFound {
    QString error, hash;
    QList<AiMarkSpot> spots;
};
} // namespace

QString ResearchStore::aiMarkColor(const QString &type)
{
    // Kinds of passage a reading guide marks, each in one of the highlight inks.
    const auto colors = annotationColors();
    if (type == "term") return colors[0];
    if (type == "result") return colors[2];
    if (type == "method") return colors[4];
    return colors[1]; // A claim or anything else.
}

void ResearchStore::addAiMarks(const QUrl &source, const QString &origin, const QVariantList &marks)
{
    const auto fail = [this, origin](const QString &error) {
        emit message(error);
        emit aiMarksAdded(origin, {}, error);
    };
    static const QRegularExpression originForm(QStringLiteral("^[^/\\s]{1,80}/[^/\\s]{1,80}$"));
    const auto url = resolvedSource(source);
    if (!originForm.match(origin).hasMatch() || marks.isEmpty()) return fail(ui("These marks cannot be added."));
    if (m_relinking) return fail(ui("Please wait until source verification finishes."));
    if (!url.isLocalFile() || !QFileInfo::exists(url.toLocalFile()))
        return fail(ui("This paper's PDF is not on this computer."));
    if (m_pending >= 4) return fail(ui("Saving annotations. Please try again shortly."));
    // What a model wrote: at most 30 marks, each a page, a kind, its words (or a figure's label), a known ink and a
    // short comment; a text label is short.
    static const QStringList kinds{"highlight", "comment", "text", "region"};
    QList<AiMarkWanted> wanted;
    for (const auto &value : marks.mid(0, 30)) {
        const auto mark = value.toMap();
        auto color = mark.value("color").toString();
        if (!annotationColors().contains(color)) color = defaultAnnotationColor();
        auto kind = mark.value("kind").toString();
        if (!kinds.contains(kind)) kind = QStringLiteral("highlight");
        auto body = mark.value("body").toString().trimmed().left(kind == "text" ? 120 : 2000);
        if (body.isNull()) body = QStringLiteral("");
        wanted.append({mark.value("page").toInt(), kind, mark.value("quote").toString().simplified().left(600),
            mark.value("figure").toString().simplified().left(40), color, body});
    }
    ++m_pending;
    emit busyChanged();
    auto *watcher = new QFutureWatcher<AiMarksFound>(this);
    connect(watcher, &QFutureWatcher<AiMarksFound>::finished, this, [this, watcher, url, origin, wanted, fail] {
        const auto found = watcher->result();
        watcher->deleteLater();
        --m_pending;
        emit busyChanged();
        if (!found.error.isEmpty()) return fail(found.error);
        const auto document = ensureDocument(url);
        if (document.isEmpty()) return fail(ui("Cannot record the source document. Check storage and permissions."));
        if (!m_database.transaction()) return fail(ui("Cannot save annotation. Check storage and permissions."));
        const auto now = QDateTime::currentDateTimeUtc().toString(Qt::ISODateWithMs);
        QHash<int, QList<QPair<int, int>>> taken;
        QVariantList results;
        HistoryStep step;
        bool ok = true;
        for (qsizetype i = 0; ok && i < found.spots.size(); ++i) {
            const auto &spot = found.spots[i];
            if (spot.status != "found") {
                results.append(QVariantMap{{"status", spot.status}});
                continue;
            }
            // A figure already outlined there is not outlined again.
            if (spot.kind == "area") {
                QSqlQuery areas(m_database);
                areas.prepare("SELECT rectangles FROM highlights WHERE document_id=? AND page=? AND kind='area' AND "
                              "deleted_at IS NULL");
                areas.addBindValue(document);
                areas.addBindValue(spot.page);
                ok = areas.exec();
                const auto r = spot.rectangles.value(0).toMap();
                const QRectF mine(r["x"].toDouble(), r["y"].toDouble(), r["width"].toDouble(), r["height"].toDouble());
                bool covered = false;
                while (ok && !covered && areas.next())
                    for (const auto &value :
                        QJsonDocument::fromJson(areas.value(0).toByteArray()).toVariant().toList()) {
                        const auto o = value.toMap();
                        const auto both = mine.intersected(QRectF(
                            o["x"].toDouble(), o["y"].toDouble(), o["width"].toDouble(), o["height"].toDouble()));
                        covered = covered || both.width() * both.height() > 0.5 * mine.width() * mine.height();
                    }
                if (!ok) break;
                if (covered) {
                    results.append(QVariantMap{{"status", "overlap"}});
                    continue;
                }
            }
            // Words already marked on the page (the reader's, or an earlier guide's) are never covered or recolored.
            const bool onWords = spot.kind == "highlight" || spot.kind == "comment";
            if (onWords && !taken.contains(spot.page)) {
                QSqlQuery marked(m_database);
                marked.prepare("SELECT start_index,end_index FROM highlights WHERE document_id=? AND sha256=? AND "
                               "page=? AND start_index>=0 AND deleted_at IS NULL");
                marked.addBindValue(document);
                marked.addBindValue(found.hash);
                marked.addBindValue(spot.page);
                ok = marked.exec();
                QList<QPair<int, int>> ranges;
                while (ok && marked.next()) ranges.append({marked.value(0).toInt(), marked.value(1).toInt()});
                taken.insert(spot.page, ranges);
                if (!ok) break;
            }
            auto &ranges = taken[spot.page];
            if (onWords && std::any_of(ranges.cbegin(), ranges.cend(), [&spot](const auto &range) {
                    return spot.start < range.second && range.first < spot.end;
                })) {
                results.append(QVariantMap{{"status", "overlap"}});
                continue;
            }
            const auto id = QUuid::createUuid().toString(QUuid::WithoutBraces);
            QSqlQuery mark(m_database);
            mark.prepare("INSERT INTO highlights(id,document_id,sha256,page,text,rectangles,start_index,end_index,"
                         "created_at,color,kind,body,font_size,ai_origin) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)");
            // A margin label is written in the darkest ink, readable on the page.
            const auto color = spot.kind == "text" ? annotationColors().constLast() : wanted[i].color;
            for (const QVariant &value : {QVariant(id), QVariant(document), QVariant(found.hash), QVariant(spot.page),
                     QVariant(spot.text.isNull() ? QStringLiteral("") : spot.text),
                     QVariant(
                         QString::fromUtf8(QJsonDocument::fromVariant(spot.rectangles).toJson(QJsonDocument::Compact))),
                     QVariant(spot.start), QVariant(spot.end), QVariant(now), QVariant(color), QVariant(spot.kind),
                     QVariant(wanted[i].body), QVariant(spot.fontSize), QVariant(origin)})
                mark.addBindValue(value);
            ok = mark.exec();
            if (!ok) break;
            if (onWords) ranges.append({spot.start, spot.end});
            // One undo takes the whole guide off: each mark's "before" is itself, deleted.
            const auto after = annotationState(id);
            auto before = after;
            before.insert("deleted", now);
            if (step.id.isEmpty()) {
                step.id = id;
                step.before = before;
                step.after = after;
            } else {
                step.more.append(QVariantMap{{"id", id}, {"before", before}, {"after", after}});
            }
            results.append(QVariantMap{{"status", "added"}, {"id", id}});
        }
        if (!ok || !m_database.commit()) {
            m_database.rollback();
            return fail(ui("Cannot save annotation. Check storage and permissions."));
        }
        const int added = step.id.isEmpty() ? 0 : int(step.more.size()) + 1;
        if (added) {
            step.label = "AI Marks";
            pushHistory(document, step);
            emit highlightsChanged();
            emit homeChanged();
        }
        emit aiMarksAdded(origin, results, QString());
        emit message(added ? QString(ui("Added %1 marks from the AI. The original PDF was not modified.")).arg(added)
                           : ui("No marks were added: their words were not found, or the places are marked already."));
    });
    watcher->setFuture(QtConcurrent::run(&m_workers, [path = url.toLocalFile(), wanted, finder = m_references] {
        AiMarksFound found;
        const auto file = QUrl::fromLocalFile(path);
        found.hash = fingerprint(file);
        QPdfDocument pdf;
        if (found.hash.isEmpty() || PdfAccess::load(pdf, path) != QPdfDocument::Error::None) {
            found.error = ui("Cannot read the source PDF.");
            return found;
        }
        QHash<int, FoldedPage> pages;
        QHash<int, QVariantList> lines;
        SelectionGeometry geometry;
        QVariantList figures;
        bool figuresRead = false;
        for (const auto &want : wanted) {
            AiMarkSpot spot;
            spot.kind = want.kind;
            // A figure or table, by its label (on the page given when the label is there twice): its float with the
            // caption, outlined.
            if (want.kind == "region") {
                spot.kind = QStringLiteral("area");
                if (!figuresRead) {
                    figures = finder->figuresOf(pdf);
                    figuresRead = true;
                }
                QVariantMap best;
                for (const auto &value : std::as_const(figures)) {
                    const auto figure = value.toMap();
                    if (want.figure.isEmpty() || figureKey(figure["label"].toString()) != figureKey(want.figure))
                        continue;
                    if (best.isEmpty() || figure["page"].toInt() == want.page) best = figure;
                }
                const int page = best.value("page", -1).toInt();
                const auto size = page >= 0 ? pdf.pagePointSize(page) : QSizeF();
                const auto r = QRectF(
                    best["x"].toDouble(), best["y"].toDouble(), best["width"].toDouble(), best["height"].toDouble())
                                   .intersected(QRectF(QPointF(), size));
                if (!best.isEmpty() && !size.isEmpty() && !r.isEmpty()) {
                    spot.status = QStringLiteral("found");
                    spot.page = page;
                    spot.text = best["caption"].toString().left(600);
                    spot.rectangles.append(QVariantMap{{"x", r.x() / size.width()}, {"y", r.y() / size.height()},
                        {"width", r.width() / size.width()}, {"height", r.height() / size.height()}});
                }
                found.spots << spot;
                continue;
            }
            const auto at = findQuote(pdf, want.page, want.quote, pages);
            if (at.page >= 0) {
                const auto selection = pdf.getSelectionAtIndex(at.page, int(at.start), int(at.length));
                const auto size = pdf.pagePointSize(at.page);
                if (selection.isValid() && !size.isEmpty() && selection.startIndex() >= 0
                    && selection.endIndex() > selection.startIndex()) {
                    if (!lines.contains(at.page))
                        lines.insert(at.page, geometry.lineRectangles(pdf.getAllText(at.page).bounds()));
                    for (const auto &value : geometry.stableRectangles(selection.bounds(), lines[at.page])) {
                        const auto r = value.toRectF().intersected(QRectF(QPointF(), size));
                        if (!r.isEmpty())
                            spot.rectangles.append(
                                QVariantMap{{"x", r.x() / size.width()}, {"y", r.y() / size.height()},
                                    {"width", r.width() / size.width()}, {"height", r.height() / size.height()}});
                    }
                    if (!spot.rectangles.isEmpty()) {
                        spot.status = QStringLiteral("found");
                        spot.page = at.page;
                        spot.text = selection.text();
                        spot.start = selection.startIndex();
                        spot.end = selection.endIndex();
                    }
                    // A label goes in the margin beside its words; with no room there, it is a comment on them.
                    if (spot.status == "found" && want.kind == "text") {
                        const double font = 7.5;
                        const auto box
                            = marginBox(lines[at.page], selection.boundingRectangle(), size, want.body, font);
                        if (box.isEmpty()) {
                            spot.kind = QStringLiteral("comment");
                        } else {
                            spot.rectangles
                                = {QVariantMap{{"x", box.x() / size.width()}, {"y", box.y() / size.height()},
                                    {"width", box.width() / size.width()}, {"height", box.height() / size.height()}}};
                            spot.fontSize = font;
                            spot.text = QStringLiteral("");
                            spot.start = spot.end = -1;
                        }
                    }
                }
            }
            found.spots << spot;
        }
        if (fingerprint(file) != found.hash) found.error = ui("The source PDF changed while saving. Please reopen it.");
        return found;
    }));
}

QStringList ResearchStore::aiMarks(const QString &origin) const
{
    QStringList ids;
    if (origin.isEmpty()) return ids;
    QSqlQuery query(m_database);
    query.prepare("SELECT id FROM highlights WHERE ai_origin=? AND deleted_at IS NULL ORDER BY page,start_index");
    query.addBindValue(origin);
    if (query.exec())
        while (query.next()) ids << query.value(0).toString();
    return ids;
}

int ResearchStore::removeAiMarks(const QString &origin)
{
    const int removed = eraseAnnotations(aiMarks(origin), "Remove AI Marks");
    if (removed) emit message(ui("Removed the AI's marks. Undo brings them back."));
    return removed;
}
