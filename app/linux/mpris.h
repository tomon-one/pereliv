#pragma once
#include "language.h"
#include "session.h"
#include <QGuiApplication>
#include <QDBusConnection>
#include <QDBusError>
#include <QDBusMessage>
#include <QDBusMetaType>
#include <QDBusVirtualObject>
#include <QTemporaryFile>
#include <QTimer>
#include <QMutex>
#include <QBuffer>
#include <QImageReader>
#include <QPainter>
#include <QUrl>
#include <functional>
#include <memory>
#include <utility>

inline QString textOf(BlikText text) {
    return QString::fromUtf8(text.data, text.len).remove(QChar::Null);
}

// JPEG уменьшаем при декодировании. Для встроенных GIF и BMP берём один кадр.
inline QImage coverFrame(const uint8_t *bytes, size_t len, int side) {
    auto raw=QByteArray::fromRawData(reinterpret_cast<const char *>(bytes),len);
    QBuffer buffer(&raw);
    buffer.open(QIODevice::ReadOnly);
    QImageReader reader(&buffer);
    reader.setAutoTransform(true);
    const auto size=reader.size();
    if (!size.isValid() || size.width()>8192 || size.height()>8192) return {};
    if (size.width()>side || size.height()>side) reader.setScaledSize(size.scaled(side,side,Qt::KeepAspectRatio));
    return reader.read();
}

inline QByteArray encodeCover(const uint8_t *bytes, size_t len, int side) {
    const auto frame=coverFrame(bytes,len,side);
    if (frame.isNull()) return {};
    QImage rgb(frame.size(),QImage::Format_RGB32);
    rgb.fill(Qt::white);
    QPainter(&rgb).drawImage(0,0,frame);
    QBuffer jpeg;
    jpeg.open(QIODevice::WriteOnly);
    return rgb.save(&jpeg,"JPEG",90) ? jpeg.data() : QByteArray{};
}

inline uint8_t *loadThumbnail(const Blik *session, size_t row, const char *cache, int side, size_t *len) {
    QByteArray result;
    return blik_thumbnail(session,row,cache,side,len,[](BlikText raw,uint32_t pixels,void *context) -> BlikText {
        auto &jpeg=*static_cast<QByteArray *>(context);
        jpeg=encodeCover(reinterpret_cast<const uint8_t *>(raw.data),raw.len,pixels);
        return {jpeg.constData(),size_t(jpeg.size())};
    },&result);
}

inline QByteArray coverJpeg(const uint8_t *bytes, size_t len, int side) {
    if (len>=2 && bytes[0]==0xff && bytes[1]==0xd8)
        return QByteArray(reinterpret_cast<const char *>(bytes),len);
    return encodeCover(bytes,len,side);
}

// Некоторые запускатели не экранируют «?» и «#» в имени файла.
inline QString localPath(const QString &uri) {
    if (!uri.startsWith("file://", Qt::CaseInsensitive)) return {};
    const auto at = uri.indexOf('/', 7);
    if (at < 0 || (at != 7 && uri.mid(7, at - 7).compare("localhost", Qt::CaseInsensitive))) return {};
    auto bytes = uri.mid(at).toUtf8();
    auto hex = [](char c) {
        if ('0' <= c && c <= '9') return c - '0';
        if ('a' <= c && c <= 'f') return c - 'a' + 10;
        if ('A' <= c && c <= 'F') return c - 'A' + 10;
        return -1;
    };
    // Декодируем на месте, одиночный % оставляем как часть имени.
    qsizetype size = 0;
    for (qsizetype i = 0; i < bytes.size(); ++i) {
        if (bytes[i] == '%' && i + 2 < bytes.size()) {
            const int a = hex(bytes[i+1]), b = hex(bytes[i+2]);
            if (a >= 0 && b >= 0) {
                bytes[size++] = char(a * 16 + b);
                i += 2;
                continue;
            }
        }
        bytes[size++] = bytes[i];
    }
    bytes.truncate(size);
    return bytes.isValidUtf8() && !bytes.contains('\0') ? QString::fromUtf8(bytes) : QString{};
}

