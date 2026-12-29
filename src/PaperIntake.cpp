#include "PaperIntake.h"

#include "ForYou.h"
#include "LibrarySync.h"
#include "ResearchStore.h"
#include "UiText.h"
#include "ai/AiService.h"

#include <QElapsedTimer>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QRegularExpression>
#include <QTimer>
#include <algorithm>

namespace {
QNetworkRequest request(const QUrl &url, int timeout)
{
    QNetworkRequest call(url);
    call.setHeader(QNetworkRequest::UserAgentHeader, "Owelk/0.1 (local research reader)");
    call.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    call.setTransferTimeout(timeout);
    return call;
}

// Not reached, or told to come back: worth another try, unlike a paper that is not there.
bool passing(const QNetworkReply *reply)
{
    const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
    return status ? status == 429 || status >= 500 : reply->error() != QNetworkReply::NoError;
}

QString plain(const QString &text)
{
    return text.toLower().remove(QRegularExpression("[^\\p{L}\\p{N}]"));
}
}

PaperIntake::PaperIntake(ResearchStore *store, QObject *parent)
    : QObject(parent), m_store(store), m_ai(qobject_cast<AiService *>(store->ai())),
      m_network(new QNetworkAccessManager(this))
{
    connect(m_ai, &AiService::papersOrganized, this, &PaperIntake::filed);
}

