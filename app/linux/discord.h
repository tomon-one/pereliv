#pragma once
#include "language.h"
#include "upload.h"
#include "mpris.h"
#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QElapsedTimer>
#include <QLocalSocket>
#include <QSaveFile>
#include <QStandardPaths>
#include <QtEndian>
#include <sys/stat.h>
#include <unistd.h>

// Только рабочий поток сессии. В сокет не попадают пути файлов и настройки.
class Discord final : public QObject {
    const QString appId = "1538052666507264050";
    const QString repo = "https://github.com/tomon-one/pereliv";
    const Blik *session;
    const QDir profile;
    QJsonObject prefs;
    bool online = false, asking = false, ready = false, retried = false, resend = false;
    bool unreadable = false;
    QString title, artist, album, icon;
    bool hasTrack = false, dirty = false, cover = false, favorite = false;
    BlikState state{};
    QElapsedTimer clock;
    qint64 paused = -1, start = 0, anchor = 0, pingSince = 0;
    int slot = 0, pings = 0;
    QLocalSocket socket;
    QTimer retry, response, later, refresh;
    QList<qint64> sentAt;
    QJsonValue sent;
    quint64 serial = 0;
    QString pending;
    Catalog *fetch = nullptr;
    bool triedIcon = false;
    Catalog *lookup = nullptr;
    QThreadPool *pool;
    const QByteArray cache;
    CoverUpload *upload = nullptr;
    QString artwork;
    int waitTracks = 0;
    bool attempted = false;
    const CoverHost *selected() const { return hostNamed(prefs["host"].toString("litterbox")); }
    static QString folder() { return QStandardPaths::writableLocation(QStandardPaths::CacheLocation) + "/discord"; }
    qint64 searchAfter = 0;
    static constexpr int maxFrame = 64 * 1024;

    bool asked() const { return prefs["asked"].toBool(!prefs.contains("asked") && prefs["show"].isBool()); }
    bool showing() const { return asked() && prefs["show"].toBool(); }
    bool catalogImages() const { return prefs["catalogImages"].toBool(); }
    bool hidden() const { return paused >= 0 && prefs["hideOnPause"].toBool() && clock.elapsed() - paused >= 10000; }
    bool active() const { return online && !state.stopped && hasTrack && (!asked() || showing()) && !hidden(); }

    QString save(const QString &name, const QByteArray &bytes) {
        QSaveFile file(profile.filePath(name));
        if (!file.open(QIODevice::WriteOnly) || !file.setPermissions(QFile::ReadOwner | QFile::WriteOwner)
            || file.write(bytes) != bytes.size() || !file.commit())
            return uiText("Не удалось записать ") + name + " · " + file.errorString();
        return {};
    }

    void loadIcon() {
        if (triedIcon) return;
        triedIcon = true;
        const QString base = "https://cdn.discordapp.com/app-icons/" + appId + "/";
        QFile file(profile.filePath("discord-icon.txt"));
        if (file.open(QIODevice::ReadOnly) && file.readLine(64).trimmed() == appId.toUtf8()) {
            auto url = QString::fromUtf8(file.read(512)).trimmed();
            if (url.startsWith(base) && validImage(url)) {
                icon = url;
                return;
            }
        }
        fetch = new Catalog(session, this);
        fetch->receive(fetch->start(QUrl("https://discord.com/api/v10/applications/" + appId + "/rpc")), maxFrame,
            [this, base](QByteArray data, QString error) {
                fetch->deleteLater();
                fetch = nullptr;
                const auto hash = QJsonDocument::fromJson(data).object()["icon"].toString();
                if (!error.isEmpty()) return report(uiText("Значок Discord · ") + error);
                if (hash.isEmpty() || hash.size() > 128) return;
                for (auto c : hash) if (!c.isLetterOrNumber() && c != '_') return;
                icon = base + hash + ".png?size=512";
                const auto failure = save("discord-icon.txt", (appId + '\n' + icon).toUtf8());
                if (!failure.isEmpty()) report(failure);
                sync();
            });
    }

    void resetCover() {
        delete upload;
        upload = nullptr;
        delete lookup;
        lookup = nullptr;
        artwork.clear();
        searchAfter = 0;
    }

    void cancelRequests() {
        resetCover();
        delete fetch;
        fetch = nullptr;
        triedIcon = !icon.isEmpty();
    }

