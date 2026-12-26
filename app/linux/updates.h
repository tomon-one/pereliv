#pragma once
#include "language.h"
#include "catalog.h"
#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDir>
#include <QProcess>
#include <QTemporaryFile>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// Оставляем старый образ на месте до явного "Установить и перезапустить".
// Оба файла в одной папке, обмен имён атомарный.
class AppImage {
    struct stat original{};
    QCryptographicHash hash{QCryptographicHash::Sha256};
    QTemporaryFile draft;
    qint64 expected = 0;
    QByteArray digest;
    struct stat verified{};

    static bool header(QFile &file) {
        const auto bytes = file.read(11);
        return bytes.size() == 11 && bytes.startsWith("\177ELF") && bytes.mid(8) == "AI\002";
    }

    bool unchanged() const {
        struct stat now{};
        return !path.isEmpty() && !::lstat(QFile::encodeName(path), &now) && now.st_ino == original.st_ino
            && now.st_dev == original.st_dev && now.st_size == original.st_size
            && now.st_mtim.tv_sec == original.st_mtim.tv_sec && now.st_mtim.tv_nsec == original.st_mtim.tv_nsec;
    }

public:
    QString path;
    explicit AppImage(const QString &program) {
        if (program == QCoreApplication::applicationFilePath() || program != qEnvironmentVariable("APPIMAGE")
            || program != QFileInfo(program).canonicalFilePath()) return;
        QFile file(program);
        if (!::lstat(QFile::encodeName(program), &original) && S_ISREG(original.st_mode)
            && QFileInfo(program).isExecutable() && file.open(QIODevice::ReadOnly) && header(file)) path = program;
    }

    QString begin(const QJsonObject &news) {
        if (!unchanged()) return uiText("Образ плеера изменился. Перезапусти плеер");
        draft.setFileTemplate(QFileInfo(path).absolutePath() + "/.pereliv.XXXXXX");
        if (!draft.open()) return uiText("Не удалось создать файл обновления · ") + draft.errorString();
        expected = news["size"].toInteger();
        digest = news["sha256"].toString().toLower().toLatin1();
        return {};
    }

    int percent() const { return expected ? int(draft.size() * 100 / expected) : 0; }

    QString append(const QByteArray &chunk) {
        if (chunk.size() > expected - draft.pos()) return uiText("Размер обновления не совпал");
        if (draft.write(chunk) != chunk.size()) return uiText("Ошибка записи обновления · ") + draft.errorString();
        hash.addData(chunk);
        return {};
    }

    QString finish() {
        if (!draft.flush() || ::fsync(draft.handle())) return uiText("Не удалось сохранить обновление на диске");
        if (draft.size() != expected || hash.result().toHex() != digest || !draft.seek(0) || !header(draft))
            return uiText("Размер, SHA-256 или формат AppImage не совпал");
        // До подтверждения установки файл может оставаться рядом с плеером.
        if (draft.fileName().isEmpty() || ::fstat(draft.handle(), &verified))
            return uiText("Не удалось проверить файл на диске");
        return {};
    }

    QString restart() {
        struct stat file{}, entry{};
        const auto temp = QFile::encodeName(draft.fileName()), target = QFile::encodeName(path);
        if (!verified.st_ino || !unchanged() || ::fstat(draft.handle(), &file) || ::lstat(temp, &entry)
            || file.st_dev != entry.st_dev || file.st_ino != entry.st_ino || file.st_size != expected
            || file.st_ctim.tv_sec != verified.st_ctim.tv_sec || file.st_ctim.tv_nsec != verified.st_ctim.tv_nsec
            || ::fchmod(draft.handle(), (original.st_mode & 0755) | 0700) || ::fsync(draft.handle()))
            return uiText("Не удалось подготовить образ. Прежняя версия сохранена");
        auto swap = [&] { return ::renameat2(AT_FDCWD, temp, AT_FDCWD, target, RENAME_EXCHANGE) == 0; };
        if (!swap()) return uiText("Не удалось заменить образ. Прежняя версия сохранена");
        draft.setAutoRemove(false);
        auto env = QProcessEnvironment::systemEnvironment();
        const auto mount = env.value("APPDIR");
        for (auto key : {"APPDIR", "APPIMAGE", "ARGV0", "OWD", "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID",
                         "PERELIV_UPDATE_BACK", "QT_PLUGIN_PATH", "QT_QPA_PLATFORM_PLUGIN_PATH"}) env.remove(key);
        for (auto key : {"LD_LIBRARY_PATH", "PATH"}) {
            auto parts = env.value(key).split(':', Qt::SkipEmptyParts);
            parts.removeIf([&](const QString &p) { return p == mount || p.startsWith(mount + "/") || p.startsWith("/tmp/.mount_"); });
            if (parts.isEmpty()) env.remove(key);
            else env.insert(key, parts.join(':'));
        }
        // Передаём пути отдельными аргументами. При сбое в первые пять секунд
        // возвращаем прежний файл и запускаем его с сообщением о возврате.
        QProcess child;
        child.setProcessEnvironment(env);
        child.setWorkingDirectory(QFileInfo(path).absolutePath());
        child.setProgram("/bin/sh");
        child.setArguments({"-c", R"(
            n=0
            while kill -0 "$1" 2>/dev/null; do
                n=$((n+1))
                if [ "$n" -gt 300 ]; then /bin/mv -f -- "$3" "$2"; exit 1; fi
                /bin/sleep 0.1
            done
            "$2" & pid=$!
            /bin/sleep 5
            if ! kill -0 "$pid" 2>/dev/null && ! wait "$pid"; then
                /bin/mv -f -- "$3" "$2" && PERELIV_UPDATE_BACK=1 exec "$2"
                exit 1
            fi
            /bin/rm -f -- "$3"
        )", "pereliv", QString::number(QCoreApplication::applicationPid()), path, draft.fileName()});
        if (child.startDetached()) return {};
        if (!swap()) return uiText("Не удалось вернуть прежний образ. Он сохранён в ") + draft.fileName();
        draft.setAutoRemove(true);
        return uiText("Не удалось перезапустить плеер. Прежняя версия восстановлена");
    }
};

class Updates final : public QObject {
    const Blik *session;
    const QString program;
    bool online = false;
    QTimer automatic, timeout;
    Catalog *http = nullptr;
    QJsonObject state;
    QByteArray manifest;
    std::unique_ptr<AppImage> image;
    int progress = -1;
    QString error;

