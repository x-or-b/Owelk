#include "ResearchStore.h"
#include "PdfFixture.h"
#include "PdfPrinting.h"
#include "AnnotationImage.h"
#include <QApplication>
#include <QPrintDialog>
#include <QPrinterInfo>
#include <QFileDialog>
#ifdef Q_OS_MACOS
#include <ImageIO/ImageIO.h>
#endif
#include <QPdfDocument>
#include <QPdfSelection>
#include <QSignalSpy>
#include <QSqlQuery>
#include <QTemporaryDir>
#include <QElapsedTimer>
#include <QFileInfo>
#include "FileFingerprint.h"
#include "AnnotatedPdf.h"
#ifdef OWELK_HAVE_QPDF
#include <qpdf/QPDF.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#endif
#include <QtTest>
#include <limits>

class AnnotationTest : public QObject {
    Q_OBJECT
private slots:
    void printDialogOpensAndCancels()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath("print.pdf");
        writeFixture(path);
        ResearchStore store(dir.filePath("data"));
        QString error;
        QVERIFY(store.initialize(&error));
        QSignalSpy loaded(&store, &ResearchStore::highlightsLoaded);
        store.loadHighlights(QUrl::fromLocalFile(path));
        QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 1, 10000);
        const auto hash = loaded[0][4].toString();
        const auto open = [](auto *type) {
            using Dialog = std::remove_pointer_t<decltype(type)>;
            for (auto *widget : QApplication::topLevelWidgets())
                if (auto *candidate = qobject_cast<Dialog *>(widget); candidate && candidate->isVisible())
                    return candidate;
            return static_cast<Dialog *>(nullptr);
        };
        const bool printers = !QPrinterInfo::availablePrinterNames().isEmpty();
        store.printDocument(QUrl::fromLocalFile(path), hash, 8);
        QVERIFY(store.printing());
        if (printers) {
            auto *dialog = open(static_cast<QPrintDialog *>(nullptr));
            QVERIFY(dialog);
            dialog->reject();
            QTRY_VERIFY(!store.printing());
            return;
        }
        // No printer: Qt would skip the macOS print panel entirely. A save dialog is offered instead,
        // and cancelling it ends the job (the window can close again).
        auto *save = open(static_cast<QFileDialog *>(nullptr));
        QVERIFY(save);
        QCOMPARE(save->acceptMode(), QFileDialog::AcceptSave);
        save->reject();
        QTRY_VERIFY(!store.printing());

        // Choosing a file prints every page into it, with the annotations.
        QSignalSpy messages(&store, &ResearchStore::message);
        store.printDocument(QUrl::fromLocalFile(path), hash, 8);
        save = open(static_cast<QFileDialog *>(nullptr));
        QVERIFY(save);
        const auto output = dir.filePath("printed.pdf");
        save->selectFile(output);
        static_cast<QDialog *>(save)->accept();
        QTRY_VERIFY_WITH_TIMEOUT(!store.printing(), 20000);
        QVERIFY2(messages.last().first().toString().startsWith("Saved a printable PDF"),
            qPrintable(messages.last().first().toString()));
        QPdfDocument printed;
        QCOMPARE(printed.load(output), QPdfDocument::Error::None);
        QCOMPARE(printed.pageCount(), 8);

        // The original can never be the output.
        store.printDocument(QUrl::fromLocalFile(path), hash, 8);
        save = open(static_cast<QFileDialog *>(nullptr));
        QVERIFY(save);
        save->setOption(QFileDialog::DontConfirmOverwrite);
        save->selectFile(path);
        static_cast<QDialog *>(save)->accept();
        QTRY_VERIFY(!store.printing());
        QVERIFY(messages.last().first().toString().contains("preserve the original"));
    }
    void heicImportOrientationAndLimits()
    {
#ifdef Q_OS_MACOS
        QTemporaryDir dir;
        const auto path = dir.filePath("sample 한글.HEIC");
        const auto bytes = QFile::encodeName(path);
        auto url = CFURLCreateFromFileSystemRepresentation(
            nullptr, reinterpret_cast<const UInt8 *>(bytes.constData()), bytes.size(), false);
        auto writer = CGImageDestinationCreateWithURL(url, CFSTR("public.heic"), 1, nullptr);
        CFRelease(url);
        QVERIFY(writer);
        QImage fixture(100, 80, QImage::Format_RGB32);
        fixture.fill(Qt::red);
        for (int y = 40; y < 80; ++y)
            for (int x = 0; x < 100; ++x) fixture.setPixelColor(x, y, Qt::blue);
        auto image = fixture.toCGImage();
        CGImageDestinationAddImage(writer, image, nullptr);
        const bool written = CGImageDestinationFinalize(writer);
        CGImageRelease(image);
        CFRelease(writer);
        if (!written)
            QSKIP("HEIC fixture encoding is unavailable in this sandbox; run this test with system codec access.");
        QString error;
        const auto decoded = readAnnotationImage(QUrl::fromLocalFile(path), &error);
        QVERIFY2(!decoded.isNull(), qPrintable(error));
        QCOMPARE(decoded.size(), fixture.size());
        QVERIFY(decoded.pixelColor(50, 10).red() > 180);
        QVERIFY(decoded.pixelColor(50, 70).blue() > 180);
        QVERIFY(readAnnotationImage(QUrl("https://example.invalid/image.heic"), &error).isNull());
#else
        QSKIP("Native HEIC import is tested on macOS; other platforms use installed Qt image codecs.");
#endif
    }
    void undoAndRedoAnnotations()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath("undo.pdf");
        writeFixture(path);
        ResearchStore store(dir.filePath("data"));
        QString error;
        QVERIFY(store.initialize(&error));
        const auto source = QUrl::fromLocalFile(path);
        QSignalSpy loaded(&store, &ResearchStore::highlightsLoaded), done(&store, &ResearchStore::annotationFinished);
        store.loadHighlights(source);
        QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 1, 10000);
        const auto hash = loaded.last()[4].toString();
        QVERIFY(!store.canUndo(source));
        const auto marks = [&] {
            QSignalSpy reloaded(&store, &ResearchStore::highlightsLoaded);
            store.loadHighlights(source);
            if (!reloaded.wait(10000)) return QVariantList{};
            return reloaded.last()[2].toList();
        };
        // A new drawing: undo removes it, redo brings it back.
        const QVariantList rects{QVariantMap{{"x", .1}, {"y", .2}, {"width", .3}, {"height", .1}}};
        const QVariantList stroke{QVariantMap{{"x", .1}, {"y", .2}}, QVariantMap{{"x", .4}, {"y", .3}}};
        store.saveAnnotation(source, 0,
            {{"kind", "draw"}, {"color", "#54a878"}, {"sha256", hash}, {"rectangles", rects}, {"drawing", stroke}});
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 1, 10000);
        const auto id = done.last()[1].toString();
        QCOMPARE(marks().size(), 1);
        QVERIFY(store.canUndo(source));
        QVERIFY(store.undo(source));
        QCOMPARE(marks().size(), 0);
        QVERIFY(store.canRedo(source));
        QVERIFY(store.redo(source));
        QCOMPARE(marks().size(), 1);
        // A color change undoes to the old color; a removal undoes to the annotation.
        QVERIFY(store.updateHighlight(id, "#d87797", ""));
        QCOMPARE(marks()[0].toMap()["color"].toString(), "#d87797");
        QVERIFY(!store.canRedo(source)); // a new change ends the redo trail
        QVERIFY(store.undo(source));
        QCOMPARE(marks()[0].toMap()["color"].toString(), "#54a878");
        QVERIFY(store.removeHighlight(id));
        QCOMPARE(marks().size(), 0);
        QVERIFY(store.undo(source));
        QCOMPARE(marks().size(), 1);
        QCOMPARE(marks()[0].toMap()["drawing"].toList().size(), 2);
        // A marked region needs no words; undo removes it, redo brings it back.
        store.saveAnnotation(source, 0,
            {{"kind", "area"}, {"color", "#54a878"}, {"sha256", hash},
                {"rectangles", QVariantList{QVariantMap{{"x", .1}, {"y", .5}, {"width", .4}, {"height", .2}}}}});
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 2, 10000);
        QVERIFY(done.last()[0].toBool());
        QCOMPARE(marks().size(), 2);
        QVERIFY(store.undo(source));
        QCOMPARE(marks().size(), 1);
        QVERIFY(store.redo(source));
        QCOMPARE(marks().size(), 2);
        // Nothing left to undo past the start.
        while (store.canUndo(source)) QVERIFY(store.undo(source));
        QVERIFY(!store.undo(source));
        QCOMPARE(marks().size(), 0);
    }
    void aiMarksFoundOnceKeptTogetherAndUndone()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath("guide.pdf");
        writeFixture(path);
        ResearchStore store(dir.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        const auto source = QUrl::fromLocalFile(path);
        const auto marks = [&] {
            QSignalSpy reloaded(&store, &ResearchStore::highlightsLoaded);
            store.loadHighlights(source);
            if (!reloaded.wait(10000)) return QVariantList{};
            return reloaded.last()[2].toList();
        };
        // The reader's own highlight on the start of the page's second line.
        QPdfDocument pdf;
        QCOMPARE(pdf.load(path), QPdfDocument::Error::None);
        const auto bounds = pdf.getSelectionAtIndex(0, pdf.getAllText(0).text().indexOf("Research finding 1.2:"), 20)
                                .boundingRectangle();
        const QPointF from(bounds.left() + 1, bounds.center().y()), to(bounds.right() - 1, bounds.center().y());
        const auto selected = pdf.getSelection(0, from, to).text();
        QSignalSpy saved(&store, &ResearchStore::highlightSaved);
        store.highlightText(source, 0, from, to, selected, "#d87797");
        QTRY_COMPARE_WITH_TIMEOUT(saved.size(), 1, 10000);
        const auto mine = saved[0][0].toString();

        const auto mark = [](int page, const QString &quote, const QString &body = QStringLiteral("Why it matters")) {
            return QVariantMap{
                {"page", page}, {"quote", quote}, {"color", ResearchStore::aiMarkColor("result")}, {"body", body}};
        };
        const QString origin = "thread-1/message-1";
        QSignalSpy added(&store, &ResearchStore::aiMarksAdded);
        store.addAiMarks(source, origin,
            {// Spacing, case and punctuation as a model may write them.
                mark(0, "RESEARCH  finding 1.5 occlusion links observation, to context"),
                // A page off: found on the next page.
                mark(1, "Research finding 3.4: occlusion links observation to context."),
                mark(0, "words that are nowhere in this paper at all"),
                // On every line of the page: which one is meant cannot be told.
                mark(0, "occlusion links observation to context."),
                // Over the reader's own highlight: left alone.
                mark(0, "Research finding 1.2: occlusion links observation to context."),
                mark(0, "This PDF is synthetic test material, not a scientific publication.", QString())});
        QTRY_COMPARE_WITH_TIMEOUT(added.size(), 1, 10000);
        QCOMPARE(added[0][0].toString(), origin);
        QVERIFY2(added[0][2].toString().isEmpty(), qPrintable(added[0][2].toString()));
        const auto results = added[0][1].toList();
        const QStringList expected{"added", "added", "missing", "missing", "overlap", "added"};
        QCOMPARE(results.size(), expected.size());
        for (int i = 0; i < expected.size(); ++i) QCOMPARE(results[i].toMap()["status"].toString(), expected[i]);
        QCOMPARE(store.aiMarks(origin).size(), 3);

        // Loaded with the paper: where they came from, the words found and the comments; the reader's mark is as it
        // was.
        auto all = marks();
        QCOMPARE(all.size(), 4);
        QStringList pages;
        for (const auto &value : all) {
            const auto m = value.toMap();
            if (m["id"] == mine) {
                QCOMPARE(m["color"].toString(), "#d87797");
                QVERIFY(m["aiOrigin"].toString().isEmpty());
                continue;
            }
            QCOMPARE(m["aiOrigin"].toString(), origin);
            QCOMPARE(m["kind"].toString(), "highlight");
            QCOMPARE(m["color"].toString(), ResearchStore::aiMarkColor("result"));
            QVERIFY(!m["rectangles"].toList().isEmpty());
            pages << QString::number(m["page"].toInt()) + ":" + m["text"].toString().left(20);
            if (m["text"].toString().startsWith("Research finding 1.5"))
                QCOMPARE(m["body"].toString(), "Why it matters");
        }
        pages.sort();
        QCOMPARE(pages, QStringList({"0:Research finding 1.5", "0:This PDF is syntheti", "2:Research finding 3.4"}));

        // Asked again, nothing doubles.
        store.addAiMarks(source, origin, {mark(0, "Research finding 1.5: occlusion links observation to context.")});
        QTRY_COMPARE_WITH_TIMEOUT(added.size(), 2, 10000);
        QCOMPARE(added[1][1].toList()[0].toMap()["status"].toString(), "overlap");
        QCOMPARE(marks().size(), 4);

        // One undo takes the whole guide off, redo brings it back; so do Remove and its undo.
        QVERIFY(store.undo(source));
        QCOMPARE(store.aiMarks(origin).size(), 0);
        QCOMPARE(marks().size(), 1);
        QVERIFY(store.redo(source));
        QCOMPARE(store.aiMarks(origin).size(), 3);
        QCOMPARE(store.removeAiMarks(origin), 3);
        QCOMPARE(marks().size(), 1);
        QVERIFY(store.undo(source));
        QCOMPARE(store.aiMarks(origin).size(), 3);

        // Not from an answer: refused.
        store.addAiMarks(
            source, "no-answer", {mark(0, "Research finding 1.7: occlusion links observation to context.")});
        QTRY_COMPARE_WITH_TIMEOUT(added.size(), 3, 10000);
        QVERIFY(!added[2][2].toString().isEmpty());
    }
    void aiMarksOfEveryKind()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath("kinds.pdf");
        writeFixture(path);
        ResearchStore store(dir.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        const auto source = QUrl::fromLocalFile(path);
        const auto mark = [](const QString &kind, const QString &quote, const QString &figure, const QString &body) {
            return QVariantMap{{"page", 0}, {"kind", kind}, {"quote", quote}, {"figure", figure},
                {"color", ResearchStore::aiMarkColor("claim")}, {"body", body}};
        };
        QSignalSpy added(&store, &ResearchStore::aiMarksAdded);
        // A comment on words, a label in the margin beside words, and a figure outlined by its label.
        store.addAiMarks(source, "t/kinds",
            {mark("comment", "Research finding 1.3: occlusion links observation to context.", {}, "Why it matters"),
                mark("text", "Research finding 1.4: occlusion links observation to context.", {}, "Main result"),
                mark("region", {}, "Fig. 1", "What the chart shows")});
        QTRY_COMPARE_WITH_TIMEOUT(added.size(), 1, 10000);
        QVERIFY2(added[0][2].toString().isEmpty(), qPrintable(added[0][2].toString()));
        for (const auto &result : added[0][1].toList()) QCOMPARE(result.toMap()["status"].toString(), "added");
        QSignalSpy loaded(&store, &ResearchStore::highlightsLoaded);
        store.loadHighlights(source);
        QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 1, 10000);
        QHash<QString, QVariantMap> byKind;
        for (const auto &value : loaded[0][2].toList()) byKind.insert(value.toMap()["kind"].toString(), value.toMap());
        QCOMPARE(byKind.size(), 3);
        QVERIFY(byKind["comment"]["text"].toString().startsWith("Research finding 1.3"));
        QCOMPARE(byKind["text"]["body"].toString(), QString("Main result"));
        QVERIFY(byKind["text"]["fontSize"].toDouble() > 0);
        const auto label = byKind["text"]["rectangles"].toList()[0].toMap();
        QVERIFY2(label["x"].toDouble() > 0.6, "in the right margin, beside the text column");
        QVERIFY(byKind["area"]["text"].toString().contains("Figure 1"));
        QCOMPARE(byKind["area"]["body"].toString(), QString("What the chart shows"));
        // The same figure again: already outlined.
        store.addAiMarks(source, "t/kinds-again", {mark("region", {}, "Figure 1", "Again")});
        QTRY_COMPARE_WITH_TIMEOUT(added.size(), 2, 10000);
        QCOMPARE(added[1][1].toList()[0].toMap()["status"].toString(), "overlap");
    }
    void aiMarksAcrossLinesAndHyphens()
    {
        QTemporaryDir dir;
        const auto lines = QUrl::fromLocalFile(dir.filePath("lines.pdf"));
        writeFixture(lines.toLocalFile());
        const auto broken = QUrl::fromLocalFile(dir.filePath("hyphen.pdf"));
        writeTextFixture(broken.toLocalFile(),
            {"The observation model is non-\nlinear in the camera pose and needs a careful first guess.\nAnother "
             "line."});
        ResearchStore store(dir.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        const auto loaded = [&](const QUrl &source) {
            QSignalSpy reloaded(&store, &ResearchStore::highlightsLoaded);
            store.loadHighlights(source);
            if (!reloaded.wait(10000) || reloaded.last()[2].toList().size() != 1) return QVariantMap{};
            return reloaded.last()[2].toList()[0].toMap();
        };
        const auto mark = [](const QString &quote) {
            return QVariantList{QVariantMap{{"page", 0}, {"quote", quote},
                {"color", ResearchStore::aiMarkColor("claim")}, {"body", "Across lines"}}};
        };
        QSignalSpy added(&store, &ResearchStore::aiMarksAdded);
        // A quote that runs over two lines of the page: marked on both.
        store.addAiMarks(lines, "t/m1",
            mark(
                "Research finding 1.8: occlusion links observation to context. Research finding 1.9: occlusion links"));
        QTRY_COMPARE_WITH_TIMEOUT(added.size(), 1, 10000);
        QCOMPARE(added[0][1].toList()[0].toMap()["status"].toString(), "added");
        auto saved = loaded(lines);
        QVERIFY(saved["rectangles"].toList().size() >= 2);
        QVERIFY(saved["text"].toString().contains("Research finding 1.8"));
        QVERIFY(saved["text"].toString().contains("Research finding 1.9"));
        // A word broken at a line end, quoted whole.
        store.addAiMarks(broken, "t/m2", mark("The observation model is nonlinear in the camera pose"));
        QTRY_COMPARE_WITH_TIMEOUT(added.size(), 2, 10000);
        QCOMPARE(added[1][1].toList()[0].toMap()["status"].toString(), "added");
        saved = loaded(broken);
        QVERIFY(saved["rectangles"].toList().size() >= 2);
        QVERIFY(saved["text"].toString().startsWith("The observation model is non"));
        QVERIFY(saved["text"].toString().contains("camera pose"));
    }
    void annotationColorsCommentsImagesAndDrawing()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath("annotated.pdf");
        writeFixture(path);
        ResearchStore store(dir.filePath("data"));
        QString error;
        QVERIFY(store.initialize(&error));
        const auto source = QUrl::fromLocalFile(path);
        QSignalSpy loaded(&store, &ResearchStore::highlightsLoaded), done(&store, &ResearchStore::annotationFinished);
        store.loadHighlights(source);
        QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 1, 10000);
        const auto hash = loaded.last()[4].toString();
        QVERIFY(!hash.isEmpty());
        const QVariantList rects{QVariantMap{{"x", .1}, {"y", .2}, {"width", .3}, {"height", .1}}};
        QVariantMap mark{{"kind", "text"}, {"body", "Visible annotation"}, {"color", "#d87797"}, {"sha256", hash},
            {"rectangles", rects}};
        store.saveAnnotation(source, 0, mark);
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 1, 10000);
        QVERIFY(done.last()[0].toBool());
        const auto textId = done.last()[1].toString();
        mark["id"] = textId;
        mark["body"] = "Edited annotation";
        mark["fontSize"] = 11.5;
        store.saveAnnotation(source, 0, mark);
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 2, 10000);
        QVERIFY(done.last()[0].toBool());
        // The text box keeps its font size; undo brings back the earlier one.
        store.loadHighlights(source);
        QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 2, 10000);
        QCOMPARE(loaded.last()[2].toList()[0].toMap()["fontSize"].toDouble(), 11.5);
        QVERIFY(store.undo(source));
        store.loadHighlights(source);
        QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 3, 10000);
        QCOMPARE(loaded.last()[2].toList()[0].toMap()["fontSize"].toDouble(), 0.0);
        QVERIFY(store.redo(source));
        mark["fontSize"] = 200; // Out of range.
        store.saveAnnotation(source, 0, mark);
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 3, 10000);
        QVERIFY(!done.last()[0].toBool());
        mark["fontSize"] = 11.5;
        done.removeLast();
        QCOMPARE(store.searchKnowledge("Edited annotation").size(), 1);
        mark.remove("id");
        mark["kind"] = "image";
        mark["body"] = "";
        QImage image(40, 30, QImage::Format_RGB32);
        image.fill(Qt::red);
        QVERIFY(image.save(dir.filePath("image.png")));
        mark["imageSource"] = QUrl::fromLocalFile(dir.filePath("image.png")).toString();
        store.saveAnnotation(source, 0, mark);
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 3, 10000);
        QVERIFY(done.last()[0].toBool());
        mark["kind"] = "draw";
        mark.remove("imageSource");
        mark["drawing"] = QVariantList{QVariantMap{{"x", .1}, {"y", .2}}, QVariantMap{{"x", .4}, {"y", .3}}};
        store.saveAnnotation(source, 0, mark);
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 4, 10000);
        QVERIFY(done.last()[0].toBool());
        QPdfDocument pdf;
        QCOMPARE(pdf.load(path), QPdfDocument::Error::None);
        const auto bounds
            = pdf.getSelectionAtIndex(0, pdf.getAllText(0).text().indexOf("Research finding"), 45).boundingRectangle();
        const QPointF from(bounds.left(), bounds.center().y()), to(bounds.right(), bounds.center().y());
        const auto quote = pdf.getSelection(0, from, to).text();
        store.commentText(source, 0, from, to, quote, "Comment on a sentence", "#9274c3");
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 5, 10000);
        QVERIFY(done.last()[0].toBool());
        store.loadHighlights(source);
        QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 4, 10000);
        const auto rows = loaded.last()[2].toList();
        QCOMPARE(rows.size(), 4);
        bool copied = false, comment = false;
        for (const auto &r : rows) {
            const auto m = r.toMap();
            if (m["kind"] == "image") {
                QVERIFY(QFile::exists(m["image"].toUrl().toLocalFile()));
                copied = true;
            }
            if (m["kind"] == "comment") {
                QCOMPARE(m["text"].toString(), quote);
                QCOMPARE(m["color"].toString(), QString("#9274c3"));
                comment = true;
            }
        }
        QVERIFY(copied && comment);
        QCOMPARE(store.searchKnowledge("sentence").size(), 1);
        QImage printed(600, 800, QImage::Format_RGB32);
        printed.fill(Qt::white);
        paintPdfAnnotations(printed, rows, 1);
        QVERIFY(printed.pixelColor(100, 180) != QColor(Qt::white));
        // The real print path, into a PDF: every page, annotations drawn, sharp and quick.
        const auto output = dir.filePath("printed.pdf");
        QSignalSpy printing(&store, &ResearchStore::printingChanged);
        QElapsedTimer clock;
        clock.start();
        const int pages = 8; // writeFixture default
        store.printDocumentTo(source, hash, pages, output);
        QTRY_VERIFY_WITH_TIMEOUT(!store.printing() && printing.size() >= 2, 30000);
        const auto elapsed = clock.elapsed();
        QPdfDocument out;
        QCOMPARE(out.load(output), QPdfDocument::Error::None);
        QCOMPARE(out.pageCount(), 8);
        const auto size = out.pagePointSize(0);
        // The text box sits at (0.1, 0.2) in pink; something other than white is drawn there.
        const auto marked = [&size](QPdfDocument &document) {
            const auto first = document.render(0, QSize(qRound(size.width()), qRound(size.height())));
            for (int y = int(size.height() * .2); y < int(size.height() * .3); ++y)
                for (int x = int(size.width() * .1); x < int(size.width() * .4); ++x)
                    if (first.pixelColor(x, y).red() > first.pixelColor(x, y).green() + 40) return true;
            return false;
        };
        QVERIFY(marked(out));
        // Kinds left out are not on the paper; the others still are.
        const auto printWithout = [&](const QStringList &without, const QString &file) {
            store.printDocumentTo(source, hash, pages, file, without);
            return QTest::qWaitFor([&] { return !store.printing(); }, 30000);
        };
        const auto plain = dir.filePath("plain.pdf"), some = dir.filePath("some.pdf");
        QVERIFY(printWithout({"highlight", "draw", "comment", "text", "image"}, plain));
        QVERIFY(printWithout({"comment"}, some));
        QPdfDocument plainOut, someOut;
        QCOMPARE(plainOut.load(plain), QPdfDocument::Error::None);
        QCOMPARE(someOut.load(some), QPdfDocument::Error::None);
        QCOMPARE(plainOut.pageCount(), 8);
        QVERIFY(!marked(plainOut));
        QVERIFY(marked(someOut));
        QVERIFY2(elapsed < 20000, qPrintable(QString::number(elapsed)));
