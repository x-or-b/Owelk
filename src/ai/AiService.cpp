#include "PdfAccess.h"
#include "UiText.h"
#include "AiService.h"
#include "FileFingerprint.h"
#include "AiContext.h"
#include "AiProviders.h"
#include "ChatGptAccount.h"
#include "CodeRepository.h"
#include "Keychain.h"
#include "ResearchStore.h"

#include <QBuffer>
#include <QCryptographicHash>
#include <QJsonObject>
#include <QClipboard>
#include <QMimeData>
#include <QDesktopServices>
#include <QElapsedTimer>
#include <QGuiApplication>
#include <QImage>
#include <QUuid>
#include <QDir>
#include <QTimer>
#include <QDateTime>
#include <QSet>
#include <QSqlQuery>
#include "WorkerConnection.h"
#include <QFile>
#include <QFileInfo>
#include <QFutureWatcher>
#include <QJsonArray>
#include <QJsonDocument>
#include <QHostAddress>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QPdfDocument>
#include <QPdfSelection>
#include <QRegularExpression>
#include <QtConcurrent>
#include <algorithm>

namespace {
struct ProviderInfo {
    const char *id, *name, *kind, *sends, *defaultModel, *defaultBase;
};
// Claude login is not offered: Anthropic does not allow third-party apps to provide claude.ai sign-in.
const ProviderInfo providerTable[] = {
    {"claude", "Claude API", "api", "Anthropic", "claude-opus-5-5", "https://api.anthropic.com/"},
    {"openai", "OpenAI API", "api", "OpenAI", "gpt-5", "https://api.openai.com/"},
    // Sign in with ChatGPT: OpenAI's API on the reader's plan. Its model comes from the account's catalog.
    {"chatgpt", "ChatGPT account", "account", "OpenAI via your ChatGPT account", "", "https://api.openai.com/"},
#if QT_CONFIG(process)
    // Runs the Codex CLI, so not where no other program can run (iPadOS).
    {"codex", "ChatGPT account (Codex)", "account", "OpenAI via your ChatGPT account", "", ""},
#endif
    // Where Ollama sends depends on its host (providers() fills it in).
    {"ollama", "Ollama (local)", "local", "", "", "http://127.0.0.1:11434/"},
};
const ProviderInfo *info(const QString &id)
{
    for (const auto &entry : providerTable)
        if (id == QLatin1String(entry.id)) return &entry;
    return nullptr;
}
QString pdfText(QPdfDocument &pdf, int page)
{
    return pdf.getAllText(page).text().simplified();
}
}

AiService::AiService(ResearchStore *store, QObject *parent)
    : QObject(parent), m_store(store), m_network(new QNetworkAccessManager(this)), m_codex(new CodexBridge(this)),
      m_chatgpt(new ChatGptAccount(store, m_network, this))
{
    connect(m_chatgpt, &ChatGptAccount::changed, this, [this] {
        emit chatGptAccountChanged(m_chatgpt->state());
        emit providersChanged();
    });
    connect(m_codex, &CodexBridge::notification, this, [this](const QString &method, const QJsonObject &params) {
        if (method == "account/login/completed") {
            if (!params.value("success").toBool())
                m_store->notify(ui("ChatGPT sign-in did not complete: ") + params.value("error").toString("cancelled"));
            refreshCodexAccount();
        } else if (method == "account/updated")
            refreshCodexAccount();
    });
    // A little after start, not while the window opens.
    QTimer::singleShot(30000, this, &AiService::sweepAttachments);
    connect(qApp, &QCoreApplication::aboutToQuit, this, &AiService::closeAll);
}

void AiService::closeAll()
{
    m_closing = true;
    for (const auto request : m_running.keys()) cancel(request);
    m_closing = false;
}

AiService::~AiService()
{
    for (const auto &provider : std::as_const(m_running))
        if (provider) provider->disconnect(this);
}

QVariantList AiService::providers() const
{
    QVariantList rows;
    for (const auto &entry : providerTable) {
        const QString id = entry.id;
        bool configured = true;
        if (QString(entry.kind) == "api")
            configured = hasApiKey(id);
        else if (id == "codex")
            configured = m_codexAccount.value("signedIn").toBool();
        else if (id == "chatgpt")
            configured = m_chatgpt->signedIn();
        // Where it sends, for the consent and notice texts.
        const auto sends = id == "ollama"
            ? (ollamaIsLocal() ? ui("this computer only") : QString(ui("Ollama on %1")).arg(baseUrl(id).host()))
            : QString(entry.kind) == "account" ? ui("OpenAI via your ChatGPT account")
                                               : QString(entry.sends);
        rows.append(QVariantMap{{"id", id}, {"name", entry.name}, {"kind", entry.kind}, {"sends", sends},
            {"configured", configured}, {"model", model(id)}, {"defaultModel", entry.defaultModel},
            {"consented", consented(id)}, {"webSearch", id != "ollama"}});
    }
    return rows;
}

QString AiService::provider() const
{
    const auto id = m_store->setting("ai.provider", "claude");
    return info(id) ? id : QStringLiteral("claude");
}

void AiService::setProvider(const QString &id)
{
    if (!info(id) || id == provider()) return;
    m_store->setSetting("ai.provider", id);
    emit providersChanged();
}

QString AiService::model(const QString &provider) const
{
    const auto *entry = info(provider);
    return m_store->setting("ai.model." + provider, entry ? entry->defaultModel : "");
}

void AiService::setModel(const QString &provider, const QString &model)
{
    if (!info(provider)) return;
    m_store->setSetting("ai.model." + provider, model.trimmed().left(120));
    emit providersChanged();
}

QString AiService::keyAccount(const QString &provider) const
{
    return provider + "-api-key";
}

bool AiService::setApiKey(const QString &provider, const QString &key)
{
    const auto *entry = info(provider);
    const auto trimmed = key.trimmed();
    if (!entry || QString(entry->kind) != "api" || trimmed.size() < 8 || trimmed.size() > 400) return false;
    const bool ok = Keychain::write(keyAccount(provider), trimmed, m_store->dataDirectory());
    if (!ok) m_store->notify(QString(ui("Cannot store the API key in %1.")).arg(Keychain::storageName()));
    emit providersChanged();
    return ok;
}

bool AiService::hasApiKey(const QString &provider) const
{
    return !Keychain::read(keyAccount(provider), m_store->dataDirectory()).isEmpty();
}

bool AiService::clearApiKey(const QString &provider)
{
    const bool ok = Keychain::remove(keyAccount(provider), m_store->dataDirectory());
    emit providersChanged();
    return ok;
}

QString AiService::keyStorage() const
{
    return Keychain::storageName();
}

bool AiService::consented(const QString &provider) const
{
    // Ollama on this computer keeps everything here; one on another computer (its host can be changed) asks first.
    if (provider == "ollama" && ollamaIsLocal()) return true;
    // Agreeing to send to OpenAI through the ChatGPT account (Codex) covers the same through Sign in with ChatGPT.
    if (provider == "chatgpt" && m_store->setting("ai.consent.chatgpt").isEmpty())
        return m_store->setting("ai.consent.codex") == "1";
    return m_store->setting("ai.consent." + provider) == "1";
}

bool AiService::ollamaIsLocal() const
{
    const auto host = baseUrl("ollama").host();
    return host.compare("localhost", Qt::CaseInsensitive) == 0 || QHostAddress(host).isLoopback();
}

void AiService::giveConsent(const QString &provider)
{
    if (!info(provider)) return;
    m_store->setSetting("ai.consent." + provider, "1");
    emit providersChanged();
}

QUrl AiService::baseUrl(const QString &provider) const
{
    // Tests (and a non-default Ollama host) override the address; everything else uses the official endpoint.
    const auto *entry = info(provider);
    auto value = m_store->setting("ai.baseUrl." + provider, entry ? entry->defaultBase : "");
    if (!value.endsWith('/')) value += '/';
    return QUrl(value);
}

AiProvider *AiService::createProvider(const QString &provider, QString *error)
{
    if (provider == "claude" || provider == "openai") {
        const auto key = Keychain::read(keyAccount(provider), m_store->dataDirectory());
        if (key.isEmpty()) {
            *error = ui("Add your %1 key in Settings → AI.").arg(info(provider)->name);
            return nullptr;
        }
        if (provider == "claude") return new AnthropicProvider(m_network, baseUrl(provider), key, this);
        return new OpenAiProvider(m_network, baseUrl(provider), key, this);
    }
    if (provider == "ollama") return new OllamaProvider(m_network, baseUrl(provider), this);
    if (provider == "chatgpt") {
        if (!m_chatgpt->signedIn()) {
            *error = ui("Sign in with ChatGPT in Settings → AI.");
            return nullptr;
        }
        return new OpenAiProvider(m_network, baseUrl(provider), m_chatgpt, this);
    }
    if (provider == "codex") return new CodexProvider(m_codex, this);
    *error = ui("Choose an AI provider in Settings → AI.");
    return nullptr;
}

