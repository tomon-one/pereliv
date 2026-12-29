#pragma once
#include "language.h"
#include "session.h"
#include <QJsonArray>
#include <QHttpMultiPart>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkProxy>
#include <QNetworkReply>
#include <QTimer>
#include <functional>
#include <memory>

inline BlikText viewOf(const QByteArray &data) {
    return {data.constData(), size_t(data.size())};
}

inline QByteArray takeString(char *raw) {
    QByteArray data(raw);
    if (raw) pereliv_free_string(raw);
    return data;
}

// Один поиск покупки или один открытый редактор. Сеть не блокирует команды плеера.
class Catalog final : public QObject {
    const Blik *session;
    QList<QNetworkAccessManager *> clients;
    static QNetworkRequest requestFor(const QUrl &url) {
        QNetworkRequest request(url);
        request.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::ManualRedirectPolicy);
        // В Qt 6.12.1 обходим повторное подключение HTTP/2 и автоматическую распаковку.
        request.setAttribute(QNetworkRequest::Http2AllowedAttribute, false);
        request.setRawHeader("Accept-Encoding", "identity");
        return request;
    }

    static constexpr int limit = 512 * 1024;

    QNetworkAccessManager *clientFor(const QJsonObject &config) {
        QNetworkProxy proxy(QNetworkProxy::NoProxy);
        if (!config.isEmpty()) {
            proxy = QNetworkProxy(QNetworkProxy::HttpProxy, config["host"].toString(), config["port"].toInt());
            const auto auth = config["credentials"].toString();
            if (!auth.isEmpty()) {
                proxy.setUser(QUrl::fromPercentEncoding(auth.section(':', 0, 0).toUtf8()));
                proxy.setPassword(QUrl::fromPercentEncoding(auth.section(':', 1).toUtf8()));
            }
        }
        // NO_PROXY может относиться только к одному из двух каталогов.
        for (auto *client : clients) if (client->proxy() == proxy) return client;
        auto *client = new QNetworkAccessManager(this);
        client->setProxy(proxy);
        clients.append(client);
        return client;
    }

public:
    using Done = std::function<void(QByteArray, QString)>;
    Catalog(const Blik *player, QObject *parent) : QObject(parent), session(player) {}

    QNetworkReply *start(const QUrl &url, QHttpMultiPart *post = nullptr, const QByteArray &id = {}) {
        const auto proxy = takeString(blik_https_proxy(session, viewOf(url.host().toUtf8())));
        if (proxy.isEmpty()) return nullptr;
        auto request = requestFor(url);
        request.setRawHeader("User-Agent", blik_user_agent());
        if (!id.isEmpty()) request.setRawHeader("Authorization", "Client-ID " + id);
        auto *client = clientFor(QJsonDocument::fromJson(proxy).object());
        return post ? client->post(request, post) : client->get(request);
    }

    void get(const QJsonObject &part, int maxBytes, Done done) {
        auto request = requestFor(QUrl(part["url"].toString(), QUrl::StrictMode));
        receive(clientFor(part["proxy"].toObject())->get(request), maxBytes, std::move(done));
    }

    void receive(QNetworkReply *reply, int maxBytes, Done done) {
        if (!reply) return done({}, QString::fromUtf8(pereliv_error()));
        reply->setReadBufferSize(maxBytes + 1);
        QTimer::singleShot(15000, reply, [reply] {
            if (!reply->isRunning()) return;
            reply->setProperty("timedOut", true);
            reply->abort();
        });
        connect(reply, &QNetworkReply::readyRead, reply, [reply, maxBytes] {
            if (reply->bytesAvailable() > maxBytes) reply->abort();
        });
        connect(reply, &QNetworkReply::finished, this, [done, reply, maxBytes] {
            reply->deleteLater();
            if (reply->property("timedOut").toBool() || reply->error()==QNetworkReply::TimeoutError)
                return done({}, uiText("Сервер не ответил за 15 секунд"));
            if (reply->error()==QNetworkReply::RemoteHostClosedError)
                return done({}, uiText("Сервер прервал передачу данных"));
            const auto status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
            if (reply->bytesAvailable() > maxBytes) return done({}, uiText("Файл слишком большой"));
            if (status && status != 200) return done({}, QString(uiText("Ошибка HTTP %1")).arg(status));
            if (reply->error() != QNetworkReply::NoError || status != 200) return done({}, reply->errorString());
            done(reply->readAll(), {});
        });
    }

    void search(const QByteArray &artist, const QByteArray &title, bool shop, Done done) {
        auto raw = takeString(blik_catalog_search(session, viewOf(artist), viewOf(title), shop));
        if (raw.isEmpty()) return done({}, QString::fromUtf8(pereliv_error()));
        const auto requests = QJsonDocument::fromJson(raw).array();
        struct Search { QByteArray answers[2]; int pending; };
        auto search = std::make_shared<Search>();
        search->pending = requests.at(0).isNull() ? 1 : 2;
        for (int i = 0; i < 2; ++i) {
            if (requests.at(i).isNull()) continue;
            get(requests.at(i).toObject(), limit, [=](QByteArray bytes, QString) {
                search->answers[i] = std::move(bytes);
                if (--search->pending) return;
                auto result = takeString(blik_catalog_results(session, viewOf(artist), viewOf(title), shop,
                    viewOf(search->answers[0]), viewOf(search->answers[1])));
                done(result, result.isEmpty() ? QString::fromUtf8(pereliv_error()) : QString{});
            });
        }
    }

    void detail(qint64 album, const QByteArray &image, bool full, Done done) {
        auto raw = takeString(blik_catalog_detail(session, album, viewOf(image)));
        if (raw.isEmpty()) return done({}, QString::fromUtf8(pereliv_error()));
        get(QJsonDocument::fromJson(raw).object(), full ? 32 << 20 : limit,
            [done, album](QByteArray bytes, QString error) {
                if (album) bytes = takeString(blik_album_year(viewOf(bytes)));
                done(bytes, error);
            });
    }
};