#ifdef OWELK_HAVE_QPDF
        // An annotated copy: standard PDF annotations other readers can show and edit.
        const auto copy = dir.filePath("annotated copy.pdf");
        QSignalSpy exported(&store, &ResearchStore::annotatedPdfExported);
        store.exportAnnotatedPdf(source, hash, copy);
        QTRY_COMPARE_WITH_TIMEOUT(exported.size(), 1, 20000);
        QVERIFY(exported[0][0].toBool());
        QCOMPARE(FileFingerprint::sha256(path), hash); // The original is untouched.
        {
            QPDF written;
            written.processFile(copy.toLocal8Bit().constData());
            auto pages = QPDFPageDocumentHelper(written).getAllPages();
            QStringList kinds;
            for (auto annot : pages[0].getObjectHandle().getKey("/Annots").aitems())
                kinds << QString::fromStdString(annot.getKey("/Subtype").getName());
            kinds.sort();
            QCOMPARE(kinds, QStringList({"/FreeText", "/Highlight", "/Ink", "/Stamp"}));
            for (auto annot : pages[0].getObjectHandle().getKey("/Annots").aitems()) {
                QVERIFY(annot.hasKey("/AP")); // Drawn by every viewer, including Owelk's own (pdfium).
                if (annot.getKey("/Subtype").getName() == "/FreeText")
                    QCOMPARE(
                        QString::fromStdString(annot.getKey("/Contents").getUTF8Value()), QString("Edited annotation"));
                if (annot.getKey("/Subtype").getName() == "/Highlight")
                    QCOMPARE(QString::fromStdString(annot.getKey("/Contents").getUTF8Value()),
                        QString("Comment on a sentence"));
            }
        }
        QPdfDocument annotated;
        QCOMPARE(annotated.load(copy), QPdfDocument::Error::None);
        QCOMPARE(annotated.pageCount(), 8);
        {
            // pdfium draws them from the appearance streams: the pink text box shows on the page.
            const auto size = annotated.pagePointSize(0);
            QPdfDocumentRenderOptions options;
            options.setRenderFlags(QPdfDocumentRenderOptions::RenderFlag::Annotations);
            const auto rendered
                = annotated.render(0, QSize(qRound(size.width() * 2), qRound(size.height() * 2)), options);
            bool pink = false;
            for (int y = int(rendered.height() * .2); y < int(rendered.height() * .3) && !pink; ++y)
                for (int x = int(rendered.width() * .1); x < int(rendered.width() * .4) && !pink; ++x)
                    pink = rendered.pixelColor(x, y).red() > rendered.pixelColor(x, y).green() + 40;
            QVERIFY(pink);
        }
        // Exporting onto the original is refused.
        store.exportAnnotatedPdf(source, hash, path);
        QCOMPARE(exported.size(), 1);