int AiService::ask(const QVariantMap &input)
{
    const int request = ++m_nextRequest;
    auto spec = input;
    const auto id = spec.value("provider").toString().isEmpty() ? provider() : spec.value("provider").toString();
    const auto fail = [this, request](const QString &error) {
        QMetaObject::invokeMethod(this, [this, request, error] { emit failed(request, error); }, Qt::QueuedConnection);
        return request;
    };
    if (!info(id)) return fail(ui("Choose an AI provider in Settings → AI."));
    if (!consented(id)) return fail(ui("Review what is sent to this provider before the first request."));
    if ((id == "ollama") && model(id).isEmpty()) return fail(ui("Choose an Ollama model in Settings → AI."));
    if (id == "chatgpt" && model(id).isEmpty()) return fail(ui("Choose a ChatGPT model in Settings → AI."));
    // A PDF dropped on a chat without a paper becomes its paper: a chat attachment, out of the Library (or the same
    // PDF's Library paper), settled before the thread is made so the chat is filed with it.
    if (const auto dropped = spec.value("source").toUrl(); dropped.isLocalFile()) {
        const auto url = m_store->chatAttachment(dropped);
        if (url != m_store->resolvedSource(dropped)) spec.insert("source", url);
    }
    // A symbol list is kept for the Symbols tab, not as a conversation.
    if (!spec.value("symbols").toBool()
        && (spec.value("threadId").toString().isEmpty()
            || m_store->aiThread(spec.value("threadId").toString()).isEmpty())) {
        const auto question = spec.value("question").toString().simplified();
        const auto action = spec.value("action").toString();
        auto title = action == "translate" ? QStringLiteral("Translate")
            : action == "summary"          ? QStringLiteral("Summary")
            : action == "guide"            ? QStringLiteral("Reading Guide")
            : action == "code"             ? QStringLiteral("Code")
                                           : QString();
        const auto source = spec.value("source").toUrl();
        // Without a question (text dropped on the desktop pet), the passage names the conversation.
        if (title.isEmpty())
            title = (question.isEmpty() ? spec.value("selection").toString().simplified() : question).left(80);
        else if (source.isValid() && !source.isEmpty())
            title += " · " + m_store->displayName(source);
        const auto thread = m_store->createAiThread({{"title", title}, {"provider", id}, {"model", model(id)},
            {"source", source}, {"folder", spec.value("folder").toString()},
            {"collection",
                spec.value("scope").toString() == "library" ? spec.value("collection").toString() : QString()}});
        if (thread.isEmpty()) return fail(ui("Cannot start an AI thread."));
        spec.insert("threadId", thread);
        // Named after its question for now; the first answer gives it a short name (AiService::run).
        if (action != "translate" && action != "summary" && action != "guide" && action != "code"
            && !question.isEmpty())
            spec.insert("autoTitle", title.simplified().left(160));
    }
    // Gather on the UI thread what the store knows; PDF text and images are read on a worker.
    const QUrl source = spec.value("source").toUrl();
    // Other papers attached to this turn, after the chat's own (P1): P2, P3… They go whole, as many as there are,
    // while their text fits what the model reads at once; past that (or for the whole library) each gets an
    // overview and the passages that answer the question, as the chat apps do with many files.
    // A PDF from elsewhere attached to the chat (not a Library paper) is its attachment, out of the Library; the same
    // PDF already there is that paper. (The chat's own paper was settled before its thread was made.)
    QList<QUrl> attached;
    for (const auto &value : spec.value("papers").toList()) {
        const auto url = m_store->chatAttachment(QUrl(value.toString()));
        if (url.isLocalFile() && url != source && !attached.contains(url) && attached.size() < 60) attached << url;
    }
    if (!attached.isEmpty()) {
        QVariantList papers;
        for (const auto &url : std::as_const(attached)) papers << url.toString();
        spec.insert("papers", papers);
    }
    for (const auto &url : std::as_const(attached))
        m_store->addLink("ai", spec.value("threadId").toString(), "document", m_store->documentLinkId(url));
    const auto scope = spec.value("scope").toString();
    const bool wholeLibrary = scope == "library" && spec.value("collection").toString().isEmpty();
    // A collection's papers are attached as papers are (up to 60); a chat that had to search goes on searching, and
    // Read each paper in full reads them one by one.
    QList<QUrl> others = attached;
    bool collectionWhole = false;
    if (scope == "library" && !wholeLibrary && !spec.value("searchPapers").toBool()
        && !spec.value("readEach").toBool()) {
        const auto papers = m_store->askedPapers(spec.value("collection").toString(), {});
        collectionWhole = !papers.isEmpty() && papers.size() <= 60;
        for (const auto &[document, url] : papers)
            if (collectionWhole && url.isLocalFile() && url != source && !others.contains(url)) others << url;
    }
    QList<QUrl> toRead;
    if ((scope == "paper" || collectionWhole) && source.isLocalFile()) toRead << source;
    toRead += others;
    if ((scope == "library" && !collectionWhole) || spec.value("searchPapers").toBool()
        || (spec.value("readEach").toBool() && toRead.size() >= 2)) {
        spec = searchInstead(spec, source, attached);
        toRead.clear();
        others.clear();
    } else if (collectionWhole) {
        // Sent whole: the chat goes on with them in its conversation, as with papers attached one by one.
        spec.insert("scope", "paper");
        spec.insert("collectionWhole", true);
    }
    // With other papers each one has a marker (P1 is the chat's own), so a page citation says which paper.
    QList<QUrl> numbered;
    if (source.isLocalFile()) numbered << source;
    numbered += others;
    QStringList markers, readNames, documents;
    for (int i = 0; i < numbered.size(); ++i) {
        documents << m_store->documentLinkId(numbered[i]);
        if (!others.isEmpty()) markers << QStringLiteral("P%1: %2").arg(i + 1).arg(m_store->displayName(numbered[i]));
    }
    QList<QPair<QUrl, QString>> reads;
    for (const auto &url : std::as_const(toRead)) {
        reads.append({url, others.isEmpty() ? QString() : markers.value(numbered.indexOf(url))});
        if (url != source) readNames << m_store->displayName(url);
    }
    spec.insert("pageDocuments", documents);
    spec.insert("paperNames", readNames);
    QVariantMap prepared;
    prepared.insert("paperMarkers", markers);
    if (source.isValid() && !source.isEmpty()) {
        const auto details = m_store->documentDetails(source);
        prepared.insert({{"title", m_store->displayName(source)}, {"authors", details.value("authors")},
            {"year", details.value("year")}});
    }
    // Images the reader attached (files, drops, pasted screenshots).
    QStringList userImages;
    for (const auto &value : spec.value("imageFiles").toList()) {
        const auto path
            = QUrl(value.toString()).isLocalFile() ? QUrl(value.toString()).toLocalFile() : value.toString();
        if (QFileInfo(path).isFile() && userImages.size() < 6) userImages << path;
    }
    const auto attachments = attachmentDirectory();
    QStringList notes, noteIds, noteTitles;
    for (const auto &noteId : spec.value("noteIds").toStringList()) {
        const auto note = m_store->note(noteId);
        if (note.isEmpty() || note.value("deleted").toBool()) continue;
        notes << note.value("body").toString();
        noteIds << noteId;
        noteTitles << note.value("title").toString();
    }
    prepared.insert({{"notes", notes}, {"noteIds", noteIds}, {"noteTitles", noteTitles}});
    m_running.insert(request, nullptr);
    emit busyChanged();
    struct Material {
        QString pageText, paperText, error;
        QList<QByteArray> images;
        QStringList paths;
        // Several papers too long for one request: they are searched instead.
        bool overflow = false;
        // Papers among several whose PDF gave no text (missing, locked, scanned), by name.
        QStringList unread;
    };
    const auto pdfSource = spec.value("source").toUrl();
    const int page = spec.value("page").toInt();
    // The papers' text up to what one request can carry: all of each while they fit. One paper too long for the
    // model keeps its leading pages (abstract, method, results); several too long are searched instead.
    const int room = paperRoom(id, spec.value("fresh").toBool() ? QString() : spec.value("threadId").toString());
    prepared.insert("paperBudget", room);
    auto *watcher = new QFutureWatcher<Material>(this);
    connect(watcher, &QFutureWatcher<Material>::finished, this,
        [this, watcher, request, id, spec, prepared, source, attached]() mutable {
            const auto material = watcher->result();
            watcher->deleteLater();
            if (!m_running.contains(request)) return; // Cancelled while reading.
            if (!material.error.isEmpty()) {
                m_running.remove(request);
                emit busyChanged();
                emit failed(request, material.error);
                return;
            }
            QVariantList images;
            for (qsizetype i = 0; i < material.images.size(); ++i)
                images.append(QVariantMap{{"data", material.images[i]}, {"path", material.paths.value(i)}});
            if (material.overflow) {
                auto next = prepared;
                next.insert("pageText", material.pageText);
                next.insert("images", images);
                searchTooLong(request, id, spec, next);
                return;
            }
            // Papers whose PDF gave no text are named with the question.
            if (!material.unread.isEmpty()) spec.insert("unread", material.unread);
            auto next = prepared;
            next.insert("pageText", material.pageText);
            next.insert("paperText", material.paperText);
            next.insert("images", images);
            if (spec.value("scope").toString() == "library" && spec.value("readEach").toBool()
                && !spec.value("wholeLibrary").toBool())
                readEach(request, id, spec, next);
            else if (spec.value("scope").toString() == "library")
                retrieveLibrary(request, id, spec, next);
            else if (!spec.contains("resend") && !CodeRepository::name(spec.value("repository").toString()).isEmpty())
                readCode(request, id, spec, next);
            else
                run(request, id, spec, next);
        });
    watcher->setFuture(QtConcurrent::run(
        [pdfSource, scope = spec.value("scope").toString(), page, reads, room, userImages, attachments] {
            Material material;
            if (pdfSource.isLocalFile() && scope == "page") {
                QPdfDocument pdf;
                if (PdfAccess::load(pdf, pdfSource.toLocalFile()) != QPdfDocument::Error::None) {
                    material.error = ui("Cannot read the PDF for this request.");
                    return material;
                }
                if (page >= 0 && page < pdf.pageCount()) material.pageText = pdfText(pdf, page);
            }
            for (const auto &[url, marker] : reads) {
                QPdfDocument pdf;
                const bool opened = PdfAccess::load(pdf, url.toLocalFile()) == QPdfDocument::Error::None;
                // One paper must be read; among several, one that cannot be (missing, locked) is named and skipped.
                if (!opened && marker.isEmpty()) {
                    material.error = ui("Cannot read the PDF for this request.");
                    return material;
                }
                // Every page while the papers fit; reading stops once they cannot.
                QString text;
                for (int i = 0; opened && i < pdf.pageCount() && material.paperText.size() + text.size() <= room; ++i)
                    text += QStringLiteral("[Page %1] ").arg(i + 1) + pdfText(pdf, i) + "\n";
                // A scanned paper has no text here (the search index has its OCR): the model is told, the reader too.
                if (!marker.isEmpty()
                    && text.simplified().remove(QRegularExpression("\\[Page \\d+\\]")).trimmed().size() < 50) {
                    material.unread << marker.section(": ", 1);
                    text = opened ? QStringLiteral("(No text could be read from this PDF; it may be scanned.)\n")
                                  : QStringLiteral("(This PDF could not be opened.)\n");
                }
                material.paperText += marker.isEmpty() ? text : "=== " + marker + " ===\n" + text + "\n";
                if (material.paperText.size() > room) {
                    material.overflow = reads.size() > 1;
                    break;
                }
            }
            // Any common format becomes a PNG at most 1568 px on its long side (what vision models use);
            // the copy in the attachments folder is what file-based providers read.
            for (const auto &path : userImages) {
                QImage image(path);
                if (image.isNull()) {
                    material.error = ui("Cannot read the image ") + QFileInfo(path).fileName() + ".";
                    return material;
                }
                const bool scaled = std::max(image.width(), image.height()) > 1568;
                if (scaled) image = image.scaled(1568, 1568, Qt::KeepAspectRatio, Qt::SmoothTransformation);
                QByteArray png;
                QBuffer buffer(&png);
                buffer.open(QIODevice::WriteOnly);
                image.save(&buffer, "PNG");
                // A picture already in the attachments folder (pasted, a region of a page) at its size is kept as it
                // is.
                auto copy = path;
                if (scaled || !path.startsWith(attachments + "/") || !path.endsWith(".png", Qt::CaseInsensitive)) {
                    copy = attachments + "/" + QUuid::createUuid().toString(QUuid::WithoutBraces) + ".png";
                    QFile out(copy);
                    if (out.open(QIODevice::WriteOnly)) out.write(png);
                }
                material.images << png;
                material.paths << copy;
            }
            return material;
        }));
    // Many papers take a moment to read: said where the thinking shows (once the view knows this request).
    if (reads.size() > 1)
        QTimer::singleShot(0, this, [this, request, count = int(reads.size())] {
            if (m_running.contains(request)) emit progress(request, QString(ui("Reading %1 papers…")).arg(count));
        });
    return request;
}

void AiService::readCode(int request, const QString &id, const QVariantMap &spec, const QVariantMap &prepared)
{
    auto *code = new CodeRepository(m_network, m_store->setting("code.apiBaseUrl", "https://api.github.com"),
        m_store->setting("code.rawBaseUrl", "https://raw.githubusercontent.com"), this);
    m_code.insert(request, code);
    connect(code, &CodeRepository::progress, this,
        [this, request](const QString &text) { emit progress(request, text); });
    connect(code, &CodeRepository::failed, this, [this, request, code](const QString &error) {
        code->deleteLater();
        m_code.remove(request);
        if (!m_running.contains(request)) return;
        m_running.remove(request);
        emit busyChanged();
        emit failed(request, error);
    });
    connect(code, &CodeRepository::done, this,
        [this, request, id, code, spec, prepared](const QString &text, const QVariantMap &info) {
            code->deleteLater();
            m_code.remove(request);
            if (!m_running.contains(request)) return;
            auto next = spec;
            auto material = prepared;
            next.insert("code", info);
            material.insert("codeText", text);
            // The code takes its share of what one request carries; the paper keeps the rest.
            material.insert("paperBudget", std::max(10000, prepared.value("paperBudget").toInt() - int(text.size())));
            run(request, id, next, material);
        });
    // At most a third of the request, and no more than about 40,000 tokens (each question is paid for).
    const int budget = std::min(120000, prepared.value("paperBudget").toInt() / 3);
    // A conversation that already has the paper: its words, for choosing the files, are in the earlier turns.
    auto paper = prepared.value("paperText").toString();
    if (paper.isEmpty())
        for (const auto &value : m_store->aiThread(spec.value("threadId").toString()).value("messages").toList())
            if (value.toMap().value("role") == "user") paper += value.toMap().value("content").toString() + "\n";
    code->read(CodeRepository::name(spec.value("repository").toString()), paper, budget);
}

void AiService::searchTooLong(int request, const QString &id, QVariantMap spec, QVariantMap prepared)
{
    // Too long to send whole: an overview of each paper and the passages that answer the question (for a collection,
    // the collection's), and the conversation says so.
    const auto source = spec.value("source").toUrl();
    QList<QUrl> attached;
    for (const auto &value : spec.value("papers").toList()) {
        const QUrl url(value.toString());
        if (url.isLocalFile() && url != source && !attached.contains(url) && attached.size() < 60) attached << url;
    }
    if (spec.value("collectionWhole").toBool()) spec.insert("scope", "library");
    spec = searchInstead(spec, source, attached);
    spec.insert("tooLong", true);
    spec.insert("pageDocuments", source.isLocalFile() ? QStringList{m_store->documentLinkId(source)} : QStringList());
    spec.insert("paperNames", QStringList());
    prepared.insert("paperMarkers", QStringList());
    prepared.insert("paperText", QString());
    m_running.insert(request, nullptr);
    emit busyChanged();
    retrieveLibrary(request, id, spec, prepared);
}

