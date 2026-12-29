#pragma once

#include <QByteArray>
#include <QHash>
#include <QList>
#include <QObject>
#include <QStringList>
#include <QUrl>
#include <QVariantList>
#include <QVariantMap>
#include <functional>

class AiService;
class QNetworkAccessManager;
class ResearchStore;

// Adds papers by their arXiv IDs with nobody at the window: `owelk --add`, in a process of its own (the store
// opened unattended) or in the Owelk already open, which the command hands them to. Details come from arXiv's API
// and the PDF from arxiv.org; nothing else is fetched and no tab opens. A paper that is here already is not
// fetched again, and one in the Trash comes back with its marks. With library.fileAdded on, the AI then puts the
// ones in no collection into one: a collection that fits, or a new one. Without the AI they stay in Unsorted.
class PaperIntake final : public QObject {
    Q_OBJECT
public:
    // One paper: {id, state, title, collection, created (the collection is new), note}. The state is "added",
    // "already" (it was in the Library), "failed" (note says why), or "later" (arXiv could not be reached).
    using Done = std::function<void(const QVariantList &results)>;
    explicit PaperIntake(ResearchStore *store, QObject *parent = nullptr);
    // One request after another; done is called once for each.
    void add(const QStringList &references, const Done &done);
    // The most papers in one request (arXiv asks for few requests; each PDF is one).
    static constexpr int most = 20;
    // The ID without its version in "2401.12345v2", "arXiv:2401.12345" or an arxiv.org abs, pdf or html address;
    // empty when it is none of them.
    static QString arxivId(const QString &reference);
    // The results as the command prints them, one JSON object a line, and its exit code: 0 all in the Library,
    // 1 some failed, 75 (EX_TEMPFAIL) worth trying again later.
    static QByteArray lines(const QVariantList &results);
    static int exitCode(const QVariantList &results);
    static constexpr int later = 75;

private:
    struct Request {
        QStringList references;
        Done done;
    };
    struct Paper {
        QString id;
        QVariantMap details, result;
        QUrl url;
    };
    void next();
    // Syncs once and goes on when it is done (at once without a sync folder, and after a while in any case).
    void syncThen(const std::function<void()> &go);
    void lookUp(int attempt);
    void fetch(qsizetype at);
    void settle();
    void file();
    void filed(int request, const QVariantList &groups, const QString &error);
    void unfiled(const QString &why);
    void finish();
    // go runs once ready() holds, or after so many milliseconds.
    void when(const std::function<bool()> &ready, int most, const std::function<void()> &go);
    ResearchStore *m_store;
    AiService *m_ai;
    QNetworkAccessManager *m_network;
    QList<Request> m_requests;
    QList<Paper> m_papers;
    bool m_running = false;
    int m_filing = -1;
};