class Mpris final : public QObject {
    const QString path = "/org/mpris/MediaPlayer2", root = "org.mpris.MediaPlayer2";
    const QString player = root + ".Player", service = root + ".pereliv";
    const QString properties = "org.freedesktop.DBus.Properties";
    const QStringList loops{"None", "Playlist", "Track"};
    QDBusConnection bus = QDBusConnection::sessionBus();
    Blik *session;
    BlikState state{};
    bool registered = false;
    QString trackId;
    QStringList arrived;
    uint64_t artKey = 0;
    std::unique_ptr<QTemporaryFile> art;
    const QVariantMap identity{
        {"Identity", uiText("Перелив")}, {"DesktopEntry", QGuiApplication::desktopFileName()},
        {"CanQuit", false}, {"CanRaise", false}, {"HasTrackList", false},
        {"SupportedUriSchemes", QStringList{"file"}},
        {"SupportedMimeTypes", QStringList{"audio/flac", "audio/x-flac", "audio/mpeg", "audio/mp4",
            "audio/x-m4a", "audio/ogg", "audio/x-vorbis+ogg", "audio/wav", "audio/x-wav",
            "audio/opus", "audio/x-opus+ogg", "audio/aiff", "audio/x-aiff", "audio/x-caf",
            "audio/aac", "audio/x-aac", "audio/x-wavpack", "audio/x-ape", "audio/ape", "audio/x-ms-wma", "audio/zvell", "audio/x-zvell"}}
    };
    QVariantMap playback{
        {"Rate", 1.0}, {"MinimumRate", 1.0}, {"MaximumRate", 1.0},
        {"CanPlay", true}, {"CanPause", true}, {"CanSeek", true}, {"CanControl", true},
        {"CanGoPrevious", true}, {"CanGoNext", true}, {"Position", qint64(0)}, {"Metadata", QVariantMap{}}
    };

    void metadata(const BlikTrack &track, const QByteArray &cache, int side) {
        // Тот же FNV-1a, что в 0.1.1. Номер в сетке не годится после пересортировки.
        quint64 hash = 0xcbf29ce484222325ULL;
        for (size_t i = 0; i < track.path.len; ++i)
            hash = (hash ^ quint8(track.path.data[i])) * 0x100000001b3ULL;
        trackId = QString("/ru/pereliv/track/%1").arg(hash, 16, 16, QChar('0'));
        QVariantMap meta{
            {"mpris:trackid", QVariant::fromValue(QDBusObjectPath(trackId))},
            {"xesam:url", QUrl::fromLocalFile(textOf(track.path)).toString(QUrl::FullyEncoded)},
            {"xesam:title", textOf(track.title)}
        };
        if (state.duration > 0) meta["mpris:length"] = state.duration * 1000LL;
        if (track.artist.len) meta["xesam:artist"] = QStringList{textOf(track.artist)};
        if (track.album.len) meta["xesam:album"] = textOf(track.album);
        if (track.album_artist.len) meta["xesam:albumArtist"] = QStringList{textOf(track.album_artist)};
        if (track.genre.len) meta["xesam:genre"] = QStringList{textOf(track.genre)};

        // У .thumb служебный заголовок. Рабочему столу нужен обычный JPEG.
        // Сохраняем только текущий, общую обложку альбома повторно не читаем.
        if (!track.cover || artKey != track.cover_key) art.reset();
        if (track.cover && !art) {
            size_t len = 0;
            if (auto *bytes = loadThumbnail(session, state.index, cache, side, &len)) {
                auto file = std::make_unique<QTemporaryFile>(QFile::decodeName(cache) + "/mpris-XXXXXX.jpg");
                const auto jpeg=coverJpeg(bytes,len,side);
                if (!jpeg.isEmpty() && file->open() && file->write(jpeg)==jpeg.size() && file->flush()) {
                    file->close();
                    art = std::move(file);
                    artKey = track.cover_key;
                } else qWarning("MPRIS: %s", qPrintable(file->errorString()));
                pereliv_free_bytes(bytes, len);
            } else qWarning("MPRIS: %s", pereliv_error());
        }
        if (art) meta["mpris:artUrl"] = QUrl::fromLocalFile(art->fileName()).toString(QUrl::FullyEncoded);
        playback["Metadata"] = meta;
    }