int AiService::paperRoom(const QString &provider, const QString &threadId) const
{
    // What the provider's models read at once, in characters of paper text (about three to a token), with room left
    // for the conversation, notes and the answer: Claude's 1M-token window, the roughly 270,000 tokens of input of
    // OpenAI's models (ChatGPT's and Codex's too), and the 16,384 tokens Owelk asks Ollama for.
    qint64 window = provider == "claude"                                       ? 1800000
        : provider == "ollama"                                                 ? 30000
        : provider == "openai" || provider == "chatgpt" || provider == "codex" ? 600000
                                                                               : 60000;
    // A smaller room set by hand (tests): what does not fit is searched.
    if (const auto set = m_store->setting("ai.paperRoom").toLongLong(); set > 0) window = set;
    // The conversation goes with every question, so it takes its share.
    qint64 sent = 0;
    if (!threadId.isEmpty())
        for (const auto &value : m_store->aiThread(threadId).value("messages").toList())
            sent += value.toMap().value("content").toString().size();
    return int(std::max(std::min<qint64>(20000, window / 2), window - sent));
}

QVariantMap AiService::searchInstead(QVariantMap spec, const QUrl &source, const QList<QUrl> &others) const
{
    const bool wholeLibrary
        = spec.value("scope").toString() == "library" && spec.value("collection").toString().isEmpty();
    // Searched together with the chat's own paper. The whole library already holds them all.
    QList<QUrl> searched;
    if (source.isLocalFile()) searched << source;
    for (const auto &url : others)
        if (!searched.contains(url)) searched << url;
    QStringList documents, names, urls;
    for (const auto &url : std::as_const(searched)) {
        if (!wholeLibrary) documents << m_store->documentLinkId(url);
        names << m_store->displayName(url);
        if (url != source) urls << url.toString();
    }
    spec.insert("searchDocuments", documents);
    spec.insert("searchedNames", wholeLibrary || spec.value("collection").toString().isEmpty() ? names : QStringList());
    // Kept with the question, so the chat goes on asking the same papers when it is opened again.
    spec.insert("searchUrls", urls);
    spec.insert("wholeLibrary", wholeLibrary);
    spec.insert("scope", "library");
    return spec;
}

void AiService::retrieveLibrary(int request, const QString &id, QVariantMap spec, QVariantMap prepared)
{
    const auto question = spec.value("question").toString().simplified();
    // With search terms (or none): an overview of each paper asked about and the passages found, then the answer.
    const auto answer = [this, request, id](QVariantMap spec, QVariantMap prepared, const QStringList &terms) {
        const auto collection = spec.value("collection").toString();
        const auto papers = spec.value("searchDocuments").toStringList();
        // Papers asked about by name (attached, a collection) each come with an overview, so a question
        // about all of them (summarize, compare, which is easiest) reaches every one; the passages found
        // for the question add the details. The whole library has no such list: passages only.
        int left = 0;
        const auto overviews = spec.value("wholeLibrary").toBool()
            ? QVariantList{}
            : m_store->paperOverviews(collection, papers, 30000, &left);
        const auto passages = m_store->libraryPassages(terms.mid(0, 20), 8, collection, papers);
        if (passages.isEmpty() && overviews.isEmpty()) {
            m_running.remove(request);
            emit busyChanged();
            emit failed(request,
                QString(ui("No passage in %1 matches this question. Only papers whose text is indexed are "
                           "searched; try other words."))
                    .arg(!collection.isEmpty() ? ui("this collection")
                            : papers.isEmpty() ? ui("your library")
                                               : ui("these papers")));
            return;
        }
        // One numbering for both, [1]… in the order sent.
        QStringList summaries, blocks;
        QVariantList sources;
        const auto heading = [&sources](QVariantMap p) {
            p["n"] = int(sources.size()) + 1;
            sources << p;
            const auto year = p["year"].toString();
            return QStringLiteral("[%1] %2%3")
                .arg(p["n"].toInt())
                .arg(p["title"].toString(), year.isEmpty() ? QString() : " (" + year + ")");
        };
        for (const auto &value : overviews) {
            const auto p = value.toMap();
            const auto opening = p["opening"].toString(), closing = p["closing"].toString();
            auto block = heading(p);
            if (opening.isEmpty())
                block += "\n(Its text is not indexed yet.)";
            else
                block += "\nBeginning (page 1): " + opening;
            if (!closing.isEmpty()) block += "\nConclusion: " + closing;
            summaries << block;
        }
        if (left > 0)
            summaries << QStringLiteral("(%1 more papers are asked about; only passages reach them.)").arg(left);
        for (const auto &value : passages) {
            const auto p = value.toMap();
            blocks << heading(p)
                    + QStringLiteral(", page %1\n%2").arg(p["page"].toInt() + 1).arg(p["excerpt"].toString());
        }
        prepared.insert("overviewText", summaries.join("\n\n"));
        prepared.insert("libraryText", blocks.join("\n\n"));
        spec.insert("sources", sources);
        m_running.insert(request, nullptr);
        run(request, id, spec, prepared);
    };
    // No question (a one-click action on papers too long to send whole): the overview of each paper is enough.
    if (question.isEmpty() && !spec.value("wholeLibrary").toBool()) {
        m_running.insert(request, nullptr);
        answer(spec, prepared, {});
        return;
    }
    QString error;
    auto *provider = question.isEmpty() ? nullptr : createProvider(id, &error);
    if (!provider) {
        m_running.remove(request);
        emit busyChanged();
        emit failed(request, question.isEmpty() ? ui("Type a question for your library.") : error);
        return;
    }
    // Papers are mostly in English while the question may not be: ask for search terms first.
    AiRequest call;
    call.system = "You turn a researcher's question into full-text search terms for their paper library. Reply with "
                  "6 to 12 terms only, comma-separated, in English (and also in the question's language when it is "
                  "not English): key technical words and short phrases, abbreviations spelled both ways.";
    call.text = question;
    call.model = model(id);
    // Room for the thinking that current models always do.
    call.maxTokens = 2000;
    m_running.insert(request, provider);
    connect(provider, &AiProvider::finished, this,
        [this, request, spec, prepared, provider, question, answer](const QString &text, const QString &) {
            provider->deleteLater();
            if (!m_running.contains(request)) return; // Stopped.
            QStringList terms;
            for (auto term : text.split(QRegularExpression("[,\\n;]"))) {
                term = term.remove(QRegularExpression("[\"'*`]")).simplified();
                if (term.size() >= 2 && term.size() <= 60 && !terms.contains(term, Qt::CaseInsensitive)) terms << term;
            }
            // The question's own longer words help too (English questions, names, acronyms).
            for (const auto &word : question.split(QRegularExpression("[^\\w-]+"), Qt::SkipEmptyParts))
                if (word.size() >= 4 && !terms.contains(word, Qt::CaseInsensitive)) terms << word;
            answer(spec, prepared, terms);
        });
    connect(provider, &AiProvider::failed, this, [this, request, provider](const QString &message) {
        provider->deleteLater();
        if (!m_running.contains(request)) return;
        m_running.remove(request);
        emit busyChanged();
        emit failed(request, message);
    });
    provider->start(call);
}

struct AiService::Reading {
    struct Paper {
        QString document, title, authors, year, text, notes, error;
    };
    QVariantMap spec, prepared;
    QString provider, model, question;
    QList<Paper> papers;
    int next = 0, done = 0;
};

void AiService::readEach(int request, const QString &id, const QVariantMap &spec, const QVariantMap &prepared)
{
    const auto fail = [this, request](const QString &error) {
        m_running.remove(request);
        emit busyChanged();
        emit failed(request, error);
    };
    const auto papers
        = m_store->askedPapers(spec.value("collection").toString(), spec.value("searchDocuments").toStringList());
    if (papers.size() < 2) return fail(ui("Read each paper in full needs two papers or more."));
    if (papers.size() > 8)
        return fail(
            QString(ui("Read each paper in full works with up to 8 papers; this asks about %1.")).arg(papers.size()));
    auto reading = std::make_shared<Reading>();
    reading->spec = spec;
    reading->prepared = prepared;
    reading->provider = id;
    reading->model = spec.value("model").toString().isEmpty() ? model(id) : spec.value("model").toString().left(120);
    reading->question = spec.value("question").toString().trimmed();
    if (reading->question.isEmpty()) return fail(ui("Type a question for these papers."));
    QList<QUrl> files;
    for (const auto &[document, source] : papers) {
        const auto details = m_store->documentDetails(source);
        reading->papers.append({document, m_store->displayName(source), details.value("authors").toString(),
            details.value("year").toString()});
        files << source;
    }
    // The conversation is known now, so a view that opens it meanwhile shows this question being answered.
    emit started(request, spec.value("threadId").toString(), id, reading->model, false);
    emit progress(request, QString(ui("Reading each paper in full · %1 of %2 done")).arg(0).arg(papers.size()));
    // Each paper whole, up to what the model reads at once (a request of its own each), as when one paper is asked.
    auto *watcher = new QFutureWatcher<QStringList>(this);
    connect(watcher, &QFutureWatcher<QStringList>::finished, this, [this, watcher, request, reading, id] {
        const auto texts = watcher->result();
        watcher->deleteLater();
        if (!m_running.contains(request)) return; // Stopped while reading.
        for (qsizetype i = 0; i < texts.size() && i < reading->papers.size(); ++i) reading->papers[i].text = texts[i];
        // A few at a time: a local model answers one by one anyway.
        for (int i = 0, at = id == "ollama" ? 1 : 3; i < at; ++i) readNext(request, reading);
    });
    watcher->setFuture(QtConcurrent::run([files, room = paperRoom(id, QString())] {
        QStringList texts;
        for (const auto &url : files) {
            QPdfDocument pdf;
            QString text;
            if (url.isLocalFile() && PdfAccess::load(pdf, url.toLocalFile()) == QPdfDocument::Error::None)
                for (int i = 0; i < pdf.pageCount() && text.size() < room; ++i)
                    text += QStringLiteral("[Page %1] ").arg(i + 1) + pdfText(pdf, i) + "\n";
            texts << text;
        }
        return texts;
    }));
}