QString PaperIntake::arxivId(const QString &reference)
{
    static const QString id = "(\\d{4}\\.\\d{4,5}|[a-z][a-z-]*(?:\\.[a-z]{2})?/\\d{7})(?:v\\d+)?";
    static const QRegularExpression alone("^(?:arxiv:)?" + id + "$", QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression address(
        "^https?://(?:www\\.|export\\.)?arxiv\\.org/(?:abs|pdf|html)/" + id + "(?:\\.pdf)?/?(?:[?#].*)?$",
        QRegularExpression::CaseInsensitiveOption);
    const auto text = reference.trimmed();
    auto match = alone.match(text);
    if (!match.hasMatch()) match = address.match(text);
    return match.captured(1);
}

QByteArray PaperIntake::lines(const QVariantList &results)
{
    QByteArray text;
    for (const auto &value : results)
        text += QJsonDocument(QJsonObject::fromVariantMap(value.toMap())).toJson(QJsonDocument::Compact) + '\n';
    return text;
}

int PaperIntake::exitCode(const QVariantList &results)
{
    const auto any = [&](const char *state) {
        return std::any_of(results.cbegin(), results.cend(),
            [&](const QVariant &value) { return value.toMap().value("state").toString() == QLatin1String(state); });
    };
    return any("later") ? later : any("failed") || results.isEmpty() ? 1 : 0;
}

void PaperIntake::add(const QStringList &references, const Done &done)
{
    m_requests.append({references, done});
    if (!m_running) next();
}

void PaperIntake::when(const std::function<bool()> &ready, int most, const std::function<void()> &go)
{
    auto *timer = new QTimer(this);
    QElapsedTimer clock;
    clock.start();
    connect(timer, &QTimer::timeout, this, [timer, clock, ready, most, go] {
        if (!ready() && clock.elapsed() < most) return;
        timer->stop();
        timer->deleteLater();
        go();
    });
    timer->start(50);
}

void PaperIntake::syncThen(const std::function<void()> &go)
{
    auto *sync = m_store->librarySync();
    if (sync->folder().isEmpty()) {
        go();
        return;
    }
    sync->syncNow();
    when([sync] { return !sync->running(); }, 180000, go);
}

void PaperIntake::next()
{
    m_running = !m_requests.isEmpty();
    if (!m_running) return;
    m_papers.clear();
    for (const auto &reference : m_requests.first().references) {
        Paper paper;
        paper.id = arxivId(reference);
        const bool asked = std::any_of(m_papers.cbegin(), m_papers.cend(),
            [&](const Paper &other) { return !paper.id.isEmpty() && other.id == paper.id; });
        if (asked) continue;
        paper.result.insert("id", paper.id.isEmpty() ? reference.trimmed().left(200) : paper.id);
        if (paper.id.isEmpty())
            paper.result.insert({{"state", "failed"}, {"note", "Not an arXiv ID or address."}});
        else if (m_papers.size() >= most)
            paper.result.insert({{"state", "failed"}, {"note", "Too many papers at once."}});
        m_papers.append(paper);
    }
    m_store->startTask("paperIntake", ui("Adding papers"));
    // What the other computers added first, so a paper added there is not added again.
    syncThen([this] {
        for (auto &paper : m_papers) {
            if (paper.result.contains("state")) continue;
            paper.url = m_store->paperUrlFor(paper.id, {});
            if (!paper.url.isEmpty()) {
                paper.result.insert("state", "already");
                continue;
            }
            // Out of the Trash (or back into the Library), with its marks and details.
            const auto removed = m_store->removedPaper(paper.id);
            if (removed.isEmpty() || m_store->addDocuments({removed}) != 1) continue;
            paper.url = m_store->paperUrlFor(paper.id, {});
            if (!paper.url.isEmpty()) paper.result.insert("state", "added");
        }
        lookUp(1);
    });
}

void PaperIntake::lookUp(int attempt)
{
    QStringList ids;
    for (const auto &paper : std::as_const(m_papers))
        if (!paper.result.contains("state")) ids << paper.id;
    if (ids.isEmpty()) {
        settle();
        return;
    }
    const auto base = m_store->setting("forYou.arxivBaseUrl", "https://export.arxiv.org/api");
    auto *reply = m_network->get(request(QUrl(base + "/query?max_results=" + QString::number(ids.size())
                                             + "&id_list=" + ids.join(',')),
        30000));
    connect(reply, &QNetworkReply::finished, this, [this, reply, attempt] {
        reply->deleteLater();
        const auto entries = reply->error() == QNetworkReply::NoError ? ForYouParse::arxivEntries(reply->readAll())
                                                                      : QVariantList();
        for (const auto &value : entries)
            for (auto &paper : m_papers)
                if (arxivId(value.toMap().value("arxiv").toString()).compare(paper.id, Qt::CaseInsensitive) == 0)
                    paper.details = value.toMap();
        // The API is often busy: once more, then the PDFs without it (their first page tells the details).
        const int pause = m_store->setting("forYou.delayMs", "3000").toInt();
        QTimer::singleShot(pause, this, [this, again = passing(reply) && attempt < 2, attempt] {
            if (again)
                lookUp(attempt + 1);
            else
                fetch(0);
        });
    });
}

void PaperIntake::fetch(qsizetype at)
{
    while (at < m_papers.size() && m_papers[at].result.contains("state")) ++at;
    if (at >= m_papers.size()) {
        settle();
        return;
    }
    // Always arXiv's own address for this ID, whatever the answer above says.
    const auto base = m_store->setting("forYou.arxivPdfUrl", "https://arxiv.org/pdf/");
    auto *reply = m_network->get(request(QUrl(base + m_papers[at].id), 90000));
    connect(reply, &QNetworkReply::finished, this, [this, reply, at] {
        reply->deleteLater();
        auto &paper = m_papers[at];
        const auto bytes = reply->readAll();
        if (reply->error() == QNetworkReply::NoError && bytes.startsWith("%PDF")) {
            auto details = paper.details;
            details.insert({{"id", "arxiv:" + paper.id}, {"arxiv", paper.id}});
            paper.url = qobject_cast<ForYou *>(m_store->forYou())->keep(details, bytes);
            if (paper.url.isEmpty())
                paper.result.insert({{"state", "failed"}, {"note", "Could not save the PDF."}});
            else
                paper.result.insert("state", "added");
        } else if (passing(reply))
            paper.result.insert({{"state", "later"}, {"note", "arXiv could not be reached."}});
        else
            paper.result.insert({{"state", "failed"},
                {"note", reply->error() == QNetworkReply::ContentNotFoundError ? "arXiv has no such paper."
                                                                               : "arXiv sent no PDF."}});
        QTimer::singleShot(
            m_store->setting("forYou.delayMs", "3000").toInt(), this, [this, at] { fetch(at + 1); });
    });
}

void PaperIntake::settle()
{
    // Syncing sends a paper with its file's hash, which is still being worked out.
    when([this] { return !m_store->readingDetails(); }, 60000, [this] {
        for (auto &paper : m_papers) {
            if (paper.url.isEmpty()) continue;
            auto details = m_store->documentDetails(paper.url);
            // Added without arXiv's answer: what its first page says, and the ID it was asked for by.
            if (paper.result.value("state") == "added" && details.value("arxiv").toString().isEmpty()) {
                details.insert("arxiv", paper.id);
                m_store->updateDocumentDetails(paper.url, details);
            }
            paper.result.insert("title", m_store->displayName(paper.url));
        }
        file();
    });
}

void PaperIntake::file()
{
    const auto collections = m_store->collections();
    const bool unsorted = std::any_of(m_papers.begin(), m_papers.end(), [&](Paper &paper) {
        return !paper.url.isEmpty()
            && m_store->documentOrganization(paper.url).value("collections").toStringList().isEmpty();
    });
    for (auto &paper : m_papers) {
        if (paper.url.isEmpty()) continue;
        const auto own = m_store->documentOrganization(paper.url).value("collections").toStringList();
        for (const auto &value : collections)
            if (own.value(0) == value.toMap().value("id").toString())
                paper.result.insert("collection", value.toMap().value("name"));
    }
    if (!unsorted) {
        finish();
        return;
    }
    // The switch in Settings › Library is the OK to send them.
    if (m_store->setting("library.fileAdded", "0") != "1") {
        finish();
        return;
    }
    const auto ask = [this] {
        if (!m_ai->canSend()) {
            unfiled("The AI is not set up on this computer.");
            return;
        }
        QVariantList papers;
        for (const auto &paper : std::as_const(m_papers)) {
            if (paper.url.isEmpty() || paper.result.contains("collection")) continue;
            const auto details = m_store->documentDetails(paper.url);
            auto opening = paper.details.value("abstract").toString();
            if (opening.isEmpty()) opening = m_store->paperOpening(paper.url, 400);
            papers.append(QVariantMap{{"id", paper.url.toString()}, {"title", paper.result.value("title")},
                {"authors", details.value("authors")}, {"year", details.value("year")}, {"opening", opening}});
        }
        QStringList names;
        for (const auto &value : m_store->collections())
            if (const auto name = value.toMap().value("name").toString(); !names.contains(name)) names << name;
        m_filing = m_ai->organizePapers(papers, names);
        // An answer that never comes leaves them in Unsorted.
        QTimer::singleShot(m_store->setting("library.fileAddedMs", "180000").toInt(), this, [this, id = m_filing] {
            if (m_filing != id) return;
            m_filing = -1; // Whatever cancelling answers is not waited for.
            m_ai->cancel(id);
            unfiled("The AI did not answer.");
        });
    };
    // Whether Codex is signed in is known only once it was asked, which windows do when they need it.
    if (m_ai->provider() == "codex" && !m_ai->canSend()) {
        m_ai->refreshCodexAccount();
        when([this] { return m_ai->canSend(); }, 20000, ask);
    } else
        ask();
}

void PaperIntake::filed(int request, const QVariantList &groups, const QString &error)
{
    if (request != m_filing) return;
    m_filing = -1;
    for (const auto &value : groups) {
        const auto group = value.toMap();
        const auto name = group.value("name").toString();
        const auto members = group.value("paperIds").toStringList();
        auto id = m_store->collectionLike(name);
        bool created = false;
        if (id.isEmpty()) {
            // A collection named after the paper itself would never take another one.
            const bool narrow = std::any_of(m_papers.cbegin(), m_papers.cend(), [&](const Paper &paper) {
                const auto title = paper.result.value("title").toString();
                return members.contains(paper.url.toString())
                    && (plain(title) == plain(name) || plain(title.section(':', 0, 0)) == plain(name));
            });
            if (narrow) continue;
            id = m_store->createCollection(name);
            created = !id.isEmpty();
        }
        if (id.isEmpty() || !m_store->setDocumentsCollection(QVariantList(members.cbegin(), members.cend()), id, true))
            continue;
        QString shown = name;
        for (const auto &row : m_store->collections())
            if (row.toMap().value("id").toString() == id) shown = row.toMap().value("name").toString();
        for (auto &paper : m_papers)
            if (members.contains(paper.url.toString()))
                paper.result.insert({{"collection", shown}, {"created", created}});
    }
    if (!error.isEmpty())
        unfiled(error);
    else
        finish();
}

void PaperIntake::unfiled(const QString &why)
{
    m_filing = -1;
    for (auto &paper : m_papers)
        if (!paper.url.isEmpty() && !paper.result.contains("collection")) paper.result.insert("note", why);
    finish();
}

void PaperIntake::finish()
{
    // A whole pass, which copies the PDFs too (the one at quit sends only the rows).
    syncThen([this] {
        QVariantList results;
        for (const auto &paper : std::as_const(m_papers)) results.append(paper.result);
        m_store->finishTask("paperIntake");
        const auto request = m_requests.takeFirst();
        request.done(results);
        next();
    });
}
