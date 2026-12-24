#include "CodeRepository.h"
#include "UiText.h"

#include <QDateTime>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QRegularExpression>
#include <QSet>
#include <QUrl>
#include <algorithm>
#include <cmath>

namespace {
constexpr qint64 largestFile = 200 * 1024;

// The words of a file's name: "GraphAttentionLayer", "graph_attention-layer" → graph, attention, layer.
QStringList nameWords(QString name)
{
    static const QRegularExpression hump("([a-z0-9])([A-Z])"), between("[^A-Za-z0-9]+");
    return name.replace(hump, "\\1 \\2").toLower().split(between, Qt::SkipEmptyParts);
}

bool isReadme(const QString &path)
{
    static const QRegularExpression readme(
        R"(^readme(\.(md|rst|txt|markdown))?$)", QRegularExpression::CaseInsensitiveOption);
    return readme.match(path).hasMatch();
}

// Each line with its number, so an answer can point to lines ("12: x = 1").
QString numbered(const QString &text)
{
    QString result;
    int number = 0;
    auto lines = text.split('\n');
    if (lines.size() > 1 && lines.last().isEmpty()) lines.removeLast();
    for (const auto &line : std::as_const(lines))
        result += (number ? "\n" : "") + QString::number(number + 1) + ": " + line, ++number;
    return result;
}

// Whole lines up to size characters.
QString clipLines(const QString &text, qsizetype size)
{
    if (text.size() <= size) return text;
    const auto end = text.lastIndexOf('\n', std::max<qsizetype>(0, size));
    return text.left(end > 0 ? end : size) + "\n[... the rest of this file is not included]";
}
}

CodeRepository::CodeRepository(QNetworkAccessManager *network, const QString &api, const QString &raw, QObject *parent)
    : QObject(parent), m_network(network), m_api(api), m_raw(raw)
{
}

CodeRepository::~CodeRepository()
{
    for (const auto &reply : std::as_const(m_replies)) {
        if (!reply) continue;
        reply->disconnect(this);
        reply->abort();
        reply->deleteLater();
    }
}

QString CodeRepository::name(const QString &url)
{
    static const QRegularExpression pattern(
        R"(^https://github\.com/([A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*)$)",
        QRegularExpression::CaseInsensitiveOption);
    return pattern.match(url).captured(1);
}

