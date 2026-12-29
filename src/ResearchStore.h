#pragma once

#include <QFileInfo>
#include <atomic>
#include <functional>
#include <memory>
#include <QObject>
#include <QHash>
#include <QImage>
#include <QRectF>
#include <QSet>
#include <QSize>
#include <QStringList>
#include <QSqlDatabase>
#include <QThreadPool>
#include <QUrl>
#include <QVariantList>
#include <QVariantMap>

class LibrarySync;
class ForYou;
class LibraryInsights;
class ArxivVersions;
class ReadingClock;
class PaperIndex;
class ReferenceFinder;
class QNetworkAccessManager;
class QPdfDocument;

class ResearchStore final : public QObject {
    Q_OBJECT
    Q_PROPERTY(QVariantMap session READ session NOTIFY homeChanged)
    Q_PROPERTY(QVariantList recentDocuments READ recentDocuments NOTIFY recentDocumentsChanged)
    Q_PROPERTY(bool busy READ busy NOTIFY busyChanged)
    Q_PROPERTY(bool printing READ printing NOTIFY printingChanged)
    // Bumps when undo/redo history changes (for enabling Undo and Redo).
    Q_PROPERTY(int historyRevision READ historyRevision NOTIFY historyChanged)
    Q_PROPERTY(QString dataDirectory READ dataDirectory CONSTANT)
    Q_PROPERTY(QVariantMap continueReading READ continueReading NOTIFY homeChanged)
    Q_PROPERTY(QObject *paperIndex READ paperIndex CONSTANT)
    // Where "[12]", "Fig. 3" and the like point, for papers without working links (ReferenceFinder).
    Q_PROPERTY(QObject *references READ references CONSTANT)
    // Online details lookup, used only from the Paper Details dialog's button.
    Q_PROPERTY(QObject *metadataLookup READ metadataLookup CONSTANT)
    Q_PROPERTY(QObject *ai READ ai CONSTANT)
    Q_PROPERTY(QObject *semantic READ semantic CONSTANT)
    // Keeping this library the same on other computers through a shared folder (LibrarySync.h).
    Q_PROPERTY(QObject *sync READ sync CONSTANT)
    // Summaries and citation counts for Library rows, when the reader turns them on (LibraryInsights.h).
    Q_PROPERTY(QObject *libraryInsights READ libraryInsights CONSTANT)
    // Newer arXiv versions of Library papers, when the reader turns them on (ArxivVersions.h).
    Q_PROPERTY(QObject *arxivVersions READ arxivVersions CONSTANT)
    // New papers in the fields the reader follows (ForYou.h).
    Q_PROPERTY(QObject *forYou READ forYou CONSTANT)
    // Counts time spent reading each paper (ReadingClock.h); readingRevision bumps when stored totals change.
    Q_PROPERTY(QObject *readingClock READ readingClock CONSTANT)
    Q_PROPERTY(int readingRevision READ readingRevision NOTIFY readingSaved)
    Q_PROPERTY(bool backingUp READ backingUp NOTIFY backingUpChanged)
    Q_PROPERTY(bool recoveredFromCrash READ recoveredFromCrash CONSTANT)
    Q_PROPERTY(QString startupMessage READ startupMessage CONSTANT)
    Q_PROPERTY(bool relinking READ relinking NOTIFY relinkingChanged)
    // Copying the Library's outside PDFs into papers/ (ResearchStorePapers.cpp).
    Q_PROPERTY(bool copyingPdfs READ copyingPdfs NOTIFY copyingPdfsChanged)
    // Long work shown in the status bar with a progress bar: [{id, label, done, total}] (total 0: no measure).
    Q_PROPERTY(QVariantList tasks READ tasks NOTIFY tasksChanged)
    Q_PROPERTY(bool fillingDetails READ fillingDetails NOTIFY fillingDetailsChanged)
    Q_PROPERTY(QStringList annotationColors READ annotationColors CONSTANT)
    // Bumped when paper titles or details change; bind to it next to displayName() calls.
    Q_PROPERTY(int documentsRevision READ documentsRevision NOTIFY documentsChanged)

public:
    explicit ResearchStore(const QString &directory, QObject *parent = nullptr);
    ~ResearchStore() override;
    bool initialize(QString *error);
    // The only accepted annotation inks; Theme.annotationInks (src/ui/Theme.cpp) must list the same values.
    static QStringList annotationColors();
    static QString defaultAnnotationColor() { return annotationColors().constFirst(); }
    // "Figure 3: …" / "Table 2 …" next to a captured region (normalised page coordinates), or empty.
    static QString figureCaption(QPdfDocument &document, int page, const QRectF &region);
    QVariantMap session() const;
    QVariantList recentDocuments() const;
    bool busy() const { return m_pending > 0; }
    bool printing() const { return m_printing; }
    QString dataDirectory() const { return m_directory; }
    QObject *paperIndex() const;
    QObject *references() const;
    QObject *metadataLookup() const { return m_lookup; }
    QObject *ai() const { return m_ai; }
    QObject *semantic() const;
    QObject *sync() const;
    QObject *forYou() const;
    QObject *libraryInsights() const;
    QObject *arxivVersions() const;
    QObject *readingClock() const;
    int readingRevision() const { return m_readingRevision; }
    // Time read (ResearchStoreReading.cpp), kept per computer, paper and day in reading_days and added up over
    // computers. recordReading adds seconds read in source on day (yyyy-MM-dd, local time).
    Q_INVOKABLE bool recordReading(const QUrl &source, const QString &day, int seconds);
    // An unread paper is being read after this much reading in all, or with its first annotation.
    static constexpr int readingAfterSeconds = 5 * 60;
    // The last days days up to today: {days: [{day, seconds, papers}] oldest first, streak (days in a row with a
    // minute or more, up to today or yesterday), today, week (seconds, the last seven days), previousWeek (the
    // seven before them)}.
    Q_INVOKABLE QVariantMap readingCalendar(int days) const;
    // The papers read from one day to another (yyyy-MM-dd, both included), longest first: [{documentId, name,
    // seconds, source}]; source is empty for a paper no longer in the Library (removed or in the Trash).
    Q_INVOKABLE QVariantList readingPapers(const QString &from, const QString &to) const;
    // Seconds read in a paper, over all days and computers.
    Q_INVOKABLE int readingSeconds(const QUrl &source) const;
    // Words saved from Gloss (ResearchStoreWords.cpp), kept in the library and synced: the term, what it means
    // there, the sentence it was in, its paper and page. word: {source, page, from, to (the selection, PDF points),
    // term, meaning}; the same term in the same paper again only updates its meaning. Answered by wordSaved.
    Q_INVOKABLE void saveWord(const QVariantMap &word);
    // Newest first, matching query in the term, meaning, sentence or paper name: {id, term, meaning, sentence,
    // documentId, source, paper, page, createdAt}.
    Q_INVOKABLE QVariantList words(const QString &query = QString()) const;
    Q_INVOKABLE bool setWordMeaning(const QString &id, const QString &meaning);
    // Removed words can be put back (Undo) by their IDs.
    Q_INVOKABLE int removeWords(const QVariantList &ids);
    Q_INVOKABLE int restoreWords(const QVariantList &ids);
    // The words (as words() lists them) to a file: "csv" (term, meaning, sentence, paper, page, saved; UTF-8 with
    // a BOM, for spreadsheets) or "anki" (tab-separated front and back, HTML, for Anki's import). The number written,
    // or -1.
    Q_INVOKABLE int exportWords(const QUrl &file, const QString &format, const QString &query = QString());
    static QByteArray wordsCsv(const QVariantList &words);
    static QByteArray wordsAnki(const QVariantList &words);
    // For adding papers from the command line, with no window (call before initialize): only the library is opened.
    // What a launch starts in the background stays off (text index, OCR, meaning search, For You and its AI, daily
    // checks, backups, emptying the Trash) and waits for the next window; syncing works. The mark of an unexpected
    // exit is left as it was.
    void setUnattended() { m_unattended = true; }
    bool unattended() const { return m_unattended; }
    // Papers just added are still being read (their file's hash, which syncing goes by, and their first page).
    bool readingDetails() const { return !m_metadataPending.isEmpty(); }
    // A paper with this arXiv ID that was put in the Trash or taken out of the Library, its PDF still here.
    QUrl removedPaper(const QString &arxiv) const;
    // Whether a paper with this arXiv ID (any version) or DOI is in the Library.
    bool hasPaper(const QString &arxiv, const QString &doi) const { return !paperUrlFor(arxiv, doi).isEmpty(); }
    // That paper's URL, or empty.
    QUrl paperUrlFor(const QString &arxiv, const QString &doi) const;
    // A collection's papers as Semantic Scholar knows them ("ArXiv:2401.12345", "DOI:10.…"), newest first.
    QStringList collectionPaperKeys(const QString &collectionId, int limit) const;
    // The paper a just-added file became: the file itself, or the paper with the same bytes.
    QUrl paperWithFile(const QUrl &file, const QString &sha256) const;
    LibrarySync *librarySync() const { return m_sync; }
    bool relinking() const { return m_relinking; }
    bool copyingPdfs() const { return m_copyingPdfs; }
    // "Keep PDFs in Owelk" (setting library.keepPdfs, on by default): PDFs that are opened, added or
    // downloaded are copied into the data folder's papers/; originals stay untouched.
    bool keepsPdfs() const;
    QString papersFolder() const;
    // A file in folder named from a suggested name (a plain name only: never a folder a server or another
    // computer chose) that nothing uses: no file there, no paper's file or earlier place (redirect), no paper
    // file sync is still bringing. Workers pass their own connection and a copy of the redirects.
    static QString unusedFile(const QSqlDatabase &db, const QHash<QString, QString> &relinks, const QString &folder,
        const QString &suggested);
    Q_INVOKABLE QUrl papersFolderUrl() const;
    // The URL to open for a PDF: the Library's own copy (made now if needed) while PDFs are kept.
    Q_INVOKABLE QUrl adoptPdf(const QUrl &source);
    // A PDF attached to an AI chat from elsewhere (not a Library paper): the same PDF's Library paper when sameBytes
    // and there is one, else the file itself, recorded as a chat attachment that stays out of the Library.
    Q_INVOKABLE QUrl chatAttachment(const QUrl &file, bool sameBytes = true);
    // Whether a PDF is such an attachment (opened, it shows Add to Library; addDocuments makes it a paper).
    Q_INVOKABLE bool chatOnly(const QUrl &source) const;
    // Opened by the reader (a file, a drop, Finder): a chat attachment becomes a Library paper. Links from a chat open
    // it as it is. Whether it was one.
    Q_INVOKABLE bool keepInLibrary(const QUrl &source);
    // Chat attachments nothing uses any more (no chat, even in the Trash; no answer or note pointing at them; no
    // marks, links, collections or tags): {count, names, bytes of Owelk's copies}, and removing them (Settings ›
    // Library › Files). Their records go on every computer; the reader's own files stay.
    QStringList unusedChatAttachments() const;
    Q_INVOKABLE QVariantMap chatAttachmentCleanup() const;
    Q_INVOKABLE int cleanUpChatAttachments();
    // Library papers whose file is still outside papers/, and copying them in (one by one, each
    // only after its copy matched byte for byte, like Locate Original PDF).
    Q_INVOKABLE int outsidePdfCount() const;
    Q_INVOKABLE void copyPdfsIntoLibrary();
    // Papers to and from the Trash (ResearchStorePapers.cpp); deleting for good removes their annotations
    // and sends a PDF Owelk keeps to the system Trash.
    Q_INVOKABLE int deletePapers(const QVariantList &sources);
    Q_INVOKABLE int restorePapers(const QVariantList &sources);
    Q_INVOKABLE int purgePapers(const QVariantList &sources);
    // One Trash for papers, notes and AI conversations (ResearchStoreTrash.cpp), newest first. Rows:
    // {kind: paper|note|ai, id, title, detail, trashedAt, daysLeft (-1: kept), url (papers)}. Items are
    // rows (or {kind, id}). After trash.days (default 30; 0 keeps them) they are deleted for good.
    Q_INVOKABLE QVariantList trash() const;
    Q_INVOKABLE int trashCount() const;
    Q_INVOKABLE int restoreFromTrash(const QVariantList &items);
    Q_INVOKABLE int deleteForGood(const QVariantList &items);
    Q_INVOKABLE int emptyTrash();
    // Notes (not in the Trash) linking to these items: their links stop opening once they are gone.
    Q_INVOKABLE int notesLinkingTo(const QVariantList &items) const;
    Q_INVOKABLE int trashDays() const;
    void purgeExpired();
    // The text index keeps only papers in the Library: entries for papers removed or deleted (here or,
    // through sync, on another computer) are dropped. Answers how many.
    int pruneIndex();
    Q_INVOKABLE QUrl resolvedSource(const QUrl &source) const;
    Q_INVOKABLE void requestRelink(const QUrl &source);
    Q_INVOKABLE void relinkSource(const QUrl &source, const QUrl &candidate);