    // Чтение последнего состояния не должно стоять в очереди за сканированием диска.
    // Команды остаются в потоке сессии, ответ отправляется после исполнения.
    struct Endpoint final : QDBusVirtualObject {
        QMutex mutex;
        Mpris *owner;
        QVariantMap snapshot;
        const QString xml;
        explicit Endpoint(Mpris *m) : owner(m), xml(m->introspect()) {}
        QString introspect(const QString &) const override { return xml; }

        bool handleMessage(const QDBusMessage &msg, const QDBusConnection &connection) override {
            QMutexLocker lock(&mutex);
            if (!owner) return false;
            const auto method=msg.member();
            if (msg.interface()==owner->properties && (method=="Get" || method=="GetAll")) {
                const bool all=method=="GetAll";
                auto error=[&](QDBusError::ErrorType code) {
                    return connection.send(msg.createErrorReply(code,method));
                };
                if (msg.signature()!=(all ? "s" : "ss")) return error(QDBusError::InvalidArgs);
                const auto args=msg.arguments();
                const auto group=args[0].toString();
                if (group!=owner->root && group!=owner->player) return error(QDBusError::UnknownInterface);
                const auto &map=group==owner->root ? owner->identity : snapshot;
                if (all) return connection.send(msg.createReply(QVariant(map)));
                auto it=map.constFind(args[1].toString());
                if (it==map.cend()) return error(QDBusError::UnknownProperty);
                return connection.send(msg.createReply(QVariant::fromValue(QDBusVariant(it.value()))));
            }
            msg.setDelayedReply(true);
            return QMetaObject::invokeMethod(owner,[m=owner,msg,connection] {
                if (!m->execute(msg,connection))
                    connection.send(msg.createErrorReply(QDBusError::UnknownMethod,msg.member()));
            },Qt::QueuedConnection);
        }
    };
    Endpoint *endpoint=nullptr;
    void publish() {
        QMutexLocker lock(&endpoint->mutex);
        endpoint->snapshot=playback;
        endpoint->snapshot["Position"]=state.position*1000LL;
    }

    void changed(const QVariantMap &values) {
        publish();
        auto msg = QDBusMessage::createSignal(path, properties, "PropertiesChanged");
        bus.send(msg << player << values << QStringList{});
    }

    static bool writable(const QString &key) {
        return key == "LoopStatus" || key == "Shuffle" || key == "Rate" || key == "Volume";
    }