QStringList CodeRepository::choose(const QList<File> &files, const QString &paper, int count)
{
    static const QSet<QString> code{"py", "c", "cc", "cpp", "cxx", "cu", "h", "hh", "hpp", "jl", "m", "r", "rs", "go",
        "java", "kt", "scala", "swift", "lua", "js", "ts", "cs", "f90", "hs", "ml"};
    static const QSet<QString> skippedFolders{"test", "tests", "testing", "doc", "docs", "third_party", "thirdparty",
        "3rdparty", "external", "extern", "externals", "vendor", "node_modules", "build", "dist", "assets", "deps",
        "submodules", "log", "logs"};
    static const QSet<QString> skippedFiles{"__init__", "setup", "conf", "conftest", "version", "_version",
        "matplotlibcpp"};
    static const QSet<QString> core{"model", "models", "network", "networks", "net", "module", "modules", "layer",
        "layers", "loss", "losses", "train", "trainer", "main", "algorithm", "attention", "encoder", "decoder",
        "policy", "agent", "solver", "optimizer", "estimator", "filter", "inference", "pipeline", "core", "run"};
    static const QSet<QString> side{"util", "utils", "helper", "helpers", "config", "configs", "example", "examples",
        "demo", "demos", "plot", "visualize", "visualization", "vis", "logger", "logging", "preprocess", "convert",
        "download", "benchmark", "benchmarks", "baseline", "baselines", "script", "scripts", "tool", "tools"};
    QHash<QString, int> used;
    static const QRegularExpression word("[A-Za-z]{4,}");
    for (auto it = word.globalMatch(paper.left(200000)); it.hasNext();) ++used[it.next().captured().toLower()];
    struct Candidate {
        QString path;
        double score;
    };
    QList<Candidate> found;
    for (const auto &file : files) {
        const QFileInfo info(file.path);
        if (!code.contains(info.suffix().toLower()) || file.size <= 0 || file.size > largestFile) continue;
        const auto stem = info.completeBaseName();
        if (skippedFiles.contains(stem.toLower()) || stem.startsWith("test_", Qt::CaseInsensitive)
            || stem.endsWith("_test", Qt::CaseInsensitive))
            continue;
        auto folders = file.path.split('/');
        folders.removeLast();
        if (std::any_of(folders.cbegin(), folders.cend(),
                [](const QString &f) { return f.startsWith('.') || skippedFolders.contains(f.toLower()); }))
            continue;
        double score = -0.7 * folders.size();
        // The name counts most, the folder it is in a little.
        const auto weigh = [&](const QString &name, double weight) {
            const auto words = nameWords(name);
            for (const auto &w : QSet<QString>(words.cbegin(), words.cend())) {
                if (core.contains(w)) score += 3 * weight;
                if (side.contains(w)) score -= 3 * weight;
                score += weight * std::min(4.0, std::log2(1.0 + used.value(w)));
            }
        };
        weigh(stem, 1);
        if (!folders.isEmpty()) weigh(folders.last(), 0.5);
        // A method takes some lines to write: small files are mostly glue.
        score += std::clamp(std::log2(file.size / 2000.0), -3.0, 3.0);
        found.append({file.path, score});
    }
    std::sort(found.begin(), found.end(), [](const Candidate &a, const Candidate &b) {
        return a.score != b.score ? a.score > b.score : a.path < b.path;
    });
    QStringList chosen;
    for (const auto &candidate : std::as_const(found))
        if (chosen.size() < count) chosen << candidate.path;
    return chosen;
}

// One address read whole (up to limit bytes): then(body, "") or then({}, what went wrong).
void CodeRepository::get(const QString &address, const QByteArray &accept, qint64 limit,
    const std::function<void(const QByteArray &, const QString &)> &then)
{
    QNetworkRequest request{QUrl(address)};
    request.setHeader(QNetworkRequest::UserAgentHeader, "Owelk/0.1 (local research reader)");
    if (!accept.isEmpty()) request.setRawHeader("Accept", accept);
    request.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    request.setTransferTimeout(30000);
    auto *reply = m_network->get(request);
    m_replies << reply;
    connect(reply, &QNetworkReply::readyRead, this, [reply, limit] {
        if (reply->bytesAvailable() > limit) reply->abort();
    });
    connect(reply, &QNetworkReply::finished, this, [reply, then] {
        reply->deleteLater();
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (reply->error() == QNetworkReply::NoError && status == 200) {
            then(reply->readAll(), {});
            return;
        }
        QString error;
        if ((status == 403 || status == 429) && reply->rawHeader("x-ratelimit-remaining") == "0") {
            const auto reset = QDateTime::fromSecsSinceEpoch(reply->rawHeader("x-ratelimit-reset").toLongLong());
            error = QString(ui("GitHub allows only so many requests an hour. Try again after %1."))
                        .arg(reset.toString("HH:mm"));
        } else if (status == 404)
            error = ui("This repository is private or no longer on GitHub.");
        else if (status == 409)
            error = ui("This repository is empty.");
        else
            error = ui("Cannot read the repository from GitHub.");
        then({}, error);
    });
}

void CodeRepository::read(const QString &name, const QString &paper, int budget)
{
    m_name = name;
    m_paper = paper;
    m_budget = budget;
    emit progress(ui("Reading the repository on GitHub…"));
    get(m_api + "/repos/" + m_name + "/commits/HEAD", "application/vnd.github.sha", 1024 * 1024,
        [this](const QByteArray &body, const QString &error) {
            static const QRegularExpression commit("^[0-9a-f]{40,64}$");
            m_commit = QString::fromLatin1(body).trimmed();
            if (error.isEmpty() && commit.match(m_commit).hasMatch())
                readTree();
            else
                emit failed(error.isEmpty() ? ui("Cannot read the repository from GitHub.") : error);
        });
}

