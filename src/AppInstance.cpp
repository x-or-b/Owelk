#include "AppInstance.h"

#include <QCryptographicHash>
#include <QDir>
#include <QFileInfo>
#include <QElapsedTimer>
#include <QFileOpenEvent>
#include <QJsonArray>
#include <QJsonDocument>
#include <QLocalServer>
#include <QLocalSocket>
#include <QPointer>
#include <QTimer>
#include <QUrl>

#ifdef Q_OS_LINUX
#include <unistd.h>
#endif
#ifdef Q_OS_MACOS
#include <functional>
// AppInstanceMac.mm
void appInstanceWatchReopen(std::function<void()> reopened);
#endif

AppInstance::AppInstance(const QString &dataDirectory, QObject *parent) : QObject(parent)
{
    // One running Owelk per data folder (and user); short, as local socket paths are limited.
    const auto folder = QDir(dataDirectory).absolutePath().toUtf8();
    const auto name = [](const QByteArray &key) {
        return "owelk-" + QString::fromLatin1(QCryptographicHash::hash(key, QCryptographicHash::Sha1).toHex().left(16));
    };
    m_name = name(folder + qgetenv("USER") + qgetenv("USERNAME"));
#if defined(Q_OS_LINUX) && !defined(Q_OS_ANDROID)
    // In the user's own runtime folder, not the /tmp every user shares (where another account could take the name).
    // The same name wherever it is started from: a service, cron or ssh may lack what the desktop sets (USERNAME,
    // XDG_RUNTIME_DIR), and `owelk --add` run there must find the window.
    auto runtime = qEnvironmentVariable("XDG_RUNTIME_DIR");
    if (runtime.isEmpty()) runtime = "/run/user/" + QString::number(getuid());
    if (QFileInfo(runtime).isDir() && QFileInfo(runtime).isWritable()) m_name = runtime + "/" + name(folder);
#endif
}

bool AppInstance::forward(const QStringList &paths, int timeoutMs)
{
    m_busy = false;
    QLocalSocket socket;
    socket.connectToServer(m_name);
    if (!socket.waitForConnected(timeoutMs)) return false;
    // Someone is there from here on: no answer means it is busy, not gone.
    m_busy = true;
    QByteArray message;
    for (const auto &path : paths) message += QFileInfo(path).absoluteFilePath().toUtf8() + '\n';
    message += "\n"; // An empty line ends the request.
    socket.write(message);
    if (!socket.waitForBytesWritten(timeoutMs)) return false;
    // The answer says the files were taken.
    const auto answer = socket.waitForReadyRead(timeoutMs) ? socket.readAll() : QByteArray();
    // Only `owelk --add` at work, which now ends: once it has closed the library, this launch opens it.
    if (answer.startsWith("leaving")) {
        m_busy = socket.state() != QLocalSocket::UnconnectedState && !socket.waitForDisconnected(60000);
        return false;
    }
    const bool taken = answer.startsWith("ok");
    if (taken) m_busy = false;
    return taken;
}

AppInstance::Added AppInstance::add(const QStringList &references, QVariantList *results, int answerMs, int doneMs)
{
    QLocalSocket socket;
    socket.connectToServer(m_name);
    if (!socket.waitForConnected(1500)) return Added::Nobody;
    QByteArray message = "add\n";
    for (const auto &reference : references) message += reference.simplified().toUtf8() + '\n';
    socket.write(message + '\n');
    // "adding" at once, then (minutes later) "added" with the results as a JSON array. An Owelk from before this
    // command answers "ok" to anything.
    QElapsedTimer clock;
    clock.start();
    QByteArray answer;
    bool taken = false;
    while (true) {
        for (qsizetype end; (end = answer.indexOf('\n')) >= 0; answer.remove(0, end + 1)) {
            const auto line = answer.left(end);
            if (line.startsWith("added ")) {
                *results = QJsonDocument::fromJson(line.mid(6)).array().toVariantList();
                return Added::Done;
            }
            if (line != "adding") return Added::Later;
            taken = true;
        }
        const auto left = (taken ? doneMs : answerMs) - clock.elapsed();
        if (left <= 0 || (!socket.bytesAvailable() && !socket.waitForReadyRead(int(left)))) return Added::Later;
        answer += socket.readAll();
    }
}

bool AppInstance::listen()
{
    // Never taken from an Owelk that runs with it (listening puts a new socket in its place, so the running one
    // would no longer hear later launches): only a name nothing answers on, left over from a crash.
    QLocalSocket probe;
    probe.connectToServer(m_name);
    if (probe.waitForConnected(300)) return false;
    QLocalServer::removeServer(m_name);
    m_server = new QLocalServer(this);
    m_server->setSocketOptions(QLocalServer::UserAccessOption);
    if (!m_server->listen(m_name)) return false;
    connect(m_server, &QLocalServer::newConnection, this, [this] {
        while (auto *socket = m_server->nextPendingConnection()) {
            connect(socket, &QLocalSocket::disconnected, socket, &QObject::deleteLater);
            connect(socket, &QLocalSocket::readyRead, socket, [this, socket] {
                const auto data = socket->peek(socket->bytesAvailable());
                if (!data.endsWith("\n\n") && data != "\n") return;
                answer(socket, socket->readAll().split('\n'));
            });
        }
    });
    return true;
}

void AppInstance::answer(QLocalSocket *socket, const QList<QByteArray> &lines)
{
    const auto say = [socket = QPointer<QLocalSocket>(socket)](const QByteArray &text) {
        if (!socket) return;
        socket->write(text + '\n');
        socket->flush();
    };
    QStringList given;
    for (const auto &line : lines)
        if (!line.isEmpty()) given << QString::fromUtf8(line);
    // Files come with their whole path, so "add" alone is never one.
    if (given.value(0) == "add") {
        if (!m_adder) {
            say("later");
            return;
        }
        say("adding");
        m_adder(given.mid(1), [say](const QVariantList &results) {
            say("added " + QJsonDocument(QJsonArray::fromVariantList(results)).toJson(QJsonDocument::Compact));
        });
        return;
    }
    if (m_leave) {
        say("leaving");
        m_leave();
        return;
    }
    say("ok");
    QVariantList urls;
    for (const auto &path : std::as_const(given)) urls.append(QUrl::fromLocalFile(path));
    deliver(urls);
}

QVariantList AppInstance::takePending()
{
    m_delivering = true;
    const auto pending = m_pending;
    m_pending.clear();
    return pending;
}

void AppInstance::deliver(const QVariantList &urls)
{
    if (m_delivering)
        emit filesRequested(urls);
    else
        m_pending.append(urls);
}

bool AppInstance::eventFilter(QObject *watched, QEvent *event)
{
    if (event->type() == QEvent::FileOpen) {
        const auto *open = static_cast<QFileOpenEvent *>(event);
        const auto url = open->url().isLocalFile() ? open->url() : QUrl::fromLocalFile(open->file());
        if (url.toLocalFile().endsWith(".pdf", Qt::CaseInsensitive)) {
            deliver({url});
            return true;
        }
    }
    return QObject::eventFilter(watched, event);
}

void AppInstance::watchReopen()
{
#ifdef Q_OS_MACOS
    // After AppKit's call returns, in Qt's own turn of the event loop.
    const QPointer<AppInstance> self(this);
    appInstanceWatchReopen([self] {
        if (self) QTimer::singleShot(0, self.data(), [self] { self->deliver({}); });
    });
#endif
}