    Q_INVOKABLE bool saveSession(const QVariantMap &state);
    Q_INVOKABLE bool rememberDocument(const QUrl &url);
    Q_INVOKABLE bool removeRecentDocument(const QUrl &url);
    Q_INVOKABLE QString fileName(const QUrl &url) const;
    // A local file URL as a path in the platform's own form (C:\Users\… on Windows), or the URL text.
    Q_INVOKABLE QString localPath(const QUrl &url) const;
    // A path (any platform form) as a file URL.
    Q_INVOKABLE QUrl fileUrl(const QString &path) const;
    // Show in Finder / Show in Folder: the paper's file selected in the file manager (FileReveal).
    Q_INVOKABLE void showInFolder(const QUrl &source) const;
    // Paper title when known, otherwise the file name.
    Q_INVOKABLE QString displayName(const QUrl &source) const;
    Q_INVOKABLE QVariantMap documentDetails(const QUrl &source) const;
    Q_INVOKABLE bool updateDocumentDetails(const QUrl &source, const QVariantMap &details);
    // Forget edits and read the details from the PDF again.
    Q_INVOKABLE void resetDocumentDetails(const QUrl &source);
    // unread | reading | read. Five minutes read or a first annotation move a paper from unread to reading
    // (startReading); opening it does not.
    Q_INVOKABLE bool setReadingState(const QUrl &source, const QString &state);
    Q_INVOKABLE bool setFavorite(const QUrl &source, bool favorite);
    // Stop offering one copy for another for this exact file version, from any of its copies.
    Q_INVOKABLE bool keepDuplicate(const QUrl &source);
    // Read the existing copy instead: the duplicate leaves Recent Papers, the existing copy is reopened (and
    // no longer offers the one set aside).
    Q_INVOKABLE bool useExistingCopy(const QUrl &duplicate, const QUrl &existing);