void CodeRepository::readTree()
{
    get(m_api + "/repos/" + m_name + "/git/trees/" + m_commit + "?recursive=1", "application/vnd.github+json",
        24 * 1024 * 1024, [this](const QByteArray &body, const QString &error) {
            if (!error.isEmpty()) {
                emit failed(error);
                return;
            }
            const auto tree = QJsonDocument::fromJson(body).object();
            m_partial = tree.value("truncated").toBool();
            for (const auto &value : tree.value("tree").toArray()) {
                const auto entry = value.toObject();
                const auto path = entry.value("path").toString();
                if (entry.value("type").toString() == "blob" && !path.isEmpty() && !path.contains('\n'))
                    m_files.append({path, entry.value("size").toInteger()});
            }
            if (m_files.isEmpty())
                emit failed(ui("This repository is empty."));
            else
                readFiles();
        });
}

void CodeRepository::readFiles()
{
    for (const auto &file : std::as_const(m_files))
        if (isReadme(file.path) && file.size > 0 && file.size <= 4 * largestFile) {
            m_chosen << file.path;
            break;
        }
    m_chosen += choose(m_files, m_paper);
    m_left = int(m_chosen.size());
    if (!m_left) {
        emit failed(ui("There is no README or code to read in this repository."));
        return;
    }
    const int all = m_left;
    for (const auto &path : std::as_const(m_chosen))
        get(m_raw + "/" + m_name + "/" + m_commit + "/" + QString::fromLatin1(QUrl::toPercentEncoding(path, "/")), {},
            4 * largestFile, [this, path, all](const QByteArray &body, const QString &error) {
                // One that cannot be read (or is not text) is left out; the answer lists what was read.
                if (error.isEmpty() && !body.contains('\0')) m_texts.insert(path, QString::fromUtf8(body));
                --m_left;
                emit progress(QString(ui("Reading the code on GitHub · %1 of %2 files")).arg(all - m_left).arg(all));
                if (!m_left) finish();
            });
}

void CodeRepository::finish()
{
    if (m_texts.isEmpty()) {
        emit failed(ui("Cannot read the repository from GitHub."));
        return;
    }
    // The files near the top first, so a long list keeps the project's shape.
    auto listed = m_files;
    std::stable_sort(listed.begin(), listed.end(),
        [](const File &a, const File &b) { return a.path.count('/') < b.path.count('/'); });
    QStringList list;
    qsizetype room = m_budget / 6;
    for (const auto &file : std::as_const(listed)) {
        room -= file.path.size() + 1;
        if (room < 0 || list.size() >= 400) break;
        list << file.path;
    }
    // Those read are always in the list: it is what the answer may link to.
    for (const auto &path : std::as_const(m_chosen))
        if (m_texts.contains(path) && !list.contains(path)) list << path;
    auto text = QStringLiteral("<repository name=\"%1\" commit=\"%2\">\n<file_list>\n").arg(m_name, m_commit)
        + list.join('\n') + "\n</file_list>\n";
    if (m_partial || list.size() < m_files.size())
        text += "(The list is not complete: the repository has more files.)\n";
    QStringList read;
    qsizetype left = m_budget - text.size();
    for (const auto &path : std::as_const(m_chosen)) {
        if (!m_texts.contains(path) || left < 500) continue;
        const qsizetype most = isReadme(path) ? m_budget / 5 : 30000;
        const auto whole = isReadme(path) ? m_texts.value(path) : numbered(m_texts.value(path));
        const auto part = clipLines(whole, std::min(left, most));
        left -= part.size();
        text += "<file path=\"" + path + "\">\n" + part + "\n</file>\n";
        read << path;
    }
    text += "</repository>";
    emit done(text,
        {{"repository", m_name}, {"commit", m_commit}, {"files", read}, {"total", int(m_files.size())}});
}
