#include "CitationStyle.h"

#include <QJsonArray>
#include <QRegularExpression>
#include <algorithm>

namespace CitationStyle {
namespace {
    // Part of an entry, kept in both forms.
    struct Text {
        QString text, html;
        Text &plain(const QString &part)
        {
            text += part;
            html += part.toHtmlEscaped();
            return *this;
        }
        Text &italic(const QString &part)
        {
            if (part.isEmpty()) return *this;
            text += part;
            html += "<i>" + part.toHtmlEscaped() + "</i>";
            return *this;
        }
        Text &add(const Text &other)
        {
            text += other.text;
            html += other.html;
            return *this;
        }
        bool isEmpty() const { return text.isEmpty(); }
    };
    Text plain(const QString &part)
    {
        return Text().plain(part);
    }
    Text italic(const QString &part)
    {
        return Text().italic(part);
    }
    Text joined(const QList<Text> &parts, const QString &separator)
    {
        Text out;
        for (const auto &part : parts) {
            if (part.isEmpty()) continue;
            if (!out.isEmpty()) out.plain(separator);
            out.add(part);
        }
        return out;
    }

    QString field(const QJsonObject &csl, const char *name)
    {
        const auto value = csl.value(name);
        if (value.isArray())
            return value.toArray().isEmpty() ? QString() : value.toArray().first().toString().simplified();
        if (value.isDouble()) return QString::number(value.toInt());
        return value.toString().simplified();
    }

    struct Name {
        QString family, given, literal;
    };
    QList<Name> authors(const QJsonObject &csl)
    {
        QList<Name> names;
        for (const auto &value : csl.value("author").toArray()) {
            const auto author = value.toObject();
            Name name{author.value("family").toString().simplified(), author.value("given").toString().simplified(),
                (author.contains("literal") ? author.value("literal") : author.value("name")).toString().simplified()};
            if (name.family.isEmpty() && name.literal.isEmpty()) std::swap(name.family, name.given);
            if (!name.family.isEmpty() || !name.literal.isEmpty()) names << name;
        }
        return names;
    }

    // "Kaiming" → "K.", "Henry S." → "H. S.", "Jia-Bin" → "J.-B."
    QString initials(const QString &given)
    {
        QStringList words;
        for (const auto &word : given.split(' ', Qt::SkipEmptyParts)) {
            QStringList pieces;
            for (const auto &piece : word.split('-', Qt::SkipEmptyParts))
                if (piece.at(0).isLetter()) pieces << QString(piece.at(0).toUpper()) + '.';
            if (!pieces.isEmpty()) words << pieces.join('-');
        }
        return words.join(' ');
    }
    QString ieeeName(const Name &name)
    {
        if (!name.literal.isEmpty()) return name.literal;
        const auto first = initials(name.given);
        return first.isEmpty() ? name.family : first + ' ' + name.family;
    }
    QString apaName(const Name &name)
    {
        if (!name.literal.isEmpty()) return name.literal;
        const auto first = initials(name.given);
        return first.isEmpty() ? name.family : name.family + ", " + first;
    }
    // IEEE names up to six authors; more become the first and "et al."
    QString ieeeAuthors(const QList<Name> &names)
    {
        if (names.isEmpty()) return {};
        if (names.size() > 6) return ieeeName(names.first()) + " et al.";
        QStringList list;
        for (const auto &name : names) list << ieeeName(name);
        if (list.size() == 1) return list.first();
        if (list.size() == 2) return list[0] + " and " + list[1];
        const auto last = list.takeLast();
        return list.join(", ") + ", and " + last;
    }
    // APA names up to twenty; more become the first nineteen, ". . ." and the last.
    QString apaAuthors(const QList<Name> &names)
    {
        QStringList list;
        for (const auto &name : names) list << apaName(name);
        if (list.size() <= 1) return list.value(0);
        if (list.size() > 20) return QStringList(list.mid(0, 19)).join(", ") + ", . . . " + list.last();
        const auto last = list.takeLast();
        return list.join(", ") + ", & " + last;
    }

