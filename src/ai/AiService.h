#pragma once

#include <QHash>
#include <QObject>
#include <QPointer>
#include <QVariantList>
#include <QVariantMap>
#include <memory>

class AiProvider;
class ChatGptAccount;
class CodeRepository;
class CodexBridge;
class QNetworkAccessManager;
class ResearchStore;

// Reading help from an AI provider: builds the request from the paper, page, selection, images and
// notes, streams the answer, and keeps keys in the Keychain. Nothing is sent before the user agreed
// to what a provider receives (consent is per provider).
class AiService final : public QObject {
    Q_OBJECT
    Q_PROPERTY(QVariantList providers READ providers NOTIFY providersChanged)
    Q_PROPERTY(QString provider READ provider WRITE setProvider NOTIFY providersChanged)
    Q_PROPERTY(bool busy READ busy NOTIFY busyChanged)
public:
    explicit AiService(ResearchStore *store, QObject *parent = nullptr);
    ~AiService() override;
    // id, name, kind (api | local | account), sends (where data goes), configured, model.
    QVariantList providers() const;
    QString provider() const;
    void setProvider(const QString &id);
    bool busy() const { return !m_running.isEmpty(); }

    Q_INVOKABLE QString model(const QString &provider) const;
    Q_INVOKABLE void setModel(const QString &provider, const QString &model);
    Q_INVOKABLE bool setApiKey(const QString &provider, const QString &key);
    Q_INVOKABLE bool hasApiKey(const QString &provider) const;
    Q_INVOKABLE bool clearApiKey(const QString &provider);
    // Where keys are kept on this system, for Settings.
    Q_INVOKABLE QString keyStorage() const;
    Q_INVOKABLE bool consented(const QString &provider) const;
    // Attached pictures no chat refers to, a day old or more, are deleted (runs a little after start).
    Q_INVOKABLE void sweepAttachments();
    // Ollama's host is this computer (localhost, 127.0.0.1, ::1).
    bool ollamaIsLocal() const;
    Q_INVOKABLE void giveConsent(const QString &provider);
    // spec: provider, action (ask|translate), question, source, page (0-based), scope (selection|page|
    // paper|library|none), selection, quote, noteIds, imageFiles and imageLabels (what each image is, for
    // images from a paper). Returns a request id.
    // repository: a GitHub repository's address, whose README and main files are read for this question (action code
    // explains them beside the paper).
    // threadId continues a conversation (earlier turns are sent along); empty starts a new thread.
    Q_INVOKABLE int ask(const QVariantMap &spec);
    // Gloss: a word or phrase explained as used here, or a passage translated, into the reader's language;
    // quick (a fast model, little reasoning) and kept nowhere. spec: source, page (0-based), text. Only the
    // text and the sentences around it are sent. Streams delta(request, text) and ends with
    // finished(request, text, {model}) or failed.
    Q_INVOKABLE int gloss(const QVariantMap &spec);
    // What Gloss uses with a provider (Settings → AI, or the Gloss popup): a model, or "auto" for a fast one
    // (Claude Haiku; elsewhere the chat model), and a reasoning effort (default low).
    Q_INVOKABLE QString glossModel(const QString &provider) const;
    Q_INVOKABLE QString glossChoice(const QString &provider) const;
    Q_INVOKABLE QString glossEffort(const QString &provider) const;
    Q_INVOKABLE void setGloss(const QString &provider, const QString &model, const QString &effort);
    // The paper's symbols, asked for on request (Document panel › Symbols) and kept per paper and answer
    // language. Ends with notationChanged(source) and finished(request, "", {symbols}), or failed.
    Q_INVOKABLE int findSymbols(const QUrl &source);
    // That list: [{symbol (LaTeX), text (as printed), match (plain forms), meaning, page (1-based, 0:
    // background knowledge), quote (the defining words on that page)}], or [] before it is made.
    Q_INVOKABLE QVariantList notation(const QUrl &source);
    // Models the provider offers: Claude's current lineup, the OpenAI/Ollama/Codex lists from the service.
    Q_INVOKABLE void listModels(const QString &provider);
    Q_INVOKABLE void cancel(int request);
    // Owelk is closing: every answer still being written is stopped and kept in its conversation with what
    // arrived, its question too when nothing had arrived yet (marked closed).
    void closeAll();
    Q_INVOKABLE void testConnection(const QString &provider);
    // Suggest named groups for open tabs. tabs: [{id, title, url, kind, authors, year, opening}].
    // Answered by tabsOrganized(request, groups [{name, tabIds}], error). Nothing is changed here.
    Q_INVOKABLE int organizeTabs(const QVariantList &tabs);
    // Suggest topic collections for papers. papers: [{id, title, authors, year, opening}]; collections:
    // names already in use, which the answer may reuse. Answered by papersOrganized(request,
    // groups [{name, paperIds}], error). Nothing is changed here.
    Q_INVOKABLE int organizePapers(const QVariantList &papers, const QStringList &collections);
    // A comparison table of papers. papers: [{title, authors, year, opening, closing}] (the start and the
    // conclusion of each); aspects: the table's columns. Streams comparisonDelta(request, text) and ends
    // with papersCompared(request, markdown, error).
    Q_INVOKABLE int comparePapers(const QVariantList &papers, const QStringList &aspects);
    // How relevant new papers are to what the reader follows, with one sentence each for why. papers:
    // [{id, title, authors, year, abstract}]; interests: the topics and followed collections, as text.
    // Answered by papersRanked(request, [{id, score (0-100), why}], error). Nothing is changed here.
    Q_INVOKABLE int rankPapers(const QVariantList &papers, const QString &interests);
    // Whether the chosen provider is set up and the reader agreed to send it material.
    bool canSend() const;
    QString providerName() const;
    // Codex app server: account status, ChatGPT sign-in (opens the browser) and sign-out.
    Q_INVOKABLE void refreshCodexAccount();
    Q_INVOKABLE void codexSignIn();
    Q_INVOKABLE void codexSignOut();
    // Sign in with ChatGPT (the plan pays for answers): {signedIn, registered, planUsage, email, pending}; sign-in
    // opens the browser, sign-out also ends the session at OpenAI.
    Q_INVOKABLE QVariantMap chatGptAccount() const;
    Q_INVOKABLE void chatGptSignIn();
    Q_INVOKABLE void chatGptSignOut();
    // A pasted screenshot: saved under the data folder and returned as a file URL (empty if none).
    bool clipboardHasImage() const;
    Q_INVOKABLE QString saveClipboardImage();
    // A picture a chat question carried, here: its path as saved (another computer's, for a synced chat) when it is
    // not on this computer, the copy sync brought into this computer's AI attachments folder.
    Q_INVOKABLE QUrl attachmentHere(const QUrl &file) const;
    // A region of a PDF page (page-relative), drawn sharp enough to read and saved like a pasted image:
    // a figure attached from its preview. Returns a file URL, or empty.
    Q_INVOKABLE QString saveRegionImage(const QUrl &source, int page, const QRectF &region);
    // Part (view-relative) of a screenshot of a view, such as a web page, saved the same way.
    Q_INVOKABLE QString saveViewImage(const QImage &image, const QRectF &region);

signals:
    void providersChanged();
    void busyChanged();
    void started(int request, const QString &threadId, const QString &provider, const QString &model, bool truncated);
    void delta(int request, const QString &text);
    // Summarized reasoning while the answer is prepared (kept with the answer, never resent).
    void thinking(int request, const QString &text);
    // What a long preparation is doing ("Reading each paper in full · 2 of 5 done"), shown until the answer.
    void progress(int request, const QString &text);
    void finished(int request, const QString &text, const QVariantMap &details);
    void failed(int request, const QString &error);
    void connectionTested(const QString &provider, bool ok, const QString &detail);
    void tabsOrganized(int request, const QVariantList &groups, const QString &error);
    void papersOrganized(int request, const QVariantList &groups, const QString &error);
    void comparisonDelta(int request, const QString &text);
    void papersCompared(int request, const QString &markdown, const QString &error);
    void papersRanked(int request, const QVariantList &ranking, const QString &error);
    void codexAccountChanged(const QVariantMap &account);
    void chatGptAccountChanged(const QVariantMap &account);
    // models: [{id, name}]
    void modelsLoaded(const QString &provider, const QVariantList &models);
    void notationChanged(const QUrl &source);

private:
    QString keyAccount(const QString &provider) const;
    QUrl baseUrl(const QString &provider) const;
    AiProvider *createProvider(const QString &provider, QString *error);
    QString attachmentDirectory() const;
    void run(int request, const QString &provider, const QVariantMap &spec, const QVariantMap &prepared);
    // <data>/ai-symbols/<paper and language>.json
    QString symbolsFile(const QUrl &source) const;
    void finishSymbols(int request, const QVariantMap &spec, const QString &answer, const QString &provider,
        const QString &model, bool stopped);
    // The paper's repository, read from GitHub before the request goes out (spec.repository).
    void readCode(int request, const QString &provider, const QVariantMap &spec, const QVariantMap &prepared);
    // "Ask your library": search terms from the question (one short request), then the matching passages.
    void retrieveLibrary(int request, const QString &provider, QVariantMap spec, QVariantMap prepared);
    // How many characters of papers one request can carry: what the provider's models read at once, less the
    // conversation sent with it (as the chat apps do: papers go whole while they fit).
    int paperRoom(const QString &provider, const QString &threadId) const;
    // The papers searched instead of sent whole (an overview of each and the passages that answer the question):
    // the chat's own paper and those attached; a collection's are found by the search itself.
    QVariantMap searchInstead(QVariantMap spec, const QUrl &source, const QList<QUrl> &others) const;
    // Papers too long for one request, searched instead (from ask, or after the AI refused them as too long).
    void searchTooLong(int request, const QString &provider, QVariantMap spec, QVariantMap prepared);
    // "Read each paper in full": a request per paper writes notes on it for the question (a few at a time), then
    // the answer is written from those notes (readNext starts the next paper, or the answer once all are read).
    struct Reading;
    void readEach(int request, const QString &provider, const QVariantMap &spec, const QVariantMap &prepared);
    void readNext(int request, const std::shared_ptr<Reading> &reading);
    // Shared by tab and paper organization: items are named <prefix>1…N in the prompt, and the
    // answer's groups list them under memberKey. reply(request, groups [{name, ids}], error).
    using GroupReply = void (AiService::*)(int, const QVariantList &, const QString &);
    int suggestGroups(const QVariantList &items, const QString &prefix, const QString &memberKey, const QString &idsKey,
        const QString &system, const QString &text, GroupReply reply);
    ResearchStore *m_store;
    QNetworkAccessManager *m_network;
    CodexBridge *m_codex;
    ChatGptAccount *m_chatgpt;
    QHash<int, QPointer<AiProvider>> m_running;
    // The papers being read for a request (Read each paper in full), stopped with it.
    QHash<int, QList<QPointer<AiProvider>>> m_readers;
    // Repositories being read, stopped with their request.
    QHash<int, QPointer<CodeRepository>> m_code;
    bool m_closing = false;
    int m_nextRequest = 0;
    QVariantMap m_codexAccount;
};