    void cacheLink(const QString &path, const QByteArray &url) {
        if (!QDir().mkpath(folder())) return report(uiText("Не удалось создать кэш обложек Discord"));
        const auto failure = save(path, url);
        if (!failure.isEmpty()) report(failure);
    }

    void shareCover() {
        if (!prefs["covers"].toBool() || !cover || attempted || !selected()) return;
        BlikTrack track{};
        if (!blik_track(session, state.index, &track) || !track.cover) return;
        const bool automatic = prefs["autoHost"].toBool();
        // Автовыбор принимает только уже сверенные байт в байт ссылки.
        const auto base = folder() + "/" + QString::number(track.cover_key, 16) + (automatic ? "-checked-" : "-");
        auto cached = [&](const CoverHost *host) {
            QFile file(base + host->key);
            if (!file.open(QIODevice::ReadOnly) || file.size() > 2048) return false;
            const auto age = QDateTime::currentSecsSinceEpoch() - file.fileTime(QFile::FileModificationTime).toSecsSinceEpoch();
            if (age < 0 || (host == &hosts[0] && age >= 70 * 3600)) return false;
            const auto url = QString::fromUtf8(file.readAll());
            if (!host->accepts(url)) return false;
            artwork = url;
            return true;
        };
        if (cached(selected())) return;
        if (automatic) {
            for (auto &host : hosts) if (&host != selected() && cached(&host)) return;
            if (waitTracks > 0) return;
        }
        upload = new CoverUpload(session, this, prefs, selected());
        upload->begin(pool, track, cache, [this, base, automatic](const CoverHost *host, QString result) {
            upload->deleteLater();
            upload = nullptr;
            if (!host) {
                attempted = true;
                if (!result.isEmpty()) return report(uiText("Обложка Discord · ") + result);
                if (automatic) waitTracks = 10;
                return report(automatic ? uiText("Хранилища обложек недоступны. Повтор через 10 треков")
                                        : uiText("Не удалось загрузить обложку в ") + QString(selected()->name));
            }
            if (!active()) return;
            artwork = result;
            cacheLink(base + host->key, result.toUtf8());
            waitTracks = 0;
            if (host != selected()) {
                prefs["host"] = host->key;
                const auto failure = save("discord.json", QJsonDocument(prefs).toJson(QJsonDocument::Compact));
                if (!failure.isEmpty()) report(failure);
            }
            sync();
        });
    }

    void loadCover() {
        if (!artwork.isEmpty() || upload || lookup || clock.elapsed() < searchAfter) return;
        searchAfter = INT64_MAX;
        if (!catalogImages() || artist.isEmpty()) return shareCover();
        // Ссылка относится к конкретному треку. Даже при совпадении альбома
        // найденный сингл не должен становиться обложкой соседней песни.
        const auto key = QJsonDocument(QJsonArray{artist, title, album}).toJson(QJsonDocument::Compact);
        const auto hash = QCryptographicHash::hash(key, QCryptographicHash::Sha256).toHex();
        const auto path = folder() + "/" + QString::fromLatin1(hash);
        QFile file(path);
        if (file.open(QIODevice::ReadOnly)) {
            const auto url = QString::fromUtf8(file.read(4097));
            if (url.isEmpty()) {
                const auto age = QDateTime::currentSecsSinceEpoch() - file.fileTime(QFile::FileModificationTime).toSecsSinceEpoch();
                if (age >= 0 && age < 7 * 86400) return shareCover();
            } else if (url.size() <= 4096 && validImage(url)) {
                artwork = url;
                return;
            }
        }
        const auto raw = takeString(blik_discord_search(session, viewOf(artist.toUtf8()), viewOf(title.toUtf8())));
        if (raw.isEmpty()) { report(QString::fromUtf8(pereliv_error())); return shareCover(); }
        lookup = new Catalog(session, this);
        lookup->get(QJsonDocument::fromJson(raw).object(), 512 * 1024, [this, path](QByteArray data, QString error) {
            lookup->deleteLater();
            lookup = nullptr;
            QByteArray url;
            if (error.isEmpty()) {
                auto *result = blik_discord_cover(viewOf(artist.toUtf8()), viewOf(title.toUtf8()),
                                                 viewOf(album.toUtf8()), viewOf(data));
                if (result) url = takeString(result);
                else error = QString::fromUtf8(pereliv_error());
            }
            if (!error.isEmpty()) {
                searchAfter = clock.elapsed() + 60000;
                report(uiText("Обложка Discord · ") + error);
            } else cacheLink(path, url);
            if (url.isEmpty()) {
                shareCover();
                if (!artwork.isEmpty()) sync();
                return;
            }
            artwork = QString::fromUtf8(url);
            sync();
        });
    }

