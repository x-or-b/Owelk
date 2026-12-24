#pragma once

#include <QHash>
#include <QList>
#include <QObject>
#include <QPointer>
#include <QStringList>
#include <QVariantMap>
#include <functional>

class QNetworkAccessManager;
class QNetworkReply;

// A paper's public GitHub repository, read for one AI question (Explain Code with AI), only when the reader asks:
// its file list, its README and the few code files that look closest to the paper. Nothing is kept or run. The
// commit is settled first, so the answer's file links stay right when the repository moves on.
class CodeRepository final : public QObject {
    Q_OBJECT
public:
    struct File {
        QString path;
        qint64 size = 0;
    };
    // api and raw: GitHub's addresses (tests give their own).
    CodeRepository(QNetworkAccessManager *network, const QString &api, const QString &raw, QObject *parent = nullptr);
    ~CodeRepository() override;
    // "owner/name" of a GitHub repository's address; empty for anything else.
    static QString name(const QString &url);
    // The code files most worth reading beside the paper, best first: by their place and name, and by how often the
    // paper uses the words of their names. Tests, documentation, copies of other projects and setup are left out.
    static QStringList choose(const QList<File> &files, const QString &paper, int count = 10);
    // Reads the repository; its text for the AI stays within budget characters. Ends with done or failed.
    void read(const QString &name, const QString &paper, int budget);

signals:
    void progress(const QString &text);
    // info: {repository, commit, files (read, README first), total (files in the repository)}.
    void done(const QString &text, const QVariantMap &info);
    void failed(const QString &error);

private:
    void get(const QString &address, const QByteArray &accept, qint64 limit,
        const std::function<void(const QByteArray &, const QString &)> &then);
    void readTree();
    void readFiles();
    void finish();
    QNetworkAccessManager *m_network;
    QString m_api, m_raw, m_name, m_commit, m_paper;
    int m_budget = 0, m_left = 0;
    bool m_partial = false;
    QList<File> m_files;
    QStringList m_chosen;
    QHash<QString, QString> m_texts;
    QList<QPointer<QNetworkReply>> m_replies;
};