    // Library organisation (ResearchStoreLibrary.cpp). Filters: see libraryDocuments().
    Q_INVOKABLE QVariantList libraryDocuments(const QVariantMap &filter = {}) const;
    Q_INVOKABLE QVariantList collections() const;
    // Last opened on this computer: notes, AI conversations ("ai") and collections, most recent first
    // (a note or conversation also counts when it was last changed; a collection when one of its papers
    // was last opened). Rows: note {id, title}, ai {id, title, paper}, collection {id, name, count}.
    Q_INVOKABLE void markOpened(const QString &kind, const QString &id);
    Q_INVOKABLE QVariantList recentItems(const QString &kind, int limit) const;
    // Papers in no collection (the Library's Unsorted view).
    Q_INVOKABLE int unsortedCount() const;
    // Papers with no title, authors or year (the Library's Missing Details view): {count, lookable}, lookable
    // being those with a DOI or arXiv ID to look them up by.
    Q_INVOKABLE QVariantMap missingDetails() const;
    // Looks those up on arXiv or Crossref, one at a time (by DOI or arXiv ID only, never by title, which can
    // find another paper), and fills only what is empty. Asked for by the reader; nothing else is sent.
    Q_INVOKABLE void fillMissingDetails();
    Q_INVOKABLE void stopFillingDetails();
    bool fillingDetails() const { return m_fillRequest >= 0 || !m_fillQueue.isEmpty(); }
    // The pause between two lookups (three times as long after arXiv's, which asks for 3 s); tests set 0.
    int detailsPauseMs = 1000;
    // Modifier keys of the current input event (list rows: Cmd/Ctrl-click and Shift-click select).
    Q_INVOKABLE int keyboardModifiers() const;
    // Adds (or removes) several papers at once.
    Q_INVOKABLE bool setDocumentsCollection(const QVariantList &sources, const QString &collectionId, bool member);
    // Adds PDFs to the Library (and to a collection, if given) without opening them; their details and
    // text are read in the background. Returns how many were added.
    Q_INVOKABLE int addDocuments(const QVariantList &sources, const QString &collectionId = QString());
    // Takes papers out of the Library: lists, recent papers, collections, tags and the text index.
    // The PDF file and annotations stay; opening the file again brings the paper back.
    Q_INVOKABLE int removeFromLibrary(const QVariantList &sources);
    // Adds every PDF under a folder (subfolders included; hidden files and links skipped), found in
    // the background. With foldersAsCollections, the folder and its subfolders become a collection
    // tree (existing ones with the same name are reused) under parentCollection. Files are not moved.
    // Answered by folderImported(request, added, collections, error).
    Q_INVOKABLE int importFolder(const QUrl &folder, const QString &parentCollection, bool foldersAsCollections);
    Q_INVOKABLE bool isFolder(const QUrl &url) const
    {
        return url.isLocalFile() && QFileInfo(url.toLocalFile()).isDir();
    }
    // Collections where similar papers already are, for a paper in none of them (or to add more):
    // answered by collectionsSuggested(request, source, [{id, name}]). No AI; the related-papers
    // search, cached until the library changes.
    Q_INVOKABLE int suggestCollections(const QUrl &source);
    // The collection a suggested name stands for (its id, or empty): the same words, whatever their case, spacing,
    // hyphens and plurals ("diffusion model" is "Diffusion Models"). One inside parentId comes first.
    Q_INVOKABLE QString collectionLike(const QString &name, const QString &parentId = QString()) const;
    Q_INVOKABLE QString createCollection(const QString &name, const QString &parentId = QString());
    Q_INVOKABLE bool renameCollection(const QString &id, const QString &name);
    Q_INVOKABLE bool deleteCollection(const QString &id);
    Q_INVOKABLE bool setDocumentCollection(const QUrl &source, const QString &collectionId, bool member);
    Q_INVOKABLE QVariantList tags() const;
    Q_INVOKABLE bool setDocumentTags(const QUrl &source, const QStringList &names);
    Q_INVOKABLE QVariantMap documentOrganization(const QUrl &source) const;
    Q_INVOKABLE bool setExcludedFromIndex(const QUrl &source, bool excluded);
    Q_INVOKABLE bool excludedFromIndex(const QUrl &source) const;