    QJsonObject call(const QByteArray &action, const QByteArray &data = {}) {
        const auto raw = takeString(blik_updates(session, viewOf(action), viewOf(data)));
        if (raw.isEmpty()) error = QString::fromUtf8(pereliv_error());
        return QJsonDocument::fromJson(raw).object();
    }

    void publish() {
        automatic.stop();
        if (!online) return;
        if (!http && !image && state["auto"].toBool()) automatic.start(1000 * state["delay"].toInt());
        auto view = state;
        view["busy"] = http != nullptr;
        view["progress"] = progress;
        view["ready"] = image && !http;
        view["install"] = state["news"].toObject().contains("url")
            && program != QCoreApplication::applicationFilePath();
        if (!error.isEmpty()) view["error"] = error;
        changed(view);
    }

    void end(const QString &action, const QString &failure = {}) {
        timeout.stop();
        const bool download = bool(image);
        http->deleteLater();
        http = nullptr;
        error = failure;
        if (!download) state = call(action.toUtf8(), manifest);
        else if (!error.isEmpty()) image.reset();
        manifest = {};
        progress = -1;
        publish();
    }

    void fetch(const QUrl &url, int hops = 4) {
        auto *reply = http->start(url);
        if (!reply) return end("failed", QString::fromUtf8(pereliv_error()));
        reply->setReadBufferSize(128 << 10);
        auto consume = [this, reply] {
            if (reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() != 200) {
                reply->readAll();
                return;
            }
            const auto part = reply->readAll();
            if (image) {
                error = image->append(part);
                const auto percent = image->percent();
                if (progress != percent) { progress = percent; publish(); }
            } else if (part.size() > (1 << 20) - manifest.size()) error = uiText("Слишком большой ответ");
            else manifest.append(part);
            if (!error.isEmpty() && !reply->isFinished()) reply->abort();
        };
        connect(reply, &QNetworkReply::readyRead, http, consume);
        connect(reply, &QNetworkReply::finished, http, [this, reply, hops, consume] {
            reply->deleteLater();
            if (reply->bytesAvailable() && error.isEmpty()) consume();
            if (!error.isEmpty()) return end("failed", error);
            const auto status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
            if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308) {
                const auto next = reply->url().resolved(reply->attribute(QNetworkRequest::RedirectionTargetAttribute).toUrl());
                if (hops > 0 && next.isValid() && blik_release_redirect(viewOf(next.toEncoded())))
                    return fetch(next, hops - 1);
                return end("failed", uiText("Недопустимый адрес обновления"));
            }
            if (status == 404 && !image) return end("missing");
            if (status != 200 || reply->error() != QNetworkReply::NoError)
                return end("failed", status && status != 200 ? QString(uiText("Ошибка HTTP %1")).arg(status) : uiText("Ошибка соединения"));
            if (image) return end({}, image->finish());
            end("ok");
        });
    }

public:
    std::function<void(QJsonObject)> changed;
    std::function<void()> quit;

    Updates(const Blik *session, const QString &program) : session(session), program(program) {
        automatic.setSingleShot(true);
        timeout.setSingleShot(true);
        connect(&automatic, &QTimer::timeout, this, [this] { run("check"); });
        connect(&timeout, &QTimer::timeout, this, [this] {
            const bool downloading = bool(image);
            delete http;
            http = nullptr;
            image.reset();
            manifest = {};
            progress = -1;
            error = uiText("Истекло время ожидания ответа");
            if (!downloading) state = call("failed");
            publish();
        });
    }

    void network(bool on) {
        online = on;
        automatic.stop();
        timeout.stop();
        delete http;
        http = nullptr;
        image.reset();
        manifest = {};
        progress = -1;
        error.clear();
        if (online) run("state");
        else state = {};
    }

    void run(const QByteArray &action) {
        if (!online) return;
        if (action == "restart" && image && !http) {
            error = image->restart();
            if (error.isEmpty()) return quit();
            image.reset();
        } else if (action == "check" || action == "install") {
            if (http || image) return;
            error.clear();
            QUrl url;
            if (action == "install") {
                const auto latest = call("state")["news"].toObject();
                if (latest.isEmpty() || latest != state["news"].toObject() || !latest.contains("url")) {
                    error = uiText("Проверь выпуск ещё раз");
                    return publish();
                }
                image = std::make_unique<AppImage>(program);
                error = image->begin(latest);
                if (!error.isEmpty()) { image.reset(); return publish(); }
                progress = 0;
                url = QUrl(latest["url"].toString(), QUrl::StrictMode);
            } else {
                url = QUrl(call("request")["url"].toString(), QUrl::StrictMode);
                if (!url.isValid()) { state = call("failed"); return publish(); }
            }
            http = new Catalog(session, this);
            timeout.start(image ? 300000 : 30000);
            publish();
            return fetch(url);
        } else {
            state = call(action);
        }
        publish();
    }
};