    static QString clipped(QString s) {
        if (s.size() <= 128) return s;
        s.truncate(s.at(126).isHighSurrogate() ? 126 : 127);
        return s + "…";
    }

    QJsonObject activity() const {
        auto line = artist;
        if (!state.playing) line = artist.isEmpty() ? uiText("⏸ На паузе") : uiText("⏸ На паузе · ") + artist;
        QJsonObject card{{"type", 2}, {"details", clipped(title).leftJustified(2)},
                         {"state", line.isEmpty() ? QString("—") : clipped(line)}};
        if (state.playing && state.duration > 0 && state.position <= state.duration)
            card["timestamps"] = QJsonObject{{"start", start}, {"end", start + state.duration}};
        const auto custom = prefs["customImage"].toString().trimmed();
        const auto image = !artwork.isEmpty() ? artwork : (!cover && validImage(custom) ? custom : icon);
        // https://docs.discord.com/developers/topics/rpc — пример SET_ACTIVITY.
        if (image.isEmpty()) {
            card["details_url"] = repo;
        } else {
            QJsonObject assets{{"large_image", image}, {"large_url", repo}};
            if (!album.isEmpty()) assets["large_text"] = clipped(album);
            if (favorite && prefs["heart"].toBool(true)) {
                assets["small_image"] = "heart";
                assets["small_text"] = uiText("В избранном");
            } else if (image != icon && !icon.isEmpty() && prefs["appIcon"].toBool(true)) {
                assets["small_image"] = icon;
                assets["small_text"] = uiText("Перелив");
            }
            card["assets"] = assets;
        }
        return card;
    }

    void frame(quint32 op, const QByteArray &body) {
        char head[8];
        qToLittleEndian(op, head);
        qToLittleEndian(quint32(body.size()), head + 4);
        if (socket.bytesToWrite() > maxFrame || socket.write(head, 8) != 8 || socket.write(body) != body.size())
            lost();
    }

    void publish(QJsonValue activity, const QString &nonce) {
        const QJsonObject args{{"pid", QCoreApplication::applicationPid()}, {"activity", activity}};
        frame(1, QJsonDocument(QJsonObject{{"cmd", "SET_ACTIVITY"}, {"args", args}, {"nonce", nonce}})
            .toJson(QJsonDocument::Compact));
    }

    void closeSocket(bool clear) {
        const bool remove = clear && ready && sent.isObject();
        ready = false;
        retry.stop();
        response.stop();
        refresh.stop();
        pending.clear();
        resend = false;
        retried = false;
        sent = QJsonValue();
        if (remove) {
            publish(QJsonValue(), "bye");
            socket.flush();
        }
        socket.abort();
    }

    void lost() {
        if (!ready && !response.isActive()) return;
        if (!ready) ++slot;
        closeSocket(false);
        if (active()) retry.start(6000);
    }

    void dial() {
        auto base = qEnvironmentVariable("XDG_RUNTIME_DIR");
        for (auto name : {"TMPDIR", "TMP", "TEMP"}) if (base.isEmpty()) base = qEnvironmentVariable(name);
        if (base.isEmpty()) base = "/tmp";
        const QString roots[] = {base, base + "/app/com.discordapp.Discord", base + "/snap.discord"};
        const bool present[] = {true, QDir(roots[1]).exists(), QDir(roots[2]).exists()};
        for (int n = 0; n < 30; ++n) {
            const int i = (slot + n) % 30;
            if (!present[i % 3]) continue;
            const auto path = roots[i % 3] + "/discord-ipc-" + QString::number(i / 3);
            struct stat info{};
            if (::stat(QFile::encodeName(path), &info) || !S_ISSOCK(info.st_mode) || info.st_uid != getuid()) continue;
            slot = i;
            response.start(5000);
            socket.connectToServer(path);
            return;
        }
        retry.start(6000);
    }