    int datePart(const QJsonObject &csl, int index)
    {
        for (const char *key : {"issued", "published-print", "published-online", "published"}) {
            const auto parts = csl.value(key).toObject().value("date-parts").toArray().first().toArray();
            if (parts.size() <= index) continue;
            const auto value = parts.at(index);
            const int number = value.isString() ? value.toString().toInt() : value.toInt();
            if (number > 0) return number;
        }
        return 0;
    }
    QString year(const QJsonObject &csl)
    {
        const int number = datePart(csl, 0);
        return number > 0 ? QString::number(number) : QString();
    }
    QString pages(const QJsonObject &csl)
    {
        auto page = field(csl, "page");
        static const QRegularExpression dash(QStringLiteral("\\s*[-‐‑‒–—]+\\s*"));
        page.replace(dash, QStringLiteral("–"));
        return page;
    }

    QString kind(const QJsonObject &csl)
    {
        const auto type = field(csl, "type");
        if (type == "journal-article" || type == "article-journal") return "journal";
        if (type == "proceedings-article" || type == "paper-conference") return "proceedings";
        if (type == "book" || type == "monograph" || type == "edited-book" || type == "reference-book") return "book";
        if (type == "book-chapter" || type == "chapter" || type == "book-section" || type == "book-part")
            return "chapter";
        return "other";
    }

    // An arXiv preprint: its arXiv ID (from the details, or from the DOI arXiv gives every paper).
    QString preprint(const QJsonObject &csl)
    {
        static const QRegularExpression arxivDoi(
            "^10\\.48550/arxiv\\.(.+)$", QRegularExpression::CaseInsensitiveOption);
        const auto doi = field(csl, "DOI");
        if (const auto match = arxivDoi.match(doi); match.hasMatch()) return match.captured(1);
        return doi.isEmpty() && field(csl, "container-title").isEmpty() ? field(csl, "_arxiv") : QString();
    }

    // A sentence's end, without a second mark after "?", "!" or an abbreviation's ".".
    QString closed(const QString &text)
    {
        return text.isEmpty() || text.endsWith('.') || text.endsWith('?') || text.endsWith('!') ? text : text + '.';
    }

    Entry ieee(const QJsonObject &csl)
    {
        const auto title = field(csl, "title"), doi = field(csl, "DOI"), where = field(csl, "container-title"),
                   publisher = field(csl, "publisher"), when = year(csl), page = pages(csl), arxiv = preprint(csl);
        static const QStringList months{
            "Jan.", "Feb.", "Mar.", "Apr.", "May", "Jun.", "Jul.", "Aug.", "Sep.", "Oct.", "Nov.", "Dec."};
        const int month = datePart(csl, 1);
        const auto pageText = page.isEmpty() ? QString() : (page.contains(QChar(0x2013)) ? "pp. " : "p. ") + page;
        const auto doiText = doi.isEmpty() || !arxiv.isEmpty() ? Text() : plain("doi: " + doi);
        const auto type = kind(csl);
        Text out;
        if (const auto who = ieeeAuthors(authors(csl)); !who.isEmpty()) out.plain(who + ", ");
        if (type == "book") {
            out.italic(title);
            const auto rest = joined({plain(publisher), plain(when), doiText}, ", ");
            out.plain(rest.isEmpty() ? "." : ". ").add(rest);
            if (!rest.isEmpty()) out.plain(".");
            return {out.text, out.html};
        }
        QList<Text> rest;
        if (type == "journal")
            rest = {italic(where), plain(field(csl, "volume").isEmpty() ? "" : "vol. " + field(csl, "volume")),
                plain(field(csl, "issue").isEmpty() ? "" : "no. " + field(csl, "issue")), plain(pageText),
                plain(month >= 1 && month <= 12 && !when.isEmpty() ? months[month - 1] + ' ' + when : when)};
        else if (type == "proceedings" || type == "chapter")
            rest = {where.isEmpty() ? Text() : plain("in ").italic(where), plain(type == "chapter" ? publisher : ""),
                plain(when), plain(pageText)};
        else if (!arxiv.isEmpty())
            rest = {plain(when), plain("arXiv:" + arxiv)};
        else
            rest = {italic(where), plain(when)};
        rest << doiText;
        const auto after = joined(rest, ", ");
        if (after.isEmpty())
            out.plain(QStringLiteral("“%1.”").arg(title));
        else
            out.plain(QStringLiteral("“%1,” ").arg(title)).add(after).plain(".");
        return {out.text, out.html};
    }