    // Standalone Markdown notes and links between knowledge objects (ResearchStoreNotes.cpp).
    // Link kinds: note, highlight (any annotation), document, ai. Note bodies link with owelk://<kind>/<id>.
    Q_INVOKABLE QString createNote(const QString &title = QString(), const QString &body = QString());
    Q_INVOKABLE QVariantMap note(const QString &id) const;
    Q_INVOKABLE bool saveNote(const QString &id, const QString &title, const QString &body);
    // A note rewritten as a whole (an AI proposal the reader applied, or its undo). An editor showing it
    // saves its own typing first (noteReplacing), so what is replaced is current. Answers the title and
    // body it had, for Undo; empty when the note is gone.
    Q_INVOKABLE QVariantMap replaceNote(const QString &id, const QString &title, const QString &body);
    Q_INVOKABLE QVariantList notes(bool trashed = false) const;
    Q_INVOKABLE bool deleteNote(const QString &id);
    Q_INVOKABLE bool restoreNote(const QString &id);
    Q_INVOKABLE bool purgeNote(const QString &id);
    // A note with neither title nor text is deleted outright (a New Note left as it was); false otherwise.
    Q_INVOKABLE bool discardEmptyNote(const QString &id);
    // Adds Markdown at the end of a note (a blank line before it). A note open with unsaved edits
    // takes the same text through noteAppended, so neither side loses words.
    Q_INVOKABLE bool appendToNote(const QString &noteId, const QString &markdown);
    // Takes a note's links to this paper and to its annotations out of its text (their words stay).
    Q_INVOKABLE bool unlinkNote(const QString &noteId, const QUrl &source);
    Q_INVOKABLE bool addLink(
        const QString &fromKind, const QString &fromId, const QString &toKind, const QString &toId);
    Q_INVOKABLE QVariantMap linkTarget(const QString &kind, const QString &id) const;
    Q_INVOKABLE QVariantList backlinks(const QString &kind, const QString &id) const;
    // Papers and notes related to a paper, computed on request: meaning vectors when meaning search
    // is on, otherwise the paper's distinctive words. Answered by relatedFound(request, papers, notes).
    Q_INVOKABLE int relatedTo(const QUrl &source);
    // The opening of a paper's indexed text (for tab organization); empty when not indexed yet.
    Q_INVOKABLE QString paperOpening(const QUrl &source, int characters = 400);
    // From the paper's text index: its start (abstract, introduction) and its conclusion.
    // Papers this one cites and papers citing it, from Semantic Scholar (only when asked; a month's cache).
    // Answered by citationsLoaded(request, source, {references, citedBy, cached, error}); each row has
    // title, year, authors, doi, arxiv, citations, url and inLibrary (the file, when it is in the Library).
    // cachedOnly answers from the cache or with {notLoaded: true}, never touching the network.
    Q_INVOKABLE int loadCitations(const QUrl &source, bool refresh = false, bool cachedOnly = false);
    // Passages from the Library for a question: the best pages for the terms (at most two per paper),
    // each as {n, documentId, source, title, year, page (0-based), excerpt}.
    // With a collection, only its papers (and those of its sub-collections).
    // Passages for a question: from a collection (and these papers too), from these papers, or (neither given)
    // from the whole library.
    QVariantList libraryPassages(const QStringList &terms, int limit, const QString &collection = QString(),
        const QStringList &documents = QStringList());
    // Every paper a question is about (these papers and a collection's, up to 40), each with its beginning and
    // conclusion from the index, sharing about `characters`; left: how many more there were.
    QVariantList paperOverviews(
        const QString &collection, const QStringList &documents, int characters, int *left = nullptr);
    // The papers a question is about that are in the Library, as (document, file): these papers first, then the
    // collection's (with its subcollections).
    QList<QPair<QString, QUrl>> askedPapers(const QString &collection, const QStringList &documents) const;
    // How many papers a question about these sources and the collection is about (for Read each paper in full).
    Q_INVOKABLE int askedPaperCount(const QString &collection, const QVariantList &sources);
    Q_INVOKABLE QVariantMap paperExcerpt(const QUrl &source, int opening = 5000, int closing = 2500);
    // Encrypted PDFs: the viewer hands over a password that worked, so indexing, annotations,
    // printing and AI can open the file too. keep: also store it in the system keyring.
    Q_INVOKABLE void rememberPdfPassword(const QUrl &source, const QString &password, bool keep);
    Q_INVOKABLE QString pdfPassword(const QUrl &source) const;
    // OCR for scanned pages with the installed Tesseract: found, program, languages, installed, enabled.
    Q_INVOKABLE QVariantMap ocrStatus() const;
    Q_INVOKABLE void setOcr(bool enabled, const QString &languages);
    // Backups: a folder with the library database and its files (see ResearchStoreBackup.cpp).
    Q_INVOKABLE void backUp(const QString &folder);
    Q_INVOKABLE QString checkBackup(const QString &folder) const;
    // Exports (new files only): a paper's annotations as Markdown; every note as a
    // Markdown file; BibTeX for papers (sources: file URLs).
    Q_INVOKABLE QString exportPaperMarkdown(const QUrl &source, const QString &folder);
    Q_INVOKABLE int exportNotesMarkdown(const QString &folder);
    Q_INVOKABLE QString bibtex(const QVariantList &sources) const;
    // Copies these papers as a reference list in "ieee" or "apa" style. Journal or conference details come from
    // doi.org (only the DOI, or arXiv's DOI, is sent) and are kept in <data>/csl; offline or without a DOI, from
    // the Library's own details. Answered by citationsCopied and a message.
    Q_INVOKABLE void copyCitations(const QVariantList &sources, const QString &style);
    Q_INVOKABLE bool exportBibTeX(const QVariantList &sources, const QString &file);
    Q_INVOKABLE bool scheduleRestore(const QString &folder);
    bool backingUp() const { return m_backingUp; }
    // Unsaved editor text, kept so a crash does not lose it.
    Q_INVOKABLE bool saveDraft(const QString &key, const QString &text);
    Q_INVOKABLE QString draft(const QString &key) const;
    Q_INVOKABLE void clearDraft(const QString &key);
    bool recoveredFromCrash() const { return m_recovered; }
    QString startupMessage() const { return m_startupMessage ? m_startupMessage() : QString(); }
    // Applies a restore staged by scheduleRestore; call before the database is opened.
    static bool applyPendingRestore(const QString &directory, std::function<QString()> *message);
    // Notes sharing the words of this note (local, immediate).
    Q_INVOKABLE QVariantList relatedNotes(const QString &noteId) const;
    Q_INVOKABLE QVariantList linkCandidates(const QString &query) const;
    Q_INVOKABLE QString documentLinkId(const QUrl &source);
    // Markdown as rich text: links in linkColor, LaTeX math ($…$, $$…$$, \(…\), \[…\]) as images in
    // textColor at the text's pixel size (see MathRenderer.h). A link to an AI conversation deleted for
    // good reads "Deleted conversation" in mutedColor. A lineHeight above 100 (percent of the font's own
    // line) spaces lines, paragraphs and headings to match, for reading at length (AI answers).
    Q_INVOKABLE QString markdownHtml(const QString &markdown, const QString &linkColor,
        const QString &textColor = QString(), int pixelSize = 0, const QString &mutedColor = QString(),
        int lineHeight = 0) const;
    // Plain text of rich text made by markdownHtml (a selection's HTML), with formulas as their LaTeX.
    Q_INVOKABLE QString plainTextWithMath(const QString &html) const;
    // "[title](owelk://kind/id)" for inserting into a note.
    Q_INVOKABLE QString markdownLink(const QString &kind, const QString &id) const;
    // AI conversations (ResearchStoreAi.cpp). A thread keeps its turns; message: role, content (sent),
    // display (typed), context, model, provider.
    Q_INVOKABLE QString createAiThread(const QVariantMap &thread);
    Q_INVOKABLE bool appendAiMessage(const QString &threadId, const QVariantMap &message);
    // Newest (last opened or answered) first, each with its paper (document, paper) and its folder ("" when
    // unfiled). With words, only conversations whose title, questions or answers contain them. (The interface
    // calls a conversation a chat and a folder of chats a Thread.)
    Q_INVOKABLE QVariantList aiThreads(const QString &words = QString()) const;
    // Folders of conversations: id, name (a paper's or collection's own folder shows its current name until
    // renamed), paper (its source, for a paper's folder), createdAt, updatedAt.
    Q_INVOKABLE QVariantList aiFolders() const;
    Q_INVOKABLE QString createAiFolder(const QString &name);
    Q_INVOKABLE bool renameAiFolder(const QString &id, const QString &name);
    // The folder goes; its conversations stay, unfiled.
    Q_INVOKABLE bool deleteAiFolder(const QString &id);
    // Into a folder ("" takes them out of any); answers how many moved.
    Q_INVOKABLE int moveAiThreads(const QStringList &ids, const QString &folderId);
    // Threads › Manual: chat or Thread ID → its place (lower first); the places sync with the rest.
    Q_INVOKABLE bool placeAiThreads(const QVariantMap &positions);
    Q_INVOKABLE bool placeAiFolders(const QVariantMap &positions);
    // Conversations to the Trash (trashed true) or back (false), and deleted for good.
    Q_INVOKABLE int trashAiThreads(const QStringList &ids, bool trashed = true);
    Q_INVOKABLE int purgeAiThreads(const QStringList &ids);
    // A thread with its messages; trashed while it is in the Trash.
    Q_INVOKABLE QVariantMap aiThread(const QString &id) const;
    Q_INVOKABLE bool renameAiThread(const QString &id, const QString &title);
    // The message and every one after it go (a question asked again or edited replaces its turn).
    Q_INVOKABLE bool truncateAiThread(const QString &id, const QString &fromMessageId);
    // A new conversation with this one's turns up to and including the message, in the same Thread; its id.
    Q_INVOKABLE QString forkAiThread(const QString &id, const QString &throughMessageId);
    Q_INVOKABLE bool appendNoteLink(const QString &noteId, const QString &kind, const QString &id);
    int documentsRevision() const { return m_documentsRevision; }
    Q_INVOKABLE bool sameSource(const QUrl &first, const QUrl &second) const { return first == second; }
    Q_INVOKABLE void highlightText(const QUrl &source, int page, const QPointF &from, const QPointF &to,
        const QString &expectedText, const QString &color = defaultAnnotationColor());
    Q_INVOKABLE void commentText(const QUrl &source, int page, const QPointF &from, const QPointF &to,
        const QString &expectedText, const QString &body, const QString &color = defaultAnnotationColor());
    Q_INVOKABLE bool updateHighlight(const QString &id, const QString &color, const QString &body);
    Q_INVOKABLE void saveAnnotation(const QUrl &source, int page, const QVariantMap &annotation);
    // A picture's size in pixels (HEIC too), to place it on a page with its own shape; empty when unreadable.
    Q_INVOKABLE QSize annotationImageSize(const QUrl &image) const;
    // What an annotation kind is called in lists and undo labels ("area" is a marked Region).
    Q_INVOKABLE static QString annotationName(const QString &kind);
    Q_INVOKABLE QUrl annotationPreviewUrl(const QUrl &source) const
    {
        return QUrl(QStringLiteral("image://annotation/")
            + QString::fromLatin1(
                source.toEncoded().toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals)));
    }
    // without: annotation kinds to leave off the paper; "comment" also covers the notes of highlights.
    Q_INVOKABLE void printDocument(
        const QUrl &source, const QString &fingerprint, int pages, const QStringList &without = {});
    // Printing without dialogs, into a PDF file (tests).
    void printDocumentTo(const QUrl &source, const QString &fingerprint, int pages, const QString &pdfFile,
        const QStringList &without = {});
    // A copy of the PDF with Owelk's annotations as standard PDF annotations (needs qpdf in the build).
    Q_INVOKABLE void exportAnnotatedPdf(const QUrl &source, const QString &fingerprint, const QString &file);
    Q_INVOKABLE bool canExportAnnotatedPdf() const;
    Q_INVOKABLE int loadHighlights(const QUrl &source);
    Q_INVOKABLE bool removeHighlight(const QString &id);
    // An eraser's swipe: these annotations go together, quietly, and one undo brings them all back. Returns how
    // many went.
    Q_INVOKABLE int eraseAnnotations(const QStringList &ids, const QString &label = QStringLiteral("Erase"));
    // Marks an AI answer proposed (a reading guide): {page (0-based), quote, color, body} each, kept as highlights
    // with comments on the paper, together (one undo). origin is "threadId/messageId", the answer they came from.
    // A quote is kept only where its whole words are found once on that page (or the page before or after) and do
    // not overlap a mark already there. Answered through aiMarksAdded.
    Q_INVOKABLE void addAiMarks(const QUrl &source, const QString &origin, const QVariantList &marks);
    // The marks that answer made that are still on the paper, and taking them off together (one undo).
    Q_INVOKABLE QStringList aiMarks(const QString &origin) const;
    Q_INVOKABLE int removeAiMarks(const QString &origin);
    // The ink for a kind of passage a reading guide marks: claim, term, method or result.
    Q_INVOKABLE static QString aiMarkColor(const QString &type);
    // Undo/redo the last annotation change in this document (Cmd+Z, Cmd+Shift+Z).
    Q_INVOKABLE bool undo(const QUrl &source) { return replay(source, false); }
    Q_INVOKABLE bool redo(const QUrl &source) { return replay(source, true); }
    Q_INVOKABLE bool canUndo(const QUrl &source) const;
    Q_INVOKABLE bool canRedo(const QUrl &source) const;
    int historyRevision() const { return m_historyRevision; }
    // Where an annotation sits (a DocumentAnchor; see ResearchStoreAnchors.cpp). openHighlight is the
    // one way to show it: verify the source, then move the reader there.
    QVariantMap anchor(const QString &id) const;
    // A place an AI answer cites ([p. N: "exact words"]): the paper opens at that page and the words
    // light up once found (answered through passageReady; nothing more happens when they are not found).
    Q_INVOKABLE void revealPassage(const QUrl &source, int page, const QString &phrase);
    // Where a quoted phrase sits on a page, in page-relative coordinates; empty when it is not there.
    // Case, spacing and line-end hyphens are ignored; a long quote is matched by its opening words.
    static QRectF passageRegion(QPdfDocument &pdf, int page, const QString &phrase);
    // Annotations made on another copy of this PDF (a publisher that stamps each download changes the
    // bytes) are hidden. Those that still fit this copy (their page exists and their words are on it)
    // move here. Returns {moved, misfits} (or {error}); while some do not fit, nothing changes unless
    // removeMisfits (the reader agreed), which deletes those and moves the rest.
    Q_INVOKABLE QVariantMap adoptAnnotations(const QUrl &source, bool removeMisfits = false);
    Q_INVOKABLE void openHighlight(const QString &id);
    Q_INVOKABLE void copyText(const QString &text);
    // Show a status message from QML through the same channel as store messages.
    Q_INVOKABLE void notify(const QString &text) { emit message(text); }
    // Long work for the status bar (also from QML: web downloads). The same id updates one entry.
    QVariantList tasks() const;
    Q_INVOKABLE void startTask(const QString &id, const QString &label, double total = 0);
    Q_INVOKABLE void progressTask(const QString &id, double done, double total, const QString &label = QString());
    Q_INVOKABLE void finishTask(const QString &id);
    Q_INVOKABLE int listFolder(const QUrl &folder);
    Q_INVOKABLE QVariantMap readingPosition(const QUrl &source) const;
    // Plain preferences in the settings table (download folder, search engine, AI language, …).
    Q_INVOKABLE QString setting(const QString &key, const QString &fallback = QString()) const;
    Q_INVOKABLE bool setSetting(const QString &key, const QString &value);
    // Where a web download should be saved: the chosen folder (default ~/Downloads) and a name that
    // never overwrites an existing file. Returns directory, fileName and url.
    // PDFs go to papers/ while PDFs are kept in Owelk.
    Q_INVOKABLE QVariantMap downloadTarget(const QString &suggestedName, bool pdf = false) const;
    // File names from paper details: the parts chosen in Settings › Library › Paper names (pdfNames.parts, e.g.
    // "author,year,title,-arxiv": order, "-" for off), as on; the title alone by default.
    QStringList fileNameParts() const;
    // How a sample paper would be named with these parts (the settings preview).
    Q_INVOKABLE QString sampleFileName(const QStringList &parts) const;
    // A PDF just downloaded into the PDF folder is named from its paper ("Title.pdf" by default) when the
    // web.pdfNames setting is "title" (the default) and the PDF names its paper clearly. Answered by
    // downloadNamed(file, named) with the file to open, the same one when the name stays.
    Q_INVOKABLE void nameDownloadedPdf(const QUrl &file);
    // Owelk's own copies of these papers (in its PDF folder) renamed after their titles, as downloads are;
    // files elsewhere and papers without a title keep their names. Notes and annotations stay with the
    // paper. Answers how many files were renamed.
    Q_INVOKABLE int renamePapersToTitles(const QVariantList &sources);
    // Whether a paper's file is one of Owelk's own copies (the ones Rename to Title may rename).
    Q_INVOKABLE bool keptByOwelk(const QUrl &source) const;
    // scopeUrls: optional list of paper URLs (library filters); null searches everything.
    Q_INVOKABLE QVariantList searchKnowledge(const QString &query, const QUrl &source = QUrl(),
        const QString &target = "all", const QVariant &scopeUrls = QVariant()) const;
    // Same results as searchKnowledge, computed off the UI thread; answered by knowledgeFound(request, rows).
    Q_INVOKABLE int searchKnowledgeAsync(const QString &query, const QUrl &source = QUrl(),
        const QString &target = "all", const QVariant &scopeUrls = QVariant());
    QVariantMap continueReading() const;

