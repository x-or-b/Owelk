#include "ResearchStore.h"
#include "AppInstance.h"
#include "LoginItem.h"
#include "PaperIntake.h"
#include "AnnotationImageProvider.h"
#include "MathImageProvider.h"
#include "SelectionGeometry.h"
#include "Theme.h"
#include "TitleBar.h"
#include "DesktopPet.h"
#include "Pencil.h"
#include "SwipeNavigation.h"
#include <QCommandLineParser>
#include <QDir>
#include <QFileInfo>
#include <QLibraryInfo>
#include <QQmlApplicationEngine>
#include "UiLanguage.h"
#include <QQmlContext>
#include <QQmlEngine>
#include <QQuickStyle>
#include <QtQml/QQmlExtensionPlugin>
#include <QStandardPaths>
#include <QTimer>
#include <QWindow>
#ifdef OWELK_HAVE_WEBENGINE
#include <QtWebEngineQuick/qtwebenginequickglobal.h>
#endif
// Desktops start the widget application, which the print dialog needs; iPadOS and Android have no print
// dialog and start the lighter one.
#if defined(Q_OS_IOS) || defined(Q_OS_ANDROID)
#include <QGuiApplication>
using Application = QGuiApplication;
#else
#include <QApplication>
using Application = QApplication;
#endif
#include <cstdio>
#include <cstring>

Q_IMPORT_QML_PLUGIN(OwelkStylePlugin)

namespace {
// `owelk --add <arXiv ID or address>…`: adds the papers without a window and prints what became of each (see
// PaperIntake). For scripts and other programs on this computer.
int addPapers(QCoreApplication &app, const QString &dataDir, const QStringList &references)
{
    if (references.isEmpty() || references.size() > PaperIntake::most) {
        fprintf(stderr, "Owelk: give 1 to %d arXiv IDs or addresses after --add.\n", PaperIntake::most);
        return 1;
    }
    const auto print = [](const QVariantList &results) {
        fputs(PaperIntake::lines(results).constData(), stdout);
        fflush(stdout);
        return PaperIntake::exitCode(results);
    };
    // Two programs never write to one library: an Owelk that is open adds them itself.
    AppInstance instance(dataDir);
    QVariantList results;
    const auto handed = instance.add(references, &results);
    if (handed == AppInstance::Added::Done) return print(results);
    if (handed == AppInstance::Added::Later || !instance.listen()) {
        fprintf(stderr, "Owelk: the Owelk that is open cannot add papers now. Try again later.\n");
        return PaperIntake::later;
    }
    if (QFileInfo::exists(dataDir + "/restore-pending")) {
        fprintf(stderr, "Owelk: open Owelk once to finish restoring the backup.\n");
        return 1;
    }
    ResearchStore store(dataDir);
    store.setUnattended();
    QString error;
    if (!store.initialize(&error)) {
        fprintf(stderr, "Owelk: %s\n", qPrintable(error));
        return 1;
    }
    PaperIntake intake(&store);
    instance.setLeave([&app] {
        fprintf(stderr, "Owelk: a window is being opened. Try again later.\n");
        app.exit(PaperIntake::later);
    });
    QTimer::singleShot(0, &intake,
        [&] { intake.add(references, [&](const QVariantList &added) { app.exit(print(added)); }); });
    return app.exec();
}
}