void AiService::readNext(int request, const std::shared_ptr<Reading> &reading)
{
    if (!m_running.contains(request)) return; // Stopped.
    auto &r = *reading;
    if (r.next >= r.papers.size()) {
        if (r.done < r.papers.size()) return; // Others are still being read.
        m_readers.remove(request);
        // The answer from the notes, each paper under its marker (P1 is the chat's own paper, first in the list).
        QStringList blocks, markers, documents;
        QString firstError;
        int read = 0;
        for (qsizetype i = 0; i < r.papers.size(); ++i) {
            const auto &paper = r.papers[i];
            markers << QStringLiteral("P%1: %2").arg(i + 1).arg(paper.title);
            documents << paper.document;
            if (!paper.notes.isEmpty())
                ++read;
            else if (firstError.isEmpty())
                firstError = paper.error;
            blocks << "=== " + markers.last() + " ===\n"
                    + (paper.notes.isEmpty() ? "(This paper could not be read: " + paper.error + ")" : paper.notes);
        }
        if (!read) {
            m_running.remove(request);
            emit busyChanged();
            emit failed(request, firstError);
            return;
        }
        emit progress(request, QString(ui("Writing the answer from %1 papers")).arg(read));
        auto spec = r.spec;
        auto prepared = r.prepared;
        // The question's own task with the papers' markers, not a library search's.
        spec.insert("scope", "papers");
        spec.insert("pageDocuments", documents);
        prepared.insert("paperText", blocks.join("\n\n"));
        prepared.insert("paperMarkers", markers);
        prepared.insert("readNotes", true);
        run(request, r.provider, spec, prepared);
        return;
    }
    const int at = r.next++;
    const auto read = [this, request, reading, at](const QString &notes, const QString &error) {
        reading->papers[at].notes = notes.trimmed();
        reading->papers[at].error = error.isEmpty() ? QStringLiteral("no notes came back") : error;
        ++reading->done;
        emit progress(request,
            QString(ui("Reading each paper in full · %1 of %2 done")).arg(reading->done).arg(reading->papers.size()));
        readNext(request, reading);
    };
    const auto &paper = r.papers[at];
    if (paper.text.trimmed().isEmpty()) return read({}, QStringLiteral("its text could not be read"));
    QString error;
    auto *provider = createProvider(r.provider, &error);
    if (!provider) return read({}, error);
    m_readers[request] << provider;
    AiRequest call;
    call.system
        = "You read one research paper in full for a reader who asked a question about several papers; another "
          "step writes the answer from your notes on each paper. Write notes on this paper for that question: "
          "first, in two or three sentences, what the paper is about and what it contributes; then everything in "
          "it that bears on the question. When the question compares or judges the papers (which is easiest, "
          "clearest, best to present), also note what reading it shows: how much background it assumes, how "
          "clearly it explains its method, and its figures and examples. Be faithful to the paper and add no "
          "outside knowledge. After each point cite its place as [p. N: \"exact words\"], where N is the page "
          "number marked in the text and the words are a short phrase (about 4 to 12 words) copied exactly from "
          "that page. Write in English, in at most about 400 words, with no preamble.";
    QStringList details{"Title: " + paper.title};
    if (!paper.authors.isEmpty()) details << "Authors: " + paper.authors;
    if (!paper.year.isEmpty()) details << "Year: " + paper.year;
    call.text = "<paper>\n" + details.join('\n') + "\n</paper>\n\n<paper_text>\n" + paper.text
        + "\n</paper_text>\n\nQuestion: " + r.question;
    call.model = r.model;
    // Reading and noting, not the answer itself: little reasoning (providers ignore what a model lacks).
    call.effort = QStringLiteral("low");
    const auto finish = [this, request, provider, read](const QString &notes, const QString &error) {
        provider->deleteLater();
        if (!m_running.contains(request)) return; // Stopped: nothing more is read.
        m_readers[request].removeAll(provider);
        read(notes, error);
    };
    connect(provider, &AiProvider::finished, this,
        [finish](const QString &notes, const QString &) { finish(notes, QString()); });
    connect(provider, &AiProvider::failed, this, [finish](const QString &message) { finish(QString(), message); });
    provider->start(call);
}

// "[2]" in a library answer becomes a link to that paper's page, and the sources are listed below it.
// [p. 3: "exact words"] (or [p. 3], [pp. 3-4]) in an answer about a paper: a link that opens the paper at
// that page and lights up the words (DocumentWorkspace.openLink, ResearchStore::revealPassage). With several
// papers the citation names one, [P2 p. 3: "…"]; documents are P1, P2… in order.
// The chat's name a first answer gives (AiMaterials::nameChat), taken out of it. An unclosed block at the end
// (a stopped answer) is dropped; one with more text after it is left alone.
static QString takeChatTitle(QString *answer)
{
    static const QRegularExpression block(R"(<chat_title>([\s\S]*?)(</chat_title>|$))");
    const auto m = block.match(*answer);
    if (!m.hasMatch() || (m.captured(2).isEmpty() && m.capturedLength(1) > 200)) return {};
    auto title = m.captured(2).isEmpty() ? QString() : m.captured(1).simplified();
    answer->remove(m.capturedStart(), m.capturedLength());
    *answer = answer->trimmed();
    static const QRegularExpression wrapping(R"(^["'\x{201c}\x{2018}*#\s]+|["'\x{201d}\x{2019}*.\s]+$)");
    return title.remove(wrapping).left(80);
}

// The questions an answer suggests asking next (AiMaterials::followUps), taken out of it: up to three.
static QStringList takeFollowUps(QString *answer)
{
    static const QRegularExpression block(R"(<followups>([\s\S]*?)(?:</followups>|$))");
    const auto m = block.match(*answer);
    if (!m.hasMatch()) return {};
    static const QRegularExpression bullet(R"(^\s*(?:[-*\x{2022}]|\d+[.)])\s*)");
    QStringList questions;
    for (auto line : m.captured(1).split('\n')) {
        line = line.remove(bullet).trimmed();
        if (!line.isEmpty() && line.size() <= 200 && questions.size() < 3) questions << line;
    }
    answer->remove(m.capturedStart(), m.capturedLength());
    *answer = answer->trimmed();
    return questions;
}

static QString withPageLinks(const QString &answer, const QStringList &documents)
{
    // Several citations may share the brackets, separated by ";" or "," ([P1 p. 2: "…"; P1 p. 3: "…"]): each
    // becomes a link of its own, and one without a paper marker is of the paper named before it.
    static const QRegularExpression brackets(R"re(\[((?:P\d{1,2}[\s,]*)?pp?\.\s*\d[^\]]*)\](?!\())re");
    static const QRegularExpression cite(
        R"re((?:P(\d{1,2})[\s,]*)?pp?\.\s*(\d{1,4})(?:\s*[-\x{2013}]\s*\d{1,4})?(?:\s*[:,]\s*["\x{201c}]([^"\x{201d}\]]{3,240})["\x{201d}])?)re");
    static const QRegularExpression separator(R"(^[\s;,]*$)");
    QString linked;
    qsizetype last = 0;
    for (auto it = brackets.globalMatch(answer); it.hasNext();) {
        const auto group = it.next();
        const auto inner = group.captured(1);
        QStringList links;
        qsizetype end = 0;
        int paper = 1;
        bool whole = true;
        for (auto c = cite.globalMatch(inner); whole && c.hasNext();) {
            const auto m = c.next();
            if (!separator.match(inner.mid(end, m.capturedStart() - end)).hasMatch()) {
                whole = false; // Text that is not a citation: the brackets stay as written.
                break;
            }
            end = m.capturedEnd();
            if (!m.captured(1).isEmpty()) paper = m.captured(1).toInt();
            const auto document = documents.value(paper - 1);
            if (document.isEmpty()) {
                whole = false;
                break;
            }
            auto link = QStringLiteral("owelk://document/%1#page=%2").arg(document, m.captured(2));
            if (!m.captured(3).isEmpty())
                link += "&q=" + QString::fromLatin1(QUrl::toPercentEncoding(m.captured(3).simplified()));
            const auto label
                = (m.captured(1).isEmpty() ? QString() : "P" + m.captured(1) + " ") + "p. " + m.captured(2);
            links << QStringLiteral("[%1](%2)").arg(label, link);
        }
        if (!whole || links.isEmpty() || !separator.match(inner.mid(end)).hasMatch()) continue;
        linked += answer.mid(last, group.capturedStart() - last) + links.join("; ");
        last = group.capturedEnd();
    }
    return linked + answer.mid(last);
}

// How many numbered lines of a file the model was given (CodeRepository numbers them from 1); 0 when none.
static int codeLines(const QString &sent, const QString &path)
{
    const auto head = "<file path=\"" + path + "\">\n";
    const auto start = sent.indexOf(head);
    if (start < 0) return 0;
    const auto end = sent.indexOf("\n</file>\n", start);
    static const QRegularExpression number("^(\\d+): ");
    int last = 0;
    for (const auto &line : sent.mid(start + head.size(), end < 0 ? -1 : end - start - head.size()).split('\n'))
        if (const auto m = number.match(line); m.hasMatch() && m.captured(1).toInt() == last + 1) ++last;
    return last;
}

// Files an answer names as [code: path] or [code: path:L10-L42] become links to them (and those lines) on GitHub, at the
// commit that was read. A path that is not in the file list the model was given (sent) stays plain text, and lines past
// what it was given are left off.
static QString withCodeLinks(const QString &answer, const QVariantMap &code, const QString &sent)
{
    static const QRegularExpression marker(R"(\[code:\s*([^\]\n]+)\](?!\())"), separator(R"(\s*[,;]\s*)"),
        place(R"(^(.*?)(?:(?:[:#]\s*|^)L?(\d+)(?:\s*[-\x{2013}]\s*L?(\d+))?)?$)");
    const auto base = "https://github.com/" + code.value("repository").toString() + "/blob/"
        + code.value("commit").toString() + "/";
    QHash<QString, int> given;
    QString linked;
    qsizetype last = 0;
    for (auto it = marker.globalMatch(answer); it.hasNext();) {
        const auto m = it.next();
        QStringList links;
        QString path;
        for (const auto &part : m.captured(1).remove('`').split(separator, Qt::SkipEmptyParts)) {
            const auto at = place.match(part.trimmed());
            // "a.py:L1-L5, L9": more lines of the same file.
            if (!at.captured(1).isEmpty()) path = at.captured(1).trimmed();
            if (path.isEmpty() || !sent.contains("\n" + path + "\n")) {
                links << part.trimmed();
                continue;
            }
            if (!given.contains(path)) given.insert(path, codeLines(sent, path));
            const int from = at.captured(2).toInt(), to = std::min(std::max(from, at.captured(3).toInt()), given[path]);
            auto label = path, address = base + QString::fromLatin1(QUrl::toPercentEncoding(path, "/"));
            if (from > 0 && from <= to) {
                label += ":" + QString::number(from) + (to > from ? "-" + QString::number(to) : QString());
                address += "#L" + QString::number(from) + (to > from ? "-L" + QString::number(to) : QString());
            }
            links << "[" + label + "](" + address + ")";
        }
        linked += answer.mid(last, m.capturedStart() - last) + links.join(", ");
        last = m.capturedEnd();
    }
    return linked + answer.mid(last);
}

// Under an answer about a repository: which of its files the AI was given.
static QString codeFooter(const QVariantMap &code)
{
    const auto files = code.value("files").toStringList();
    QStringList list;
    for (const auto &path : files) list << "- [code: " + path + "]";
    return QStringLiteral("\n\n**Code read** · %1 of %2 files in [%3](https://github.com/%3/tree/%4)\n")
               .arg(files.size())
               .arg(code.value("total").toInt())
               .arg(code.value("repository").toString(), code.value("commit").toString())
        + list.join('\n');
}

static QString withSourceLinks(const QString &answer, const QVariantList &sources)
{
    QHash<int, QString> links;
    for (const auto &value : sources) {
        const auto p = value.toMap();
        links.insert(p["n"].toInt(),
            QStringLiteral("owelk://document/%1#page=%2").arg(p["documentId"].toString()).arg(p["page"].toInt() + 1));
    }
    QString text = answer;
    static const QRegularExpression marker(R"(\[(\d{1,2})\](?!\())");
    QString linked;
    QSet<int> cited;
    qsizetype last = 0;
    for (auto it = marker.globalMatch(text); it.hasNext();) {
        const auto m = it.next();
        linked += text.mid(last, m.capturedStart() - last);
        const auto link = links.value(m.captured(1).toInt());
        linked += link.isEmpty() ? m.captured() : "[[" + m.captured(1) + "]](" + link + ")";
        if (!link.isEmpty()) cited.insert(m.captured(1).toInt());
        last = m.capturedEnd();
    }
    linked += text.mid(last);
    // The sources the answer cites (a collection's overviews would make a long list), or all when it cites none.
    QStringList list;
    for (const auto &value : sources) {
        const auto p = value.toMap();
        if (!cited.isEmpty() && !cited.contains(p["n"].toInt())) continue;
        list << QStringLiteral("- [%1] [%2, p. %3](%4)")
                    .arg(p["n"].toInt())
                    .arg(p["title"].toString())
                    .arg(p["page"].toInt() + 1)
                    .arg(links.value(p["n"].toInt()));
    }
    return linked.trimmed() + "\n\n**Sources**\n" + list.join('\n');
}

