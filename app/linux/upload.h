#pragma once
#include "language.h"
#include "catalog.h"
#include "mpris.h"
#include <QFutureWatcher>
#include <QtConcurrent/QtConcurrentRun>

// Временный объект на одну обложку. При смене трека удаляется вместе
// с запросами. Фоновая подготовка JPEG не обращается к сессии.
struct CoverHost {
    const char *key, *name, *endpoint, *images;
    bool accepts(const QString &address) const {
        const QUrl url(address, QUrl::StrictMode);
        return address.size() <= 2048 && url.isValid() && url.scheme() == "https"
            && url.host() == images && url.port(443) == 443 && !url.authority().contains('@')
            && !url.hasFragment() && url.path().size() > 1;
    }
};

inline constexpr CoverHost hosts[] = {
    {"litterbox", "Litterbox", "https://litterbox.catbox.moe/resources/internals/api.php", "litter.catbox.moe"},
    {"imgur", "Imgur", "https://api.imgur.com/3/image", "i.imgur.com"},
    {"catbox", "Catbox", "https://catbox.moe/user/api.php", "files.catbox.moe"},
    {"zeroX0", "0x0.st", "https://0x0.st/", "0x0.st"},
};

inline const CoverHost *hostNamed(const QString &key) {
    for (auto &host : hosts) if (key == host.key) return &host;
    return nullptr;
}

inline bool validClientId(const QByteArray &id) {
    return !id.isEmpty() && id.size() <= 128 && std::all_of(id.begin(), id.end(), [](uchar c) {
        return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
    });
}

class CoverUpload final : public QObject {
    Catalog http;
    QList<const CoverHost *> choices;
    QByteArray jpeg, id;
    bool automatic;
    std::function<void(const CoverHost *, QString)> done;

    void sendNext() {
        if (choices.isEmpty()) return done(nullptr, {});
        auto *host = choices.takeFirst();
        const bool imgur = host == &hosts[1];
        auto *form = new QHttpMultiPart(QHttpMultiPart::FormDataType, this);
        auto append = [form](QByteArray name, const QByteArray &bytes, bool file = false) {
            QHttpPart part;
            auto value = "form-data; name=\"" + name + "\"";
            if (file) {
                value += "; filename=\"cover.jpg\"";
                part.setRawHeader("Content-Type", "image/jpeg");
            }
            part.setRawHeader("Content-Disposition", value);
            part.setBody(bytes);
            form->append(part);
        };
        if (host == &hosts[0] || host == &hosts[2]) {
            append("reqtype", "fileupload");
            if (host == &hosts[0]) append("time", "72h");
            append("fileToUpload", jpeg, true);
        } else if (imgur) {
            append("type", "file");
            append("image", jpeg, true);
        } else append("file", jpeg, true);
        auto *reply = http.start(QUrl(host->endpoint), form, imgur ? id : QByteArray{});
        if (reply) form->setParent(reply);
        http.receive(reply, 64 << 10, [this, host, imgur](QByteArray result, QString error) {
            if (!error.isEmpty()) return sendNext();
            QString url;
            if (imgur) {
                const auto json = QJsonDocument::fromJson(result).object();
                if (json["success"] != true) return sendNext();
                url = json["data"].toObject()["link"].toString();
            } else url = QString::fromUtf8(result.trimmed());
            if (!host->accepts(url)) return sendNext();
            if (!automatic) return done(host, url);
            http.receive(http.start(QUrl(url)), jpeg.size(), [this, host, url](QByteArray data, QString error) {
                if (!error.isEmpty() || data != jpeg) return sendNext();
                done(host, url);
            });
        });
    }

public:
    CoverUpload(const Blik *session, QObject *parent, const QJsonObject &prefs, const CoverHost *first)
        : QObject(parent), http(session, this), id(prefs["imgurKey"].toString().trimmed().toUtf8()),
          automatic(prefs["autoHost"].toBool()) {
        auto add = [this](const CoverHost *host) {
            if (host && !choices.contains(host) && (host != &hosts[1] || validClientId(id))) choices.append(host);
        };
        add(first);
        if (automatic) {
            add(&hosts[2]);
            for (auto &host : hosts) add(&host);
        }
    }

    void begin(QThreadPool *pool, const BlikTrack &track, const QByteArray &cache,
               std::function<void(const CoverHost *, QString)> callback) {
        done = std::move(callback);
        if (choices.isEmpty()) return done(nullptr, uiText("Укажи Client ID Imgur"));
        const auto path = QByteArray(track.cover_path.data, track.cover_path.len);
        using Result = std::pair<QByteArray, QString>;
        auto *job = new QFutureWatcher<Result>(this);
        connect(job, &QFutureWatcher<Result>::finished, this, [this, job] {
            auto result = job->result();
            job->deleteLater();
            if (result.first.isEmpty()) return done(nullptr, result.second);
            jpeg = std::move(result.first);
            sendNext();
        });
        job->setFuture(QtConcurrent::run(pool, [path, cache, key = track.cover_key, embedded = track.embedded]() -> Result {
            size_t len = 0;
            auto *bytes = blik_share_image(path, embedded, key, cache, &len);
            if (!bytes) return {{}, QString::fromUtf8(pereliv_error())};
            auto jpeg=coverJpeg(bytes,len,512);
            pereliv_free_bytes(bytes, len);
            if (jpeg.isEmpty()) return {{}, uiText("Не удалось подготовить обложку в JPEG")};
            return {std::move(jpeg), {}};
        }));
    }
};