    // Пересчитываем по событиям. У таймера нет очереди старых карточек.
    void sync(bool force = false) {
        later.stop();
        if (!active()) {
            cancelRequests();
            closeSocket(true);
            return;
        }
        const auto now = clock.elapsed();
        if (paused >= 0 && prefs["hideOnPause"].toBool()) later.start(int(qMax<qint64>(1, paused + 10000 - now)));
        if (!ready) {
            if (!response.isActive() && !retry.isActive()) dial();
            return;
        }
        if (!asked()) {
            if (!asking) {
                asking = true;
                consent();
            }
            return;
        }
        while (!sentAt.isEmpty() && now - sentAt.first() >= 20500) sentAt.removeFirst();
        qint64 wait = sentAt.size() < 5 ? 0 : sentAt.first() + 20500 - now;
        if (paused >= 0) wait = qMax(wait, paused + 300 - now);
        if (wait > 0) {
            if (!later.isActive() || later.remainingTime() > wait) later.start(int(wait));
            resend |= force;
            return;
        }
        if (dirty) {
            BlikTrack track{};
            if (!blik_track(session, state.index, &track)) return closeSocket(true);
            title = textOf(track.title);
            artist = textOf(track.artist);
            album = textOf(track.album);
            cover = track.cover;
            favorite = blik_favorite(session, state.index);
            dirty = false;
        }
        loadCover();
        if (artwork.isEmpty() || (prefs["appIcon"].toBool(true) && !(favorite && prefs["heart"].toBool(true))))
            loadIcon();
        const auto next = activity();
        if (!force && !resend && sent == next) {
            if (state.playing && pending.isEmpty() && !refresh.isActive()) refresh.start(15000);
            return;
        }
        resend = false;
        if (sent != next) retried = false;
        sent = next;
        sentAt.append(now);
        refresh.stop();
        pending = QString::number(++serial);
        response.start(5000);
        publish(sent, pending);
    }

    void failed(bool timeout) {
        pending.clear();
        if (retried) {
            report(timeout ? uiText("Discord не подтвердил карточку") : uiText("Discord отклонил карточку"));
            if (timeout) lost();
            return;
        }
        retried = true;
        sync(true);
    }

    void read() {
        while (socket.bytesAvailable() >= 8) {
            char head[8];
            if (socket.peek(head, 8) != 8) return lost();
            const auto op = qFromLittleEndian<quint32>(head), len = qFromLittleEndian<quint32>(head + 4);
            if (len > maxFrame || op == 2) return lost();
            if (socket.bytesAvailable() < 8 + len) return;
            socket.skip(8);
            const auto body = socket.read(len);
            if (op == 3) {
                if (clock.elapsed() - pingSince >= 1000) { pingSince = clock.elapsed(); pings = 0; }
                if (++pings > 10) return lost();
                frame(4, body);
            } else if (op == 1) {
                const auto doc = QJsonDocument::fromJson(body);
                if (!doc.isObject()) return lost();
                const auto message = doc.object();
                const auto cmd = message["cmd"], evt = message["evt"];
                if (!ready && cmd == "DISPATCH" && evt == "READY") {
                    response.stop();
                    ready = true;
                    sync();
                } else if (ready && !pending.isEmpty() && cmd == "SET_ACTIVITY" && message["nonce"] == pending
                           && (evt == "ERROR" || evt.isNull() || evt.isUndefined())) {
                    response.stop();
                    pending.clear();
                    if (evt == "ERROR") failed(false);
                    else {
                        retried = false;
                        if (state.playing) refresh.start(15000);
                    }
                }
            }
        }
    }

public:
    std::function<void()> consent;
    std::function<void(QString)> report;

    Discord(const Blik *player, QThreadPool *pool, QByteArray cache)
        : session(player), profile(textOf(blik_profile_dir(session))), pool(pool), cache(std::move(cache)) {
        clock.start();
        for (auto *timer : {&retry, &later, &response, &refresh}) {
            timer->setSingleShot(true);
            timer->setTimerType(Qt::PreciseTimer);
        }
        connect(&retry, &QTimer::timeout, this, [this] { sync(); });
        connect(&later, &QTimer::timeout, this, [this] { sync(); });
        connect(&refresh, &QTimer::timeout, this, [this] { sync(true); });
        connect(&response, &QTimer::timeout, this, [this] {
            if (ready) failed(true);
            else { ++slot; closeSocket(false); retry.start(6000); }
        });
        socket.setReadBufferSize(maxFrame + 8);
        connect(&socket, &QLocalSocket::connected, this, [this] {
            pings = 0;
            frame(0, QJsonDocument(QJsonObject{{"v", 1}, {"client_id", appId}}).toJson(QJsonDocument::Compact));
        });
        connect(&socket, &QLocalSocket::readyRead, this, &Discord::read);
        connect(&socket, &QLocalSocket::errorOccurred, this, [this] { lost(); });
        connect(&socket, &QLocalSocket::disconnected, this, &Discord::lost);
    }