signals:
    void highlightsChanged();
    void documentsChanged();
    // A paper the reader marked as read here (not one read on another computer).
    void markedRead(const QUrl &source);
    void settingsChanged();
    void notesChanged();
    void noteAppended(const QString &noteId, const QString &markdown);
    void noteReplacing(const QString &noteId);
    void linksChanged();
    void relatedFound(int request, const QVariantList &papers, const QVariantList &notes);
    void collectionsSuggested(int request, const QUrl &source, const QVariantList &suggestions);
    void folderImported(int request, int added, int collections, const QString &error);
    void citationsLoaded(int request, const QUrl &source, const QVariantMap &result);
    // incomplete: papers copied without their journal or conference (no DOI, or doi.org not reached).
    void citationsCopied(const QString &text, int incomplete);
    void ocrChanged();
    void backingUpChanged();
    void backupFinished(bool ok, const QString &path, const QString &message);
    void annotatedPdfExported(bool ok, const QString &file);
    void aiThreadsChanged();
    // The opened file has the same bytes as another library entry that still exists.
    void duplicateFound(const QUrl &source, const QUrl &existing, const QString &existingTitle);
    void highlightSaved(const QString &id, const QUrl &source);
    // hidden: annotations kept for another copy of this PDF (its bytes differ), not shown.
    void highlightsLoaded(int request, const QUrl &source, const QVariantList &highlights, const QString &error,
        const QString &fingerprint, int hidden);
    void annotationSaved(const QString &id);
    void annotationFinished(bool success, const QString &id);
    // results: one {status: added | missing | overlap, id} for each mark asked, in order; error when none could be.
    void aiMarksAdded(const QString &origin, const QVariantList &results, const QString &error);
    void recentDocumentsChanged();
    void busyChanged();
    void printingChanged();
    void historyChanged();
    void message(const QString &text);
    void downloadNamed(const QUrl &file, const QUrl &named);
    void knowledgeFound(int request, const QVariantList &results);
    void sourceReady(const QUrl &source, int page, const QRectF &region);
    // Words an AI answer cites, found on their page (revealPassage).
    void passageReady(const QUrl &source, int page, const QRectF &region);
    void folderLoaded(int requestId, const QUrl &folder, const QVariantList &entries, const QString &error);
    void homeChanged();
    void readingSaved();
    void wordsChanged();
    // updated: the term was in that paper's words already; its meaning is the newer one now.
    void wordSaved(const QString &id, bool updated);
    void relinkingChanged();
    void copyingPdfsChanged();
    void tasksChanged();
    void fillingDetailsChanged();
    // Papers moved to the Trash: their open tabs close.
    void papersDeleted(const QVariantList &sources);
    void relinkRequested(const QUrl &source);
    void sourceRelinked(const QUrl &source, const QUrl &candidate);
    void relinkFinished(bool success, const QString &detail);