void AiService::run(int request, const QString &id, const QVariantMap &spec, const QVariantMap &prepared)
{
    const auto threadId = spec.value("threadId").toString();
    QList<AiTurn> history;
    // The repository this question reads, or one an earlier question of the conversation did.
    auto code = spec.contains("resendContext") ? spec.value("resendContext").toMap().value("code").toMap()
                                               : spec.value("code").toMap();
    const bool codeRead = !code.isEmpty();
    // A fresh turn (a page translation) stands alone: earlier turns are kept in the thread, not resent.
    if (!spec.value("fresh").toBool())
        for (const auto &value : m_store->aiThread(threadId).value("messages").toList()) {
            const auto message = value.toMap();
            // A question Owelk closed on before any answer came: neither goes out again.
            if (message.value("role") == "assistant" && message.value("content").toString().trimmed().isEmpty()) {
                if (!history.isEmpty() && history.last().role == "user") history.removeLast();
                continue;
            }
            history.append({message.value("role").toString(), message.value("content").toString()});
            const auto earlier = message.value("context").toMap().value("code").toMap();
            if (!codeRead && !earlier.isEmpty()) code = earlier;
        }
    AiMaterials materials;
    // The paper's details introduce the first turn; later turns already carry them.
    if (history.isEmpty()) {
        materials.title = prepared.value("title").toString();
        materials.authors = prepared.value("authors").toString();
        materials.year = prepared.value("year").toString();
    }
    materials.selection = spec.value("selection").toString();
    materials.quote = spec.value("quote").toString().left(4000);
    materials.pageText = prepared.value("pageText").toString();
    materials.paperText = prepared.value("paperText").toString();
    materials.codeText = prepared.value("codeText").toString();
    materials.paperBudget = prepared.value("paperBudget").toInt();
    if (!materials.paperText.isEmpty()) materials.paperMarkers = prepared.value("paperMarkers").toStringList();
    materials.overviewText = prepared.value("overviewText").toString();
    materials.readNotes = prepared.value("readNotes").toBool();
    materials.libraryText = prepared.value("libraryText").toString();
    materials.notes = prepared.value("notes").toStringList();
    materials.noteIds = prepared.value("noteIds").toStringList();
    materials.noteTitles = prepared.value("noteTitles").toStringList();
    materials.pageNumber = spec.value("scope").toString() == "page" ? spec.value("page").toInt() + 1 : 0;
    materials.level = m_store->setting("ai.explainLevel", "easy");
    materials.guideMode = m_store->setting("ai.guideMode", "detailed");
    materials.instructions = m_store->setting("ai.instructions").left(2000);
    // What attached images are ("Figure 3, page 5"), when they come from a paper.
    for (const auto &label : spec.value("imageLabels").toStringList())
        if (!label.trimmed().isEmpty()) materials.imageLabels << label.simplified().left(200);
    const auto images = prepared.value("images").toList();
    materials.hasImage = !images.isEmpty();
    const auto action
        = spec.value("scope").toString() == "library" ? QStringLiteral("library") : spec.value("action").toString();
    materials.followUps = (action.isEmpty() || action == "ask" || action == "library" || action == "guide"
                              || action == "code")
        && !spec.value("fresh").toBool() && !spec.value("symbols").toBool()
        && m_store->setting("ai.followUps", "1") == "1";
    // A chat about one paper on this computer can propose marks for it (a reading guide).
    materials.marks = (action.isEmpty() || action == "ask" || action == "guide") && !spec.value("symbols").toBool()
        && spec.value("source").toUrl().isLocalFile() && spec.value("papers").toList().isEmpty()
        && materials.paperMarkers.size() <= 1;
    materials.nameChat = history.isEmpty() && spec.contains("autoTitle");
    // The web, when the reader turned it on: for questions, with the provider's own search (Ollama has none).
    materials.webSearch = spec.value("webSearch").toBool() && id != "ollama" && !spec.value("symbols").toBool()
        && (action.isEmpty() || action == "ask" || action == "library");
    auto prompt = buildAiPrompt(action.isEmpty() ? QStringLiteral("ask") : action, m_store->setting("aiLanguage", "ko"),
        spec.value("question").toString(), materials);
    // Asked again: exactly what was sent then (its material included), after the turns before it.
    if (spec.contains("resend")) {
        prompt.context.clear();
        prompt.text = spec.value("resend").toString();
    }
    QString error;
    auto *provider = createProvider(id, &error);
    if (!provider) {
        m_running.remove(request);
        emit busyChanged();
        emit failed(request, error);
        return;
    }
    AiRequest call;
    call.system = prompt.system;
    call.history = history;
    call.context = prompt.context;
    call.text = prompt.text;
    call.model = spec.value("model").toString().isEmpty() ? model(id) : spec.value("model").toString().left(120);
    // Provider level names only (low, medium, xhigh, …); anything else is ignored.
    static const QRegularExpression level("^[a-z_-]{1,16}$");
    const auto effort = spec.value("effort").toString();
    if (level.match(effort).hasMatch()) call.effort = effort;
    call.fast = spec.value("fast").toBool();
    call.webSearch = materials.webSearch;
    // Reasoning summaries, unless turned off (Settings → AI) or refused by this OpenAI account before.
    call.thinkingSummary = m_store->setting("ai.showThinking", "1") == "1"
        && !((id == "openai" || id == "chatgpt") && m_store->setting("ai.reasoningSummary." + id) == "0");
    for (const auto &value : images) {
        const auto image = value.toMap();
        call.images.append({image.value("data").toByteArray(), "image/png", image.value("path").toString()});
    }
    m_running.insert(request, provider);
    const auto done = [this, request, provider] {
        m_running.remove(request);
        provider->deleteLater();
        emit busyChanged();
    };
    // The summary and the time until the answer began, stored with the answer.
    struct Thought {
        QString text;
        QElapsedTimer clock;
        qint64 untilAnswer = -1;
    };
    auto thought = std::make_shared<Thought>();
    thought->clock.start();
    connect(provider, &AiProvider::thinkingDelta, this, [this, request, thought](const QString &text) {
        thought->text += text;
        emit thinking(request, text);
    });
    connect(provider, &AiProvider::delta, this, [this, request, thought](const QString &text) {
        if (thought->untilAnswer < 0) thought->untilAnswer = thought->clock.elapsed();
        emit delta(request, text);
    });
    // A web search under way, with its words: shown where the thinking is.
    connect(
        provider, &AiProvider::status, this, [this, request](const QString &text) { emit progress(request, text); });
    // Stores the turn: a whole answer, or what had arrived when the reader stopped it.
    // What the reader attached, kept with the question so the thread shows it: image names and the copies
    // that were sent (thumbnails).
    QStringList sentImages;
    for (const auto &value : images)
        sentImages << QUrl::fromLocalFile(value.toMap().value("path").toString()).toString();
    const auto store = [this, request, id, prompt, spec, done, threadId, thought, provider, attached = materials,
                           code, codeRead,
                           sentImages](const QString &answer, const QString &used, bool stopped) {
        done();
        auto reply = answer;
        const auto chatTitle = takeChatTitle(&reply);
        const auto followUps = takeFollowUps(&reply);
        auto text = spec.contains("sources") ? withSourceLinks(reply, spec.value("sources").toList()) : reply;
        // Page citations in an answer about papers become links to those places.
        if (!spec.contains("sources")
            && (!attached.pageText.isEmpty() || !attached.paperText.isEmpty() || spec.contains("resend")))
            text = withPageLinks(text, spec.value("pageDocuments").toStringList());
        const auto usedModel = used.isEmpty() ? model(id) : used;
        const auto sent = prompt.context.isEmpty() ? prompt.text : prompt.context + "\n\n" + prompt.text;
        if (!code.isEmpty()) {
            // An answer stopped before any text has nothing to list files under.
            if (codeRead && !text.trimmed().isEmpty()) text += codeFooter(code);
            auto listed = sent;
            for (const auto &turn : m_store->aiThread(threadId).value("messages").toList())
                if (turn.toMap().value("role") == "user") listed += "\n" + turn.toMap().value("content").toString();
            text = withCodeLinks(text, code, listed);
        }
        if (spec.value("symbols").toBool()) {
            finishSymbols(request, spec, answer, id, usedModel, stopped);
            return;
        }
        // Question and answer are stored together, so a thread always alternates them.
        auto display = spec.value("question").toString().trimmed();
        if (display.isEmpty()) display = spec.value("label").toString();
        if (display.isEmpty())
            display = spec.value("action").toString() == "translate" ? QStringLiteral("Translate") : "Ask";
        QStringList attachments;
        if (!attached.selection.isEmpty()) attachments << "selection";
        if (!attached.pageText.isEmpty()) attachments << QStringLiteral("page %1").arg(attached.pageNumber);
        if (!attached.paperText.isEmpty() && !attached.readNotes) attachments << "paper";
        if (attached.hasImage) attachments << "image";
        if (codeRead) attachments << "code";
        // A collection sent whole is one chip; papers attached one by one, a chip each.
        if (spec.value("collectionWhole").toBool())
            attachments << "collection";
        else if (!spec.value("paperNames").toStringList().isEmpty())
            attachments << "papers";
        if (!attached.libraryText.isEmpty() || !attached.overviewText.isEmpty() || attached.readNotes)
            attachments << "library";
        if (!attached.quote.isEmpty()) attachments << "quote";
        if (!attached.notes.isEmpty()) attachments << "notes";
        // What went with it, enough to ask it again or edit it (an edit attaches the same again).
        QVariantMap context{{"attachments", attachments}, {"selection", attached.selection.left(4000)},
            {"quote", attached.quote.left(4000)}, {"page", spec.value("page")}, {"papers", spec.value("paperNames")},
            {"searched", spec.value("searchedNames")}, {"searchUrls", spec.value("searchUrls")},
            {"wholeLibrary", spec.value("wholeLibrary")}, {"collection", spec.value("collection")},
            {"collectionName", spec.value("collectionName")}, {"notes", attached.noteTitles},
            {"noteIds", attached.noteIds}, {"action", spec.value("action")}, {"readEach", attached.readNotes},
            {"webSearch", attached.webSearch}, {"tooLong", spec.value("tooLong")}, {"unread", spec.value("unread")},
            // Papers sent whole, so an edited question attaches them again.
            {"paperUrls", spec.value("scope").toString() == "library" ? QVariant() : spec.value("papers")},
            {"collectionWhole", spec.value("collectionWhole")}, {"code", codeRead ? QVariant(code) : QVariant()},
            {"paperCount",
                int(spec.value("paperNames").toStringList().size())
                    + (spec.value("source").toUrl().isLocalFile() ? 1 : 0)},
            {"images", spec.value("imageNames").toStringList().mid(0, sentImages.size())}, {"imageFiles", sentImages}};
        if (spec.contains("resendContext")) {
            context = spec.value("resendContext").toMap();
            context.insert("imageFiles", sentImages);
        }
        m_store->appendAiMessage(threadId,
            {{"role", "user"}, {"content", sent}, {"display", display}, {"provider", id}, {"model", usedModel},
                {"context", context}});
        // The reasoning summary sits in the answer's context: shown folded, never copied or resent.
        QVariantMap answerContext;
        const auto reasoning = thought->text.trimmed();
        if (!reasoning.isEmpty()) {
            answerContext.insert("thinking", reasoning);
            const auto ms = thought->untilAnswer >= 0 ? thought->untilAnswer : thought->clock.elapsed();
            answerContext.insert("thinkingSeconds", qMax<qint64>(1, (ms + 500) / 1000));
        }
        const bool cutOff = !stopped && provider->cutOff(), interrupted = !stopped && provider->interrupted();
        if (cutOff) answerContext.insert("cutOff", true);
        if (interrupted) answerContext.insert("interrupted", true);
        if (stopped) answerContext.insert("stopped", true);
        if (stopped && m_closing) answerContext.insert("closed", true);
        if (!followUps.isEmpty()) answerContext.insert("followUps", followUps);
        m_store->appendAiMessage(threadId,
            {{"role", "assistant"}, {"content", text}, {"model", usedModel}, {"provider", id},
                {"context", answerContext}});
        // Named by its first answer, unless the reader renamed it meanwhile.
        if (!chatTitle.isEmpty() && spec.contains("autoTitle")
            && m_store->aiThread(threadId).value("title").toString() == spec.value("autoTitle").toString())
            m_store->renameAiThread(threadId, chatTitle);
        emit finished(request, text,
            {{"provider", id}, {"model", usedModel}, {"prompt", sent}, {"threadId", threadId},
                {"action", spec.value("action")}, {"question", spec.value("question")},
                {"source", spec.value("source")}, {"page", spec.value("page")}, {"cutOff", cutOff},
                {"interrupted", interrupted}, {"stopped", stopped},
                // Searched rather than sent whole: the next question searches again.
                {"searched", spec.value("scope").toString() == "library"}});
    };
    connect(provider, &AiProvider::finished, this,
        [store](const QString &answer, const QString &used) { store(answer, used, false); });
    connect(provider, &AiProvider::failed, this,
        [this, request, done, store, provider, id, spec, prepared, summary = call.thinkingSummary](
            const QString &message) {
            // Stopped part-way: the text so far is kept as the answer, with Copy and Save as Note. Owelk closing keeps
            // the question even before any text (not a symbol list, which is kept only whole).
            if (message == "Stopped."
                && (!provider->partialText().trimmed().isEmpty() || (m_closing && !spec.value("symbols").toBool()))) {
                store(provider->partialText(), QString(), true);
                return;
            }
            done();
            // Papers sent whole that the AI still finds too long (it counts the text differently from Owelk's
            // estimate): asked again once, several papers searched instead, one paper with its leading third.
            static const QRegularExpression tooLong(
                "too long|context.?(length|window)|too many (input )?tokens|maximum (context|input)|exceeds? the "
                "(context|maximum|input)",
                QRegularExpression::CaseInsensitiveOption);
            const auto paperText = prepared.value("paperText").toString();
            if (!spec.value("shrunk").toBool() && !paperText.isEmpty() && message.contains(tooLong)) {
                auto again = spec;
                again.insert("shrunk", true);
                auto material = prepared;
                if (prepared.value("paperMarkers").toStringList().size() > 1) {
                    searchTooLong(request, id, again, material);
                } else {
                    material.insert("paperBudget", std::max(10000, int(paperText.size() / 3)));
                    run(request, id, again, material);
                }
                return;
            }
            // Some OpenAI accounts may not receive reasoning summaries: ask again without, and remember.
            if (summary && (id == "openai" || id == "chatgpt")
                && (message.contains("summar", Qt::CaseInsensitive)
                    || message.contains("verif", Qt::CaseInsensitive))) {
                m_store->setSetting("ai.reasoningSummary." + id, "0");
                run(request, id, spec, prepared);
                return;
            }
            emit failed(request, message);
        });
    emit started(request, threadId, id, call.model, prompt.truncated);
    provider->start(call);
}