    Entry apa(const QJsonObject &csl)
    {
        const auto title = field(csl, "title"), doi = field(csl, "DOI"), where = field(csl, "container-title"),
                   publisher = field(csl, "publisher"), when = year(csl), page = pages(csl), arxiv = preprint(csl);
        const auto type = kind(csl);
        const auto date = plain("(" + (when.isEmpty() ? QStringLiteral("n.d.") : when) + ").");
        // Books and preprints stand alone: their own title is in italics.
        const auto named = type == "book" || !arxiv.isEmpty() ? italic(title) : plain(title);
        Text heading = named;
        heading.plain(title.endsWith('?') || title.endsWith('!') || title.endsWith('.') ? "" : ".");
        QList<Text> parts;
        if (const auto who = apaAuthors(authors(csl)); !who.isEmpty())
            parts << plain(closed(who)) << date << heading;
        else
            parts << heading << date;
        const auto pagesNote
            = page.isEmpty() ? QString() : (page.contains(QChar(0x2013)) ? " (pp. " : " (p. ") + page + ")";
        if (type == "journal" && !where.isEmpty()) {
            Text source = italic(where);
            if (const auto volume = field(csl, "volume"); !volume.isEmpty()) source.plain(", ").italic(volume);
            if (const auto issue = field(csl, "issue"); !issue.isEmpty()) source.plain("(" + issue + ")");
            if (!page.isEmpty()) source.plain(", " + page);
            parts << source.plain(".");
        } else if ((type == "proceedings" || type == "chapter") && !where.isEmpty()) {
            parts << plain("In ").italic(where).plain(pagesNote + ".");
            if (!publisher.isEmpty()) parts << plain(closed(publisher));
        } else if (!arxiv.isEmpty()) {
            parts << plain("arXiv.");
        } else if (type == "book" && !publisher.isEmpty()) {
            parts << plain(closed(publisher));
        } else if (!where.isEmpty()) {
            parts << italic(where).plain(".");
        }
        if (!arxiv.isEmpty())
            parts << plain("https://doi.org/10.48550/arXiv." + arxiv);
        else if (!doi.isEmpty())
            parts << plain("https://doi.org/" + doi);
        const auto out = joined(parts, " ");
        return {out.text, out.html};
    }
}

QJsonObject fromDetails(const QVariantMap &details)
{
    QJsonObject csl{{"title", details.value("title").toString().simplified()}};
    QJsonArray names;
    static const QRegularExpression separators("\\s*(?:;|,|&|\\band\\b)\\s*");
    for (const auto &part : details.value("authors").toString().split(separators, Qt::SkipEmptyParts)) {
        const auto words = part.simplified().split(' ', Qt::SkipEmptyParts);
        if (words.size() == 1)
            names.append(QJsonObject{{"literal", words.first()}});
        else if (words.size() > 1)
            names.append(QJsonObject{
                {"family", words.last()}, {"given", QStringList(words.mid(0, words.size() - 1)).join(' ')}});
    }
    if (!names.isEmpty()) csl.insert("author", names);
    if (const int number = details.value("year").toString().left(4).toInt(); number > 0)
        csl.insert("issued", QJsonObject{{"date-parts", QJsonArray{QJsonArray{number}}}});
    if (const auto doi = details.value("doi").toString().trimmed(); !doi.isEmpty()) csl.insert("DOI", doi);
    auto arxiv = details.value("arxiv").toString().trimmed();
    arxiv.remove(QRegularExpression("v\\d+$"));
    if (!arxiv.isEmpty()) csl.insert("_arxiv", arxiv);
    return csl;
}

bool usable(const QJsonObject &csl)
{
    return !field(csl, "title").isEmpty();
}

bool complete(const QJsonObject &csl)
{
    return !field(csl, "container-title").isEmpty() || !preprint(csl).isEmpty()
        || (kind(csl) == "book" && !field(csl, "publisher").isEmpty());
}

Entry format(const QJsonObject &csl, const QString &style)
{
    return style == "apa" ? apa(csl) : ieee(csl);
}

Entry list(QList<Entry> entries, const QString &style)
{
    if (entries.size() == 1) return entries.first();
    if (style == "apa")
        std::stable_sort(entries.begin(), entries.end(),
            [](const Entry &a, const Entry &b) { return a.text.localeAwareCompare(b.text) < 0; });
    QStringList texts, htmls;
    for (int i = 0; i < entries.size(); ++i) {
        const auto number = style == "apa" ? QString() : QStringLiteral("[%1] ").arg(i + 1);
        texts << number + entries[i].text;
        htmls << "<p>" + number.toHtmlEscaped() + entries[i].html + "</p>";
    }
    return {texts.join('\n'), htmls.join(QString())};
}
}