private:
    bool placeAi(const QString &table, const QVariantMap &positions);
    friend class ForYou; // Its tables live in the library.
    void saveTextSelection(const QUrl &source, int page, const QPointF &from, const QPointF &to,
        const QString &expectedText, const QString &color, const QString &kind = "highlight",
        const QString &body = QString());
    // Saved data is keyed by document ID; QML keeps passing file URLs.
    QString findDocument(const QUrl &source) const;
    QString ensureDocument(const QUrl &source);
    QString ensureWebDocument(const QUrl &page, const QString &title);
    void loadDocumentNames();
    void syncNoteLinks(const QString &noteId, const QString &body);
    void rememberTitle(const QUrl &url, const QString &title);
    // A paper's shown name from its details (pdfNames.parts); a web page's title as it is.
    void rememberPaperName(const QUrl &url);
    void refreshMetadata(const QString &id, const QUrl &url, bool force, bool checkDuplicate = false);
    void reportDuplicate(const QString &id, const QUrl &url, const QString &hash);
    bool answerDuplicates(const QString &id);
    // These papers and a collection's (with its subcollections); empty with neither, for the whole library.
    QStringList askedDocuments(const QString &collection, const QStringList &documents) const;
    void announceDocumentsChanged();
    static bool adoptDocumentIds(QSqlDatabase &db, QString *error);
    QVariantMap canonicalState(const QVariantMap &state) const;
    bool applyRelink(const QUrl &source, const QUrl &candidate, const QString &hash, QString *error);
    QHash<QString, QString> m_relinks;
    bool m_relinking = false;
    bool m_copyingPdfs = false;
    QList<QVariantMap> m_tasks;
    // Missing details being looked up: what is left, the request out, and the count so far.
    QList<QVariantMap> m_fillQueue;
    int m_fillRequest = -1;
    bool m_fillAfterArxiv = false;
    int m_fillTotal = 0, m_fillDone = 0, m_fillFilled = 0, m_fillFailures = 0;
    void fillNextDetails();
    void detailsLookedUp(int request, const QVariantMap &details, const QString &error);
    void endFillingDetails(const QString &note);
    // progress(done) is called after each file (on the worker); once stop is set the rest stay as they are.
    static QStringList adoptPdfFiles(const QString &directory, const QString &papers,
        const QHash<QString, QString> &relinks, const QStringList &paths, const std::function<void(int)> &progress = {},
        const std::atomic_bool *stop = nullptr);
    // Same-bytes files met earlier in one batch reuse that copy.
    QUrl adoptPdf(const QUrl &source, QHash<QString, QUrl> *batch);
    // Redirects that end at this file (its paper deleted for good): the files they came from open as themselves.
    void forgetRelinksTo(const QUrl &target);
    static QString defaultPapersFolder(const QString &directory);
    void relocatePapers();
    QString m_papers;
    QString m_directory;
    QString m_connection;
    QSqlDatabase m_database;
    // Writes (annotations, relink, print) stay ordered on one thread.
    // Read-only source checks and folder listing use their own pool so a click never waits behind a save.
    QThreadPool m_workers;
    QThreadPool m_verifiers;
    QThreadPool m_metadataWorkers;
    // Copying PDFs in and importing folders (long, file by file, reporting progress to this object): at quit
    // they stop after the file they are on, and the store waits for them before it goes.
    QThreadPool m_fileWorkers;
    std::shared_ptr<std::atomic_bool> m_stopping = std::make_shared<std::atomic_bool>(false);
    QHash<QString, QString> m_titles;
    QStringList m_nameParts{QStringLiteral("title")};
    QSet<QString> m_metadataPending;
    QSet<QString> m_duplicateChecks;
    int m_documentsRevision = 0;
    bool m_documentsChangePending = false;
    int m_pending = 0;
    int m_folderRequest = 0;
    int m_highlightRequest = 0;
    int m_knowledgeRequest = 0;
    bool m_printing = false;
    // Undo and redo, per document, for this session: annotation states before and after each change.
    struct HistoryStep {
        QString id, label;
        QVariantMap before, after;
        // More annotations changed in the same step (an eraser's swipe): {id, before, after} each.
        QVariantList more;
    };
    QHash<QString, QList<HistoryStep>> m_undo, m_redo;
    bool m_replaying = false;
    int m_historyRevision = 0;
    QVariantMap annotationState(const QString &id) const;
    bool deleteAiThread(const QString &id);
    void revealAnchor(const QVariantMap &anchor);
    bool applyAnnotationState(const QString &id, const QVariantMap &state);
    void recordAnnotation(const QString &id, const QVariantMap &before, const QString &label);
    void pushHistory(const QString &document, const HistoryStep &step);
    bool replay(const QUrl &source, bool forward);
    int m_relatedRequest = 0;
    int m_suggestRequest = 0;
    int m_importRequest = 0;
    bool m_quietAdd = false;
    bool m_unattended = false;
    QHash<QString, QVariantList> m_suggestions;
    void configureOcr();
    void scheduleAutomaticBackup();
    void markRunning();
    void markStopped();
    bool m_backingUp = false, m_recovered = false;
    // Worded when read, so it follows the interface language set up after the library opens.
    std::function<QString()> m_startupMessage;
    QString m_ocrProgram;
    QStringList m_ocrInstalled;
    QVariantList notesSharing(const QStringList &terms, const QString &exceptNote) const;
    bool readPrintMarks(const QUrl &source, const QString &hash, QVariantList *marks);
    PaperIndex *m_index;
    ReferenceFinder *m_references;
    QNetworkAccessManager *m_citationNetwork = nullptr;
    int m_citationRequest = 0, m_copyCitationRequest = 0;
    QVariantMap withLibraryMatches(QVariantMap result) const;
    QObject *m_lookup;
    QObject *m_ai;
    class SemanticIndex *m_semantic = nullptr;
    LibrarySync *m_sync;
    ForYou *m_forYou = nullptr;
    LibraryInsights *m_libraryInsights = nullptr;
    ArxivVersions *m_arxivVersions = nullptr;
    ReadingClock *m_readingClock = nullptr;
    int m_readingRevision = 0;
    QString readingDevice();
    QString m_readingDevice;
    // Unread to reading, once readingAfterSeconds are read (or at once with an annotation).
    void startReading(const QString &document, bool annotated);
    int markWords(const QVariantList &ids, bool removed);
    // Seconds read by paper, over all days and computers. A paper merged by sync with another copy (sync_alias)
    // counts as the one it became: each computer's rows stay as that computer wrote them.
    QHash<QString, qint64> readingTotals() const;
    QHash<QString, QString> mergedPapers() const;
    // Seconds read by day and paper (as merged), from since (yyyy-MM-dd; empty: all).
    QHash<QString, QHash<QString, qint64>> readingByDay(const QString &since) const;
    void syncReceived(const QSet<QString> &tables, const QStringList &sources);
};