    ~Discord() override { closeSocket(true); }

    static bool validImage(const QString &image) {
        const QUrl url(image, QUrl::StrictMode);
        return url.isValid() && url.scheme() == "https" && !url.host().isEmpty() && url.userInfo().isEmpty();
    }

    void resetSettings() {
        network(false);
        prefs = {};
        asking = false;
        network(true);
    }

    void network(bool on) {
        online = on;
        waitTracks = 0;
        attempted = false;
        cancelRequests();
        if (on && prefs.isEmpty()) {
            QFile file(profile.filePath("discord.json"));
            unreadable = false;
            if (file.exists()) {
                QJsonDocument doc;
                if (file.open(QIODevice::ReadOnly) && file.size() <= maxFrame) doc = QJsonDocument::fromJson(file.readAll());
                if (!doc.isObject()) {
                    unreadable = true;
                    report(uiText("Не удалось прочитать discord.json. Показ трека отключён"));
                } else {
                    prefs = doc.object();
                    // У «Искры» было одно разрешение. Разделяем его только при чтении старого файла.
                    if (!prefs.contains("catalogImages"))
                        prefs["catalogImages"] = prefs["covers"].toBool();
                }
            }
        }
        if (unreadable) online = false;
        sync();
    }

    QJsonObject options() const {
        return {{"show", showing()}, {"catalogImages", catalogImages()}, {"hideOnPause", prefs["hideOnPause"].toBool()},
                {"heart", prefs["heart"].toBool(true)}, {"appIcon", prefs["appIcon"].toBool(true)},
                {"covers", prefs["covers"].toBool()}, {"autoHost", prefs["autoHost"].toBool()},
                {"host", prefs["host"].toString("litterbox")}, {"hasId", !prefs["imgurKey"].toString().isEmpty()},
                {"customImage", prefs["customImage"].toString()}};
    }

    void configure(QJsonObject changes) {
        asking = false;
        if (unreadable) return report(uiText("Настройки Discord не сохранены. Проверь discord.json"));
        if (!online) return;
        auto next = prefs;
        next["catalogImages"] = catalogImages();
        next["asked"] = true;
        for (auto it = changes.begin(); it != changes.end(); ++it) next[it.key()] = it.value();
        if (next != prefs) {
            for (auto key : {"show", "catalogImages", "covers", "host", "autoHost", "imgurKey"}) {
                if (next.value(key) == prefs.value(key)) continue;
                resetCover();
                attempted = false;
                waitTracks = 0;
                break;
            }
            const auto failure = save("discord.json", QJsonDocument(next).toJson(QJsonDocument::Compact));
            if (!failure.isEmpty()) {
                report(failure);
                // Запрет применяем сразу, новое разрешение при ошибке не выдаём.
                prefs["show"] = showing() && next["show"].toBool();
                if (next["covers"] == false) prefs["covers"] = false;
                if (next["catalogImages"] == false) {
                    prefs["catalogImages"] = false;
                    resetCover();
                }
                prefs["asked"] = true;
                return sync();
            }
            prefs = next;
        }
        sync();
    }

    void update(BlikState next, bool changedTrack, bool available) {
        hasTrack = available;
        dirty |= changedTrack;
        if (changedTrack) {
            if (waitTracks && state.index != next.index) --waitTracks;
            attempted = false;
            resetCover();
        }
        const auto at = clock.elapsed() - next.position;
        const bool shifted = next.playing && qAbs(at - anchor) >= 750;
        const bool changed = changedTrack || next.playing != state.playing || next.stopped != state.stopped || shifted;
        state = next;
        if (!changed) return;
        if (next.playing || next.stopped) paused = -1;
        else if (paused < 0) paused = clock.elapsed();
        if (next.playing && (changedTrack || shifted || !start)) {
            anchor = at;
            start = QDateTime::currentMSecsSinceEpoch() - next.position;
        }
        sync();
    }
};
