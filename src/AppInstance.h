#pragma once

#include <QObject>
#include <QStringList>
#include <QVariantList>
#include <functional>

class QLocalServer;
class QLocalSocket;

// Files to open from outside: Finder (Open With, double-click: QFileOpenEvent) and a second launch
// with file arguments, which hands them to the Owelk already running for the same data folder and
// exits. Files that arrive before the window is ready wait in takePending().
class AppInstance final : public QObject {
    Q_OBJECT
public:
    explicit AppInstance(const QString &dataDirectory, QObject *parent = nullptr);
    // True when a running Owelk took the files (or was asked to come forward when there are none).
    bool forward(const QStringList &paths, int timeoutMs = 1500);
    // The last forward() reached a running Owelk that did not answer in time (still starting, or stuck): this launch
    // must not start a second Owelk on the same data.
    bool busy() const { return m_busy; }
    // `owelk --add`: papers for the running Owelk to add (PaperIntake), without its window coming forward. Nobody:
    // none is running. Later: it cannot now, stopped before it was done, or is an older Owelk that does not know how.
    enum class Added { Nobody, Later, Done };
    Added add(const QStringList &references, QVariantList *results, int answerMs = 15000, int doneMs = 900000);
    // Who adds papers that `owelk --add` hands to this Owelk; its answer takes the results.
    using Results = std::function<void(const QVariantList &)>;
    using Adder = std::function<void(const QStringList &, const Results &)>;
    void setAdder(const Adder &adder) { m_adder = adder; }
    // For `owelk --add` in a process of its own: a window being opened meanwhile goes first. It is told to wait until
    // this process is gone (forward does), and leave is called, which must end it soon.
    void setLeave(const std::function<void()> &leave) { m_leave = leave; }
    // Starts answering later launches; false when another Owelk holds the name (it is never taken from it).
    bool listen();
    // Files that arrived before the window asked; afterwards they come through filesRequested.
    Q_INVOKABLE QVariantList takePending();
    QString serverName() const { return m_name; }
    // Takes Finder's file-open events for PDFs (installed on the application).
    bool eventFilter(QObject *watched, QEvent *event) override;
    // macOS: a click on Owelk's Dock icon (or opening it again from Finder) asks the window to come forward,
    // as a later launch does elsewhere. With the window closed, that is how it comes back.
    void watchReopen();

signals:
    // urls of PDFs to open; empty when another launch only asked this window to come forward.
    void filesRequested(const QVariantList &urls);

private:
    void deliver(const QVariantList &urls);
    void answer(QLocalSocket *socket, const QList<QByteArray> &lines);
    QString m_name;
    QLocalServer *m_server = nullptr;
    QVariantList m_pending;
    Adder m_adder;
    std::function<void()> m_leave;
    bool m_delivering = false;
    bool m_busy = false;
};