#ifdef Q_OS_UNIX
        // Also when the original is named another way (through a link): the writer never empties it.
        const auto other = dir.filePath("link to original.pdf");
        QVERIFY(QFile::link(path, other));
        store.exportAnnotatedPdf(source, hash, other);
        QVERIFY(!AnnotatedPdf::write(path, other, {}, {}).isEmpty());
        QCOMPARE(exported.size(), 1);
        QCOMPARE(FileFingerprint::sha256(path), hash);
#endif
#endif
        // A source that changed since it was verified is not printed.
        store.printDocumentTo(source, "0000", pages, dir.filePath("stale.pdf"));
        QTRY_VERIFY_WITH_TIMEOUT(!store.printing(), 10000);
        QVERIFY(QFileInfo(dir.filePath("stale.pdf")).size() < 2000);
        QVERIFY(!store.updateHighlight(textId, "not-a-color", ""));
        mark["rectangles"] = QVariantList{QVariantMap{{"x", .9}, {"y", .2}, {"width", .3}, {"height", .1}}};
        store.saveAnnotation(source, 0, mark);
        QTRY_COMPARE_WITH_TIMEOUT(done.size(), 6, 10000);
        QVERIFY(!done.last()[0].toBool());
        ResearchStore reopened(dir.filePath("data"));
        QVERIFY(reopened.initialize(&error));
        QCOMPARE(reopened.searchKnowledge("Edited annotation").size(), 1);
    }
    void highlightsPersistVerifyRelinkAndRemove()
    {
        QTemporaryDir directory;
        const auto path = directory.filePath("marked.pdf");
        writeFixture(path);
        const auto source = QUrl::fromLocalFile(path);
        QFile original(path);
        QVERIFY(original.open(QIODevice::ReadOnly));
        const auto bytes = original.readAll();
        original.close();
        QString id;
        {
            ResearchStore store(directory.filePath("data"));
            QString error;
            QVERIFY(store.initialize(&error));
            QPdfDocument pdf;
            QCOMPARE(pdf.load(path), QPdfDocument::Error::None);
            const auto bounds = pdf.getSelectionAtIndex(0, pdf.getAllText(0).text().indexOf("Research finding"), 45)
                                    .boundingRectangle();
            const QPointF from(bounds.left(), bounds.center().y()), to(bounds.right(), bounds.center().y() + 20);
            const auto selected = pdf.getSelection(0, from, to).text();
            QSignalSpy saved(&store, &ResearchStore::highlightSaved), loaded(&store, &ResearchStore::highlightsLoaded);
            store.highlightText(source, 0, from, to, selected);
            QTRY_COMPARE_WITH_TIMEOUT(saved.size(), 1, 10000);
            id = saved[0][0].toString();
            store.loadHighlights(source);
            QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 1, 10000);
            const auto marks = loaded[0][2].toList();
            QCOMPARE(marks.size(), 1);
            QCOMPARE(marks[0].toMap()["text"].toString(), selected);
            QVERIFY(marks[0].toMap()["rectangles"].toList().size() >= 2);
            for (const auto &r : marks[0].toMap()["rectangles"].toList()) {
                const auto rect = r.toMap();
                QVERIFY(rect["x"].toDouble() >= 0);
                QVERIFY(rect["width"].toDouble() > 0);
                QVERIFY(rect["x"].toDouble() + rect["width"].toDouble() <= 1.0001);
            }
            store.highlightText(source, 0, from, to, selected);
            QTRY_COMPARE_WITH_TIMEOUT(saved.size(), 2, 10000);
            QCOMPARE(saved[1][0].toString(), id);
            const auto results = store.searchKnowledge("occlusion");
            QCOMPARE(results.size(), 1);
            QCOMPARE(results[0].toMap()["kind"].toString(), "highlight");
            QVERIFY(original.open(QIODevice::ReadOnly));
            QCOMPARE(original.readAll(), bytes);
            original.close();
        }
        {
            ResearchStore store(directory.filePath("data"));
            QString error;
            QVERIFY(store.initialize(&error));
            QSignalSpy loaded(&store, &ResearchStore::highlightsLoaded), ready(&store, &ResearchStore::sourceReady);
            store.loadHighlights(source);
            QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 1, 10000);
            QCOMPARE(loaded.last()[2].toList().size(), 1);
            // A different version at the same path must not receive old highlights.
            QVERIFY(original.open(QIODevice::Append));
            original.write("\n% modified\n");
            original.close();
            store.loadHighlights(source);
            QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 2, 10000);
            QVERIFY(loaded.last()[2].toList().isEmpty());
            QVERIFY(!loaded.last()[3].toString().isEmpty());
            QVERIFY(original.open(QIODevice::WriteOnly));
            original.write(bytes);
            original.close();
            const auto moved = directory.filePath("moved.pdf");
            QVERIFY(QFile::rename(path, moved));
            QSignalSpy relinked(&store, &ResearchStore::relinkFinished);
            store.relinkSource(source, QUrl::fromLocalFile(moved));
            QTRY_COMPARE_WITH_TIMEOUT(relinked.size(), 1, 10000);
            QVERIFY(relinked[0][0].toBool());
            store.openHighlight(id);
            QTRY_COMPARE_WITH_TIMEOUT(ready.size(), 1, 10000);
            QCOMPARE(ready[0][0].toUrl(), QUrl::fromLocalFile(moved));
            store.loadHighlights(QUrl::fromLocalFile(moved));
            QTRY_COMPARE_WITH_TIMEOUT(loaded.size(), 3, 10000);
            QCOMPARE(loaded.last()[2].toList()[0].toMap()["id"].toString(), id);
            QVERIFY(store.removeHighlight(id));
            QVERIFY(!store.removeHighlight(id));
            QVERIFY(store.searchKnowledge("occlusion").isEmpty());
        }
        ResearchStore reopened(directory.filePath("data"));
        QString error;
        QVERIFY(reopened.initialize(&error));
        QVERIFY(reopened.searchKnowledge("occlusion").isEmpty());
    }
    void saveAndReopen_data()
    {
        QTest::addColumn<bool>("reverse");
        QTest::addColumn<int>("lines");
        QTest::newRow("single") << false << 1;
        QTest::newRow("multiline") << false << 3;
        QTest::newRow("reversed") << true << 3;
    }
    void saveAndReopen()
    {
        QFETCH(bool, reverse);
        QFETCH(int, lines);
        QTemporaryDir directory;
        const auto path = directory.filePath("evidence.pdf");
        writeFixture(path);
        QPdfDocument pdf;
        QCOMPARE(pdf.load(path), QPdfDocument::Error::None);
        const auto bounds
            = pdf.getSelectionAtIndex(2, pdf.getAllText(2).text().indexOf("Research finding"), 45).boundingRectangle();
        QPointF from(bounds.left(), bounds.center().y());
        QPointF to(bounds.right(), bounds.center().y() + (lines - 1) * 20);
        if (reverse) std::swap(from, to);
        const auto selection = pdf.getSelection(2, from, to);
        const auto text = selection.text();
        QVERIFY(text.contains("Research finding 3.1"));
        if (lines > 1) QVERIFY(text.contains("Research finding 3.2"));
        const QUrl source = QUrl::fromLocalFile(path);
        QString id, error;
        {
            ResearchStore store(directory.filePath("data"));
            QVERIFY2(store.initialize(&error), qPrintable(error));
            QSignalSpy saved(&store, &ResearchStore::highlightSaved);
            store.highlightText(source, 2, from, to, text);
            QVERIFY(store.busy());
            QTRY_COMPARE_WITH_TIMEOUT(saved.size(), 1, 10000);
            QVERIFY(!store.busy());
            id = saved[0][0].toString();
            const auto results = store.searchKnowledge("OCCLUSION");
            QCOMPARE(results.size(), 1);
            QCOMPARE(results[0].toMap()["id"].toString(), id);
            QVERIFY(results[0].toMap()["snippet"].toString().contains("occlusion"));
            QSignalSpy ready(&store, &ResearchStore::sourceReady);
            store.openHighlight(id);
            QTRY_COMPARE_WITH_TIMEOUT(ready.size(), 1, 10000);
            QCOMPARE(ready[0][0].toUrl(), source);
            QCOMPARE(ready[0][1].toInt(), 2);
            const auto rect = ready[0][2].toRectF();
            const auto page = pdf.pagePointSize(2);
            QVERIFY(qAbs(rect.x() * page.width() - selection.boundingRectangle().x()) < 1);
        }
        ResearchStore reopened(directory.filePath("data"));
        QVERIFY(reopened.initialize(&error));
        QCOMPARE(reopened.searchKnowledge("occlusion").size(), 1);
        // Relinking keeps the highlight and verifies the same source bytes.
        pdf.close();
        const auto moved = directory.filePath("moved.pdf");
        QVERIFY(QFile::rename(path, moved));
        QSignalSpy relinked(&reopened, &ResearchStore::relinkFinished);
        reopened.relinkSource(source, QUrl::fromLocalFile(moved));
        QTRY_COMPARE_WITH_TIMEOUT(relinked.size(), 1, 10000);
        QVERIFY2(relinked[0][0].toBool(), qPrintable(relinked[0][1].toString()));
        QCOMPARE(reopened.anchor(id).value("source").toUrl(), QUrl::fromLocalFile(moved));
        QCOMPARE(reopened.anchor(id).value("quote").toMap().value("exact").toString(), text);
        QVERIFY(reopened.removeHighlight(id));
        QVERIFY(reopened.searchKnowledge("occlusion").isEmpty());
        QVERIFY(QFileInfo::exists(moved));
        // Removal is soft: the quote and its place in the text stay in SQLite.
        const auto connection = QStringLiteral("highlight-check");
        {
            auto db = QSqlDatabase::addDatabase("QSQLITE", connection);
            db.setDatabaseName(directory.filePath("data/owelk.sqlite3"));
            QVERIFY(db.open());
            QSqlQuery query(db);
            query.prepare("SELECT text,start_index,end_index FROM highlights WHERE id=?");
            query.addBindValue(id);
            QVERIFY(query.exec() && query.next());
            QCOMPARE(query.value(0).toString(), text);
            QCOMPARE(query.value(1).toInt(), selection.startIndex());
            QCOMPARE(query.value(2).toInt(), selection.endIndex());
        }
        QSqlDatabase::removeDatabase(connection);
    }
    void rejectInvalidOrStaleSelections()
    {
        QTemporaryDir directory;
        const auto path = directory.filePath("original.pdf");
        writeFixture(path);
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY(store.initialize(&error));
        QSignalSpy saved(&store, &ResearchStore::highlightSaved);
        const auto source = QUrl::fromLocalFile(path);
        store.highlightText(source, 0, {}, {}, "");
        store.highlightText(source, -1, {}, {}, "quote");
        store.highlightText(QUrl("https://example.com/test.pdf"), 0, {}, {}, "quote");
        store.highlightText(source, 0, {std::numeric_limits<double>::quiet_NaN(), 0}, {}, "quote");
        QVERIFY(!store.busy());
        QPdfDocument pdf;
        QCOMPARE(pdf.load(path), QPdfDocument::Error::None);
        const auto bounds
            = pdf.getSelectionAtIndex(0, pdf.getAllText(0).text().indexOf("Research finding"), 45).boundingRectangle();
        const QPointF from(bounds.left(), bounds.center().y()), to(bounds.right(), bounds.center().y());
        const auto text = pdf.getSelection(0, from, to).text();
        store.highlightText(source, 0, from, to, "stale UI text");
        store.highlightText(source, 1000, from, to, text);
        QTRY_VERIFY_WITH_TIMEOUT(!store.busy(), 10000);
        QCOMPARE(saved.size(), 0);
        store.highlightText(source, 0, from, to, text);
        QTRY_COMPARE_WITH_TIMEOUT(saved.size(), 1, 10000);
        const auto id = saved[0][0].toString();
        pdf.close();
        QFile changed(path);
        QVERIFY(changed.open(QIODevice::Append));
        changed.write("\n% changed\n");
        changed.close();
        QSignalSpy messages(&store, &ResearchStore::message);
        QSignalSpy ready(&store, &ResearchStore::sourceReady);
        store.openHighlight(id);
        QTRY_VERIFY_WITH_TIMEOUT(!messages.isEmpty(), 10000);
        QVERIFY(messages.last()[0].toString().contains("changed"));
        QCOMPARE(ready.size(), 0);
        QCOMPARE(store.anchor(id).value("quote").toMap().value("exact").toString(), text);
        QVERIFY(QFile::rename(path, directory.filePath("missing.pdf")));
        QSignalSpy missing(&store, &ResearchStore::relinkRequested);
        store.openHighlight(id);
        QTRY_COMPARE_WITH_TIMEOUT(missing.size(), 1, 10000);
        QCOMPARE(ready.size(), 0);
    }
};
QTEST_MAIN(AnnotationTest)
#include "AnnotationTest.moc"