QString AiService::glossChoice(const QString &provider) const
{
    return m_store->setting("ai.glossModel." + provider, "auto");
}

QString AiService::glossModel(const QString &provider) const
{
    const auto choice = glossChoice(provider);
    if (choice != "auto" && !choice.isEmpty()) return choice;
    // Claude has a small, fast model; elsewhere the chosen chat model answers with little reasoning.
    return provider == "claude" ? QStringLiteral("claude-haiku-5-5") : model(provider);
}

QString AiService::glossEffort(const QString &provider) const
{
    return m_store->setting("ai.glossEffort." + provider, "low");
}

void AiService::setGloss(const QString &provider, const QString &model, const QString &effort)
{
    if (!info(provider)) return;
    m_store->setSetting("ai.glossModel." + provider, model.isEmpty() ? QStringLiteral("auto") : model.left(120));
    static const QRegularExpression level("^[a-z_-]{1,16}$");
    if (level.match(effort).hasMatch()) m_store->setSetting("ai.glossEffort." + provider, effort);
    emit providersChanged();
}

int AiService::gloss(const QVariantMap &spec)
{
    const int request = ++m_nextRequest;
    const auto id = provider();
    const auto fail = [this, request](const QString &error) {
        QMetaObject::invokeMethod(this, [this, request, error] { emit failed(request, error); }, Qt::QueuedConnection);
        return request;
    };
    if (!info(id)) return fail(ui("Choose an AI provider in Settings → AI."));
    if (!consented(id)) return fail(ui("Review what is sent to this provider before the first request."));
    const auto text = spec.value("text").toString().simplified().left(1500);
    if (text.isEmpty()) return fail(ui("Select a word or a passage."));
    m_running.insert(request, nullptr);
    emit busyChanged();
    const auto url = m_store->resolvedSource(spec.value("source").toUrl());
    const int page = spec.value("page").toInt();
    auto *watcher = new QFutureWatcher<QString>(this);
    connect(watcher, &QFutureWatcher<QString>::finished, this, [this, watcher, request, id, text] {
        const auto context = watcher->result();
        watcher->deleteLater();
        if (!m_running.contains(request)) return; // Stopped while reading.
        QString error;
        auto *provider = createProvider(id, &error);
        if (!provider) {
            m_running.remove(request);
            emit busyChanged();
            emit failed(request, error);
            return;
        }
        const auto language = aiLanguageName(m_store->setting("aiLanguage", "ko"));
        const auto into = language.isEmpty() ? QStringLiteral("English") : language;
        // A word or a short phrase: what it means here; anything longer: its translation.
        const bool term = text.split(' ', Qt::SkipEmptyParts).size() <= 3 && text.size() <= 48;
        AiRequest call;
        call.system = QStringLiteral("You are Gloss, a quick reading aid in a paper reader. Answer at once, briefly, "
                                     "in %1, with no headings or preamble. Keep math as LaTeX in $...$.")
                          .arg(into);
        call.text = (context.isEmpty() ? QString() : "<passage>\n" + context + "\n</passage>\n\n") + "<selection>\n"
            + text + "\n</selection>\n\n"
            + (term ? QStringLiteral("Give the selected term in %1 first, as \"**term** — translation\"; then, in one "
                                     "or two short sentences, what it means in this passage.")
                          .arg(into)
                    : QStringLiteral("Translate the selection into %1. Give only the translation, faithful and "
                                     "natural; keep equations, symbols and citation markers unchanged.")
                          .arg(into));
        call.model = glossModel(id);
        // Providers ignore an effort the model does not have.
        call.effort = glossEffort(id);
        call.maxTokens = 1500;
        m_running.insert(request, provider);
        const auto done = [this, request, provider] {
            m_running.remove(request);
            provider->deleteLater();
            emit busyChanged();
        };
        connect(
            provider, &AiProvider::delta, this, [this, request](const QString &part) { emit delta(request, part); });
        connect(
            provider, &AiProvider::finished, this, [this, request, done](const QString &answer, const QString &used) {
                done();
                emit finished(request, answer, {{"model", used}});
            });
        connect(provider, &AiProvider::failed, this, [this, request, done](const QString &message) {
            done();
            emit failed(request, message);
        });
        provider->start(call);
    });
    // The sentences around the selection, from its page: enough to tell which sense a word has.
    watcher->setFuture(QtConcurrent::run([url, page, text] {
        QPdfDocument pdf;
        if (!url.isLocalFile() || PdfAccess::load(pdf, url.toLocalFile()) != QPdfDocument::Error::None || page < 0
            || page >= pdf.pageCount())
            return QString();
        const auto all = pdf.getAllText(page).text().simplified();
        const auto at = all.indexOf(text.left(60));
        if (at < 0) return QString();
        const auto from = std::max<qsizetype>(0, at - 400);
        return all.mid(from, at + text.size() + 400 - from);
    }));
    return request;
}

QString AiService::symbolsFile(const QUrl &source) const
{
    const auto url = m_store->resolvedSource(source);
    const auto paper = url.isLocalFile() ? FileFingerprint::sha256(url.toLocalFile()) : url.toString();
    if (paper.isEmpty()) return {};
    // Per paper (its bytes, wherever the file is) and answer language.
    const auto key = QCryptographicHash::hash(
        (paper + '\n' + m_store->setting("aiLanguage", "ko")).toUtf8(), QCryptographicHash::Sha1);
    return m_store->dataDirectory() + "/ai-symbols/" + QString::fromLatin1(key.toHex()) + ".json";
}

int AiService::findSymbols(const QUrl &source)
{
    return ask({{"source", source}, {"action", "notation"}, {"scope", "paper"}, {"symbols", true}});
}

namespace {
// The symbol list in a notation answer: {"symbols": [...]}, maybe wrapped in prose or a code fence.
QVariantList parseSymbols(const QString &answer)
{
    const auto start = answer.indexOf('{'), end = answer.lastIndexOf('}');
    if (start < 0 || end <= start) return {};
    QVariantList symbols;
    for (const auto &value :
        QJsonDocument::fromJson(answer.mid(start, end - start + 1).toUtf8()).object().value("symbols").toArray()) {
        const auto entry = value.toObject();
        const auto symbol = entry.value("symbol").toString().trimmed().left(120);
        const auto meaning = entry.value("meaning").toString().simplified().left(300);
        if (symbol.isEmpty() || meaning.isEmpty()) continue;
        QStringList text;
        const auto printed = entry.value("text");
        for (const auto &form : printed.isArray() ? printed.toArray() : QJsonArray{printed})
            if (!form.toString().trimmed().isEmpty()) text << form.toString().simplified().left(40);
        const int page = entry.value("background").toBool() ? 0 : std::max(0, entry.value("page").toInt());
        symbols.append(QVariantMap{{"symbol", symbol}, {"text", text}, {"meaning", meaning}, {"page", page},
            {"quote", page ? entry.value("quote").toString().simplified().left(200) : QString()}});
        if (symbols.size() >= 120) break;
    }
    return symbols;
}
} // namespace

void AiService::finishSymbols(int request, const QVariantMap &spec, const QString &answer, const QString &provider,
    const QString &model, bool stopped)
{
    const auto symbols = parseSymbols(answer);
    if (symbols.isEmpty()) {
        emit failed(request, stopped ? QStringLiteral("Stopped.") : ui("No symbol list came back. Try again."));
        return;
    }
    const auto source = spec.value("source").toUrl();
    const auto path = symbolsFile(source);
    QFile file(path);
    if (path.isEmpty() || !QDir().mkpath(QFileInfo(path).absolutePath()) || !file.open(QIODevice::WriteOnly)
        || file.write(QJsonDocument(
               QJsonObject::fromVariantMap({{"source", source.toString()}, {"symbols", symbols}, {"provider", provider},
                   {"model", model}, {"created", QDateTime::currentDateTimeUtc().toString(Qt::ISODate)}}))
                   .toJson(QJsonDocument::Compact))
            <= 0) {
        emit failed(request, ui("Cannot keep the symbol list in the data folder."));
        return;
    }
    file.close();
    emit notationChanged(source);
    emit finished(request, {}, {{"symbols", symbols.size()}, {"provider", provider}, {"model", model}});
}

QVariantList AiService::notation(const QUrl &source)
{
    if (source.isEmpty()) return {};
    QFile file(symbolsFile(source));
    if (!file.open(QIODevice::ReadOnly)) return {};
    auto symbols = QJsonDocument::fromJson(file.readAll()).object().value("symbols").toVariant().toList();
    // How each symbol may be printed, as plain forms (math letters as plain ones, no spaces), to match
    // the word under the pointer (ReferenceFinder::wordAt).
    for (auto &value : symbols) {
        auto entry = value.toMap();
        QStringList match;
        for (const auto &form : entry.value("text").toStringList()) {
            const auto plain = form.normalized(QString::NormalizationForm_KC).remove(QRegularExpression("\\s"));
            if (!plain.isEmpty() && !match.contains(plain)) match << plain;
        }
        entry.insert("match", match);
        value = entry;
    }
    return symbols;
}

void AiService::cancel(int request)
{
    if (!m_running.contains(request)) return;
    const auto provider = m_running.value(request);
    if (provider)
        provider->cancel();
    else {
        m_running.remove(request);
        // Papers still being read for it (Read each paper in full) stop too, after it ends, so none goes on.
        for (const auto &reader : m_readers.take(request))
            if (reader) reader->cancel();
        delete m_code.take(request).data();
        emit busyChanged();
        emit failed(request, "Stopped.");
    }
}

// Items are named t1…tN (tabs) or p1…pN (papers) in the prompt: short, and no paths or URLs needed in the answer.
static QVariantList parseGroups(
    const QString &answer, const QHash<QString, QString> &ids, const QString &memberKey, const QString &idsKey)
{
    const auto start = answer.indexOf('{'), end = answer.lastIndexOf('}');
    if (start < 0 || end <= start) return {};
    const auto groups
        = QJsonDocument::fromJson(answer.mid(start, end - start + 1).toUtf8()).object().value("groups").toArray();
    QSet<QString> used;
    QVariantList result;
    for (const auto &value : groups) {
        const auto entry = value.toObject();
        const auto name = entry.value("name").toString().simplified().left(80);
        QStringList members;
        for (const auto &member : entry.value(memberKey).toArray()) {
            const auto id = ids.value(member.toString());
            // Unknown names are ignored; an item joins only the first group that claims it.
            if (!id.isEmpty() && !used.contains(id)) {
                members << id;
                used.insert(id);
            }
        }
        if (!name.isEmpty() && !members.isEmpty()) result.append(QVariantMap{{"name", name}, {idsKey, members}});
    }
    return result;
}