int main(int argc, char *argv[])
{
    // Without a window (and so without a display: a service may run it before anyone logs in).
    bool adding = false;
    for (int i = 1; i < argc; ++i) adding = adding || !std::strcmp(argv[i], "--add");
#if defined(Q_OS_LINUX) && !defined(Q_OS_ANDROID)
    if (adding && !qEnvironmentVariableIsSet("QT_QPA_PLATFORM")
        && QFileInfo::exists(QLibraryInfo::path(QLibraryInfo::PluginsPath) + "/platforms/libqoffscreen.so"))
        qputenv("QT_QPA_PLATFORM", "offscreen");
#endif
#ifdef OWELK_HAVE_WEBENGINE
    // Web tabs need WebEngine set up before the application object exists.
    if (!adding) QtWebEngineQuick::initialize();
#endif
    Application app(argc, argv);
    app.setOrganizationName("Owelk");
    app.setApplicationName("Owelk");
    app.setApplicationVersion("0.1.0");
    // The window and Dock icon follow Settings → Appearance (Theme); the macOS bundle has owelk.icns.
    app.setDesktopFileName("owelk");
    QQuickStyle::setStyle("OwelkStyle");

    QCommandLineParser parser;
    parser.setApplicationDescription("Owelk — a local research reader");
    parser.addHelpOption();
    parser.addVersionOption();
    parser.addOption({"data-dir", "Store local data in this directory.", "directory"});
    parser.addOption({"smoke-test", "Load the UI and exit after three seconds."});
    parser.addOption({"add", "Add papers to the Library by their arXiv IDs or addresses, without opening a window."});
    parser.addPositionalArgument(
        "pdf", "PDF files to open in the left and right panes (with --add, arXiv IDs).", "[pdf ...]");
    parser.process(app);
    const QString dataDir = parser.isSet("data-dir")
        ? QDir(parser.value("data-dir")).absolutePath()
        : QStandardPaths::writableLocation(QStandardPaths::AppLocalDataLocation);
    if (parser.isSet("add")) return addPapers(app, dataDir, parser.positionalArguments());
    // A second launch hands its files to the Owelk already running (Linux, Windows, command line).
    AppInstance instance(dataDir);
    if (!parser.isSet("smoke-test")) {
        if (instance.forward(parser.positionalArguments())) return 0;
        // One that is still starting up gets longer; one that never answers keeps its data to itself.
        if (instance.busy() && instance.forward(parser.positionalArguments(), 15000)) return 0;
        if (instance.busy()) {
            fprintf(stderr, "Owelk: an Owelk using this data folder is running but does not answer. Quit it first.\n");
            return 1;
        }
    }
    if (!instance.listen())
        fprintf(stderr, "Owelk: files opened from later launches cannot reach this window (%s).\n",
            qPrintable(instance.serverName()));
    // Finder: Open With and double-click arrive as file-open events.
    app.installEventFilter(&instance);
    instance.watchReopen();
    ResearchStore store(dataDir);
    QString error;
    if (!store.initialize(&error)) {
        fprintf(stderr, "Owelk: %s\n", qPrintable(error));
        return 1;
    }
    PaperIntake intake(&store);
    instance.setAdder([&intake](const QStringList &references, const AppInstance::Results &done) {
        intake.add(references, done);
    });
    QVariantList initialFiles;
    for (const auto &path : parser.positionalArguments())
        initialFiles.append(QUrl::fromLocalFile(QFileInfo(path).absoluteFilePath()));

    SelectionGeometry selectionGeometry;
    // Read before the window exists, so the first frame already has the chosen theme.
    Theme theme(&store);
    qmlRegisterSingletonInstance("Owelk.Ui", 1, 0, "Theme", &theme);
    DesktopPet pet(&store);
    qmlRegisterSingletonInstance("Owelk.Ui", 1, 0, "DesktopPet", &pet);
    // Apple Pencil's double tap and squeeze (iPadOS; quiet elsewhere).
    Pencil pencil;
    qmlRegisterSingletonInstance("Owelk.Ui", 1, 0, "Pencil", &pencil);
    UiLanguage language(&store);
    // Asks the system only when Settings shows it.
    LoginItem loginItem;
    // Declared before the engine, so it outlives the QML that uses it.
    WindowChrome chrome;
    SwipeNavigation swipe;
    QQmlApplicationEngine engine;
    QObject::connect(&language, &UiLanguage::changed, &engine, &QQmlEngine::retranslate);
    engine.addImageProvider("annotation", new AnnotationImageProvider);
    engine.addImageProvider("math", new MathImageProvider);
    engine.rootContext()->setContextProperty("selectionGeometry", &selectionGeometry);
    engine.rootContext()->setContextProperty("researchStore", &store);
    engine.rootContext()->setContextProperty("initialFiles", initialFiles);
    engine.rootContext()->setContextProperty("appInstance", &instance);
    engine.rootContext()->setContextProperty("uiLanguage", &language);
    engine.rootContext()->setContextProperty("loginItem", &loginItem);
    engine.rootContext()->setContextProperty("windowChrome", &chrome);
    engine.rootContext()->setContextProperty("swipeNavigation", &swipe);
    QObject::connect(
        &engine, &QQmlApplicationEngine::objectCreationFailed, &app, [] { QCoreApplication::exit(1); },
        Qt::QueuedConnection);
    engine.loadFromModule("Owelk", "Main");
    // The macOS title bar takes the theme's window colour and its light or dark look, now and on every change.
    if (auto *window = qobject_cast<QWindow *>(engine.rootObjects().value(0))) {
        pencil.attach(window);
        const auto follow
            = [window, &theme] { TitleBar::follow(window, theme.property("window").value<QColor>(), theme.dark()); };
        follow();
        QObject::connect(&theme, &Theme::changed, window, follow);
    }
    if (parser.isSet("smoke-test")) QTimer::singleShot(3000, &app, &QCoreApplication::quit);
    return app.exec();
}
