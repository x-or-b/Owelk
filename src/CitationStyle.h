#pragma once

#include <QJsonObject>
#include <QList>
#include <QString>
#include <QVariantMap>

// Reference-list entries in IEEE or APA style, as plain text and as HTML (journal and book titles in italics),
// from CSL-JSON (what doi.org answers for a DOI) or, without it, from a paper's own details.
namespace CitationStyle {
struct Entry {
    QString text, html;
};
// A paper's details (title, authors as "Given Family, Given Family", year, doi, arxiv) as CSL-JSON.
QJsonObject fromDetails(const QVariantMap &details);
// Whether it is a paper's details at all (has a title).
bool usable(const QJsonObject &csl);
// Whether it names its journal, proceedings or publisher, or is an arXiv preprint (which needs none).
bool complete(const QJsonObject &csl);
// style: "ieee" or "apa".
Entry format(const QJsonObject &csl, const QString &style);
// Several entries as one list: IEEE numbered in the given order, APA by author.
Entry list(QList<Entry> entries, const QString &style);
}