static QString describeItem(const QString &name, const QVariantMap &item)
{
    QStringList parts{name + ": " + item.value("title").toString().left(200)};
    if (!item.value("authors").toString().isEmpty() || !item.value("year").toString().isEmpty())
        parts << "  by " + item.value("authors").toString().left(120) + " " + item.value("year").toString();
    if (!item.value("url").toString().isEmpty()) parts << "  address: " + item.value("url").toString().left(200);
    if (!item.value("opening").toString().isEmpty()) parts << "  begins: " + item.value("opening").toString().left(400);
    return parts.join('\n');
}

int AiService::suggestGroups(const QVariantList &items, const QString &prefix, const QString &memberKey,
    const QString &idsKey, const QString &system, const QString &text, GroupReply reply)
{
    const int request = ++m_nextRequest;
    const auto id = provider();
    QString error;
    // One paper can go to its collection; tabs are grouped, so there must be two.
    auto *provider = items.size() < (prefix == "t" ? 2 : 1) ? nullptr : createProvider(id, &error);
    if (!provider) {
        if (error.isEmpty())
            error = prefix == "t" ? ui("Open at least two tabs to organize.") : ui("Choose papers to organize.");
        QMetaObject::invokeMethod(
            this, [this, request, error, reply] { emit(this->*reply)(request, {}, error); }, Qt::QueuedConnection);
        return request;
    }
    QHash<QString, QString> ids;
    QStringList lines;
    for (qsizetype i = 0; i < items.size() && i < 80; ++i) {
        const auto item = items[i].toMap();
        const auto name = prefix + QString::number(i + 1);
        ids.insert(name, item.value("id").toString());
        lines << describeItem(name, item);
    }
    AiRequest call;
    call.system = system;
    call.text = text + "\n\n" + lines.join("\n\n");
    call.model = model(id);
    call.maxTokens = 8000;
    m_running.insert(request, provider);
    emit busyChanged();
    const auto done = [this, request, provider] {
        m_running.remove(request);
        provider->deleteLater();
        emit busyChanged();
    };
    connect(provider, &AiProvider::finished, this,
        [this, request, ids, done, memberKey, idsKey, reply](const QString &answer, const QString &) {
            done();
            const auto groups = parseGroups(answer, ids, memberKey, idsKey);
            emit(this->*reply)(request, groups, groups.isEmpty() ? ui("No groups were suggested.") : QString());
        });
    connect(provider, &AiProvider::failed, this, [this, request, done, reply](const QString &message) {
        done();
        emit(this->*reply)(request, {}, message);
    });
    provider->start(call);
    return request;
}

int AiService::organizeTabs(const QVariantList &tabs)
{
    return suggestGroups(tabs, "t", "tabs", "tabIds",
        QStringLiteral(
            "You organize a researcher's open tabs into a few named groups by topic. Use short, specific group "
            "names (2-5 words) in the language of the tab titles. Leave a tab out when it fits no group. Reply "
            "with JSON only: {\"groups\": [{\"name\": \"…\", \"tabs\": [\"t1\", \"t2\"]}]}."),
        "Group these tabs:", &AiService::tabsOrganized);
}

int AiService::organizePapers(const QVariantList &papers, const QStringList &collections)
{
    QString text = "Group these papers:";
    if (!collections.isEmpty()) {
        QStringList names;
        for (const auto &name : collections.mid(0, 60)) names << "- " + name.left(80);
        text = "Collections that already exist:\n" + names.join('\n') + "\n\n" + text;
    }
    return suggestGroups(papers, "p", "papers", "paperIds",
        QStringLiteral(
            "You sort a researcher's papers into topic collections. First look at the collections that already "
            "exist: when a paper's topic fits one, use its exact name, even if you would have named it differently. "
            "Collections not named after a topic (a reading list, a to-do, a course or a project) are the "
            "researcher's own: never use them. Only when no topic fits, name a new collection, for a single paper "
            "too. Name it after the research field, broad enough for papers added later to join it: \"Generative "
            "Models\", not \"MeanFlow\"; \"Computer Vision\", not \"YOLO\". Never use the name of a method, model, "
            "dataset or paper. Names have 1-4 words, in the language of the paper titles. Each paper goes into one "
            "collection. Leave a paper out when you are not sure where it belongs. Reply with JSON only: "
            "{\"groups\": [{\"name\": \"…\", \"papers\": [\"p1\", \"p2\"]}]}."),
        text, &AiService::papersOrganized);
}

bool AiService::canSend() const
{
    const auto id = provider();
    if (!consented(id)) return false;
    const auto *about = info(id);
    if (about && QString(about->kind) == "api") return hasApiKey(id);
    if (id == "chatgpt") return m_chatgpt->signedIn();
    return id != "codex" || m_codexAccount.value("signedIn").toBool();
}

QString AiService::providerName() const
{
    const auto *about = info(provider());
    return about ? QString(about->name) : QString();
}

int AiService::rankPapers(const QVariantList &papers, const QString &interests)
{
    const int request = ++m_nextRequest;
    const auto id = provider();
    QString error;
    auto *provider = papers.isEmpty() ? nullptr : createProvider(id, &error);
    if (!provider) {
        QMetaObject::invokeMethod(
            this, [this, request, error] { emit papersRanked(request, {}, error); }, Qt::QueuedConnection);
        return request;
    }
    QHash<QString, QString> ids;
    QStringList lines;
    for (qsizetype i = 0; i < papers.size() && i < 40; ++i) {
        const auto paper = papers[i].toMap();
        const auto name = "p" + QString::number(i + 1);
        ids.insert(name, paper.value("id").toString());
        QStringList about{"Title: " + paper.value("title").toString().left(300)};
        if (!paper.value("authors").toString().isEmpty())
            about << "Authors: " + paper.value("authors").toString().left(200);
        if (!paper.value("year").toString().isEmpty()) about << "Year: " + paper.value("year").toString();
        if (!paper.value("abstract").toString().isEmpty())
            about << "Abstract: " + paper.value("abstract").toString().left(1200);
        lines << QString("<paper id=\"%1\">\n%2\n</paper>").arg(name, about.join('\n'));
    }
    const auto language = aiLanguageName(m_store->setting("aiLanguage", "ko"));
    AiRequest call;
    call.system = QStringLiteral(
        "You help a researcher decide which new papers to read. You get what they follow (topics, and titles of "
        "papers in the collections they follow) and new papers with their abstracts. For each paper, judge how "
        "relevant it is to what they follow: a score from 0 to 100 (high: directly on their topics; middle: "
        "related; low: tangential). The papers are listed by this score, so use the whole range and give two papers "
        "the same score only when they are equally relevant. Add one short sentence (at most 25 words) summing up "
        "the paper itself from its abstract: the problem, the method or the finding. Do not mention the researcher "
        "or what they follow (the order already shows the fit; they judge it themselves). Be concrete and do not "
        "repeat the title. Write the sentences in %1. Reply with JSON only, covering every paper: "
        "{\"papers\": [{\"id\": \"p1\", \"score\": <0-100>, \"why\": \"…\"}]}.")
                      .arg(language.isEmpty() ? QStringLiteral("the language of the paper titles") : language);
    call.text = "What the researcher follows:\n" + interests.left(6000) + "\n\nNew papers:\n\n" + lines.join("\n\n");
    call.model = model(id);
    call.maxTokens = 8000;
    m_running.insert(request, provider);
    emit busyChanged();
    const auto done = [this, request, provider] {
        m_running.remove(request);
        provider->deleteLater();
        emit busyChanged();
    };
    connect(provider, &AiProvider::finished, this, [this, request, ids, done](const QString &answer, const QString &) {
        done();
        QVariantList ranking;
        const auto start = answer.indexOf('{'), end = answer.lastIndexOf('}');
        if (start >= 0 && end > start) {
            const auto list = QJsonDocument::fromJson(answer.mid(start, end - start + 1).toUtf8())
                                  .object()
                                  .value("papers")
                                  .toArray();
            for (const auto &value : list) {
                const auto entry = value.toObject();
                const auto paper = ids.value(entry.value("id").toString());
                if (paper.isEmpty()) continue; // Unknown names are ignored.
                ranking.append(QVariantMap{{"id", paper}, {"score", qBound(0, entry.value("score").toInt(), 100)},
                    {"why", entry.value("why").toString().simplified().left(300)}});
            }
        }
        emit papersRanked(request, ranking, ranking.isEmpty() ? ui("The AI did not rank the papers.") : QString());
    });
    connect(provider, &AiProvider::failed, this, [this, request, done](const QString &message) {
        done();
        emit papersRanked(request, {}, message);
    });
    provider->start(call);
    return request;
}

int AiService::comparePapers(const QVariantList &papers, const QStringList &aspects)
{
    const int request = ++m_nextRequest;
    const auto id = provider();
    QString error;
    auto *provider = papers.size() < 2 ? nullptr : createProvider(id, &error);
    if (!provider) {
        if (error.isEmpty()) error = ui("Choose at least two papers to compare.");
        QMetaObject::invokeMethod(
            this, [this, request, error] { emit papersCompared(request, {}, error); }, Qt::QueuedConnection);
        return request;
    }
    QStringList parts;
    for (qsizetype i = 0; i < papers.size() && i < 8; ++i) {
        const auto paper = papers[i].toMap();
        QStringList lines{"Title: " + paper.value("title").toString().left(300)};
        if (!paper.value("authors").toString().isEmpty())
            lines << "Authors: " + paper.value("authors").toString().left(200);
        if (!paper.value("year").toString().isEmpty()) lines << "Year: " + paper.value("year").toString();
        lines << "Beginning:\n" + paper.value("opening").toString().left(5000);
        if (!paper.value("closing").toString().isEmpty())
            lines << "Conclusion:\n" + paper.value("closing").toString().left(2500);
        parts << QString("<paper n=\"%1\">\n%2\n</paper>").arg(i + 1).arg(lines.join('\n'));
    }
    QStringList columns;
    for (const auto &aspect : aspects)
        if (!aspect.trimmed().isEmpty()) columns << aspect.trimmed().left(60);
    if (columns.isEmpty()) columns = QStringList{"Problem", "Method", "Data", "Results", "Limitations"};
    const auto language = aiLanguageName(m_store->setting("aiLanguage", "ko"));
    AiRequest call;
    call.system
        = QStringLiteral(
              "You compare research papers for a researcher, using only the text given for each paper. Write a "
              "Markdown "
              "table with one row per paper, in the order given: the first column names the paper (a short title and "
              "the year), then one column per requested aspect. Keep each cell short (at most about 25 words) and "
              "exact about numbers, datasets and terms; write \"not stated\" when the given text does not say. After "
              "the "
              "table, add 3-5 bullet points on the main differences and when each paper is the better choice. Output "
              "only the table and the bullets.")
        + (language.isEmpty()
                ? QStringLiteral(" Write in the language of the papers.")
                : QStringLiteral(" Write in %1; keep technical terms in their original form.").arg(language));
    call.text = "Aspects: " + columns.join(", ") + "\n\n" + parts.join("\n\n");
    call.model = model(id);
    call.maxTokens = 16000;
    m_running.insert(request, provider);
    emit busyChanged();
    const auto done = [this, request, provider] {
        m_running.remove(request);
        provider->deleteLater();
        emit busyChanged();
    };
    connect(provider, &AiProvider::delta, this,
        [this, request](const QString &text) { emit comparisonDelta(request, text); });
    connect(provider, &AiProvider::finished, this, [this, request, done](const QString &text, const QString &) {
        done();
        emit papersCompared(
            request, text.trimmed(), text.trimmed().isEmpty() ? ui("No comparison came back.") : QString());
    });
    connect(provider, &AiProvider::failed, this, [this, request, done](const QString &message) {
        done();
        emit papersCompared(request, {}, message);
    });
    provider->start(call);
    return request;
}

