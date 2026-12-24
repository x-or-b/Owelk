#pragma once

#include <QString>
#include <QStringList>

// What a reading request sends: the paper's details, the passage or page, and attached notes.
struct AiMaterials {
    QString title, authors, year;
    // The paper's repository: its file list, README and some of its code (CodeRepository).
    QString codeText;
    QString selection; // Selected text or an excerpt.
    QString quote; // A passage the reader quoted from the conversation (Ask About This).
    QString pageText; // The current page.
    QString paperText; // The paper's pages (for "Ask about paper"), or several papers', each whole.
    int paperBudget = 0; // Characters of paperText one request carries (AiService::paperRoom); 0: the budget.
    QString libraryText; // Passages from several papers, each marked [n] (for "Ask your library").
    QString overviewText; // Each paper asked about: its beginning and conclusion, marked [n] like the passages.
    // Several papers in paperText, each opened by "=== P2: Title ===": "P1: Title", "P2: Title"…
    QStringList paperMarkers;
    // paperText holds notes made by reading each paper in full for the question (Read each paper in full).
    bool readNotes = false;
    // Notes the reader attached: their Markdown, with ids and titles so an answer can propose changes.
    QStringList notes, noteIds, noteTitles;
    int pageNumber = 0; // 1-based; 0 when unknown.
    bool hasImage = false;
    // What attached images from a paper are: "Figure 3, page 5", "Equation (2), page 3".
    QStringList imageLabels;
    // How the reader wants things explained: "easy" (plain words and examples) or "brief"; and the
    // reader's own standing instructions (Settings → AI).
    QString level, instructions;
    // The answer ends with questions the reader might ask next, in a <followups> block Owelk takes out.
    bool followUps = false;
    // A chat's first answer also names the chat, in a <chat_title> block Owelk takes out.
    bool nameChat = false;
    // The provider may search the web for this answer (AiRequest::webSearch).
    bool webSearch = false;
    // A chat about one paper: an answer may propose marks for it (a reading guide), in a <marks> block Owelk shows
    // as a card; the reader adds them to the paper.
    bool marks = false;
    // How a reading guide marks the paper: "concise" (a few marks, short comments) or "detailed" (about one a page).
    QString guideMode;
};

struct AiPrompt {
    // context: the paper's details and text, the same for every request about that paper, so providers
    // can cache it (it goes first); text: the rest of the material and the task.
    QString system, context, text;
    bool truncated = false;
};

// "Korean" for "ko" and so on; empty for "source" (the paper's own language).
QString aiLanguageName(const QString &language);

// action: ask | translate | library | notation | summary | guide | code.
// language: ko | en | source. Long material is cut to the character budget (page text first; the paper's
// text has a budget of its own) with a visible marker.
AiPrompt buildAiPrompt(const QString &action, const QString &language, const QString &question,
    const AiMaterials &materials, int budget = 60000);