    QString introspect() const {
        auto fields = [](const QVariantMap &map) {
            QString xml;
            for (auto it = map.cbegin(); it != map.cend(); ++it) {
                xml += QString(R"(<property name="%1" type="%2" access="%3"/>)")
                    .arg(it.key(), QDBusMetaType::typeToSignature(it->metaType()), writable(it.key()) ? "readwrite" : "read");
            }
            return xml;
        };
        return "<interface name=\"" + root + "\">" + fields(identity) +
            R"(<method name="Raise"/><method name="Quit"/></interface>)" +
            "<interface name=\"" + player + "\">" + fields(playback) +
            R"(<method name="Play"/><method name="Pause"/><method name="PlayPause"/>
               <method name="Stop"/><method name="Previous"/><method name="Next"/>
               <method name="Seek"><arg type="x" direction="in"/></method>
               <method name="OpenUri"><arg type="s" direction="in"/></method>
               <method name="SetPosition"><arg type="o" direction="in"/><arg type="x" direction="in"/></method>
               <signal name="Seeked"><arg type="x"/></signal></interface>)";
    }

    bool execute(const QDBusMessage &msg, const QDBusConnection &connection) {
        const auto method = msg.member(), sig = msg.signature(), iface = msg.interface();
        const auto args = msg.arguments();
        auto error = [&](QDBusError::ErrorType code) {
            return connection.send(msg.createErrorReply(code, method));
        };
        QString failure;
        auto apply = [&](BlikAction action, qint64 value) { failure = command(action, value); };
        if (iface == properties) {
            if (method!="Set") return false;
            if (sig!="ssv") return error(QDBusError::InvalidArgs);
            const auto group = args[0].toString();
            if (group != root && group != player) return error(QDBusError::UnknownInterface);
            const auto &map = group == root ? identity : playback;
            const auto key = args[1].toString();
            if (!map.contains(key)) return error(QDBusError::UnknownProperty);
            if (!writable(key)) return error(QDBusError::PropertyReadOnly);
            const auto value = args[2].value<QDBusVariant>().variant();
            if (map[key].metaType() != value.metaType()) return error(QDBusError::InvalidArgs);
            if (value != map[key]) {
                if (key == "Volume") {
                    if (!qIsFinite(value.toDouble())) return error(QDBusError::InvalidArgs);
                    const bool ok = setVolume(value.toDouble());
                    if (!ok) return connection.send(msg.createErrorReply(QDBusError::Failed, pereliv_error()));
                } else if (key == "Shuffle") apply(BLIK_SHUFFLE, 0);
                else if (key == "LoopStatus" && loops.contains(value.toString()))
                    apply(BLIK_REPEAT, loops.indexOf(value.toString()));
                else return error(QDBusError::InvalidArgs);
            }
        } else if (iface == player) {
            if (method == "OpenUri") {
                if (sig != "s") return error(QDBusError::InvalidArgs);
                const auto file = localPath(args[0].toString());
                if (file.isEmpty()) return error(QDBusError::InvalidArgs);
                // Один таймер на подборку, без задержки для запуска с готовым списком.
                if (arrived.isEmpty()) QTimer::singleShot(250, this, [this] {
                    openFiles(std::exchange(arrived, {}));
                });
                arrived.append(file);
            } else if (method == "Seek" || method == "SetPosition") {
                const bool relative = method == "Seek";
                if (sig != (relative ? "x" : "ox")) return error(QDBusError::InvalidArgs);
                const qint64 us = args.last().toLongLong();
                const qint64 ms = relative ? qMax(0LL, state.position + us / 1000) : us / 1000;
                if (relative || (args[0].value<QDBusObjectPath>().path() == trackId && us >= 0
                                 && (!state.duration || us <= state.duration * 1000LL))) {
                    if (state.duration && ms >= state.duration) apply(BLIK_MEDIA_NEXT, 0);
                    else if (relative) apply(BLIK_NUDGE, us / 1000);
                    else apply(BLIK_SEEK, ms);
                }
            } else if (!sig.isEmpty()) return error(QDBusError::InvalidArgs);
            else if (method == "Next") {
                if (playback["CanGoNext"].toBool()) apply(BLIK_MEDIA_NEXT, 0);
            } else if (method == "Previous") {
                if (playback["CanGoPrevious"].toBool()) apply(BLIK_MEDIA_PREVIOUS, 0);
            }
            else if (method == "Stop") apply(BLIK_STOP, 0);
            else if (method == "PlayPause") apply(BLIK_TOGGLE, 0);
            else if (method == "Play") apply(BLIK_PLAY, 0);
            else if (method == "Pause") apply(BLIK_PAUSE, 0);
            else return false;
        } else if (iface != root || (method != "Raise" && method != "Quit")) return false;
        return connection.send(failure.isEmpty() ? msg.createReply() :
            msg.createErrorReply(QDBusError::Failed, failure));
    }