void AiService::testConnection(const QString &id)
{
    QString error;
    if (!info(id)) return;
    auto *provider = createProvider(id, &error);
    if (!provider) {
        emit connectionTested(id, false, error);
        return;
    }
    connect(provider, &AiProvider::finished, this, [this, id, provider](const QString &text, const QString &used) {
        provider->deleteLater();
        emit connectionTested(id, true, ui("Connected (%1): %2").arg(used.isEmpty() ? model(id) : used, text.left(80)));
    });
    connect(provider, &AiProvider::failed, this, [this, id, provider](const QString &message) {
        provider->deleteLater();
        emit connectionTested(id, false, message);
    });
    AiRequest call;
    call.system = "Reply with the single word: ok";
    call.text = "Connection test.";
    call.model = model(id);
    // A small limit would go to thinking before the answer.
    call.maxTokens = 512;
    provider->start(call);
}

void AiService::refreshCodexAccount()
{
    m_codex->call("account/read", {}, [this](const QJsonValue &result, const QString &error) {
        const auto account = result.toObject().value("account").toObject();
        QVariantMap next{{"available", error.isEmpty() || !error.contains("Codex")}, {"error", error},
            {"signedIn", account.value("type").toString() == "chatgpt" || account.value("type").toString() == "apiKey"},
            {"email", account.value("email").toString()}, {"plan", account.value("planType").toString()}};
        if (!error.isEmpty()) next.insert("available", false);
        emit codexAccountChanged(next);
        // Only a real change updates the provider list: listeners that re-read the account
        // when providers change must not loop.
        if (next == m_codexAccount) return;
        m_codexAccount = next;
        emit providersChanged();
    });
}

void AiService::codexSignIn()
{
    m_codex->call("account/login/start", {{"type", "chatgpt"}}, [this](const QJsonValue &result, const QString &error) {
        if (!error.isEmpty()) {
            m_store->notify(error);
            return;
        }
        // The browser completes OpenAI's own sign-in page; Owelk never sees the password.
        const QUrl url(result.toObject().value("authUrl").toString());
        if (url.scheme() == "https")
            QDesktopServices::openUrl(url);
        else
            m_store->notify(ui("Codex did not return a sign-in address."));
    });
}

void AiService::codexSignOut()
{
    m_codex->call("account/logout", {}, [this](const QJsonValue &, const QString &) { refreshCodexAccount(); });
}

QVariantMap AiService::chatGptAccount() const
{
    return m_chatgpt->state();
}

void AiService::chatGptSignIn()
{
    m_chatgpt->signIn();
}

void AiService::chatGptSignOut()
{
    m_chatgpt->signOut();
}

void AiService::listModels(const QString &provider)
{
    if (provider == "claude") {
        // Anthropic's current models; the first is the default. Haiku has no effort levels, and only
        // Opus offers fast mode.
        const QStringList levels{"low", "medium", "high", "xhigh", "max"};
        emit modelsLoaded(provider,
            {QVariantMap{{"id", "claude-opus-5-5"}, {"name", "Claude Opus 5.5"}, {"efforts", levels},
                 {"defaultEffort", "medium"}, {"fast", true}},
                QVariantMap{{"id", "claude-sonnet-5-5"}, {"name", "Claude Sonnet 5.5"}, {"efforts", levels},
                    {"defaultEffort", "medium"}, {"fast", false}},
                QVariantMap{{"id", "claude-haiku-5-5"}, {"name", "Claude Haiku 5.5"}, {"efforts", QStringList()}},
                QVariantMap{{"id", "claude-fable-5-1"}, {"name", "Claude Fable 5.1"}, {"efforts", levels},
                    {"defaultEffort", "medium"}, {"fast", false}}});
        return;
    }
    if (provider == "codex") {
        m_codex->call("model/list", {}, [this, provider](const QJsonValue &result, const QString &) {
            QVariantList models;
            for (const auto &value : result.toObject().value("data").toArray()) {
                const auto entry = value.toObject();
                if (entry.value("hidden").toBool()) continue;
                QStringList efforts;
                for (const auto &option : entry.value("supportedReasoningEfforts").toArray())
                    efforts << option.toObject().value("reasoningEffort").toString();
                bool fast = false;
                for (const auto &tier : entry.value("serviceTiers").toArray())
                    fast = fast || tier.toObject().value("id").toString() == "priority";
                models.append(QVariantMap{{"id", entry.value("model").toString(entry.value("id").toString())},
                    {"name", entry.value("displayName").toString(entry.value("model").toString())},
                    {"isDefault", entry.value("isDefault").toBool()}, {"efforts", efforts},
                    {"defaultEffort", entry.value("defaultReasoningEffort").toString()}, {"fast", fast}});
            }
            emit modelsLoaded(provider, models);
        });
        return;
    }
    if (provider == "chatgpt") {
        m_chatgpt->withAccessToken(this, [this, provider](const QString &token, const QString &) {
            if (token.isEmpty()) {
                emit modelsLoaded(provider, {});
                return;
            }
            QNetworkRequest request(baseUrl(provider).resolved(QUrl("v1/models")));
            request.setRawHeader("Authorization", "Bearer " + token.toUtf8());
            request.setTransferTimeout(10000);
            auto *reply = m_network->get(request);
            connect(reply, &QNetworkReply::finished, this, [this, reply, provider] {
                reply->deleteLater();
                // The account's own catalog in the service's order, only the models meant to be shown; no faster
                // tier on the plan.
                QVariantList models;
                for (const auto &value : QJsonDocument::fromJson(reply->readAll()).object().value("models").toArray()) {
                    const auto entry = value.toObject();
                    const auto id = entry.value("slug").toString();
                    if (id.isEmpty() || entry.value("visibility").toString() != "list") continue;
                    const bool reasoning = openAiReasons(id);
                    models.append(QVariantMap{{"id", id}, {"name", entry.value("display_name").toString(id)},
                        {"isDefault", models.isEmpty()},
                        {"efforts", reasoning ? QStringList{"low", "medium", "high"} : QStringList()},
                        {"defaultEffort", reasoning ? "medium" : ""}, {"fast", false}});
                }
                emit modelsLoaded(provider, models);
                // The first is the model until the reader picks another the account has.
                const auto chosen = model(provider);
                if (!models.isEmpty() && std::none_of(models.cbegin(), models.cend(), [&](const QVariant &m) {
                        return m.toMap().value("id").toString() == chosen;
                    }))
                    setModel(provider, models.first().toMap().value("id").toString());
            });
        });
        return;
    }
    if (provider != "openai" && provider != "ollama") return;
    QNetworkRequest request(provider == "ollama" ? baseUrl(provider).resolved(QUrl("api/tags"))
                                                 : baseUrl(provider).resolved(QUrl("v1/models")));
    if (provider == "openai") {
        const auto key = Keychain::read(keyAccount(provider), m_store->dataDirectory());
        if (key.isEmpty()) {
            emit modelsLoaded(provider, {});
            return;
        }
        request.setRawHeader("Authorization", "Bearer " + key.toUtf8());
    }
    request.setTransferTimeout(10000);
    auto *reply = m_network->get(request);
    connect(reply, &QNetworkReply::finished, this, [this, reply, provider] {
        reply->deleteLater();
        const auto json = QJsonDocument::fromJson(reply->readAll()).object();
        QVariantList models;
        // Chat models only; embeddings, audio, image and moderation models cannot answer here.
        static const QRegularExpression other(
            "embed|whisper|tts|audio|dall-e|image|moderation|realtime|transcribe|search");
        for (const auto &value : json.value(provider == "ollama" ? "models" : "data").toArray()) {
            const auto id = value.toObject().value(provider == "ollama" ? "name" : "id").toString();
            if (id.isEmpty()
                || (provider == "openai" && (id.contains(other) || !(id.startsWith("gpt") || id.startsWith('o')))))
                continue;
            // OpenAI reasoning models take reasoning.effort; every model can use the priority tier.
            const bool reasoning
                = provider == "openai" && (id.startsWith("gpt-5") || id.startsWith("gpt-6") || id.startsWith('o'));
            models.append(QVariantMap{{"id", id}, {"name", id},
                {"efforts", reasoning ? QStringList{"low", "medium", "high"} : QStringList()},
                {"defaultEffort", reasoning ? "medium" : ""}, {"fast", provider == "openai"}});
        }
        std::sort(models.begin(), models.end(), [](const QVariant &a, const QVariant &b) {
            return a.toMap().value("id").toString() > b.toMap().value("id").toString();
        });
        emit modelsLoaded(provider, models);
    });
}

// --- Attached images ----------------------------------------------------------------------------

QUrl AiService::attachmentHere(const QUrl &file) const
{
    const auto path = file.isLocalFile() ? file.toLocalFile() : file.toString();
    if (path.isEmpty() || QFileInfo(path).isFile()) return file;
    const auto name = QFileInfo(path).fileName();
    const auto here = attachmentDirectory() + "/" + name;
    // A plain name only (it came from another computer).
    if (name.isEmpty() || name.startsWith('.') || name.contains('/') || name.contains('\\')) return file;
    return QFileInfo(here).isFile() ? QUrl::fromLocalFile(here) : file;
}

// Pictures attached to chats stay while a chat refers to them. The rest (removed before sending, the copies of
// large ones, those of chats deleted for good) go once they are a day old, so one about to be sent stays.
void AiService::sweepAttachments()
{
    const auto directory = m_store->dataDirectory() + "/ai-attachments";
    if (m_store->unattended() || !QFileInfo(directory).isDir()) return;
    // Plain values only: it may still run while Owelk quits.
    (void)QtConcurrent::run([directory, database = m_store->dataDirectory() + "/owelk.sqlite3"] {
        WorkerConnection db(database, true);
        if (!db.db.isOpen()) return;
        const auto cutoff = QDateTime::currentDateTime().addDays(-1);
        for (const auto &file : QDir(directory).entryInfoList(QDir::Files)) {
            if (file.lastModified() > cutoff) continue;
            QSqlQuery used(db.db);
            used.prepare("SELECT 1 FROM ai_messages WHERE instr(context_json,?)>0 LIMIT 1");
            used.addBindValue(file.fileName());
            if (!used.exec()) return; // Cannot tell: everything stays.
            if (!used.next()) QFile::remove(file.absoluteFilePath());
        }
    });
}

QString AiService::attachmentDirectory() const
{
    const auto directory = m_store->dataDirectory() + "/ai-attachments";
    QDir().mkpath(directory);
    return directory;
}

bool AiService::clipboardHasImage() const
{
    const auto *data = QGuiApplication::clipboard()->mimeData();
    return data && data->hasImage();
}

QString AiService::saveRegionImage(const QUrl &source, int page, const QRectF &region)
{
    const auto url = m_store->resolvedSource(source);
    QPdfDocument pdf;
    if (!url.isLocalFile() || PdfAccess::load(pdf, url.toLocalFile()) != QPdfDocument::Error::None) return {};
    // About 1600 pixels across the region: the size the providers read best.
    const auto image = PdfAccess::renderRegion(pdf, page, region);
    const auto path = attachmentDirectory() + "/figure-p" + QString::number(page + 1) + "-"
        + QUuid::createUuid().toString(QUuid::WithoutBraces).left(8) + ".png";
    return !image.isNull() && image.save(path, "PNG") ? QUrl::fromLocalFile(path).toString() : QString();
}

QString AiService::saveViewImage(const QImage &image, const QRectF &region)
{
    const auto area = region.intersected(QRectF(0, 0, 1, 1));
    if (image.isNull() || area.isEmpty()) return {};
    const auto part = image.copy(QRect(qRound(area.x() * image.width()), qRound(area.y() * image.height()),
        qRound(area.width() * image.width()), qRound(area.height() * image.height())));
    const auto path = attachmentDirectory() + "/" + QUuid::createUuid().toString(QUuid::WithoutBraces) + ".png";
    return !part.isNull() && part.save(path, "PNG") ? QUrl::fromLocalFile(path).toString() : QString();
}

QString AiService::saveClipboardImage()
{
    if (!clipboardHasImage()) return {};
    return saveViewImage(QGuiApplication::clipboard()->image(), QRectF(0, 0, 1, 1));
}
