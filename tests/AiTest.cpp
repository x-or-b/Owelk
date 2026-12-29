#include "AiContext.h"
#include <QSqlDatabase>
#include <QSqlQuery>
#include "FileFingerprint.h"
#include "LibrarySync.h"
#include "AiProviders.h"
#include "AiService.h"
#include "CodeRepository.h"
#include "ForYou.h"
#include "PaperIntake.h"
#include "PaperIndex.h"
#include "Keychain.h"
#include "PdfFixture.h"
#include "ResearchStore.h"

#include <QClipboard>
#include <QCryptographicHash>
#include <QDesktopServices>
#include <QGuiApplication>
#include <QImage>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QProcess>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTemporaryDir>
#include <QUrlQuery>
#include <QUuid>
#include <QtTest>

// Takes the addresses Owelk would open in the browser (QDesktopServices::setUrlHandler).
class BrowserCatcher : public QObject {
    Q_OBJECT
public:
    QList<QUrl> urls;
public slots:
    void open(const QUrl &url) { urls.append(url); }
};

namespace {
// A local HTTP server that records each request and answers with a canned (streamed) body.
class MockServer : public QObject {
public:
    struct Seen {
        QString requestLine;
        QHash<QString, QString> headers;
        QJsonObject body;
        // The body as sent (forms are not JSON).
        QByteArray raw;
    };
    QList<Seen> seen;
    int status = 200;
    QByteArray contentType = "text/event-stream";
    QList<QByteArray> chunks;
    // Send the chunks and leave the stream open (an answer still coming).
    bool keepOpen = false;
    // One-off replies for the next requests ({status, content type, body}), before the usual ones.
    struct Reply {
        int status;
        QByteArray type, body;
    };
    QList<Reply> replies;
    // Replies by path, whatever order the requests come in (status 0: the usual reply).
    std::function<Reply(const QString &path)> route;
    explicit MockServer(QObject *parent = nullptr) : QObject(parent)
    {
        server.listen(QHostAddress::LocalHost);
        connect(&server, &QTcpServer::newConnection, this, [this] {
            auto *socket = server.nextPendingConnection();
            auto buffer = std::make_shared<QByteArray>();
            connect(socket, &QTcpSocket::readyRead, socket, [this, socket, buffer] {
                *buffer += socket->readAll();
                const auto end = buffer->indexOf("\r\n\r\n");
                if (end < 0) return;
                const auto head = QString::fromUtf8(buffer->left(end));
                int length = 0;
                Seen request;
                const auto lines = head.split("\r\n");
                request.requestLine = lines.value(0);
                for (const auto &line : lines.mid(1)) {
                    const auto colon = line.indexOf(':');
                    request.headers.insert(line.left(colon).trimmed().toLower(), line.mid(colon + 1).trimmed());
                }
                length = request.headers.value("content-length").toInt();
                if (buffer->size() < end + 4 + length) return;
                request.raw = buffer->mid(end + 4, length);
                request.body = QJsonDocument::fromJson(request.raw).object();
                seen.append(request);
                QByteArray body;
                for (const auto &chunk : chunks) body += chunk;
                const auto routed = route ? route(request.requestLine.section(' ', 1, 1)) : Reply{0, {}, {}};
                if (routed.status || !replies.isEmpty()) {
                    const auto reply = routed.status ? routed : replies.takeFirst();
                    socket->write("HTTP/1.1 " + QByteArray::number(reply.status) + " X\r\nContent-Type: " + reply.type
                        + "\r\nConnection: close\r\nContent-Length: " + QByteArray::number(reply.body.size())
                        + "\r\n\r\n" + reply.body);
                    socket->disconnectFromHost();
                    return;
                }
                if (keepOpen) {
                    socket->write("HTTP/1.1 200 X\r\nContent-Type: " + contentType + "\r\n\r\n" + body);
                    return;
                }
                socket->write("HTTP/1.1 " + QByteArray::number(status) + " X\r\nContent-Type: " + contentType
                    + "\r\nConnection: close\r\nContent-Length: " + QByteArray::number(body.size()) + "\r\n\r\n"
                    + body);
                socket->disconnectFromHost();
            });
        });
    }
    QUrl base() const { return QUrl(QStringLiteral("http://127.0.0.1:%1/").arg(server.serverPort())); }
    static QByteArray sse(const QByteArray &event, const QJsonObject &data)
    {
        return "event: " + event + "\ndata: " + QJsonDocument(data).toJson(QJsonDocument::Compact) + "\n\n";
    }

private:
    QTcpServer server;
};

// Stand-ins for arXiv's API and its PDFs, and an AI answering with the given groups, in one MockServer.
struct FakeArxiv {
    struct Paper {
        QString title, abstract;
        QByteArray pdf;
    };
    QTemporaryDir directory;
    MockServer server;
    QHash<QString, Paper> papers;
    // The status arXiv's API or its PDFs answer with, when not 200.
    int api = 200, pdf = 200;
    FakeArxiv()
    {
        server.route = [this](const QString &path) -> MockServer::Reply {
            if (path.startsWith("/api/query")) {
                if (api != 200) return {api, "text/plain", "busy"};
                QString atom = "<?xml version=\"1.0\"?><feed xmlns=\"http://www.w3.org/2005/Atom\">";
                for (const auto &id : QUrlQuery(QUrl(path)).queryItemValue("id_list").split(','))
                    if (papers.contains(id))
                        atom
                            += QStringLiteral("<entry><id>http://arxiv.org/abs/%1v2</id><published>2025-05-19T10:00:00Z"
                                              "</published><title>%2</title><summary>%3</summary><author><name>Ada "
                                              "Lovelace</name></author></entry>")
                                   .arg(id, papers[id].title, papers[id].abstract);
                return {200, "application/atom+xml", (atom + "</feed>").toUtf8()};
            }
            if (path.startsWith("/pdf/")) {
                const auto id = path.mid(5);
                if (pdf != 200) return {pdf, "text/plain", "busy"};
                return papers.contains(id) ? MockServer::Reply{200, "application/pdf", papers[id].pdf}
                                           : MockServer::Reply{404, "text/html", "no such paper"};
            }
            return {0, {}, {}};
        };
    }
    void addPaper(const QString &id, const QString &title, const QString &abstract = "We propose a method.")
    {
        const auto path = directory.filePath(QString(id).replace('/', '-') + "-served.pdf");
        writeFixture(path, title, 2);
        QFile file(path);
        if (file.open(QIODevice::ReadOnly)) papers.insert(id, {title, abstract, file.readAll()});
    }
    void answer(const QString &json)
    {
        server.chunks
            = {MockServer::sse("content_block_delta",
                   {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", json}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
    }
    void configure(ResearchStore &store)
    {
        const auto base = server.base().toString();
        store.setSetting("forYou.arxivBaseUrl", base + "api");
        store.setSetting("forYou.arxivPdfUrl", base + "pdf/");
        store.setSetting("forYou.delayMs", "1");
        store.setSetting("ai.baseUrl.claude", base);
        store.setSetting("ai.provider", "claude");
    }
    // The paths asked for, in order ("/v1/messages": the AI).
    QStringList asked() const
    {
        QStringList paths;
        for (const auto &seen : server.seen) paths << seen.requestLine.section(' ', 1, 1).section('?', 0, 0);
        return paths;
    }
};
QVariantList take(PaperIntake &intake, const QStringList &references)
{
    QVariantList results;
    bool done = false;
    intake.add(references, [&](const QVariantList &added) {
        results = added;
        done = true;
    });
    return QTest::qWaitFor([&] { return done; }, 20000) ? results : QVariantList();
}

struct Outcome {
    QString text, error, thinking;
    QStringList deltas, statuses;
};
Outcome run(AiProvider *provider, const AiRequest &request)
{
    Outcome outcome;
    QObject::connect(provider, &AiProvider::delta, [&](const QString &text) { outcome.deltas << text; });
    QObject::connect(provider, &AiProvider::thinkingDelta, [&](const QString &text) { outcome.thinking += text; });
    QObject::connect(provider, &AiProvider::status, [&](const QString &text) { outcome.statuses << text; });
    QSignalSpy finished(provider, &AiProvider::finished), failed(provider, &AiProvider::failed);
    provider->start(request);
    if (!QTest::qWaitFor([&] { return finished.size() + failed.size() > 0; }, 10000)) outcome.error = "timeout";
    if (!finished.isEmpty()) outcome.text = finished[0][0].toString();
    if (!failed.isEmpty()) outcome.error = failed[0][0].toString();
    return outcome;
}
}

class AiTest : public QObject {
    Q_OBJECT
private slots:
    void initTestCase()
    {
        // Keychain items written by tests never mix with the app's.
        qputenv("OWELK_KEYCHAIN_SERVICE",
            ("org.owelk.tests." + QUuid::createUuid().toString(QUuid::WithoutBraces)).toUtf8());
    }
    void promptCarriesTaskLanguageAndBudget()
    {
        AiMaterials materials;
        materials.title = "Occlusion Paper";
        materials.selection = "The FAV gate filters views.";
        materials.pageText = QString(5000, 'x');
        materials.pageNumber = 3;
        auto prompt = buildAiPrompt("translate", "ko", {}, materials, 1000);
        QVERIFY(prompt.system.contains("Korean"));
        QVERIFY(prompt.text.contains("<selection>\nThe FAV gate filters views.\n</selection>"));
        QVERIFY(prompt.text.contains("Translate the selected passage into Korean"));
        QVERIFY(prompt.text.contains("[…truncated]"));
        QVERIFY(prompt.truncated);
        QVERIFY(prompt.text.size() < 2000);
        prompt = buildAiPrompt("ask", "source", "왜 이 방법이 필요한가?", materials);
        QVERIFY(prompt.system.contains("language of the reader"));
        QVERIFY(prompt.text.endsWith("왜 이 방법이 필요한가?"));
        QVERIFY(!prompt.truncated);
        // A typed question keeps its own language even with a preferred one; actions use the preference.
        prompt = buildAiPrompt("ask", "ja", "What does this show?", materials);
        QVERIFY(prompt.system.contains("language of the reader's request"));
        QVERIFY(!prompt.system.contains("Japanese"));
        prompt = buildAiPrompt("translate", "ja", {}, materials);
        QVERIFY(prompt.system.contains("Answer in Japanese"));
        // "Same as the paper" still needs a translation target.
        prompt = buildAiPrompt("translate", "source", {}, materials);
        QVERIFY(prompt.text.contains("into English"));
        QVERIFY(!prompt.system.contains("note_update"));
        // Attached notes go with their id and title, and questions may get a whole note back to apply.
        materials.notes = {"Old body"};
        materials.noteIds = {"n1"};
        materials.noteTitles = {"A \"quoted\" title"};
        prompt = buildAiPrompt("ask", "ko", "Rewrite it", materials);
        QVERIFY(prompt.text.contains("<note id=\"n1\" title=\"A &quot;quoted&quot; title\">\nOld body\n</note>"));
        QVERIFY(prompt.system.contains("<note_update id=\"ID\""));
        QVERIFY(prompt.system.contains("<note_new title="));
        // Marks for the paper are offered only in a chat about one paper; a reading guide asks for them.
        QVERIFY(!prompt.system.contains("<marks>"));
        materials.marks = true;
        prompt = buildAiPrompt("ask", "ko", "Highlight the key sentences", materials);
        QVERIFY(prompt.system.contains(
            "<marks>\n<mark page=\"N\" kind=\"highlight\" type=\"claim\" quote=\"exact words\">"));
        QVERIFY(prompt.system.contains("region (outlines a whole figure or table"));
        // Detailed unless the reader chose Concise.
        QVERIFY(prompt.system.contains("about one mark per page"));
        materials.guideMode = "concise";
        QVERIFY(
            buildAiPrompt("ask", "ko", "Mark it", materials).system.contains("about one mark for every three pages"));
        materials.guideMode.clear();
        QVERIFY(prompt.system.contains("for a reading guide: one short new note"));
        prompt = buildAiPrompt("guide", "ko", {}, materials);
        QVERIFY(prompt.text.contains("Make a reading guide for this paper"));
        QVERIFY(prompt.system.contains("Answer in Korean"));
        QVERIFY(!buildAiPrompt("translate", "ko", {}, materials).system.contains("<marks>"));
    }
    void keychainRoundTrip()
    {
        QTemporaryDir directory;
        QVERIFY(Keychain::write("claude-api-key", "sk-test-123456", directory.path()));
        QCOMPARE(Keychain::read("claude-api-key", directory.path()), QString("sk-test-123456"));
        QVERIFY(Keychain::write("claude-api-key", "sk-test-replaced", directory.path()));
        QCOMPARE(Keychain::read("claude-api-key", directory.path()), QString("sk-test-replaced"));
        QVERIFY(Keychain::remove("claude-api-key", directory.path()));
        QVERIFY(Keychain::read("claude-api-key", directory.path()).isEmpty());
    }
    void claudeStreamsTextAndHandlesRefusalAndErrors()
    {
        MockServer server;
        server.chunks = {MockServer::sse("message_start",
                             {{"type", "message_start"}, {"message", QJsonObject{{"model", "claude-opus-5-5"}}}}),
            MockServer::sse("content_block_start", {{"type", "content_block_start"}, {"index", 0}}),
            MockServer::sse("ping", {{"type", "ping"}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"},
                    {"delta", QJsonObject{{"type", "thinking_delta"}, {"thinking", ""}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Hello "}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", "reader"}}}}),
            MockServer::sse(
                "message_delta", {{"type", "message_delta"}, {"delta", QJsonObject{{"stop_reason", "end_turn"}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        QNetworkAccessManager network;
        AiRequest request;
        request.system = "system text";
        request.text = "question";
        request.model = "claude-opus-5-5";
        request.images = {{QByteArray("png-bytes"), "image/png", {}}};
        auto outcome = run(new AnthropicProvider(&network, server.base(), "sk-ant-test", this), request);
        QCOMPARE(outcome.error, QString());
        QCOMPARE(outcome.text, QString("Hello reader"));
        QCOMPARE(outcome.deltas, QStringList({"Hello ", "reader"}));
        const auto &seen = server.seen[0];
        QVERIFY(seen.requestLine.startsWith("POST /v1/messages"));
        QCOMPARE(seen.headers.value("x-api-key"), QString("sk-ant-test"));
        QCOMPARE(seen.headers.value("anthropic-version"), QString("2023-06-01"));
        QCOMPARE(seen.headers.value("anthropic-beta"), QString("server-side-fallback-2026-07-01"));
        QCOMPARE(seen.body["model"].toString(), QString("claude-opus-5-5"));
        QCOMPARE(seen.body["fallbacks"].toString(), QString("default"));
        QVERIFY(seen.body["stream"].toBool());
        QCOMPARE(seen.body["system"].toString(), QString("system text"));
        QCOMPARE(seen.body["output_config"].toObject()["effort"].toString(), QString("medium"));
        QCOMPARE(seen.body["cache_control"].toObject()["type"].toString(), QString("ephemeral"));
        QVERIFY(!seen.body.contains("thinking")); // Opus 5.5 thinks adaptively; it cannot be configured off.
        const auto content = seen.body["messages"].toArray()[0].toObject()["content"].toArray();
        QCOMPARE(content[0].toObject()["type"].toString(), QString("image"));
        QCOMPARE(
            content[0].toObject()["source"].toObject()["data"].toString(), QString(QByteArray("png-bytes").toBase64()));
        QCOMPARE(content[1].toObject()["text"].toString(), QString("question"));
        // The reader's effort and fast mode reach the request; fast mode is Opus-only.
        request.effort = "xhigh";
        request.fast = true;
        run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QCOMPARE(server.seen.last().body["output_config"].toObject()["effort"].toString(), QString("xhigh"));
        QCOMPARE(server.seen.last().body["speed"].toString(), QString("fast"));
        QCOMPARE(server.seen.last().headers.value("anthropic-beta"),
            QString("server-side-fallback-2026-07-01,fast-mode-2026-02-01"));
        request.model = "claude-sonnet-5-5";
        run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QVERIFY(!server.seen.last().body.contains("speed"));
        QCOMPARE(server.seen.last().headers.value("anthropic-beta"), QString("server-side-fallback-2026-07-01"));
        request.model = "claude-haiku-4-5";
        run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QVERIFY(!server.seen.last().body.contains("output_config")); // Haiku 4.5 has no effort levels.
        QVERIFY(!server.seen.last().headers.contains("anthropic-beta"));
        request.model = "claude-opus-5-5";
        request.effort.clear();
        request.fast = false;
        // Asked for, the reasoning summary streams apart from the answer, a paragraph per thinking block.
        server.chunks = {MockServer::sse("content_block_start",
                             {{"type", "content_block_start"}, {"content_block", QJsonObject{{"type", "thinking"}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"},
                    {"delta", QJsonObject{{"type", "thinking_delta"}, {"thinking", "Checking the setup."}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"},
                    {"delta", QJsonObject{{"type", "signature_delta"}, {"signature", "x"}}}}),
            MockServer::sse("content_block_start",
                {{"type", "content_block_start"}, {"content_block", QJsonObject{{"type", "thinking"}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"},
                    {"delta", QJsonObject{{"type", "thinking_delta"}, {"thinking", "Then the data."}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Answer."}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        request.thinkingSummary = true;
        outcome = run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QCOMPARE(outcome.text, QString("Answer."));
        QCOMPARE(outcome.thinking, QString("Checking the setup.\n\nThen the data."));
        QCOMPARE(server.seen.last().body["thinking"].toObject(),
            QJsonObject({{"type", "adaptive"}, {"display", "summarized"}}));
        request.model = "claude-haiku-4-5"; // No adaptive thinking there: nothing is asked.
        run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QVERIFY(!server.seen.last().body.contains("thinking"));
        request.model = "claude-opus-5-5";
        request.thinkingSummary = false;
        // An answer that hit the output limit is kept and marked as cut off.
        server.chunks
            = {MockServer::sse("content_block_delta",
                   {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Long"}}}}),
                MockServer::sse("message_delta",
                    {{"type", "message_delta"}, {"delta", QJsonObject{{"stop_reason", "max_tokens"}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        auto *limited = new AnthropicProvider(&network, server.base(), "k", this);
        QCOMPARE(run(limited, request).text, QString("Long"));
        QVERIFY(limited->cutOff());
        QCOMPARE(server.seen.last().body["max_tokens"].toInt(), 64000);
        // A refusal discards partial text.
        server.chunks = {
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", "partial"}}}}),
            MockServer::sse(
                "message_delta", {{"type", "message_delta"}, {"delta", QJsonObject{{"stop_reason", "refusal"}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        outcome = run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QVERIFY(outcome.error.contains("declined"));
        QVERIFY(outcome.text.isEmpty());
        // A mid-stream error event and an HTTP error both surface as messages.
        server.chunks = {MockServer::sse("error",
            {{"type", "error"}, {"error", QJsonObject{{"type", "overloaded_error"}, {"message", "Overloaded"}}}})};
        QVERIFY(run(new AnthropicProvider(&network, server.base(), "k", this), request).error.contains("Overloaded"));
        server.status = 401;
        server.contentType = "application/json";
        server.chunks = {R"({"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}})"};
        QVERIFY(run(new AnthropicProvider(&network, server.base(), "k", this), request).error.contains("API key"));
    }
    void webSearchGoesWithTheQuestion()
    {
        AiMaterials materials;
        QVERIFY(!buildAiPrompt("ask", "en", "q", materials).system.contains("search the web"));
        materials.webSearch = true;
        QVERIFY(buildAiPrompt("ask", "en", "q", materials).system.contains("You can search the web"));
        MockServer server;
        QNetworkAccessManager network;
        AiRequest request;
        request.text = "What came after this paper?";
        request.model = "claude-opus-5-5";
        // Claude: its search tool, the words searched shown as they are known, cited pages listed after the answer.
        const QJsonObject citation{
            {"type", "web_search_result_location"}, {"url", "https://example.org/a"}, {"title", "A [survey]"}};
        server.chunks = {
            MockServer::sse("content_block_start",
                {{"type", "content_block_start"}, {"index", 0},
                    {"content_block", QJsonObject{{"type", "server_tool_use"}, {"id", "s1"}, {"name", "web_search"}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"}, {"index", 0},
                    {"delta", QJsonObject{{"type", "input_json_delta"}, {"partial_json", R"({"query": "SLAM )"}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"}, {"index", 0},
                    {"delta", QJsonObject{{"type", "input_json_delta"}, {"partial_json", R"(2026"})"}}}}),
            MockServer::sse("content_block_stop", {{"type", "content_block_stop"}, {"index", 0}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"}, {"index", 2},
                    {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Newer work exists."}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"}, {"index", 2},
                    {"delta", QJsonObject{{"type", "citations_delta"}, {"citation", citation}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        request.webSearch = true;
        auto outcome = run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QCOMPARE(outcome.error, QString());
        QCOMPARE(outcome.text, QString("Newer work exists.\n\nSources:\n- [A (survey)](https://example.org/a)"));
        QCOMPARE(outcome.statuses, QStringList({"Searching the web…", "Searching the web: SLAM 2026"}));
        const auto tool = server.seen.last().body["tools"].toArray()[0].toObject();
        QCOMPARE(tool["type"].toString(), QString("web_search_20260209"));
        QCOMPARE(tool["max_uses"].toInt(), 5);
        request.model = "claude-haiku-4-5";
        run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QCOMPARE(server.seen.last().body["tools"].toArray()[0].toObject()["type"].toString(),
            QString("web_search_20250305"));
        request.webSearch = false;
        run(new AnthropicProvider(&network, server.base(), "k", this), request);
        QVERIFY(!server.seen.last().body.contains("tools"));
        // OpenAI: its search tool; a page the answer already links is not listed again.
        server.chunks = {MockServer::sse("response.output_item.added",
                             {{"type", "response.output_item.added"},
                                 {"item", QJsonObject{{"type", "web_search_call"}, {"id", "ws1"}}}}),
            MockServer::sse("response.output_item.done",
                {{"type", "response.output_item.done"},
                    {"item",
                        QJsonObject{{"type", "web_search_call"}, {"id", "ws1"},
                            {"action", QJsonObject{{"type", "search"}, {"query", "SLAM 2026"}}}}}}),
            MockServer::sse("response.output_text.delta",
                {{"type", "response.output_text.delta"}, {"delta", "See [B](https://example.org/b)."}}),
            MockServer::sse("response.output_text.annotation.added",
                {{"type", "response.output_text.annotation.added"},
                    {"annotation",
                        QJsonObject{{"type", "url_citation"}, {"url", "https://example.org/b"}, {"title", "B"}}}}),
            MockServer::sse(
                "response.completed", {{"type", "response.completed"}, {"response", QJsonObject{{"model", "gpt-5"}}}})};
        request.model = "gpt-5";
        request.webSearch = true;
        outcome = run(new OpenAiProvider(&network, server.base(), "k", this), request);
        QCOMPARE(outcome.text, QString("See [B](https://example.org/b)."));
        QCOMPARE(outcome.statuses, QStringList({"Searching the web…", "Searching the web: SLAM 2026"}));
        QCOMPARE(server.seen.last().body["tools"].toArray()[0].toObject()["type"].toString(), QString("web_search"));
        QCOMPARE(server.seen.last().body["max_tool_calls"].toInt(), 5);
    }
    void openAiAndOllamaStream()
    {
        MockServer server;
        server.chunks = {MockServer::sse("response.created", {{"type", "response.created"}}),
            MockServer::sse("response.output_text.delta", {{"type", "response.output_text.delta"}, {"delta", "Open"}}),
            MockServer::sse("response.output_text.delta", {{"type", "response.output_text.delta"}, {"delta", "AI"}}),
            MockServer::sse(
                "response.completed", {{"type", "response.completed"}, {"response", QJsonObject{{"model", "gpt-5"}}}})};
        QNetworkAccessManager network;
        AiRequest request;
        request.system = "sys";
        request.text = "q";
        request.model = "gpt-5";
        request.images = {{QByteArray("img"), "image/png", {}}};
        auto outcome = run(new OpenAiProvider(&network, server.base(), "sk-openai", this), request);
        QCOMPARE(outcome.text, QString("OpenAI"));
        QVERIFY(server.seen[0].requestLine.startsWith("POST /v1/responses"));
        QCOMPARE(server.seen[0].headers.value("authorization"), QString("Bearer sk-openai"));
        QCOMPARE(server.seen[0].body["instructions"].toString(), QString("sys"));
        const auto content = server.seen[0].body["input"].toArray()[0].toObject()["content"].toArray();
        QCOMPARE(content[1].toObject()["image_url"].toString(),
            QString("data:image/png;base64,") + QByteArray("img").toBase64());
        QVERIFY(!server.seen[0].body.contains("reasoning"));
        // Reasoning models give a summary when asked; each part is a paragraph.
        server.chunks = {MockServer::sse("response.reasoning_summary_part.added",
                             {{"type", "response.reasoning_summary_part.added"}}),
            MockServer::sse("response.reasoning_summary_text.delta",
                {{"type", "response.reasoning_summary_text.delta"}, {"delta", "**Reading the table**"}}),
            MockServer::sse(
                "response.reasoning_summary_part.added", {{"type", "response.reasoning_summary_part.added"}}),
            MockServer::sse("response.reasoning_summary_text.delta",
                {{"type", "response.reasoning_summary_text.delta"}, {"delta", "Comparing rows."}}),
            MockServer::sse("response.output_text.delta", {{"type", "response.output_text.delta"}, {"delta", "Done"}}),
            MockServer::sse(
                "response.completed", {{"type", "response.completed"}, {"response", QJsonObject{{"model", "gpt-5"}}}})};
        request.thinkingSummary = true;
        outcome = run(new OpenAiProvider(&network, server.base(), "k", this), request);
        QCOMPARE(outcome.text, QString("Done"));
        QCOMPARE(outcome.thinking, QString("**Reading the table**\n\nComparing rows."));
        QCOMPARE(server.seen.last().body["reasoning"].toObject()["summary"].toString(), QString("auto"));
        request.thinkingSummary = false;
        server.chunks = {MockServer::sse("response.failed",
            {{"type", "response.failed"}, {"response", QJsonObject{{"error", QJsonObject{{"message", "quota"}}}}}})};
        QVERIFY(run(new OpenAiProvider(&network, server.base(), "k", this), request).error.contains("quota"));
        server.contentType = "application/x-ndjson";
        server.chunks = {R"({"message":{"role":"assistant","content":"","thinking":"Hmm, local."},"done":false})"
                         "\n",
            R"({"message":{"role":"assistant","content":"Lo"},"done":false})"
            "\n",
            R"({"message":{"role":"assistant","content":"cal"},"done":false})"
            "\n",
            R"({"model":"llama3.2","done":true})"
            "\n"};
        outcome = run(new OllamaProvider(&network, server.base(), this), request);
        QCOMPARE(outcome.text, QString("Local"));
        QCOMPARE(outcome.thinking, QString("Hmm, local."));
        QVERIFY(server.seen.last().requestLine.startsWith("POST /api/chat"));
        QCOMPARE(server.seen.last().body["options"].toObject()["num_ctx"].toInt(), 16384);
        QCOMPARE(server.seen.last().body["messages"].toArray()[1].toObject()["images"].toArray()[0].toString(),
            QString(QByteArray("img").toBase64()));
    }
    void chatGptSignInRefreshesAndAnswersOnThePlan()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        QVERIFY(ai);
        MockServer auth, api;
        auth.contentType = api.contentType = "application/json";
        store.setSetting("ai.authUrl.chatgpt", auth.base().toString());
        store.setSetting("ai.baseUrl.chatgpt", api.base().toString());
        // The sign-in page is not opened: its address comes here.
        BrowserCatcher browser;
        QDesktopServices::setUrlHandler("http", &browser, "open");
        const auto restore = qScopeGuard([] { QDesktopServices::unsetUrlHandler("http"); });
        ai->chatGptSignIn();
        QTRY_COMPARE_WITH_TIMEOUT(browser.urls.size(), 1, 5000);
        const QUrlQuery authorize(browser.urls[0]);
        const auto value = [&](const char *key) { return authorize.queryItemValue(key, QUrl::FullyDecoded); };
        QCOMPARE(browser.urls[0].path(), QString("/api/accounts/authorize"));
        QCOMPARE(value("client_id"), QString("dynamic_agent_client"));
        QCOMPARE(value("agent_name_hint"), QString("Owelk"));
        QVERIFY(value("ext_agent_host_id").startsWith("urn:uuid:"));
        QCOMPARE(value("resource"), QString("https://api.openai.com/v1"));
        QVERIFY(value("scope").split(' ').contains("chatgpt.tokens.use.direct"));
        QCOMPARE(value("code_challenge_method"), QString("S256"));
        const QUrl redirect(value("redirect_uri"));
        QCOMPARE(redirect.host(), QString("127.0.0.1"));
        QCOMPARE(redirect.path(), QString("/auth/callback"));
        QVERIFY(ai->chatGptAccount().value("pending").toBool());
        // The browser comes back to Owelk's listener, whose page waits for the outcome.
        QNetworkAccessManager network;
        const auto back = [&](const QUrl &redirect, const QString &query) {
            auto url = redirect;
            url.setQuery(query);
            auto *reply = network.get(QNetworkRequest(url));
            const bool finished = QTest::qWaitFor([reply] { return reply->isFinished(); }, 5000);
            const auto page = finished ? QString::fromUtf8(reply->readAll()) : QString();
            reply->deleteLater();
            return page;
        };
        // Another attempt's answer is turned away, and this one keeps waiting.
        QVERIFY(back(redirect, "code=forged&state=other&client_id=oaiapp_test").contains("no longer waiting"));
        QVERIFY(ai->chatGptAccount().value("pending").toBool());
        QVERIFY(auth.seen.isEmpty());
        // OpenAI refuses the first code (invalid_grant): as its guide says, the sign-in starts again with the client
        // it issued, now without registering.
        auth.status = 400;
        auth.chunks = {R"({"error":"invalid_grant"})"};
        QVERIFY(
            back(redirect, "code=first&state=" + value("state") + "&client_id=oaiapp_test").contains("One more step"));
        QTRY_COMPARE_WITH_TIMEOUT(browser.urls.size(), 2, 5000);
        const QUrlQuery retry(browser.urls[1]);
        const auto second = [&](const char *key) { return retry.queryItemValue(key, QUrl::FullyDecoded); };
        QCOMPARE(second("client_id"), QString("oaiapp_test"));
        QVERIFY(!retry.hasQueryItem("agent_name_hint"));
        QCOMPARE(second("ext_agent_host_id"), value("ext_agent_host_id"));
        QVERIFY(second("state") != value("state") && second("nonce") != value("nonce"));
        QVERIFY(store.setting("ai.chatgpt.clientId").isEmpty()); // Kept only once the sign-in works.
        // Now OpenAI exchanges the code for tokens; the ID token names the account and this attempt.
        const auto jwt = [](const QJsonObject &claims) {
            return "e30."
                + QJsonDocument(claims)
                      .toJson(QJsonDocument::Compact)
                      .toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals)
                + ".signature";
        };
        const QString scope = "chatgpt.tokens.use.direct email offline_access openid profile resource.invoke";
        auth.status = 200;
        auth.chunks = {
            QJsonDocument(QJsonObject{{"access_token", "at-1"}, {"refresh_token", "rt-1"}, {"expires_in", 30},
                              {"token_type", "Bearer"}, {"scope", scope},
                              {"id_token",
                                  QString::fromLatin1(jwt({{"iss", "https://auth.openai.com"}, {"aud", "oaiapp_test"},
                                      {"sub", "user-1"}, {"email", "reader@example.com"}, {"nonce", second("nonce")},
                                      {"exp", QDateTime::currentSecsSinceEpoch() + 3600}}))}})
                .toJson()};
        const QUrl redirectAgain(second("redirect_uri"));
        // The reauthorization may come back without the client id.
        QVERIFY(back(redirectAgain, "code=abc&state=" + second("state")).contains("Signed in"));
        QTRY_VERIFY_WITH_TIMEOUT(ai->chatGptAccount().value("signedIn").toBool(), 5000);
        QCOMPARE(ai->chatGptAccount().value("email").toString(), QString("reader@example.com"));
        QCOMPARE(store.setting("ai.chatgpt.clientId"), QString("oaiapp_test"));
        QUrlQuery form(QString::fromLatin1(auth.seen[0].raw));
        QCOMPARE(form.queryItemValue("client_id"), QString("oaiapp_test"));
        QCOMPARE(form.queryItemValue("code"), QString("first"));
        QVERIFY(auth.seen[1].requestLine.startsWith("POST /api/accounts/oauth/token"));
        form = QUrlQuery(QString::fromLatin1(auth.seen[1].raw));
        QCOMPARE(form.queryItemValue("grant_type"), QString("authorization_code"));
        QCOMPARE(form.queryItemValue("client_id"), QString("oaiapp_test"));
        QCOMPARE(form.queryItemValue("code"), QString("abc"));
        QCOMPARE(QUrl(form.queryItemValue("redirect_uri", QUrl::FullyDecoded)), redirectAgain);
        QCOMPARE(form.queryItemValue("resource", QUrl::FullyDecoded), QString("https://api.openai.com/v1"));
        // The verifier sent with the code is the one the challenge was made from.
        QCOMPARE(QString::fromLatin1(QCryptographicHash::hash(
                     form.queryItemValue("code_verifier").toLatin1(), QCryptographicHash::Sha256)
                         .toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals)),
            second("code_challenge"));
        // Only the refresh token is kept, in the keyring.
        QCOMPARE(Keychain::read("chatgpt-refresh-token", store.dataDirectory()), QString("rt-1"));
        const auto providers = ai->providers();
        QVERIFY(std::any_of(providers.cbegin(), providers.cend(), [](const QVariant &p) {
            return p.toMap().value("id").toString() == "chatgpt" && p.toMap().value("configured").toBool();
        }));
        // The access token is about to expire: listing the models refreshes it first.
        auth.chunks = {QJsonDocument(
            QJsonObject{{"access_token", "at-2"}, {"refresh_token", "rt-2"}, {"expires_in", 3600}, {"scope", scope}})
                .toJson()};
        api.chunks = {QJsonDocument(QJsonObject{{"models",
                                        QJsonArray{QJsonObject{{"slug", "gpt-6.1-sol"}, {"display_name", "GPT-6.1 Sol"},
                                                       {"visibility", "list"}},
                                            QJsonObject{{"slug", "internal"}, {"visibility", "hide"}}}}})
                .toJson()};
        QSignalSpy models(ai, &AiService::modelsLoaded);
        ai->listModels("chatgpt");
        QTRY_COMPARE_WITH_TIMEOUT(models.size(), 1, 5000);
        const auto list = models[0][1].toList();
        QCOMPARE(list.size(), 1);
        QCOMPARE(list[0].toMap().value("name").toString(), QString("GPT-6.1 Sol"));
        QVERIFY(!list[0].toMap().value("fast").toBool());
        QCOMPARE(ai->model("chatgpt"), QString("gpt-6.1-sol"));
        form = QUrlQuery(QString::fromLatin1(auth.seen[2].raw));
        QCOMPARE(form.queryItemValue("grant_type"), QString("refresh_token"));
        QCOMPARE(form.queryItemValue("refresh_token"), QString("rt-1"));
        QCOMPARE(form.queryItemValue("client_id"), QString("oaiapp_test"));
        QCOMPARE(Keychain::read("chatgpt-refresh-token", store.dataDirectory()), QString("rt-2"));
        QCOMPARE(api.seen[0].headers.value("authorization"), QString("Bearer at-2"));
        // An answer on the plan: nothing stored at OpenAI, no output limit or faster tier.
        api.contentType = "text/event-stream";
        api.chunks
            = {MockServer::sse("response.output_text.delta", {{"type", "response.output_text.delta"}, {"delta", "ok"}}),
                MockServer::sse("response.completed",
                    {{"type", "response.completed"}, {"response", QJsonObject{{"model", "gpt-6.1-sol"}}}})};
        QSignalSpy tested(ai, &AiService::connectionTested);
        ai->testConnection("chatgpt");
        QTRY_COMPARE_WITH_TIMEOUT(tested.size(), 1, 5000);
        QVERIFY2(tested[0][1].toBool(), qPrintable(tested[0][2].toString()));
        const auto body = api.seen.last().body;
        QVERIFY(api.seen.last().requestLine.startsWith("POST /v1/responses"));
        QCOMPARE(api.seen.last().headers.value("authorization"), QString("Bearer at-2"));
        QCOMPARE(body["model"].toString(), QString("gpt-6.1-sol"));
        QCOMPARE(body["store"], QJsonValue(false));
        QCOMPARE(body["stream"], QJsonValue(true));
        QVERIFY(!body.contains("max_output_tokens") && !body.contains("service_tier"));
        QCOMPARE(auth.seen.size(), 3); // The new token is still good.
        // The plan's limit says where to look.
        api.status = 429;
        api.contentType = "application/json";
        api.chunks = {R"({"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"limit"}})"};
        ai->testConnection("chatgpt");
        QTRY_COMPARE_WITH_TIMEOUT(tested.size(), 2, 5000);
        QVERIFY(!tested[1][1].toBool());
        QVERIFY(tested[1][2].toString().contains("chatgpt.com/settings/usage"));
        // Signing out ends the session at OpenAI and keeps the registration for next time.
        auth.chunks
            = {QJsonDocument(QJsonObject{{"revocation_endpoint", auth.base().toString() + "oauth/revoke"}}).toJson()};
        ai->chatGptSignOut();
        QVERIFY(!ai->chatGptAccount().value("signedIn").toBool());
        QVERIFY(Keychain::read("chatgpt-refresh-token", store.dataDirectory()).isEmpty());
        QTRY_COMPARE_WITH_TIMEOUT(auth.seen.size(), 5, 5000);
        QVERIFY(auth.seen[3].requestLine.startsWith("GET /.well-known/openid-configuration"));
        QVERIFY(auth.seen[4].requestLine.startsWith("POST /oauth/revoke"));
        form = QUrlQuery(QString::fromLatin1(auth.seen[4].raw));
        QCOMPARE(form.queryItemValue("token"), QString("rt-2"));
        QCOMPARE(form.queryItemValue("token_type_hint"), QString("refresh_token"));
        QCOMPARE(form.queryItemValue("client_id"), QString("oaiapp_test"));
        // The next sign-in reuses the issued client and suggests the same account.
        ai->chatGptSignIn();
        QTRY_COMPARE_WITH_TIMEOUT(browser.urls.size(), 3, 5000);
        const QUrlQuery again(browser.urls[2]);
        QCOMPARE(again.queryItemValue("client_id"), QString("oaiapp_test"));
        QVERIFY(!again.hasQueryItem("agent_name_hint"));
        QCOMPARE(again.queryItemValue("login_hint", QUrl::FullyDecoded), QString("reader@example.com"));
        // A code refused twice is not tried a third time: OpenAI's reason stays in Settings (the browser was in
        // front when it came) and on the browser's page.
        auth.status = 400;
        auth.chunks = {R"({"error":"invalid_grant","error_description":"Workspace not allowed"})"};
        QVERIFY(back(QUrl(again.queryItemValue("redirect_uri", QUrl::FullyDecoded)),
            "code=refused&state=" + again.queryItemValue("state"))
                .contains("One more step"));
        QTRY_COMPARE_WITH_TIMEOUT(browser.urls.size(), 4, 5000);
        const QUrlQuery last(browser.urls[3]);
        QVERIFY(back(QUrl(last.queryItemValue("redirect_uri", QUrl::FullyDecoded)),
            "code=refused&state=" + last.queryItemValue("state"))
                .contains("Workspace not allowed"));
        QCOMPARE(browser.urls.size(), 4);
        QVERIFY(ai->chatGptAccount().value("error").toString().contains("Workspace not allowed"));
        QVERIFY(ai->chatGptAccount().value("error").toString().contains("HTTP 400"));
        QVERIFY(!ai->chatGptAccount().value("signedIn").toBool());
        QVERIFY(!ai->chatGptAccount().value("pending").toBool());
    }
    void codexAppServerSignInAndTurns()
    {
        qputenv("OWELK_CODEX", QByteArray(QUICK_TEST_SOURCE_DIR) + "/fake_codex.py");
        CodexBridge bridge;
        QJsonValue account;
        bool answered = false;
        bridge.call("account/read", {}, [&](const QJsonValue &result, const QString &) {
            account = result;
            answered = true;
        });
        QTRY_VERIFY_WITH_TIMEOUT(answered, 10000);
        QVERIFY(account.toObject()["account"].isNull());
        AiRequest request;
        request.system = "sys";
        request.text = "<selection>\nquote\n</selection>";
        auto outcome = run(new CodexProvider(&bridge, this), request);
        QCOMPARE(outcome.error, QString());
        QCOMPARE(outcome.text, QString("Codex answer"));
        // Codex lists the account's models, without hidden ones.
        QJsonValue models;
        answered = false;
        bridge.call("model/list", {}, [&](const QJsonValue &result, const QString &) {
            models = result;
            answered = true;
        });
        QTRY_VERIFY_WITH_TIMEOUT(answered, 5000);
        QCOMPARE(models.toObject()["data"].toArray().size(), 2);
        // Effort and the fast tier go with the turn.
        request.effort = "high";
        request.fast = true;
        QCOMPARE(run(new CodexProvider(&bridge, this), request).text, QString("Codex answer [high, priority]"));
        request.effort.clear();
        request.fast = false;
        // Web search is asked for live when turned on (and turned off otherwise); a word before the answer is
        // thinking, not answer.
        request.webSearch = true;
        outcome = run(new CodexProvider(&bridge, this), request);
        QCOMPARE(outcome.text, QString("Codex answer [web]"));
        QCOMPARE(outcome.thinking, QString("Looking it up."));
        QCOMPARE(outcome.statuses, QStringList({"Searching the web…", "Searching the web: recent SLAM"}));
        request.webSearch = false;
        // Earlier turns travel inside the text for the stateless Codex threads.
        request.history = {{"user", "first question"}, {"assistant", "first answer"}};
        outcome = run(new CodexProvider(&bridge, this), request);
        QCOMPARE(outcome.text, QString("Codex answer"));
        request.history.clear();
        request.text = "no material";
        QVERIFY(!run(new CodexProvider(&bridge, this), request).error.isEmpty());
        // A Codex that refuses to start answers what waits with an error instead of leaving it waiting forever.
        qputenv("FAKE_CODEX_REFUSE", "1");
        {
            CodexBridge refusing;
            QString refused;
            bool answered = false;
            refusing.call("account/read", {}, [&](const QJsonValue &, const QString &error) {
                refused = error;
                answered = true;
            });
            QTRY_VERIFY_WITH_TIMEOUT(answered, 10000);
            QVERIFY(!refused.isEmpty());
        }
        qunsetenv("FAKE_CODEX_REFUSE");
    }
    void organizeTabsSuggestsGroupsWithoutApplying()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        // The model answers with tab names t1…tN; unknown names and repeats are ignored.
        const auto answer = QStringLiteral(
            "Here you go: {\"groups\": [{\"name\": \"Radar odometry\", \"tabs\": [\"t1\", \"t3\", \"t9\"]}, "
            "{\"name\": \"Scenes\", \"tabs\": [\"t2\", \"t1\"]}, {\"name\": \"Empty\", \"tabs\": []}]}");
        server.chunks
            = {MockServer::sse("content_block_delta",
                   {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", answer}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-test-key"));
        QSignalSpy organized(ai, &AiService::tabsOrganized);
        const QVariantList tabs{
            QVariantMap{{"id", "tab-a"}, {"title", "Radar odometry under gravity"}, {"opening", "We fuse doppler…"}},
            QVariantMap{{"id", "tab-b"}, {"title", "Indoor scenes"}, {"url", "https://example.org/scenes"}},
            QVariantMap{
                {"id", "tab-c"}, {"title", "Doppler radar inertial odometry"}, {"authors", "Kim"}, {"year", "2025"}}};
        ai->organizeTabs(tabs);
        QTRY_COMPARE_WITH_TIMEOUT(organized.size(), 1, 10000);
        QCOMPARE(organized[0][2].toString(), QString());
        const auto groups = organized[0][1].toList();
        QCOMPARE(groups.size(), 2);
        QCOMPARE(groups[0].toMap()["name"].toString(), QString("Radar odometry"));
        QCOMPARE(groups[0].toMap()["tabIds"].toStringList(), QStringList({"tab-a", "tab-c"}));
        QCOMPARE(groups[1].toMap()["tabIds"].toStringList(), QStringList({"tab-b"}));
        // What was sent: titles, openings and short tab names, no tab IDs.
        const auto sent = server.seen.last()
                              .body["messages"]
                              .toArray()
                              .last()
                              .toObject()["content"]
                              .toArray()
                              .last()
                              .toObject()["text"]
                              .toString();
        QVERIFY(sent.contains("t1: Radar odometry under gravity"));
        QVERIFY(sent.contains("begins: We fuse doppler"));
        QVERIFY(!sent.contains("tab-a"));
        // One tab: nothing to organize, nothing sent.
        const auto requests = server.seen.size();
        ai->organizeTabs({tabs[0]});
        QTRY_COMPARE_WITH_TIMEOUT(organized.size(), 2, 5000);
        QVERIFY(!organized[1][2].toString().isEmpty());
        QCOMPARE(server.seen.size(), requests);
        QVERIFY(ai->clearApiKey("claude"));
    }
    void comparePapersSendsExcerptsAndAspects()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        const auto answer = QStringLiteral("| Paper | Method |\n|---|---|\n| A 2020 | radar |");
        server.chunks
            = {MockServer::sse("content_block_delta",
                   {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", answer}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        store.setSetting("aiLanguage", "en");
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-test-key"));
        QSignalSpy compared(ai, &AiService::papersCompared);
        QSignalSpy streamed(ai, &AiService::comparisonDelta);
        const QVariantList papers{QVariantMap{{"title", "Radar odometry"}, {"year", "2020"},
                                      {"opening", "We fuse doppler"}, {"closing", "Radar wins"}},
            QVariantMap{{"title", "Lidar odometry"}, {"opening", "We match scans"}}};
        ai->comparePapers(papers, {"Method", " Data ", ""});
        QTRY_COMPARE_WITH_TIMEOUT(compared.size(), 1, 10000);
        QCOMPARE(compared[0][2].toString(), QString());
        QCOMPARE(compared[0][1].toString(), answer);
        QVERIFY(!streamed.isEmpty());
        const auto body = server.seen.last().body;
        const auto sent
            = body["messages"].toArray().last().toObject()["content"].toArray().last().toObject()["text"].toString();
        QVERIFY(sent.startsWith("Aspects: Method, Data\n"));
        QVERIFY(sent.contains("<paper n=\"1\">\nTitle: Radar odometry"));
        QVERIFY(sent.contains("Conclusion:\nRadar wins"));
        QVERIFY(sent.contains("Beginning:\nWe match scans"));
        QVERIFY(body["system"].toString().contains("Write in English"));
        // One paper: nothing to compare, nothing sent.
        const auto requests = server.seen.size();
        ai->comparePapers({papers[0]}, {});
        QTRY_COMPARE_WITH_TIMEOUT(compared.size(), 2, 5000);
        QVERIFY(!compared[1][2].toString().isEmpty());
        QCOMPARE(server.seen.size(), requests);
        QVERIFY(ai->clearApiKey("claude"));
    }
    void askingTheLibraryCitesPagesFromPassages()
    {
        QTemporaryDir directory;
        const auto pdf = directory.filePath("occlusion.pdf");
        writeFixture(pdf, "Occlusion Paper");
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        QVERIFY(store.rememberDocument(QUrl::fromLocalFile(pdf)));
        auto *index = qobject_cast<PaperIndex *>(store.paperIndex());
        index->enqueue(QUrl::fromLocalFile(pdf));
        QTRY_VERIFY_WITH_TIMEOUT(!index->busy(), 10000);
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        // Both requests get this answer: as search terms it finds the fixture's pages; as the answer, [1] cites one.
        const auto answer = QStringLiteral("occlusion, context [1]");
        server.chunks
            = {MockServer::sse("content_block_delta",
                   {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", answer}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-test-key"));
        ai->giveConsent("claude");
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed);
        ai->ask(
            {{"provider", "claude"}, {"action", "ask"}, {"scope", "library"}, {"question", "가려짐은 어떻게 다루나?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 1, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        // Two requests: search terms, then the answer from passages marked [n].
        QCOMPARE(server.seen.size(), 2);
        const auto sent = server.seen.last()
                              .body["messages"]
                              .toArray()
                              .last()
                              .toObject()["content"]
                              .toArray()
                              .last()
                              .toObject()["text"]
                              .toString();
        QVERIFY(sent.contains("<library_passages>"));
        QVERIFY(sent.contains("[1] Occlusion Paper"));
        // The saved answer links [1] to the paper's page and lists the sources.
        const auto text = finished[0][1].toString();
        QVERIFY2(text.contains("[[1]](owelk://document/"), qPrintable(text));
        QVERIFY(text.contains("#page="));
        QVERIFY(text.contains("**Sources**"));
        QVERIFY(ai->clearApiKey("claude"));
    }
    void severalPapersAreReadOrSearched()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *index = qobject_cast<PaperIndex *>(store.paperIndex());
        QList<QUrl> papers;
        for (const auto *name : {"Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta"}) {
            const auto pdf = directory.filePath(QString(name) + ".pdf");
            writeFixture(pdf, QString(name) + " Paper", 2);
            papers << QUrl::fromLocalFile(pdf);
            QVERIFY(store.rememberDocument(papers.last()));
            index->enqueue(papers.last());
        }
        QTRY_VERIFY_WITH_TIMEOUT(!index->busy(), 20000);
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        const auto answer = [&](const QString &text) {
            server.chunks = {
                MockServer::sse("content_block_delta",
                    {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", text}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        };
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-several"));
        ai->giveConsent("claude");
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed);
        const auto lastText = [&] {
            return server.seen.last()
                .body["messages"]
                .toArray()
                .last()
                .toObject()["content"]
                .toArray()[0]
                .toObject()["text"]
                .toString();
        };
        // Two papers: both read, each opened by its marker; a citation names the paper and links to it.
        answer("Beta differs [P2 p. 1: \"Research finding 1.1\"] from Alpha [p. 2]. Both say so [P1 p. 1: "
               "\u201cResearch finding 1.1\u201d; P2 p. 2: \u201cResearch finding 2.1\u201d; p. 2].");
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", QVariantList{papers[1].toString()}},
            {"question", "How do they differ?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 1, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        QVERIFY(lastText().contains("=== P1: Alpha Paper ==="));
        QVERIFY(lastText().contains("=== P2: Beta Paper ==="));
        QVERIFY(server.seen.last().body["system"].toString().contains("[P2 p. N:"));
        const auto linked = finished[0][1].toString();
        QVERIFY2(linked.contains("[P2 p. 1](owelk://document/" + store.documentLinkId(papers[1]) + "#page=1"),
            qPrintable(linked));
        QVERIFY(linked.contains("[p. 2](owelk://document/" + store.documentLinkId(papers[0]) + "#page=2"));
        // Citations sharing brackets each become a link; one without a marker is of the paper named before it.
        QVERIFY2(linked.contains("Both say so [P1 p. 1](owelk://document/" + store.documentLinkId(papers[0])
                     + "#page=1&q=Research%20finding%201.1); [P2 p. 2](owelk://document/"
                     + store.documentLinkId(papers[1]) + "#page=2&q=Research%20finding%202.1); [p. 2](owelk://document/"
                     + store.documentLinkId(papers[1]) + "#page=2)."),
            qPrintable(linked));
        const auto thread = finished[0][2].toMap()["threadId"].toString();
        // The other paper finds the chat among its links; the question keeps what went with it.
        const auto links = store.backlinks("document", store.documentLinkId(papers[1]));
        QVERIFY(std::any_of(
            links.cbegin(), links.cend(), [&](const QVariant &b) { return b.toMap()["id"].toString() == thread; }));
        const auto asked = store.aiThread(thread)["messages"].toList()[0].toMap()["context"].toMap();
        QCOMPARE(asked["papers"].toStringList(), QStringList{"Beta Paper"});
        // Five papers: each goes whole, every page, while they fit what the model reads at once.
        answer("occlusion, context [1]");
        QVariantList five;
        for (int i = 1; i < 5; ++i) five << papers[i].toString();
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", five}, {"question", "Where is occlusion?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 2, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        const auto whole = lastText();
        for (const auto *marker : {"=== P1: Alpha Paper ===", "=== P3: Gamma Paper ===", "=== P5: Epsilon Paper ==="})
            QVERIFY2(whole.contains(marker), marker);
        QCOMPARE(whole.count("[Page 2]"), 5);
        QVERIFY(!whole.contains("<library_passages>"));
        QVERIFY(!finished.last()[2].toMap()["searched"].toBool());
        // Too long for one request (a small room here): the passages come from those five only, as chat apps search
        // many files, and the question says so.
        store.setSetting("ai.paperRoom", "3000");
        answer("occlusion, context [1]");
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", five}, {"question", "Where is occlusion?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 3, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        QVERIFY(finished.last()[2].toMap()["searched"].toBool());
        const auto searchedThread = finished.last()[2].toMap()["threadId"].toString();
        const auto searchedAsk = store.aiThread(searchedThread)["messages"].toList().first().toMap()["context"].toMap();
        QVERIFY(searchedAsk["tooLong"].toBool());
        QVERIFY(searchedAsk["attachments"].toStringList().contains("library"));
        const auto sent = lastText()
            + server.seen.last()
                  .body["messages"]
                  .toArray()
                  .last()
                  .toObject()["content"]
                  .toArray()
                  .last()
                  .toObject()["text"]
                  .toString();
        QVERIFY(sent.contains("<library_passages>"));
        QVERIFY(!sent.contains("Zeta Paper"));
        QVERIFY(!sent.contains("=== P1"));
        // Each of the five comes first with its overview (beginning and conclusion), before the passages.
        const auto from = sent.indexOf("<paper_overviews>"), to = sent.indexOf("</paper_overviews>");
        QVERIFY(from >= 0 && to > from && to < sent.indexOf("<library_passages>"));
        const auto overviews = sent.mid(from, to - from);
        QCOMPARE(overviews.count("Beginning (page 1): "), 5);
        for (const auto *name : {"Alpha", "Beta", "Gamma", "Delta", "Epsilon"})
            QVERIFY2(overviews.contains(QStringLiteral("%1 Paper").arg(name)), qPrintable(overviews.left(600)));
        // A question about all of them has no topic words: no passage matches, yet every paper is there.
        answer("zzqx, wqzz");
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", five},
            {"question", "여기있는 논문들 전부 간단하게 요약해줘"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 4, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        const auto summarized = server.seen.last()
                                    .body["messages"]
                                    .toArray()
                                    .last()
                                    .toObject()["content"]
                                    .toArray()
                                    .last()
                                    .toObject()["text"]
                                    .toString();
        QVERIFY(summarized.contains("<paper_overviews>"));
        QVERIFY(!summarized.contains("<library_passages>"));
        for (const auto *name : {"Alpha", "Beta", "Gamma", "Delta", "Epsilon"})
            QVERIFY2(summarized.contains(QStringLiteral("%1 Paper").arg(name)), name);
        QVERIFY(summarized.contains("covers every paper in the overviews"));
        // A collection's papers go whole too, as one chip; the next question has them in the conversation.
        store.setSetting("ai.paperRoom", "");
        const auto collection = store.createCollection("Reading group");
        QVERIFY(store.setDocumentsCollection({papers[1], papers[2]}, collection, true));
        answer("Both agree.");
        ai->ask({{"scope", "library"}, {"collection", collection}, {"collectionName", "Reading group"},
            {"question", "Compare them"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 5, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        const auto grouped = lastText();
        // Numbered in the collection's order, whichever that is.
        QVERIFY2(grouped.contains("=== P1: ") && grouped.contains("=== P2: ") && grouped.contains("Beta Paper ===")
                && grouped.contains("Gamma Paper ==="),
            qPrintable(grouped.left(300)));
        QVERIFY(!grouped.contains("<library_passages>"));
        QVERIFY(!finished.last()[2].toMap()["searched"].toBool());
        const auto groupAsk = store.aiThread(finished.last()[2].toMap()["threadId"].toString())["messages"]
                                  .toList()
                                  .first()
                                  .toMap()["context"]
                                  .toMap();
        QVERIFY(groupAsk["attachments"].toStringList().contains("collection"));
        QCOMPARE(groupAsk["paperCount"].toInt(), 2);
        // One paper longer than the model reads at once keeps its leading pages, marked as cut.
        store.setSetting("ai.paperRoom", "600");
        answer("It is long.");
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"question", "What is it about?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 6, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        QVERIFY(lastText().contains("[Page 1]"));
        QVERIFY(!lastText().contains("[Page 2]"));
        QVERIFY(lastText().contains("[…truncated]"));
        // The AI counts the text differently and refuses it as too long: asked again once, searched instead.
        store.setSetting("ai.paperRoom", "");
        server.replies = {{400, "application/json",
            R"({"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 1200000 tokens > 1000000 maximum"}})"}};
        answer("occlusion, context [1]");
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", five}, {"question", "Where is occlusion?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 7, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        QVERIFY(finished.last()[2].toMap()["searched"].toBool());
        QVERIFY(store.aiThread(finished.last()[2].toMap()["threadId"].toString())["messages"]
                .toList()
                .first()
                .toMap()["context"]
                .toMap()["tooLong"]
                .toBool());
        // A paper among several that cannot be opened is named and skipped; the others still go.
        const auto gone = directory.filePath("Gone.pdf");
        writeFixture(gone, "Gone Paper", 1);
        QVERIFY(store.rememberDocument(QUrl::fromLocalFile(gone)));
        QVERIFY(QFile::remove(gone));
        answer("Only Beta.");
        ai->ask({{"source", papers[0]}, {"scope", "paper"},
            {"papers", QVariantList{papers[1].toString(), QUrl::fromLocalFile(gone).toString()}},
            {"question", "Compare"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 8, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        QVERIFY(lastText().contains("=== P2: Beta Paper ==="));
        QVERIFY(lastText().contains("(This PDF could not be opened.)"));
        const auto skipped = store.aiThread(finished.last()[2].toMap()["threadId"].toString())["messages"]
                                 .toList()
                                 .first()
                                 .toMap()["context"]
                                 .toMap();
        QCOMPARE(skipped["unread"].toStringList().size(), 1);
        QCOMPARE(skipped["paperUrls"].toList().size(), 2);
        // Too long and no question typed (a one-click action): the overview of each paper answers, no search terms.
        store.setSetting("ai.paperRoom", "3000");
        answer("Summaries.");
        const auto before = server.seen.size();
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", five}, {"action", "summary"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 9, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        QCOMPARE(server.seen.size(), before + 1);
        QVERIFY(server.seen.last()
                .body["messages"]
                .toArray()
                .last()
                .toObject()["content"]
                .toArray()
                .last()
                .toObject()["text"]
                .toString()
                .contains("<paper_overviews>"));
        store.setSetting("ai.paperRoom", "");
        QVERIFY(ai->clearApiKey("claude"));
    }
    void outsidePdfsStayChatAttachments()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        const auto paper = QUrl::fromLocalFile(directory.filePath("Alpha.pdf"));
        writeFixture(paper.toLocalFile(), "Alpha Paper", 2);
        QVERIFY(store.addDocuments({paper}) == 1);
        const auto slides = QUrl::fromLocalFile(directory.filePath("Slides.pdf"));
        writeFixture(slides.toLocalFile(), "Lecture Slides", 1);
        // A copy of a Library paper elsewhere on the disk.
        const auto copy = QUrl::fromLocalFile(directory.filePath("Alpha copy.pdf"));
        QVERIFY(QFile::copy(paper.toLocalFile(), copy.toLocalFile()));
        // The Library's paper (Owelk keeps its own copy of the PDF).
        const auto library = store.libraryDocuments({}).first().toMap()["url"].toUrl();
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        server.chunks = {MockServer::sse("content_block_delta",
                             {{"type", "content_block_delta"},
                                 {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Both [P2 p. 1]."}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-outside"));
        ai->giveConsent("claude");
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed);
        const auto inLibrary = [&](const QUrl &url) {
            const auto list = store.libraryDocuments({});
            return std::any_of(list.cbegin(), list.cend(), [&](const QVariant &d) {
                return store.sameSource(d.toMap()["url"].toUrl(), store.resolvedSource(url));
            });
        };
        QTRY_VERIFY_WITH_TIMEOUT(store.documentsRevision() > 0, 5000);
        // Its fingerprint is known once its details are read (a copy is recognized by it).
        QTRY_VERIFY_WITH_TIMEOUT(!FileFingerprint::knownSha256(library.toLocalFile()).isEmpty(), 5000);
        const int papers = int(store.libraryDocuments({}).size());
        ai->ask({{"source", library}, {"scope", "paper"}, {"papers", QVariantList{slides.toString(), copy.toString()}},
            {"question", "Compare"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 1, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        // The slides are the chat's attachment: read and cited, not a Library paper; the copy is the paper itself.
        QVERIFY(store.chatOnly(slides));
        QVERIFY(!store.chatOnly(copy));
        const auto sent = server.seen.last()
                              .body["messages"]
                              .toArray()
                              .last()
                              .toObject()["content"]
                              .toArray()[0]
                              .toObject()["text"]
                              .toString();
        QVERIFY(sent.contains("=== P2: ") && sent.contains("Lecture Slides"));
        QVERIFY2(!sent.contains("=== P3: "), "the copy is the chat's own paper, sent once");
        QTest::qWait(100);
        QCOMPARE(int(store.libraryDocuments({}).size()), papers);
        QVERIFY(!inLibrary(slides));
        // Opened (from the answer's citation), it shows as it is: not into the Library or Recent.
        QVERIFY(store.rememberDocument(slides));
        QVERIFY(store.chatOnly(slides));
        QVERIFY(!inLibrary(slides));
        const auto recent = store.recentDocuments();
        QVERIFY(std::none_of(recent.cbegin(), recent.cend(),
            [&](const QVariant &d) { return store.sameSource(d.toMap()["url"].toUrl(), slides); }));
        // Not searched, and time with it is not reading a paper.
        QVERIFY(store.excludedFromIndex(slides));
        QVERIFY(!store.recordReading(slides, QDate::currentDate().toString(Qt::ISODate), 60));
        // Dropped on a chat without a paper, a PDF becomes its paper: an attachment too, and the chat is filed with it.
        const auto notes = QUrl::fromLocalFile(directory.filePath("Notes.pdf"));
        writeFixture(notes.toLocalFile(), "Course Notes", 1);
        ai->ask({{"source", notes}, {"scope", "paper"}, {"question", "What is this?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 2, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        QVERIFY(store.chatOnly(notes));
        QVERIFY(!inLibrary(notes));
        QVERIFY(store.sameSource(
            store.aiThread(finished.last()[2].toMap()["threadId"].toString())["source"].toUrl(), notes));
        // A copy of a Library paper dropped the same way is that paper.
        const auto second = QUrl::fromLocalFile(directory.filePath("Alpha again.pdf"));
        QVERIFY(QFile::copy(paper.toLocalFile(), second.toLocalFile()));
        ai->ask({{"source", second}, {"scope", "paper"}, {"question", "What is this?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 3, 10000);
        QVERIFY(store.sameSource(
            store.aiThread(finished.last()[2].toMap()["threadId"].toString())["source"].toUrl(), library));
        QVERIFY(!store.chatOnly(second));
        // Opened by the reader (a file, Finder): a paper.
        QVERIFY(store.keepInLibrary(notes));
        QVERIFY(!store.chatOnly(notes));
        QTRY_VERIFY_WITH_TIMEOUT(inLibrary(notes), 5000);
        QVERIFY(!store.keepInLibrary(notes));
        // To another computer: the attachment's record arrives hidden, waits for no file, and does not take the same
        // PDF out of that computer's Library.
        const auto drive = directory.filePath("Drive");
        QVERIFY(QDir().mkpath(drive));
        QCOMPARE(store.librarySync()->setFolder(QUrl::fromLocalFile(drive)), QString());
        QVERIFY(store.librarySync()->syncBlocking().error.isEmpty());
        ResearchStore ubuntu(directory.filePath("ubuntu"));
        QVERIFY2(ubuntu.initialize(&error), qPrintable(error));
        const auto own = QUrl::fromLocalFile(directory.filePath("ubuntu slides.pdf"));
        QVERIFY(QFile::copy(slides.toLocalFile(), own.toLocalFile()));
        QCOMPARE(ubuntu.addDocuments({own}), 1);
        // Its fingerprint saved there, so the slides from the Mac would be recognized as the same PDF.
        const auto storedSha = [&] {
            QString sha;
            {
                auto peek = QSqlDatabase::addDatabase("QSQLITE", "peek");
                peek.setDatabaseName(directory.filePath("ubuntu/owelk.sqlite3"));
                if (peek.open()) {
                    QSqlQuery query(peek);
                    if (query.exec("SELECT sha256 FROM documents WHERE removed_at IS NULL") && query.next())
                        sha = query.value(0).toString();
                }
            }
            QSqlDatabase::removeDatabase("peek");
            return sha;
        };
        QTRY_COMPARE_WITH_TIMEOUT(storedSha().size(), 64, 5000);
        QCOMPARE(ubuntu.librarySync()->setFolder(QUrl::fromLocalFile(drive)), QString());
        const auto outcome = ubuntu.librarySync()->syncBlocking();
        QVERIFY2(outcome.error.isEmpty(), qPrintable(outcome.error));
        QCOMPARE(outcome.waiting, 0);
        // Its own slides stay a paper; the Mac's two papers (Alpha, Course Notes) came; the attachment did not.
        QTRY_COMPARE_WITH_TIMEOUT(int(ubuntu.libraryDocuments({}).size()), 3, 5000);
        const auto there = ubuntu.libraryDocuments({});
        QVERIFY(std::any_of(there.cbegin(), there.cend(),
            [](const QVariant &d) { return d.toMap()["url"].toUrl().fileName() == "ubuntu slides.pdf"; }));
        // Add to Library makes it a paper here too.
        QCOMPARE(store.addDocuments({slides}), 1);
        QVERIFY(!store.chatOnly(slides));
        QTRY_VERIFY_WITH_TIMEOUT(inLibrary(slides), 5000);
        QVERIFY(ai->clearApiKey("claude"));
    }
    void chatAttachmentsGoToOtherComputers()
    {
        QTemporaryDir directory;
        ResearchStore mac(directory.filePath("mac"));
        QString error;
        QVERIFY2(mac.initialize(&error), qPrintable(error));
        const auto slides = QUrl::fromLocalFile(directory.filePath("Slides.pdf"));
        writeFixture(slides.toLocalFile(), "Lecture Slides", 1);
        const auto photo = directory.filePath("board.png");
        QImage board(40, 30, QImage::Format_RGB32);
        board.fill(Qt::white);
        QVERIFY(board.save(photo));
        auto *ai = qobject_cast<AiService *>(mac.ai());
        MockServer server;
        server.chunks = {MockServer::sse("content_block_delta",
                             {{"type", "content_block_delta"},
                                 {"delta", QJsonObject{{"type", "text_delta"}, {"text", "It shows a board."}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        mac.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-attachments"));
        ai->giveConsent("claude");
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed);
        const auto handout = QUrl::fromLocalFile(directory.filePath("Handout.pdf"));
        writeFixture(handout.toLocalFile(), "Course Handout", 1);
        ai->ask({{"source", slides}, {"scope", "paper"}, {"question", "What is on the board?"},
            {"papers", QVariantList{handout.toString()}},
            {"imageFiles", QVariantList{QUrl::fromLocalFile(photo).toString()}}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 1, 10000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        const auto thread = finished[0][2].toMap()["threadId"].toString();
        const auto sentPicture = QUrl(mac.aiThread(thread)["messages"]
                .toList()
                .first()
                .toMap()["context"]
                .toMap()["imageFiles"]
                .toList()
                .first()
                .toString());
        QVERIFY(QFileInfo::exists(sentPicture.toLocalFile()));
        QVERIFY(mac.chatOnly(slides));
        // Its fingerprint saved, so the PDF can go to the shared folder.
        const auto storedSha = [&] {
            QString sha;
            {
                auto peek = QSqlDatabase::addDatabase("QSQLITE", "peekMac");
                peek.setDatabaseName(directory.filePath("mac/owelk.sqlite3"));
                if (peek.open()) {
                    QSqlQuery query(peek);
                    if (query.exec("SELECT sha256 FROM documents WHERE chat_only=1") && query.next())
                        sha = query.value(0).toString();
                }
            }
            QSqlDatabase::removeDatabase("peekMac");
            return sha;
        };
        QTRY_COMPARE_WITH_TIMEOUT(storedSha().size(), 64, 5000);
        const auto drive = directory.filePath("Drive");
        QVERIFY(QDir().mkpath(drive));
        QCOMPARE(mac.librarySync()->setFolder(QUrl::fromLocalFile(drive)), QString());
        QVERIFY(mac.librarySync()->syncBlocking().error.isEmpty());
        QTRY_VERIFY_WITH_TIMEOUT(!QDir(drive + "/Owelk/Papers").entryList({"*.pdf"}, QDir::Files).isEmpty()
                || !QDir(drive + "/Papers").entryList({"*.pdf"}, QDir::Files).isEmpty(),
            5000);
        // The other computer: the chat, its attachment (out of the Library) and its picture.
        ResearchStore ubuntu(directory.filePath("ubuntu"));
        QVERIFY2(ubuntu.initialize(&error), qPrintable(error));
        QCOMPARE(ubuntu.librarySync()->setFolder(QUrl::fromLocalFile(drive)), QString());
        auto outcome = ubuntu.librarySync()->syncBlocking();
        QVERIFY2(outcome.error.isEmpty(), qPrintable(outcome.error));
        QCOMPARE(outcome.waiting, 0);
        QVERIFY(ubuntu.libraryDocuments({}).isEmpty());
        const auto there = ubuntu.aiThread(thread);
        QVERIFY(!there.isEmpty());
        const QUrl attachment = there["source"].toUrl();
        QVERIFY2(attachment.toLocalFile().startsWith(directory.filePath("ubuntu/chat-files/")),
            qPrintable(attachment.toString()));
        QVERIFY(QFileInfo::exists(attachment.toLocalFile()));
        QVERIFY(ubuntu.chatOnly(attachment));
        auto *aiThere = qobject_cast<AiService *>(ubuntu.ai());
        // Saved with the Mac's path; here it is found in this computer's own attachments folder.
        const auto name = QFileInfo(sentPicture.toLocalFile()).fileName();
        QVERIFY(QFileInfo::exists(directory.filePath("ubuntu/ai-attachments/" + name)));
        const auto elsewhere = QUrl::fromLocalFile("/Users/someone/Library/Owelk/ai-attachments/" + name);
        QCOMPARE(aiThere->attachmentHere(elsewhere).toLocalFile(), directory.filePath("ubuntu/ai-attachments/" + name));
        // Deleted for good on the Mac, the chat goes from both computers; its attachment stays (with anything made on
        // it, on either computer), out of the Library, and its files too.
        QVERIFY(mac.trashAiThreads({thread}, true));
        QCOMPARE(mac.purgeAiThreads({thread}), 1);
        QVERIFY(mac.chatOnly(slides));
        QVERIFY(mac.librarySync()->syncBlocking().error.isEmpty());
        outcome = ubuntu.librarySync()->syncBlocking();
        QVERIFY2(outcome.error.isEmpty(), qPrintable(outcome.error));
        QVERIFY(ubuntu.aiThread(thread).isEmpty());
        QVERIFY(ubuntu.chatOnly(attachment));
        QVERIFY(QFileInfo::exists(attachment.toLocalFile()));
        QVERIFY(ubuntu.libraryDocuments({}).isEmpty());
        // Cleaned up when asked: only what nothing uses (a note still points at the handout), on both computers; the
        // reader's own file stays.
        QVERIFY(!mac.createNote("Reading", "See [the handout](owelk://document/" + mac.documentLinkId(handout) + ").\n")
                .isEmpty());
        const auto unused = mac.chatAttachmentCleanup();
        QCOMPARE(unused["count"].toInt(), 1);
        QCOMPARE(unused["names"].toStringList(), QStringList{"Lecture Slides"});
        QCOMPARE(mac.cleanUpChatAttachments(), 1);
        QVERIFY(!mac.chatOnly(slides));
        QVERIFY(mac.chatOnly(handout));
        QVERIFY(QFileInfo::exists(slides.toLocalFile()));
        QVERIFY(mac.librarySync()->syncBlocking().error.isEmpty());
        outcome = ubuntu.librarySync()->syncBlocking();
        QVERIFY2(outcome.error.isEmpty(), qPrintable(outcome.error));
        QVERIFY(!ubuntu.chatOnly(attachment));
        QTRY_VERIFY_WITH_TIMEOUT(!QFileInfo::exists(attachment.toLocalFile()), 5000);
        QVERIFY(ai->clearApiKey("claude"));
    }
    void readingEachPaperInFull()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        QList<QUrl> papers;
        for (const auto *name : {"Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta", "Eta", "Theta", "Iota"}) {
            const auto pdf = directory.filePath(QString(name) + ".pdf");
            writeFixture(pdf, QString(name) + " Paper", 2);
            papers << QUrl::fromLocalFile(pdf);
            QVERIFY(store.rememberDocument(papers.last()));
        }
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        // Every request gets this: as notes on a paper, then as the answer, which cites the second paper.
        server.chunks = {MockServer::sse("content_block_delta",
                             {{"type", "content_block_delta"},
                                 {"delta",
                                     QJsonObject{{"type", "text_delta"},
                                         {"text", "Beta is clearest [P2 p. 1: \"Research finding 1.1\"]."}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-read-each"));
        ai->giveConsent("claude");
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed),
            progress(ai, &AiService::progress);
        const auto others = [&](int count) {
            QVariantList list;
            for (int i = 1; i <= count; ++i) list << papers[i].toString();
            return list;
        };
        // Four papers: a request per paper with its whole text and the question, then the answer from the notes.
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", others(3)}, {"readEach", true},
            {"question", "Which is easiest to present?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size() + failed.size(), 1, 15000);
        QVERIFY2(failed.isEmpty(), failed.isEmpty() ? "" : qPrintable(failed[0][1].toString()));
        QCOMPARE(server.seen.size(), 5);
        const auto textOf = [](const QJsonObject &body) {
            QString text;
            for (const auto &part : body["messages"].toArray().last().toObject()["content"].toArray())
                text += part.toObject()["text"].toString();
            return text;
        };
        QStringList read;
        for (int i = 0; i < 4; ++i) {
            const auto body = server.seen[i].body;
            QVERIFY(body["system"].toString().contains("You read one research paper in full"));
            const auto text = textOf(body);
            QVERIFY(text.contains("[Page 2]") && text.contains("Question: Which is easiest to present?"));
            read << text.section("Title: ", 1, 1).section('\n', 0, 0);
        }
        read.sort();
        QCOMPARE(read, QStringList({"Alpha Paper", "Beta Paper", "Delta Paper", "Gamma Paper"}));
        const auto last = server.seen.last().body;
        QVERIFY(last["system"].toString().contains("notes made by reading the whole paper"));
        const auto material = textOf(last);
        for (const auto *marker : {"=== P1: Alpha Paper ===", "=== P2: Beta Paper ===", "=== P4: Delta Paper ==="})
            QVERIFY2(material.contains(marker), marker);
        QVERIFY(!material.contains("[Page 2]") && !material.contains("<library_passages>"));
        // The answer's citation opens the second paper at its page; the question keeps that it read each in full.
        const auto answer = finished[0][1].toString();
        QVERIFY2(answer.contains("[P2 p. 1](owelk://document/" + store.documentLinkId(papers[1]) + "#page=1"),
            qPrintable(answer));
        QVERIFY(progress.size() >= 5);
        QVERIFY(progress.last()[1].toString().contains("4"));
        const auto thread = finished[0][2].toMap()["threadId"].toString();
        const auto asked = store.aiThread(thread)["messages"].toList()[0].toMap()["context"].toMap();
        QVERIFY(asked["readEach"].toBool());
        QVERIFY(asked["attachments"].toStringList().contains("library"));
        QVERIFY(!asked["attachments"].toStringList().contains("paper"));
        // Nine papers: too many to read each.
        ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", others(8)}, {"readEach", true},
            {"question", "Which is easiest?"}});
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 1, 5000);
        QVERIFY(failed[0][1].toString().contains("up to 8"));
        QCOMPARE(server.seen.size(), 5);
        // Three at a time; Stop ends them all and reads no more.
        server.keepOpen = true;
        server.chunks = {};
        const int request = ai->ask({{"source", papers[0]}, {"scope", "paper"}, {"papers", others(4)},
            {"readEach", true}, {"question", "Which is easiest?"}});
        QTRY_COMPARE_WITH_TIMEOUT(server.seen.size(), 8, 5000);
        QTest::qWait(200);
        QCOMPARE(server.seen.size(), 8);
        ai->cancel(request);
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 2, 5000);
        QCOMPARE(failed[1][1].toString(), QString("Stopped."));
        QTest::qWait(200);
        QCOMPARE(server.seen.size(), 8);
        QVERIFY(!ai->busy());
        QVERIFY(ai->clearApiKey("claude"));
    }
    void organizePapersSuggestsCollectionsWithoutApplying()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        // An existing collection is reused by name; papers are named p1…pN.
        const auto answer = QStringLiteral("{\"groups\": [{\"name\": \"Radar\", \"papers\": [\"p2\", \"p1\"]}, "
                                           "{\"name\": \"Scenes\", \"papers\": [\"p3\", \"t1\"]}]}");
        server.chunks
            = {MockServer::sse("content_block_delta",
                   {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", answer}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-test-key"));
        QSignalSpy organized(ai, &AiService::papersOrganized);
        const QVariantList papers{QVariantMap{{"id", "file:///a.pdf"}, {"title", "Radar odometry"}},
            QVariantMap{{"id", "file:///b.pdf"}, {"title", "Doppler inertial odometry"}, {"year", "2025"}},
            QVariantMap{{"id", "file:///c.pdf"}, {"title", "Indoor scenes"}, {"opening", "We render rooms…"}}};
        ai->organizePapers(papers, {"Radar", "Reading list"});
        QTRY_COMPARE_WITH_TIMEOUT(organized.size(), 1, 10000);
        QCOMPARE(organized[0][2].toString(), QString());
        const auto groups = organized[0][1].toList();
        QCOMPARE(groups.size(), 2);
        QCOMPARE(groups[0].toMap()["paperIds"].toStringList(), QStringList({"file:///b.pdf", "file:///a.pdf"}));
        QCOMPARE(groups[1].toMap()["paperIds"].toStringList(), QStringList({"file:///c.pdf"}));
        const auto sent = server.seen.last()
                              .body["messages"]
                              .toArray()
                              .last()
                              .toObject()["content"]
                              .toArray()
                              .last()
                              .toObject()["text"]
                              .toString();
        QVERIFY(sent.contains("- Reading list"));
        QVERIFY(sent.contains("p3: Indoor scenes"));
        QVERIFY(!sent.contains("file:///"));
        // One paper is enough (it may need a collection of its own); none is not. Tabs are grouped: two at least.
        ai->organizePapers({papers[2]}, {"Radar"});
        QTRY_COMPARE_WITH_TIMEOUT(organized.size(), 2, 10000);
        QCOMPARE(server.seen.size(), 2);
        ai->organizePapers({}, {"Radar"});
        QTRY_COMPARE_WITH_TIMEOUT(organized.size(), 3, 10000);
        QCOMPARE(organized[2][2].toString(), QString("Choose papers to organize."));
        QSignalSpy tabs(ai, &AiService::tabsOrganized);
        ai->organizeTabs({papers[0]});
        QTRY_COMPARE_WITH_TIMEOUT(tabs.size(), 1, 10000);
        QCOMPARE(tabs[0][2].toString(), QString("Open at least two tabs to organize."));
        QCOMPARE(server.seen.size(), 2);
        QVERIFY(ai->clearApiKey("claude"));
    }
    void arxivIdsAreReadFromWhatIsGiven()
    {
        for (const auto *text : {"2505.13447", "2505.13447v2", " arXiv:2505.13447 ", "https://arxiv.org/abs/2505.13447",
                 "http://www.arxiv.org/pdf/2505.13447v1.pdf", "https://arxiv.org/html/2505.13447v1#S2",
                 "https://export.arxiv.org/abs/2505.13447?context=cs"})
            QCOMPARE(PaperIntake::arxivId(text), QString("2505.13447"));
        QCOMPARE(PaperIntake::arxivId("https://arxiv.org/abs/hep-th/9901001v3"), QString("hep-th/9901001"));
        QCOMPARE(PaperIntake::arxivId("math.AG/0601001"), QString("math.AG/0601001"));
        for (const auto *text : {"", "MeanFlow", "2505.1", "https://example.com/abs/2505.13447",
                 "https://arxiv.org.example.com/abs/2505.13447", "2505.13447/../x", "2505.13447&id_list=1",
                 "file:///etc/passwd", "10.48550/arXiv.2505.13447"})
            QVERIFY2(PaperIntake::arxivId(text).isEmpty(), text);
    }
    void papersAddedByCommandAreFiledAndSynced()
    {
        FakeArxiv arxiv;
        arxiv.addPaper("2505.13447", "Mean Flows for One-step Generative Modeling", "We propose average velocity.");
        arxiv.addPaper("2601.00002", "Doppler Odometry");
        arxiv.addPaper("2601.00003", "Already Here");
        arxiv.answer("{\"groups\": [{\"name\": \"Generative Models\", \"papers\": [\"p1\"]}, "
                     "{\"name\": \"odometry\", \"papers\": [\"p2\"]}]}");
        const auto data = arxiv.directory.filePath("data"), drive = arxiv.directory.filePath("Drive");
        QVERIFY(QDir().mkpath(drive));
        QString error, sorted;
        {
            ResearchStore window(data);
            QVERIFY2(window.initialize(&error), qPrintable(error));
            arxiv.configure(window);
            QVERIFY(window.setSetting("library.fileAdded", "1"));
            auto *ai = qobject_cast<AiService *>(window.ai());
            ai->giveConsent("claude");
            QVERIFY(ai->setApiKey("claude", "sk-ant-intake"));
            const auto here = QUrl::fromLocalFile(arxiv.directory.filePath("here.pdf"));
            writeFixture(here.toLocalFile(), "Already Here");
            QCOMPARE(window.addDocuments({here}), 1);
            QTRY_VERIFY_WITH_TIMEOUT(!window.readingDetails(), 10000);
            QVERIFY(window.updateDocumentDetails(window.libraryDocuments({})[0].toMap()["url"].toUrl(),
                {{"title", "Already Here"}, {"arxiv", "2601.00003v1"}}));
            sorted = window.createCollection("Odometry");
            QVERIFY(window.setDocumentCollection(
                window.libraryDocuments({})[0].toMap()["url"].toUrl(), window.createCollection("My Reading"), true));
            QCOMPARE(window.librarySync()->setFolder(QUrl::fromLocalFile(drive)), QString());
            QVERIFY(window.librarySync()->syncBlocking().error.isEmpty());
        }
        QVERIFY(!QFileInfo::exists(data + "/.running"));
        {
            ResearchStore store(data);
            store.setUnattended();
            QVERIFY2(store.initialize(&error), qPrintable(error));
            QVERIFY2(!QFileInfo::exists(data + "/.running"), "no mark of a window that is open");
            QSignalSpy web(qobject_cast<ForYou *>(store.forYou()), &ForYou::webRequested);
            PaperIntake intake(&store);
            const auto results = take(intake,
                {"https://arxiv.org/abs/2505.13447v1", "2601.00002", "2601.00003", "2505.13447", "MeanFlow",
                    "2601.09999"});
            QCOMPARE(results.size(), 5); // Asked for twice, it is one paper.
            const auto field = [&](int at, const char *key) { return results[at].toMap()[key]; };
            QCOMPARE(field(0, "id").toString(), QString("2505.13447"));
            QCOMPARE(field(0, "state").toString(), QString("added"));
            QCOMPARE(field(0, "title").toString(), QString("Mean Flows for One-step Generative Modeling"));
            QCOMPARE(field(0, "collection").toString(), QString("Generative Models"));
            QVERIFY(field(0, "created").toBool());
            // The collection there already, as it is written there.
            QCOMPARE(field(1, "collection").toString(), QString("Odometry"));
            QVERIFY(!field(1, "created").toBool());
            QCOMPARE(field(2, "state").toString(), QString("already"));
            QCOMPARE(field(2, "collection").toString(), QString("My Reading"));
            QCOMPARE(field(3, "state").toString(), QString("failed"));
            QCOMPARE(field(4, "state").toString(), QString("failed"));
            QCOMPARE(field(4, "note").toString(), QString("arXiv has no such paper."));
            QCOMPARE(PaperIntake::exitCode(results), 1);
            QCOMPARE(PaperIntake::lines(results).count('\n'), 5);
            // One question for the details, each PDF once, one question to the AI (without the paper filed already).
            QCOMPARE(arxiv.asked(),
                QStringList({"/api/query", "/pdf/2505.13447", "/pdf/2601.00002", "/pdf/2601.09999", "/v1/messages"}));
            const auto sent = QString::fromUtf8(arxiv.server.seen.last().raw);
            QVERIFY(sent.contains("We propose average velocity."));
            QVERIFY(sent.contains("- Odometry"));
            QVERIFY(!sent.contains("p3:") && !sent.contains("file://"));
            QCOMPARE(web.size(), 0);
            QCOMPARE(store.libraryDocuments({}).size(), 3);
            QCOMPARE(store.libraryDocuments({{"collection", sorted}}).size(), 1);
            const auto details = store.documentDetails(store.paperUrlFor("2505.13447", {}));
            QCOMPARE(details["authors"].toString(), QString("Ada Lovelace"));
            QCOMPARE(details["year"].toString(), QString("2025"));
            // Their text waits for a window.
            QVERIFY(!qobject_cast<PaperIndex *>(store.paperIndex())->busy());
            // Asked for again, nothing is fetched, and the reader's own choice of collection stays.
            QVERIFY(store.setDocumentCollection(store.paperUrlFor("2601.00002", {}), sorted, false));
            const auto mine = store.createCollection("Mine");
            QVERIFY(store.setDocumentCollection(store.paperUrlFor("2601.00002", {}), mine, true));
            const auto again = take(intake, {"2601.00002"});
            QCOMPARE(again[0].toMap()["state"].toString(), QString("already"));
            QCOMPARE(again[0].toMap()["collection"].toString(), QString("Mine"));
            QCOMPARE(PaperIntake::exitCode(again), 0);
            QCOMPARE(arxiv.server.seen.size(), 5);
        }
        // Another computer gets them from the shared folder, with their PDFs and collections.
        ResearchStore other(arxiv.directory.filePath("other"));
        QVERIFY2(other.initialize(&error), qPrintable(error));
        QCOMPARE(other.librarySync()->setFolder(QUrl::fromLocalFile(drive)), QString());
        const auto outcome = other.librarySync()->syncBlocking();
        QVERIFY2(outcome.error.isEmpty(), qPrintable(outcome.error));
        QCOMPARE(outcome.waiting, 0);
        const auto there = other.paperUrlFor("2505.13447", {});
        QVERIFY(QFileInfo(there.toLocalFile()).size() > 0);
        QCOMPARE(other.documentOrganization(there)["collections"].toStringList().size(), 1);
    }
    void aPaperFromTheTrashComesBackWithoutFetching()
    {
        FakeArxiv arxiv;
        arxiv.addPaper("2601.00002", "Doppler Odometry");
        ResearchStore store(arxiv.directory.filePath("data"));
        QString error;
        store.setUnattended();
        QVERIFY2(store.initialize(&error), qPrintable(error));
        arxiv.configure(store);
        PaperIntake intake(&store);
        QCOMPARE(take(intake, {"2601.00002"})[0].toMap()["state"].toString(), QString("added"));
        const auto url = store.paperUrlFor("2601.00002", {});
        QCOMPARE(store.deletePapers({url}), 1);
        QVERIFY(store.paperUrlFor("2601.00002", {}).isEmpty());
        const auto requests = arxiv.server.seen.size();
        const auto back = take(intake, {"2601.00002"});
        QCOMPARE(back[0].toMap()["state"].toString(), QString("added"));
        QCOMPARE(back[0].toMap()["title"].toString(), QString("Doppler Odometry"));
        QCOMPARE(store.paperUrlFor("2601.00002", {}), url);
        QCOMPARE(arxiv.server.seen.size(), requests);
    }
    void papersAreAddedWhenArxivIsBusyOrTheAiIsNot()
    {
        FakeArxiv arxiv;
        for (const auto *id : {"2601.00001", "2601.00002", "2601.00003", "2601.00004", "2601.00005"})
            arxiv.addPaper(id, QString("Paper Number ") + QString(id).right(1));
        ResearchStore store(arxiv.directory.filePath("data"));
        QString error;
        store.setUnattended();
        QVERIFY2(store.initialize(&error), qPrintable(error));
        arxiv.configure(store);
        auto *ai = qobject_cast<AiService *>(store.ai());
        QVERIFY(ai->setApiKey("claude", "sk-ant-intake"));
        QSignalSpy web(qobject_cast<ForYou *>(store.forYou()), &ForYou::webRequested);
        PaperIntake intake(&store);
        const auto unsorted = [&](const QString &id) {
            const auto url = store.paperUrlFor(id, {});
            return !url.isEmpty() && store.documentOrganization(url)["collections"].toStringList().isEmpty();
        };
        // Its API does not answer (asked twice): the first page tells the title, and the ID is kept.
        arxiv.api = 429;
        auto result = take(intake, {"2601.00001"})[0].toMap();
        QCOMPARE(result["state"].toString(), QString("added"));
        QCOMPARE(result["title"].toString(), QString("Paper Number 1"));
        QCOMPARE(arxiv.asked(), QStringList({"/api/query", "/api/query", "/pdf/2601.00001"}));
        // The switch is off: nothing went to the AI, and nothing is said about it.
        QVERIFY(unsorted("2601.00001"));
        QVERIFY(!result.contains("note"));
        // The PDF cannot be had now: later, not failed; no web tab is asked for.
        arxiv.api = 200;
        arxiv.pdf = 503;
        const auto later = take(intake, {"2601.00002"});
        QCOMPARE(later[0].toMap()["state"].toString(), QString("later"));
        QCOMPARE(PaperIntake::exitCode(later), PaperIntake::later);
        QVERIFY(!store.hasPaper("2601.00002", {}));
        QCOMPARE(web.size(), 0);
        arxiv.pdf = 200;
        // On, but this computer's AI was never agreed to: nothing is sent.
        QVERIFY(store.setSetting("library.fileAdded", "1"));
        result = take(intake, {"2601.00002"})[0].toMap();
        QCOMPARE(result["state"].toString(), QString("added"));
        QVERIFY(result["note"].toString().contains("not set up"));
        QVERIFY(!arxiv.asked().contains("/v1/messages"));
        // An error, an answer that never comes, and a name only this paper would fit: Unsorted, and added all the same.
        ai->giveConsent("claude");
        arxiv.server.status = 500;
        result = take(intake, {"2601.00003"})[0].toMap();
        QCOMPARE(result["state"].toString(), QString("added"));
        QVERIFY(!result["note"].toString().isEmpty());
        QVERIFY(unsorted("2601.00003"));
        arxiv.server.status = 200;
        arxiv.server.keepOpen = true;
        QVERIFY(store.setSetting("library.fileAddedMs", "300"));
        result = take(intake, {"2601.00004"})[0].toMap();
        QCOMPARE(result["note"].toString(), QString("The AI did not answer."));
        QVERIFY(unsorted("2601.00004"));
        QVERIFY(!ai->busy());
        arxiv.server.keepOpen = false;
        QVERIFY(store.setSetting("library.fileAddedMs", "20000"));
        arxiv.answer("{\"groups\": [{\"name\": \"Paper number 5\", \"papers\": [\"p1\"]}]}");
        take(intake, {"2601.00005"});
        QVERIFY(unsorted("2601.00005"));
        QVERIFY(store.collections().isEmpty());
        // Asked for again, a paper still in Unsorted gets its collection.
        arxiv.answer("{\"groups\": [{\"name\": \"Numbers\", \"papers\": [\"p1\"]}]}");
        result = take(intake, {"2601.00005"})[0].toMap();
        QCOMPARE(result["state"].toString(), QString("already"));
        QCOMPARE(result["collection"].toString(), QString("Numbers"));
        QVERIFY(ai->clearApiKey("claude"));
    }
    void codexFilesPapersThoughNoWindowAskedWhoIsSignedIn()
    {
        FakeArxiv arxiv;
        arxiv.addPaper("2601.00001", "Paper Number 1");
        arxiv.addPaper("2601.00002", "Paper Number 2");
        qputenv("OWELK_CODEX", QByteArray(QUICK_TEST_SOURCE_DIR) + "/fake_codex.py");
        qputenv("FAKE_CODEX_SIGNED_IN", "1");
        qputenv("FAKE_CODEX_ANSWER", "{\"groups\": [{\"name\": \"Numbers\", \"papers\": [\"p1\"]}]}");
        const auto tidy = qScopeGuard([] {
            qunsetenv("FAKE_CODEX_SIGNED_IN");
            qunsetenv("FAKE_CODEX_ANSWER");
        });
        ResearchStore store(arxiv.directory.filePath("data"));
        QString error;
        store.setUnattended();
        QVERIFY2(store.initialize(&error), qPrintable(error));
        arxiv.configure(store);
        store.setSetting("ai.provider", "codex");
        store.setSetting("library.fileAdded", "1");
        qobject_cast<AiService *>(store.ai())->giveConsent("codex");
        PaperIntake intake(&store);
        // Two requests at once are done one after the other.
        QVariantList second;
        bool done = false;
        QVariantList first;
        intake.add({"2601.00001"}, [&](const QVariantList &added) { first = added; });
        intake.add({"2601.00002"}, [&](const QVariantList &added) {
            second = added;
            done = true;
        });
        QTRY_VERIFY_WITH_TIMEOUT(done, 20000);
        QCOMPARE(first[0].toMap()["collection"].toString(), QString("Numbers"));
        QVERIFY(first[0].toMap()["created"].toBool());
        QCOMPARE(second[0].toMap()["collection"].toString(), QString("Numbers"));
        QVERIFY(!second[0].toMap()["created"].toBool());
    }
    void theCommandAddsWithoutAWindow()
    {
#ifndef OWELK_PROGRAM
        QSKIP("Only where the app is built.");
#else
        FakeArxiv arxiv;
        arxiv.addPaper("2601.00002", "Doppler Odometry");
        const auto data = arxiv.directory.filePath("data");
        QString error;
        {
            ResearchStore store(data);
            QVERIFY2(store.initialize(&error), qPrintable(error));
            arxiv.configure(store);
        }
        const auto command = [&](const QStringList &arguments, QByteArray *out) {
            QProcess process;
            auto environment = QProcessEnvironment::systemEnvironment();
            // As a service has it before anyone logs in: no display.
            for (const auto *name : {"DISPLAY", "WAYLAND_DISPLAY"}) environment.remove(name);
#ifdef Q_OS_LINUX
            environment.remove("QT_QPA_PLATFORM");
#endif
            process.setProcessEnvironment(environment);
            QSignalSpy finished(&process, &QProcess::finished);
            process.start(OWELK_PROGRAM, QStringList{"--data-dir", data, "--add"} + arguments);
            if (!finished.wait(30000)) return -1;
            *out = process.readAllStandardOutput();
            return process.exitCode();
        };
        QByteArray out;
        QCOMPARE(command({"2601.00002"}, &out), 0);
        const auto result = QJsonDocument::fromJson(out.trimmed()).object();
        QCOMPARE(result["state"].toString(), QString("added"));
        QCOMPARE(result["title"].toString(), QString("Doppler Odometry"));
        QCOMPARE(command({}, &out), 1);
        ResearchStore store(data);
        QVERIFY2(store.initialize(&error), qPrintable(error));
        QVERIFY(store.hasPaper("2601.00002", {}));
        QVERIFY(!store.recoveredFromCrash());
#endif
    }
    void collectionNamesMatchHoweverTheyAreWritten()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        const auto diffusion = store.createCollection("Diffusion Models"), slam = store.createCollection("SLAM"),
                   analysis = store.createCollection("Data Analysis"), surveys = store.createCollection("로봇 학습"),
                   cpp = store.createCollection("C++");
        for (const auto *name :
            {"Diffusion Models", "diffusion models", " Diffusion  Model ", "Diffusion-Models", "DiffusionModels"})
            QCOMPARE(store.collectionLike(name), diffusion);
        QCOMPARE(store.collectionLike("slam"), slam);
        QCOMPARE(store.collectionLike("Data analysis"), analysis);
        QCOMPARE(store.collectionLike("로봇학습"), surveys);
        QCOMPARE(store.collectionLike("C++"), cpp);
        for (const auto *name : {"", " - ", "Diffusion", "Latent Diffusion Models", "C"})
            QVERIFY2(store.collectionLike(name).isEmpty(), name);
        // Inside the collection being shown first; then the name written the same way.
        const auto inside = store.createCollection("diffusion model", slam);
        QCOMPARE(store.collectionLike("Diffusion Models", slam), inside);
        QCOMPARE(store.collectionLike("Diffusion Models"), diffusion);
        const auto same = store.createCollection("Diffusion-Model");
        QCOMPARE(store.collectionLike("diffusion-model"), same);
        QCOMPARE(store.collectionLike("Diffusion Models"), diffusion);
    }
    void serviceKeepsThinkingApartFromTheAnswer()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        server.chunks = {MockServer::sse("content_block_start",
                             {{"type", "content_block_start"}, {"content_block", QJsonObject{{"type", "thinking"}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"},
                    {"delta", QJsonObject{{"type", "thinking_delta"}, {"thinking", "Weighing the evidence."}}}}),
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"},
                    {"delta", QJsonObject{{"type", "text_delta"}, {"text", "The answer."}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->giveConsent("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-thinking-test"));
        QSignalSpy finished(ai, &AiService::finished), thinking(ai, &AiService::thinking);
        ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"}, {"question", "Why?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 10000);
        QCOMPARE(thinking.size(), 1);
        QCOMPARE(server.seen[0].body["thinking"].toObject()["display"].toString(), QString("summarized"));
        // Stored beside the answer, not in it.
        const auto threadId = finished[0][2].toMap()["threadId"].toString();
        auto messages = store.aiThread(threadId)["messages"].toList();
        const auto answer = messages[1].toMap();
        QCOMPARE(answer["content"].toString(), QString("The answer."));
        QCOMPARE(answer["context"].toMap()["thinking"].toString(), QString("Weighing the evidence."));
        QVERIFY(answer["context"].toMap()["thinkingSeconds"].toInt() >= 1);
        // A follow-up resends the answer without its reasoning; turned off, no summary is asked for.
        store.setSetting("ai.showThinking", "0");
        ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"threadId", threadId}, {"action", "ask"},
            {"question", "And then?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 10000);
        const auto followUp = server.seen.last().body;
        QCOMPARE(followUp["messages"].toArray()[1].toObject()["content"].toString(), QString("The answer."));
        QVERIFY(!QJsonDocument(followUp).toJson().contains("Weighing"));
        QVERIFY(!followUp.contains("thinking"));
        ai->clearApiKey("claude");
    }
    void droppedTextIsExplainedWithoutAPaper()
    {
        // Text dropped on the desktop pet: no paper, no question; the passage names the conversation and
        // the AI explains it at the reader's level.
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        server.chunks = {MockServer::sse("content_block_delta",
                             {{"type", "content_block_delta"},
                                 {"delta", QJsonObject{{"type", "text_delta"}, {"text", "They add up to one."}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->giveConsent("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-explain-test"));
        QSignalSpy finished(ai, &AiService::finished);
        ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "explain"},
            {"selection", "The attention   weights sum to one."}, {"question", ""}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 10000);
        const auto threadId = finished[0][2].toMap()["threadId"].toString();
        QCOMPARE(store.aiThread(threadId)["title"].toString(), QString("The attention weights sum to one."));
        const auto request = QJsonDocument(server.seen[0].body).toJson();
        QVERIFY(request.contains("Help me understand this material."));
        QVERIFY(request.contains("The attention   weights sum to one."));
        QVERIFY(request.contains("a student new to this field"));
        ai->clearApiKey("claude");
    }
    void chatsAreNamedByTheirFirstAnswer()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        server.chunks = {
            MockServer::sse("content_block_delta",
                {{"type", "content_block_delta"},
                    {"delta",
                        QJsonObject{{"type", "text_delta"},
                            {"text", "Radar waves pass through fog.\n<chat_title>\"안개 속 레이더.\"</chat_title>"}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->giveConsent("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-title-test"));
        QSignalSpy finished(ai, &AiService::finished);
        // The first answer names the chat, in the same request; the name is not part of the answer.
        ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"},
            {"question", "레이더는 안개를 어떻게 통과하나요?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 10000);
        const auto threadId = finished[0][2].toMap()["threadId"].toString();
        QCOMPARE(store.aiThread(threadId)["title"].toString(), QString("안개 속 레이더"));
        QCOMPARE(finished[0][1].toString(), QString("Radar waves pass through fog."));
        QCOMPARE(server.seen.size(), 1);
        QVERIFY(server.seen[0].body["system"].toString().contains("<chat_title>"));
        // Later turns keep the name (also one the reader gave): no naming asked, a stray block taken out.
        QVERIFY(store.renameAiThread(threadId, "My radar notes"));
        ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"}, {"threadId", threadId},
            {"question", "더 자세히"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 10000);
        QCOMPARE(store.aiThread(threadId)["title"].toString(), QString("My radar notes"));
        QVERIFY(!server.seen[1].body["system"].toString().contains("<chat_title>"));
        QVERIFY(!finished[1][1].toString().contains("chat_title"));
        // A translation keeps its plain name.
        ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "translate"},
            {"selection", "Radar waves pass through fog."}, {"question", ""}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 3, 10000);
        QVERIFY(!server.seen[2].body["system"].toString().contains("<chat_title>"));
        QCOMPARE(
            store.aiThread(finished[2][2].toMap()["threadId"].toString())["title"].toString(), QString("Translate"));
        ai->clearApiKey("claude");
    }
    void attachedFiguresAreNamedAndSymbolsAreKept()
    {
        QTemporaryDir directory;
        const auto pdf = directory.filePath("attach.pdf");
        writeFixture(pdf, "Attach Paper", 2);
        const auto source = QUrl::fromLocalFile(pdf);
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        QVERIFY(store.rememberDocument(source));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        const auto answer = [&](const QString &text) {
            server.chunks = {
                MockServer::sse("content_block_delta",
                    {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", text}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        };
        answer("It shows $x$ [p. 1: \"Research finding 1.1\"].");
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        ai->giveConsent("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-attach-test"));
        store.setSetting("ai.instructions", "Put English terms in brackets.");
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed);
        // A figure from the paper goes with its name; the paper leads the request with its own cache mark.
        const auto image = ai->saveRegionImage(source, 0, QRectF(0.05, 0.5, 0.9, 0.25));
        QVERIFY(!image.isEmpty());
        ai->ask({{"source", source}, {"scope", "paper"}, {"question", "What does the chart compare?"},
            {"imageFiles", QVariantList{image}}, {"imageLabels", QStringList{"Figure 1, page 1"}}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 10000);
        const auto content = server.seen[0].body["messages"].toArray().last().toObject()["content"].toArray();
        QCOMPARE(content[0].toObject()["cache_control"].toObject()["type"].toString(), QString("ephemeral"));
        QVERIFY(content[0].toObject()["text"].toString().contains("<paper_text>"));
        QCOMPARE(content[1].toObject()["type"].toString(), QString("image"));
        QVERIFY(content[2].toObject()["text"].toString().contains("Attached from the paper: Figure 1, page 1."));
        const auto system = server.seen[0].body["system"].toString();
        QVERIFY(system.contains("new to this field"));
        QVERIFY(system.contains("Put English terms in brackets."));
        QVERIFY(finished[0][1].toString().contains("owelk://document/"));
        store.setSetting("ai.explainLevel", "brief");
        ai->ask({{"source", source}, {"scope", "paper"}, {"question", "Again"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 10000);
        QVERIFY(server.seen[1].body["system"].toString().contains("Be brief"));
        store.setSetting("ai.explainLevel", "easy");
        const auto threads = store.aiThreads().size();

        // The paper's symbols: kept for the Symbols tab and hints, not as a conversation.
        answer(
            "```json\n{\"symbols\": [{\"symbol\": \"\\\\omega_m\", \"text\": [\"ωm\"], \"meaning\": \"angular "
            "velocity\", "
            "\"page\": 2, \"quote\": \"the angular velocity from the IMU\", \"background\": false}, {\"symbol\": "
            "\"\\\\mathbf{p}_r\", \"text\": \"𝐩𝑟\", \"meaning\": \"robot position\", \"page\": null, \"background\": "
            "true}]}\n```");
        QSignalSpy notation(ai, &AiService::notationChanged);
        QVERIFY(ai->notation(source).isEmpty());
        ai->findSymbols(source);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 3, 10000);
        QCOMPARE(notation.size(), 1);
        QCOMPARE(finished[2][2].toMap()["symbols"].toInt(), 2);
        QCOMPARE(store.aiThreads().size(), threads);
        const auto symbols = ai->notation(source);
        QCOMPARE(symbols.size(), 2);
        QCOMPARE(symbols[0].toMap()["quote"].toString(), QString("the angular velocity from the IMU"));
        QCOMPARE(symbols[0].toMap()["page"].toInt(), 2);
        // Background knowledge has no page; printed math letters match as plain ones.
        QCOMPARE(symbols[1].toMap()["page"].toInt(), 0);
        QCOMPARE(symbols[1].toMap()["match"].toStringList(), QStringList{"pr"});
        // A list that does not come back is an error, and the kept one stays.
        answer("Sorry, no list.");
        ai->findSymbols(source);
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 1, 10000);
        QCOMPARE(ai->notation(source).size(), 2);
        ai->clearApiKey("claude");
    }
    void glossIsQuickAndKeptNowhere()
    {
        QTemporaryDir directory;
        const auto pdf = directory.filePath("gloss.pdf");
        writeFixture(pdf, "Gloss Paper", 1);
        const auto source = QUrl::fromLocalFile(pdf);
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        server.chunks = {MockServer::sse("content_block_delta",
                             {{"type", "content_block_delta"},
                                 {"delta", QJsonObject{{"type", "text_delta"}, {"text", "**occlusion** — 가림"}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-gloss-test"));
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed);
        // Nothing leaves before the provider was agreed to.
        ai->gloss({{"source", source}, {"page", 0}, {"text", "occlusion"}});
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 1, 5000);
        QVERIFY(server.seen.isEmpty());
        ai->giveConsent("claude");
        // A word: its meaning here, from the fast model, with the sentences around it and no paper.
        ai->gloss({{"source", source}, {"page", 0}, {"text", "occlusion"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 10000);
        QCOMPARE(finished[0][1].toString(), QString("**occlusion** — 가림"));
        const auto body = server.seen[0].body;
        QCOMPARE(body["model"].toString(), QString("claude-haiku-5-5"));
        QVERIFY(!body.contains("thinking"));
        const auto text
            = body["messages"].toArray().last().toObject()["content"].toArray().last().toObject()["text"].toString();
        QVERIFY(text.contains("<selection>\nocclusion\n</selection>"));
        QVERIFY(text.contains("<passage>") && text.contains("occlusion links observation to context"));
        QVERIFY(!text.contains("<paper_text>"));
        QVERIFY(text.contains("what it means in this passage"));
        QVERIFY(store.aiThreads().isEmpty());
        // A passage: its translation; with the model and effort chosen for Gloss.
        ai->setGloss("claude", "claude-sonnet-5-5", "medium");
        QCOMPARE(ai->glossChoice("claude"), QString("claude-sonnet-5-5"));
        ai->gloss({{"source", source}, {"page", 0},
            {"text", "Research finding 1.1: occlusion links observation to context."}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 10000);
        QCOMPARE(server.seen[1].body["model"].toString(), QString("claude-sonnet-5-5"));
        QCOMPARE(server.seen[1].body["output_config"].toObject()["effort"].toString(), QString("medium"));
        ai->setGloss("claude", "", "low");
        QCOMPARE(ai->glossModel("claude"), QString("claude-haiku-5-5"));
        QVERIFY(QJsonDocument(server.seen[1].body).toJson().contains("Translate the selection into Korean"));
        QVERIFY(store.aiThreads().isEmpty());
        ai->clearApiKey("claude");
    }
    void attachedPicturesNobodyNeedsAreCleanedUp()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        const auto folder = store.dataDirectory() + "/ai-attachments";
        QVERIFY(QDir().mkpath(folder));
        const auto make = [&](const QString &name, int daysOld) {
            QFile file(folder + "/" + name);
            if (!file.open(QIODevice::WriteOnly)) return;
            file.write("png");
            file.flush();
            file.setFileTime(QDateTime::currentDateTime().addDays(-daysOld), QFileDevice::FileModificationTime);
        };
        make("kept.png", 3);
        make("orphan.png", 3);
        make("fresh.png", 0);
        const auto thread = store.createAiThread({{"provider", "claude"}, {"model", "m"}, {"title", "Pictures"}});
        QVERIFY(store.appendAiMessage(thread,
            {{"role", "user"}, {"content", "q"}, {"display", "q"},
                {"context",
                    QVariantMap{{"imageFiles", QStringList{QUrl::fromLocalFile(folder + "/kept.png").toString()}}}}}));
        // One a chat shows stays; one nobody refers to goes once a day old; a new one (about to be sent) stays.
        QMetaObject::invokeMethod(ai, "sweepAttachments");
        QTRY_VERIFY_WITH_TIMEOUT(!QFileInfo::exists(folder + "/orphan.png"), 5000);
        QVERIFY(QFileInfo::exists(folder + "/kept.png"));
        QVERIFY(QFileInfo::exists(folder + "/fresh.png"));
    }
    void ollamaOnAnotherComputerAsksFirst()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        const auto sends = [&] {
            for (const auto &row : ai->providers())
                if (row.toMap()["id"] == "ollama") return row.toMap()["sends"].toString();
            return QString();
        };
        // On this computer nothing leaves it: no question.
        QVERIFY(ai->consented("ollama"));
        QCOMPARE(sends(), QString("this computer only"));
        // A host elsewhere (a lab server) receives the text: asked first, and said where.
        QVERIFY(store.setSetting("ai.baseUrl.ollama", "http://192.168.0.20:11434/"));
        QVERIFY(!ai->consented("ollama"));
        QCOMPARE(sends(), QString("Ollama on 192.168.0.20"));
        ai->giveConsent("ollama");
        QVERIFY(ai->consented("ollama"));
        QVERIFY(store.setSetting("ai.baseUrl.ollama", "http://localhost:11434/"));
        QCOMPARE(sends(), QString("this computer only"));
    }
    void messagesKeepTheirOrder()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        const auto thread = store.createAiThread({{"title", "Quick"}, {"provider", "claude"}, {"model", "m"}});
        const auto said = [&] {
            QStringList list;
            for (const auto &value : store.aiThread(thread)["messages"].toList())
                list << value.toMap()["content"].toString();
            return list;
        };
        // Many saved within a millisecond are still read as they were saved.
        QStringList expected;
        const auto add = [&](const QString &role, const QString &content) {
            QVERIFY(store.appendAiMessage(thread, {{"role", role}, {"content", content}}));
            expected << content;
        };
        for (int i = 0; i < 50; ++i) {
            add("user", "Q" + QString::number(i));
            add("assistant", "A" + QString::number(i));
        }
        QCOMPARE(said(), expected);
        // So is one saved after a message from a computer whose clock is an hour ahead.
        {
            const auto name = QUuid::createUuid().toString();
            {
                auto database = QSqlDatabase::addDatabase("QSQLITE", name);
                database.setDatabaseName(directory.filePath("data/owelk.sqlite3"));
                QVERIFY(database.open());
                QSqlQuery query(database);
                query.prepare("UPDATE ai_messages SET created_at=? WHERE content='A49'");
                query.addBindValue(QDateTime::currentDateTimeUtc().addSecs(3600).toString(Qt::ISODateWithMs));
                QVERIFY(query.exec());
                QCOMPARE(query.numRowsAffected(), 1);
            }
            QSqlDatabase::removeDatabase(name);
        }
        add("user", "Q50");
        add("assistant", "A50");
        QCOMPARE(said(), expected);
    }

    void codeIsReadFromGitHubAndLinked()
    {
        // Only a GitHub repository's own address is read.
        QCOMPARE(CodeRepository::name("https://github.com/lab/net.torch"), QString("lab/net.torch"));
        QVERIFY(CodeRepository::name("https://gitlab.com/lab/net").isEmpty());
        QVERIFY(CodeRepository::name("https://github.com/lab/net/../../x").isEmpty());
        // Files named as the paper speaks come first; tests, copies of other projects and huge files never.
        const QList<CodeRepository::File> files{{"README.md", 900}, {"setup.py", 500}, {"utils/plot.py", 900},
            {"src/graph_attention.py", 4000}, {"src/other.py", 4000}, {"tests/test_model.py", 4000},
            {"third_party/model.py", 4000}, {"model.py", 9000000}, {"data/a.bin", 10}};
        const auto chosen = CodeRepository::choose(files, "Graph attention. The graph attention layer.");
        QCOMPARE(chosen, (QStringList{"src/graph_attention.py", "src/other.py", "utils/plot.py"}));

        QTemporaryDir directory;
        const auto pdf = directory.filePath("code.pdf");
        writeFixture(pdf, "Code Paper", 2);
        const auto source = QUrl::fromLocalFile(pdf);
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        QVERIFY(store.rememberDocument(source));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server, github;
        const auto answer = [&server](const QString &text) {
            server.chunks = {
                MockServer::sse("content_block_delta",
                    {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", text}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        };
        const QString commit(40, 'a');
        int status = 200;
        github.route = [&](const QString &path) -> MockServer::Reply {
            if (status != 200) return {status, "application/json", "{}"};
            if (path == "/repos/lab/net/commits/HEAD") return {200, "text/plain", commit.toLatin1()};
            if (path == "/repos/lab/net/git/trees/" + commit + "?recursive=1")
                return {200, "application/json",
                    R"({"tree":[{"path":"src","type":"tree"},{"path":"README.md","type":"blob","size":20},)"
                    R"({"path":"src/my model.py","type":"blob","size":600},)"
                    R"({"path":"data.bin","type":"blob","size":9}]})"};
            if (path == "/lab/net/" + commit + "/README.md") return {200, "text/plain", "# The net"};
            if (path == "/lab/net/" + commit + "/src/my%20model.py") return {200, "text/plain", "class Net:\n    pass\n"};
            return {404, "text/plain", "none"};
        };
        auto base = github.base().toString();
        base.chop(1);
        store.setSetting("code.apiBaseUrl", base);
        store.setSetting("code.rawBaseUrl", base);
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->setProvider("claude");
        ai->giveConsent("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-code-test"));
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed);
        const QVariantMap spec{{"action", "code"}, {"scope", "paper"}, {"source", source},
            {"repository", "https://github.com/lab/net"}, {"label", "Explain Code"}};
        answer("See [code: src/my model.py], not [code: made/up.py:L3]. Lines [code: src/my model.py:L1-L2, L2] "
               "and [code: src/my model.py:L40-L50].");
        ai->ask(spec);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 10000);
        // The paper and the code went together; the answer links the real file at that commit and lists what was read.
        const auto sent = finished[0][2].toMap()["prompt"].toString();
        QVERIFY(sent.contains("<paper_text>"));
        QVERIFY(sent.contains("<file path=\"src/my model.py\">\n1: class Net:\n2:     pass\n</file>"));
        const auto link = "[src/my model.py](https://github.com/lab/net/blob/" + commit + "/src/my%20model.py)";
        const auto text = finished[0][1].toString();
        QVERIFY2(text.startsWith("See " + link + ", not made/up.py:L3."), qPrintable(text));
        // Lines go to those lines; lines the AI was not given are left off.
        const auto address = "https://github.com/lab/net/blob/" + commit + "/src/my%20model.py";
        QVERIFY2(text.contains("Lines [src/my model.py:1-2](" + address + "#L1-L2), [src/my model.py:2](" + address
                     + "#L2) and " + link + "."),
            qPrintable(text));
        QVERIFY(text.contains("**Code read** · 2 of 3 files"));
        QVERIFY(text.endsWith("- " + link));
        const auto thread = finished[0][2].toMap()["threadId"].toString();
        const auto asked = store.aiThread(thread)["messages"].toList()[0].toMap();
        QVERIFY(asked["context"].toMap()["attachments"].toStringList().contains("code"));
        // A follow-up reads nothing again, and its files are links too, without the list.
        const auto requests = github.seen.size();
        answer("It is in [code: src/my model.py].");
        ai->ask(
            {{"action", "ask"}, {"source", source}, {"scope", "none"}, {"question", "Where?"}, {"threadId", thread}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 10000);
        QCOMPARE(finished[1][1].toString(), "It is in " + link + ".");
        QCOMPARE(github.seen.size(), requests);
        // Asked again, the same goes out without reading GitHub.
        ai->ask({{"action", "code"}, {"source", source}, {"scope", "none"}, {"resend", asked["content"]},
            {"resendContext", asked["context"]}, {"repository", "https://github.com/lab/net"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 3, 10000);
        QCOMPARE(github.seen.size(), requests);
        QVERIFY(finished[2][1].toString().contains("**Code read**"));
        // A repository that is not there: said, and nothing goes to the AI.
        const auto questions = server.seen.size();
        status = 404;
        ai->ask(spec);
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 1, 10000);
        QVERIFY(failed[0][1].toString().contains("private or no longer"));
        // Stopped while reading: nothing goes out either.
        status = 200;
        const int stopped = ai->ask(spec);
        QSignalSpy progress(ai, &AiService::progress);
        QTRY_VERIFY_WITH_TIMEOUT(!progress.isEmpty(), 10000);
        ai->cancel(stopped);
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 2, 10000);
        QTest::qWait(300);
        QCOMPARE(server.seen.size(), questions);
        QVERIFY(!ai->busy());
    }

    void askedAgainSendsWhatWasSentAndBranchesKeepTheTurns()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        const auto answer = [&server](const QString &text) {
            server.chunks = {
                MockServer::sse("content_block_delta",
                    {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", text}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        };
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->giveConsent("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-again-test"));
        QSignalSpy finished(ai, &AiService::finished);
        const QVariantMap base{{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"}};
        answer("First answer");
        auto first = base;
        first.insert({{"question", "What is it?"}, {"selection", "The selected words"}});
        ai->ask(first);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 5000);
        const auto thread = finished[0][2].toMap()["threadId"].toString();
        answer("Second answer");
        auto second = base;
        second.insert({{"question", "And then?"}, {"threadId", thread}, {"quote", "A quoted line"}});
        ai->ask(second);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 5000);
        auto messages = store.aiThread(thread)["messages"].toList();
        QCOMPARE(messages.size(), 4);
        const auto asked = messages[2].toMap();
        QVERIFY(asked["content"].toString().contains("A quoted line"));
        QCOMPARE(asked["context"].toMap()["action"].toString(), QString("ask"));
        // Asked again: the turn goes, and exactly what was sent then goes again after the turns before it.
        QVERIFY(!store.truncateAiThread(thread, "missing"));
        QVERIFY(store.truncateAiThread(thread, asked["id"].toString()));
        QCOMPARE(store.aiThread(thread)["messages"].toList().size(), 2);
        answer("Better answer");
        auto again = base;
        again.insert({{"question", "And then?"}, {"threadId", thread}, {"resend", asked["content"]},
            {"resendContext", asked["context"]}, {"scope", "none"}});
        ai->ask(again);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 3, 5000);
        const auto sent = server.seen.last().body["messages"].toArray();
        QCOMPARE(sent.size(), 3);
        QString lastText;
        for (const auto &block : sent.last().toObject()["content"].toArray())
            if (block.toObject()["type"].toString() == "text") lastText += block.toObject()["text"].toString();
        if (lastText.isEmpty()) lastText = sent.last().toObject()["content"].toString();
        QCOMPARE(lastText, asked["content"].toString());
        messages = store.aiThread(thread)["messages"].toList();
        QCOMPARE(messages.size(), 4);
        QCOMPARE(messages[2].toMap()["content"], asked["content"]);
        QCOMPARE(messages[2].toMap()["display"].toString(), QString("And then?"));
        QCOMPARE(messages[2].toMap()["context"].toMap()["quote"].toString(), QString("A quoted line"));
        QCOMPARE(messages[3].toMap()["content"].toString(), QString("Better answer"));
        // A new chat from the first answer: those turns, in order, in the same Thread; the original stays whole.
        const auto fork = store.forkAiThread(thread, messages[1].toMap()["id"].toString());
        QVERIFY(!fork.isEmpty());
        const auto branch = store.aiThread(fork), original = store.aiThread(thread);
        QCOMPARE(branch["title"].toString(), "Branch · " + original["title"].toString());
        QCOMPARE(branch["folder"], original["folder"]);
        const auto copied = branch["messages"].toList();
        QCOMPARE(copied.size(), 2);
        QCOMPARE(copied[0].toMap()["content"], messages[0].toMap()["content"]);
        QCOMPARE(copied[1].toMap()["content"].toString(), QString("First answer"));
        QVERIFY(copied[0].toMap()["id"] != messages[0].toMap()["id"]);
        QCOMPARE(original["messages"].toList().size(), 4);
        // A branch of a branch keeps one prefix.
        QCOMPARE(
            store.aiThread(store.forkAiThread(fork, copied[1].toMap()["id"].toString()))["title"], branch["title"]);
    }

    void suggestedQuestionsAreKeptApartFromTheAnswer()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        server.chunks = {MockServer::sse("content_block_delta",
                             {{"type", "content_block_delta"},
                                 {"delta",
                                     QJsonObject{{"type", "text_delta"},
                                         {"text",
                                             "The answer.\n\n<followups>\n- What comes next?\n2. Why "
                                             "so?\n</followups>\n"}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->giveConsent("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-next-test"));
        QSignalSpy finished(ai, &AiService::finished);
        const QVariantMap base{{"provider", "claude"}, {"model", "claude-opus-5-5"}};
        auto ask = base;
        ask.insert({{"action", "ask"}, {"question", "What is it?"}});
        ai->ask(ask);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 5000);
        QVERIFY(server.seen.last().body["system"].toString().contains("<followups>"));
        // The answer is what is shown, copied and sent again; the questions go with it.
        QCOMPARE(finished[0][1].toString(), QString("The answer."));
        const auto messages = store.aiThread(finished[0][2].toMap()["threadId"].toString())["messages"].toList();
        QCOMPARE(messages[1].toMap()["content"].toString(), QString("The answer."));
        QCOMPARE(messages[1].toMap()["context"].toMap()["followUps"].toStringList(),
            QStringList({"What comes next?", "Why so?"}));
        // Not for a translation, nor when turned off.
        auto translate = base;
        translate.insert({{"action", "translate"}, {"selection", "Ein Satz."}});
        ai->ask(translate);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 5000);
        QVERIFY(!server.seen.last().body["system"].toString().contains("<followups>"));
        store.setSetting("ai.followUps", "0");
        ai->ask(ask);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 3, 5000);
        QVERIFY(!server.seen.last().body["system"].toString().contains("<followups>"));
    }

    void stoppedAnswersKeepWhatArrived()
    {
        QTemporaryDir directory;
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        auto *ai = qobject_cast<AiService *>(store.ai());
        MockServer server;
        server.keepOpen = true;
        server.chunks = {MockServer::sse("content_block_delta",
            {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Half an "}}}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        ai->giveConsent("claude");
        QVERIFY(ai->setApiKey("claude", "sk-ant-stop-test"));
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed), delta(ai, &AiService::delta);
        const int request
            = ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"}, {"question", "Go on"}});
        QTRY_COMPARE_WITH_TIMEOUT(delta.size(), 1, 10000);
        ai->cancel(request);
        // The text so far is kept as the answer, marked as stopped.
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 5000);
        QCOMPARE(failed.size(), 0);
        QVERIFY(finished[0][2].toMap()["stopped"].toBool());
        const auto messages = store.aiThread(finished[0][2].toMap()["threadId"].toString())["messages"].toList();
        QCOMPARE(messages.size(), 2);
        QCOMPARE(messages[1].toMap()["content"].toString(), QString("Half an "));
        QVERIFY(messages[1].toMap()["context"].toMap()["stopped"].toBool());
        // Stopped before any text: nothing is stored.
        server.chunks = {};
        const int empty
            = ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"}, {"question", "Wait"}});
        QTRY_VERIFY_WITH_TIMEOUT(server.seen.size() == 2, 5000);
        ai->cancel(empty);
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 1, 5000);
        QCOMPARE(failed[0][1].toString(), QString("Stopped."));
        int stored = 0;
        for (const auto &thread : store.aiThreads()) stored += thread.toMap()["messages"].toInt();
        QCOMPARE(stored, 2);
        // The connection ends before the answer does (no closing event): what arrived is kept, marked as such.
        server.keepOpen = false;
        server.chunks = {MockServer::sse("content_block_delta",
            {{"type", "content_block_delta"}, {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Cut short"}}}})};
        ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"}, {"question", "More"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 5000);
        QVERIFY(finished[1][2].toMap()["interrupted"].toBool());
        QVERIFY(!finished[1][2].toMap()["cutOff"].toBool());
        const auto cut = store.aiThread(finished[1][2].toMap()["threadId"].toString())["messages"].toList();
        QVERIFY(cut.last().toMap()["context"].toMap()["interrupted"].toBool());
        // Owelk closing: answers still coming are kept, the question too when nothing had come yet (marked closed),
        // and a later question in that conversation does not send the unanswered one again.
        server.keepOpen = true;
        server.chunks = {};
        auto seenBefore = server.seen.size();
        ai->ask(
            {{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"}, {"question", "Before closing"}});
        QTRY_VERIFY_WITH_TIMEOUT(server.seen.size() == seenBefore + 1, 5000);
        ai->closeAll();
        QVERIFY(!ai->busy());
        const auto closed = store.aiThreads("Before closing");
        QCOMPARE(closed.size(), 1);
        const auto closedId = closed[0].toMap()["id"].toString();
        const auto kept = store.aiThread(closedId)["messages"].toList();
        QCOMPARE(kept.size(), 2);
        QVERIFY(kept[1].toMap()["content"].toString().isEmpty());
        QVERIFY(kept[1].toMap()["context"].toMap()["closed"].toBool());
        server.keepOpen = false;
        server.chunks = {MockServer::sse("content_block_delta",
                             {{"type", "content_block_delta"},
                                 {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Answered"}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        seenBefore = server.seen.size();
        ai->ask({{"provider", "claude"}, {"model", "claude-opus-5-5"}, {"action", "ask"},
            {"question", "After reopening"}, {"threadId", closedId}});
        QTRY_VERIFY_WITH_TIMEOUT(server.seen.size() == seenBefore + 1, 5000);
        const auto sent = QJsonDocument(server.seen.last().body).toJson();
        QVERIFY(sent.contains("After reopening"));
        QVERIFY(!sent.contains("Before closing"));
        QTRY_COMPARE_WITH_TIMEOUT(store.aiThread(closedId)["messages"].toList().size(), 4, 5000);
        ai->clearApiKey("claude");
    }
    void serviceRequiresConsentKeyAndSavesAnswers()
    {
        QTemporaryDir directory;
        const auto pdf = directory.filePath("paper.pdf");
        writeFixture(pdf, "Service Paper");
        ResearchStore store(directory.filePath("data"));
        QString error;
        QVERIFY2(store.initialize(&error), qPrintable(error));
        QVERIFY(store.rememberDocument(QUrl::fromLocalFile(pdf)));
        // The title is read from the PDF in the background.
        QTRY_COMPARE_WITH_TIMEOUT(store.displayName(QUrl::fromLocalFile(pdf)), QString("Service Paper"), 10000);
        auto *ai = qobject_cast<AiService *>(store.ai());
        QVERIFY(ai);
        MockServer server;
        server.chunks = {MockServer::sse("content_block_delta",
                             {{"type", "content_block_delta"},
                                 {"delta", QJsonObject{{"type", "text_delta"}, {"text", "Page answer"}}}}),
            MockServer::sse("message_stop", {{"type", "message_stop"}})};
        store.setSetting("ai.baseUrl.claude", server.base().toString());
        QSignalSpy finished(ai, &AiService::finished), failed(ai, &AiService::failed);
        const QVariantMap spec{{"provider", "claude"}, {"action", "ask"}, {"question", "Summarize this page"},
            {"source", QUrl::fromLocalFile(pdf)}, {"page", 2}, {"scope", "page"}};
        ai->ask(spec);
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 1, 5000);
        QVERIFY(failed[0][1].toString().contains("Review what is sent")); // No consent yet: nothing leaves the Mac.
        QVERIFY(server.seen.isEmpty());
        ai->giveConsent("claude");
        ai->ask(spec);
        QTRY_COMPARE_WITH_TIMEOUT(failed.size(), 2, 5000);
        QVERIFY(failed[1][1].toString().contains("key")); // No key yet.
        QVERIFY(ai->setApiKey("claude", "sk-ant-service-test"));
        QVERIFY(ai->hasApiKey("claude"));
        QVERIFY(store.setting("ai.consent.claude") == "1");
        ai->ask(spec);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 10000);
        QCOMPARE(finished[0][1].toString(), QString("Page answer"));
        // The page's text and the paper's title went into the request.
        const auto text = server.seen[0]
                              .body["messages"]
                              .toArray()[0]
                              .toObject()["content"]
                              .toArray()
                              .last()
                              .toObject()["text"]
                              .toString();
        QVERIFY(text.contains("Title: Service Paper"));
        QVERIFY(text.contains("<page number=\"3\">"));
        QVERIFY(text.contains("Research finding 3.1"));
        // Page text comes with the request to cite places.
        QVERIFY(server.seen[0].body["system"].toString().contains("[p. N: \"exact words\"]"));
        QVERIFY(server.seen[0].body["system"].toString().contains("language of the reader's request"));
        // The answer is kept as a thread: searchable and linked to the paper.
        QCOMPARE(store.searchKnowledge("Page answer").value(0).toMap()["kind"].toString(), QString("ai"));
        QCOMPARE(
            store.backlinks("document", store.documentLinkId(QUrl::fromLocalFile(pdf)))[0].toMap()["kind"].toString(),
            QString("ai"));
        // The answer was stored as a thread; a follow-up sends the earlier turn along and extends the thread.
        const auto threadId = finished[0][2].toMap()["threadId"].toString();
        QVERIFY(!threadId.isEmpty());
        QCOMPARE(store.aiThread(threadId)["messages"].toList().size(), 2);
        ai->ask({{"provider", "claude"}, {"threadId", threadId}, {"action", "ask"}, {"question", "And the method?"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 2, 10000);
        const auto followUp = server.seen.last().body["messages"].toArray();
        QCOMPARE(followUp.size(), 3);
        QCOMPARE(followUp[0].toObject()["role"].toString(), QString("user"));
        QCOMPARE(followUp[1].toObject()["content"].toString(), QString("Page answer"));
        QVERIFY(followUp[2].toObject()["content"].toArray().last().toObject()["text"].toString().endsWith(
            "And the method?"));
        const auto thread = store.aiThread(threadId)["messages"].toList();
        QCOMPARE(thread.size(), 4);
        QCOMPARE(thread[2].toMap()["display"].toString(), QString("And the method?"));
        QCOMPARE(thread[0].toMap()["display"].toString(), QString("Summarize this page"));
        QCOMPARE(store.searchKnowledge("the method").value(0).toMap()["id"].toString(), threadId);
        // A fresh turn (one page translated) goes alone, with its own label, and still joins the thread.
        ai->ask({{"provider", "claude"}, {"threadId", threadId}, {"action", "translate"}, {"scope", "page"},
            {"source", QUrl::fromLocalFile(pdf)}, {"page", 0}, {"fresh", true}, {"label", "Translate page 1"}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 3, 10000);
        QCOMPARE(server.seen.last().body["messages"].toArray().size(), 1);
        QCOMPARE(store.aiThread(threadId)["messages"].toList().size(), 6);
        QCOMPARE(store.aiThread(threadId)["messages"].toList()[4].toMap()["display"].toString(),
            QString("Translate page 1"));
        // The AI filter returns threads only; other targets leave them out.
        const auto aiOnly = store.searchKnowledge("Page", QUrl(), "ai");
        QVERIFY(!aiOnly.isEmpty());
        for (const auto &row : aiOnly) QCOMPARE(row.toMap()["kind"].toString(), QString("ai"));
        for (const auto &row : store.searchKnowledge("Page", QUrl(), "notes"))
            QVERIFY(row.toMap()["kind"].toString() != "ai");
        // An attached JPEG is sent as a PNG, scaled to the vision limit, and noted in the thread.
        const auto photo = directory.filePath("photo.jpg");
        QImage big(3000, 1500, QImage::Format_RGB32);
        big.fill(Qt::darkCyan);
        QVERIFY(big.save(photo, "JPG"));
        ai->ask({{"provider", "claude"}, {"threadId", threadId}, {"action", "ask"}, {"question", "What is this?"},
            {"imageFiles", QVariantList{QUrl::fromLocalFile(photo).toString()}}});
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 4, 10000);
        const auto withImage = server.seen.last().body["messages"].toArray().last().toObject()["content"].toArray();
        QCOMPARE(withImage[0].toObject()["type"].toString(), QString("image"));
        const auto png
            = QByteArray::fromBase64(withImage[0].toObject()["source"].toObject()["data"].toString().toLatin1());
        QCOMPARE(QImage::fromData(png, "PNG").size(), QSize(1568, 784));
        QVERIFY(store.aiThread(threadId)["messages"]
                .toList()[6]
                .toMap()["context"]
                .toMap()["attachments"]
                .toStringList()
                .contains("image"));
        QVERIFY(QFileInfo::exists(photo)); // The reader's file is left as it was.
        // A pasted screenshot is saved under the data folder.
        QImage shot(40, 30, QImage::Format_RGB32);
        shot.fill(Qt::red);
        QGuiApplication::clipboard()->setImage(shot);
        QVERIFY(ai->clipboardHasImage());
        const QUrl pasted(ai->saveClipboardImage());
        QVERIFY(pasted.toLocalFile().startsWith(store.dataDirectory() + "/ai-attachments/"));
        QCOMPARE(QImage(pasted.toLocalFile()).size(), QSize(40, 30));
        QGuiApplication::clipboard()->setText("text only");
        QVERIFY(ai->saveClipboardImage().isEmpty());
        QSignalSpy models(ai, &AiService::modelsLoaded);
        ai->listModels("claude");
        QCOMPARE(models[0][1].toList()[0].toMap()["id"].toString(), QString("claude-opus-5-5"));
        // Page citations in an answer about the paper become links to the page and the quoted words.
        server.chunks
            = {MockServer::sse("content_block_delta",
                   {{"type", "content_block_delta"},
                       {"delta",
                           QJsonObject{{"type", "text_delta"},
                               {"text", "Occlusion matters [p. 3: \u201cResearch finding 3.1\u201d]; see [p. 4]."}}}}),
                MockServer::sse("message_stop", {{"type", "message_stop"}})};
        ai->ask(spec);
        QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 5, 10000);
        const auto paper = store.documentLinkId(QUrl::fromLocalFile(pdf));
        QVERIFY(finished[4][1].toString().contains(
            "[p. 3](owelk://document/" + paper + "#page=3&q=Research%20finding%203.1)"));
        QVERIFY(finished[4][1].toString().contains("[p. 4](owelk://document/" + paper + "#page=4)"));
        QCOMPARE(store.purgeAiThreads({threadId}), 1);
        QVERIFY(store.aiThread(threadId).isEmpty());
        QVERIFY(ai->clearApiKey("claude"));
        QVERIFY(!ai->hasApiKey("claude"));
    }
};

QTEST_MAIN(AiTest)
#include "AiTest.moc"
