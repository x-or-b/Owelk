#pragma once

#include <QDateTime>
#include <QHash>
#include <QMutex>
#include <QObject>
#include <QPointF>
#include <QStringList>
#include <QThreadPool>
#include <QUrl>
#include <QVariantMap>
#include <atomic>
#include <memory>

class QPdfDocument;

// Where a reference in the text points, for PDFs without working links (most publisher downloads):
// "[12]" to its entry under References, "Fig. 3" / "Table II" to the caption, "Eq. (4)" to the numbered
// equation, "Vaswani et al. (2017)" to the matching entry. Runs only for a spot the reader rests on,
// one request at a time on a low-priority thread, and waits while the reader zooms or scrolls.
class ReferenceFinder final : public QObject {
    Q_OBJECT
public:
    ReferenceFinder(std::shared_ptr<std::atomic_bool> readerBusy, QObject *parent = nullptr);
    ~ReferenceFinder() override;
    // point is in PDF points on that page. Answered by resolved(request, target) with
    // {kind, label, text (the target's text), page, x, y, width, height (PDF points), top (0..1 of the
    // page)}, or {} for no reference.
    Q_INVOKABLE int resolve(const QUrl &source, int page, const QPointF &point);
    // The reference-list entry at a point (a link's destination): {kind: "citation", label, text, page, x,
    // y, width, height, top}, or {} when no entry ("[n] …" or "n. …") starts around there.
    Q_INVOKABLE int entryAt(const QUrl &source, int page, const QPointF &point);
    // Every figure and table of a paper, by their captions (a line starting "Figure N", "Fig. N" or "Table N"):
    // answered by figuresFound(request, figures) with [{kind (figure | table), label ("Figure 3", "Table II"),
    // page, x, y, width, height (the float with its caption, PDF points), caption}] in page order. The page
    // texts come from the same cache as references; it waits while the reader zooms or scrolls, and answers
    // again from memory for the same file.
    Q_INVOKABLE int figures(const QUrl &source);
    // The same, for a PDF already open on the caller's own thread (a worker): read now, not cached.
    QVariantList figuresOf(QPdfDocument &pdf);
    // Local repository links, independent of hover cancellation; at most three canonical repositories.
    Q_INVOKABLE int codeLinks(const QUrl &source);
    static QStringList repositoryLinks(const QStringList &pages, const QVariantList &annotations = {});
    static QVariantMap entryAround(const QString &text, qsizetype index);

    // The text-only steps, also used by tests. referenceAt: {kind, key, label, start} for the reference
    // covering index in text, or {}. locate: {page, start, length} of its target among the pages, or {}.
    static QVariantMap referenceAt(const QString &text, qsizetype index);
    static QVariantMap locate(
        const QStringList &pages, const QVariantMap &reference, int fromPage, qsizetype fromIndex);
    // A figure or table around its caption's first line (PDF points): the whole caption, and the figure
    // above it (a table: below it) up to the nearest paragraph of body text. {x, y, width, height,
    // caption (its text)}, or {} when the page has no text to go by. Figure and table previews show
    // this area, and Ask AI sends it.
    static QVariantMap floatRegion(QPdfDocument &pdf, int page, const QRectF &captionLine, bool table);
    // The figure, table, algorithm or displayed equation at a point (PDF points), for Explain:
    // {kind (figure | table | algorithm | equation), label ("Figure 3", "Algorithm 1", "Equation (2)"),
    // page, x, y, width, height (the whole object with its caption, PDF points), caption}, or {}.
    // Answered by objectFound(request, target); never dropped for a newer hover.
    Q_INVOKABLE int objectAt(const QUrl &source, int page, const QPointF &point);
    static QVariantMap findObject(QPdfDocument &pdf, int page, const QPointF &point);
    // The word and the character under a point (PDF points; tolerance: how far off a glyph still counts),
    // for symbol hints: {word, glyph, plainWord, plainGlyph (math letters as plain ones, no spaces), page,
    // x, y, width, height (the word's box)}, or {}. Answered by wordFound(request, word).
    Q_INVOKABLE int wordAt(const QUrl &source, int page, const QPointF &point, qreal tolerance = 2);
    // The word (unit "word", a double click) or the sentence ("sentence", a triple click) at a point (PDF points):
    // {page, from, to (points on its first and last characters: a selection between them is exactly it), text},
    // or {} off the text. Answered by spanFound(request, span).
    Q_INVOKABLE int spanAt(const QUrl &source, int page, const QPointF &point, const QString &unit);
    static QVariantMap findSpan(QPdfDocument &pdf, int page, const QPointF &point, const QString &unit);
    // Where the word or the sentence around text[at] begins and ends (end exclusive); {-1, -1} for none.
    static QPair<qsizetype, qsizetype> wordBounds(const QString &text, qsizetype at);
    static QPair<qsizetype, qsizetype> sentenceBounds(const QString &text, qsizetype at);

signals:
    void codeLinksFound(int request, const QStringList &links);
    void figuresFound(int request, const QVariantList &figures);
    void resolved(int request, const QVariantMap &target);
    void objectFound(int request, const QVariantMap &target);
    void wordFound(int request, const QVariantMap &word);
    void spanFound(int request, const QVariantMap &span);

private:
    QVariantMap find(const QString &path, int page, const QPointF &point, int request);
    QVariantMap findEntry(const QString &path, int page, const QPointF &point, int request);
    QStringList pageTexts(QPdfDocument &pdf, const QString &path, int request);
    QVariantList figuresIn(QPdfDocument &pdf, const QStringList &texts);
    static QVariantMap describe(QPdfDocument &pdf, const QStringList &texts, const QVariantMap &target);
    std::shared_ptr<std::atomic_bool> m_readerBusy;
    std::atomic_int m_latest{0};
    int m_next = 0;
    QThreadPool m_pool;
    QMutex m_mutex;
    // Page texts of the last two documents, dropped when the file changes.
    struct Texts {
        QDateTime modified;
        QStringList pages;
    };
    QHash<QString, Texts> m_texts;
    QStringList m_order;
    // The figures of the last few files, by file and its time.
    QHash<QString, QPair<QDateTime, QVariantList>> m_figures;
};