public:
    std::function<void(const QStringList &)> openFiles;
    std::function<QString(BlikAction, qint64)> command;
    std::function<void(double)> volumeChanged;
    bool setVolume(double value) {
        const bool ok = blik_set_slider(session, value);
        const double actual = blik_slider(session);
        if (registered && playback["Volume"] != actual) {
            playback["Volume"] = actual;
            changed({{"Volume", actual}});
            volumeChanged(actual);
        }
        return ok;
    }
    explicit Mpris(Blik *s) : session(s) {}
    ~Mpris() override {
        if (endpoint) {
            QMutexLocker lock(&endpoint->mutex);
            endpoint->owner=nullptr;
        }
        if (registered) {
            bus.unregisterService(service);
            bus.unregisterObject(path);
        }
        if (endpoint) endpoint->deleteLater();
    }

    bool update(BlikState next, BlikAction action, const BlikTrack *track, const QByteArray &cache, int side) {
        if (!registered && !bus.isConnected()) {
            qWarning("MPRIS: %s", qPrintable(bus.lastError().message()));
            return false;
        }
        const auto old = state;
        state = next;
        const bool available = blik_has_current(session);
        if (!available) track=nullptr;
        const bool seeked = !track && (action == BLIK_SEEK || action == BLIK_NUDGE || state.position < old.position);
        const bool cleared = !available && !trackId.isEmpty();
        const bool statusChanged = !registered || track || cleared || state.playing != old.playing ||
            state.lost != old.lost || state.stopped != old.stopped;
        if (registered && old.position!=state.position) {
            QMutexLocker lock(&endpoint->mutex);
            endpoint->snapshot["Position"]=state.position*1000LL;
        }
        if (!statusChanged && !seeked && state.repeat == old.repeat && state.shuffled == old.shuffled
                && state.revision == old.revision)
            return true;

        QVariantMap values;
        auto capability = [&](const char *name, bool on) {
            if (!registered || playback[name].toBool()!=on) values[name] = playback[name] = on;
        };
        for (const auto *key : {"CanPlay", "CanPause", "CanSeek"}) capability(key, available);
        capability("CanGoPrevious", available && blik_cursor(session)>0);
        capability("CanGoNext", available && blik_can_advance(session));
        if (statusChanged) {
            const QString status = state.stopped ? "Stopped" :
                state.playing && !state.lost ? "Playing" : "Paused";
            values["PlaybackStatus"] = playback["PlaybackStatus"] = status;
        }
        if (!registered || state.repeat != old.repeat)
            values["LoopStatus"] = playback["LoopStatus"] = loops[state.repeat];
        if (!registered || state.shuffled != old.shuffled)
            values["Shuffle"] = playback["Shuffle"] = state.shuffled;
        if (track) {
            metadata(*track, cache, side);
            values["Metadata"] = playback["Metadata"];
        } else if (cleared) {
            trackId.clear();
            art.reset();
            artKey = 0;
            values["Metadata"] = playback["Metadata"] = QVariantMap{};
        }
        if (!registered) {
            // До объявления имени первая карточка уже должна содержать обложку.
            playback["Volume"] = blik_slider(session);
            endpoint=new Endpoint(this);
            endpoint->moveToThread(qApp->thread());
            publish();
            if (!bus.registerVirtualObject(path, endpoint)) {
                qWarning("MPRIS: %s", qPrintable(bus.lastError().message()));
                return false;
            }
            registered = bus.registerService(service);
            if (!registered) {
                bus.unregisterObject(path);
                qWarning("MPRIS: %s", qPrintable(bus.lastError().message()));
            }
            return registered;
        }
        if (!values.isEmpty()) changed(values);
        if (seeked) {
            auto msg = QDBusMessage::createSignal(path, player, "Seeked");
            bus.send(msg << state.position * 1000LL);
        }
        return true;
    }
};
