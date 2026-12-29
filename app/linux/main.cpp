#include "language.h"
#include "mpris.h"
#include "discord.h"
#include "network.h"
#include "updates.h"
#include <QApplication>
#include <QStyle>
#include <QCache>
#include <QComboBox>
#include <QPointer>
#include <QPaintEvent>
#include <QActionGroup>
#include <QSaveFile>
#include <QPlainTextEdit>
#include <QProgressBar>
#include <QSocketNotifier>
#include <QSystemTrayIcon>
#include <QScopeGuard>
#include <QShortcut>
#include <QFileSystemWatcher>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/inotify.h>
#include <unistd.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif
#include <QScreen>
#include <QWindow>
#include <QToolButton>
#include <QPropertyAnimation>
#include <QDBusConnectionInterface>
#include <QDBusPendingCallWatcher>
#include <QDesktopServices>
#include <QDir>
#include <QDropEvent>
#include <QLabel>
#include <QJsonArray>
#include <csignal>
#include <sys/eventfd.h>
#include <unistd.h>
#include <QKeyEvent>
#include <QListView>
#include <QLockFile>
#include <QMenu>
#include <QMessageBox>
#include <QMimeData>
#include <QPushButton>
#include <QSet>
#include <QSlider>
#include <QStandardPaths>
#include <QDirIterator>
#include <QThread>
#include <QThreadPool>
#include <QTimer>
#include <QVBoxLayout>
#include <algorithm>
#include <QScrollArea>
#include <QScrollBar>
#include <QSplitter>
#include "playback.h"
#include "editor.h"
#include "look.h"
#include <cstring>
#include <functional>
#include <optional>

static constexpr int side = 168;

static QString programPath() {
    const auto exe = QCoreApplication::applicationFilePath();
    const auto image = qEnvironmentVariable("APPIMAGE");
    if (qEnvironmentVariableIsEmpty("APPDIR") || !image.startsWith('/'))
        return exe;
    const auto dir = QDir(qEnvironmentVariable("APPDIR")).canonicalPath();
    // Не принимать родительский AppImage за свой.
    if (!dir.isEmpty() && dir != "/" && exe.startsWith(dir + '/'))
        return image;
    return exe;
}

// Отдельный файл стенда, чтобы не менять автозапуск 0.1.1.
static QString autostartFile() {
    return QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation)
        + "/autostart/ru.pereliv.blik.desktop";
}

static QString setAutostart(bool on, const QString &program) {
    const auto path = autostartFile();
    const QFileInfo info(path);
    if (info.isSymLink() || (info.exists() && !info.isFile()))
        return uiText("Файл автозапуска занят: ") + path;
    if (!on) {
        QFile file(path);
        if (!info.exists() || file.remove()) return {};
        return uiText("Автозапуск не выключился: ") + file.errorString();
    }
    if (!program.startsWith('/') || program.contains('\n') || program.contains('\r'))
        return uiText("Неверный путь к плееру");
    if (!QDir().mkpath(info.absolutePath())) return uiText("Не удалось создать папку автозапуска");
    // Сначала экранирование Exec, затем строки desktop-файла.
    QString quoted;
    for (QChar ch : program) {
        if (ch == '"' || ch == '$' || ch == '`' || ch == '\\') quoted += '\\';
        if (ch == '%') quoted += '%';
        quoted += ch;
    }
    const auto entry = QString("[Desktop Entry]\nType=Application\nName=Pereliv\nName[ru]=Перелив\n"
        "Comment=Music player\nComment[ru]=Музыкальный плеер\nExec=\"%1\"\nIcon=pereliv\nTerminal=false\n"
        "X-GNOME-Autostart-enabled=true\n").arg(quoted.replace("\\", "\\\\")).toUtf8();
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly) || file.write(entry) != entry.size() || !file.commit())
        return uiText("Автозапуск не включился: ") + file.errorString();
    return {};
}

static QString readAutostart(bool &on, const QString &program = {}) {
    on = false;
    QFile file(autostartFile());
    const QFileInfo info(file);
    if (!info.exists() && !info.isSymLink()) return {};
    if (!info.isFile() || info.isSymLink() || info.size() > 65536)
        return uiText("Неверный файл автозапуска: ") + file.fileName();
    if (!file.open(QIODevice::ReadOnly)) return uiText("Автозапуск: ") + file.errorString();
    QString old;
    while (!file.atEnd()) {
        auto line = file.readLine().trimmed();
        if (line == "Hidden=true" || line == "X-GNOME-Autostart-enabled=false") return {};
        if (!program.isEmpty() && line.startsWith("Exec=\"") && line.endsWith('"')) {
            auto path = QString::fromUtf8(line.mid(6, line.size()-7)).replace("\\\\", "\\");
            for (qsizetype i = 0; i < path.size(); ++i) {
                if (path[i] == '\\' && i+1 < path.size()) ++i;
                else if (path[i] == '%' && i+1 < path.size() && path[i+1] == '%') ++i;
                old += path[i];
            }
        }
    }
    if (file.error() != QFileDevice::NoError) return uiText("Автозапуск: ") + file.errorString();
    on = true;
    // Обновление AppImage. Не перехватывать другую работающую копию.
    if (old.startsWith('/') && old != program && !QFileInfo::exists(old))
        return setAutostart(true, program);
    return {};
}

static QString label(const BlikTrack &track, const QString &separator) {
    auto title = textOf(track.title);
    if (track.artist.len) title += separator + textOf(track.artist);
    return title;
}

struct Tile {
    QString text, path;
    QIcon icon;
    int pixels;
    QString duration;
};

class Tiles : public QAbstractListModel {
public:
    QSize cellSize{175,222};
    int pixels = side;
    int count = 0;
    QList<int> matches;
    bool filtered = false;
    int playlist = -1;
    int id(int pos) const { return filtered ? matches.value(pos, -1) : pos; }
    QModelIndex locate(int row) const {
        if (!filtered) return index(row);
        if (playlist >= 0) return index(matches.indexOf(row));
        const auto it = std::lower_bound(matches.cbegin(), matches.cend(), row);
        return it != matches.cend() && *it == row ? index(it - matches.cbegin()) : QModelIndex{};
    }
    void filter(bool on, QList<int> ids = {}, int list = -1) {
        beginResetModel();
        playlist = list;
        filtered = on;
        matches = std::move(ids);
        endResetModel();
    }
    QCache<int, Tile> cache;
    std::function<void(int)> request;

    int rowCount(const QModelIndex &parent = {}) const override { return parent.isValid() ? 0 : filtered ? matches.size() : count; }
    QVariant data(const QModelIndex &index, int role) const override {
        if (role == Qt::SizeHintRole) return cellSize;
        if (!index.isValid() || (role != Qt::DisplayRole && role != Qt::DecorationRole)) return {};
        if (auto *tile = cache.object(id(index.row()))) {
            if (role == Qt::DisplayRole) return tile->text;
            // До замены оставляем прежнюю картинку, даже если изменился масштаб.
            if (tile->pixels < pixels && !tile->icon.isNull()) request(id(index.row()));
            return tile->icon;
        }
        request(id(index.row()));
        return {};
    }
    void loaded(int row, const QString &text, const QString &path, const QImage &image, int requested, int seconds) {
        const auto duration = seconds > 0 ? QString::asprintf("%d:%02d",seconds/60,seconds%60) : QString{};
        cache.insert(row, new Tile{text, path, QIcon(QPixmap::fromImage(image)), requested, duration});
        if (auto pos = locate(row); pos.isValid()) emit dataChanged(pos, pos, {Qt::DisplayRole, Qt::DecorationRole});
    }
    void reset(int rows, const QList<BlikCachedRow> &reuse = {}) {
        beginResetModel();
        QList<std::pair<int, Tile *>> kept;
        for (auto [before, after] : reuse)
            if (after >= 0)
                if (auto *tile = cache.take(before)) kept.append({after, tile});
        cache.clear();
        for (auto [row, tile] : kept) cache.insert(row, tile);
        count = rows;
        playlist = -1;
        filtered = false;
        matches.clear();
        endResetModel();
    }
};

class NowPane final : public QWidget {
public:
    using QWidget::QWidget;
    QList<int> ids;
    int offset=0;
    QString first, second;
    std::function<Tile *(int)> lookup;
    std::function<void(int)> activate;
    void mouseReleaseEvent(QMouseEvent *e) override {
        if (e->button()!=Qt::LeftButton || ids.isEmpty()) return;
        const int y=e->pos().y();
        if (y>=50 && y<289) activate(0);
        else if (y>=379 && (y-379)/44+1<ids.size()) activate((y-379)/44+1);
    }
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        p.setRenderHint(QPainter::Antialiasing);
        p.setRenderHint(QPainter::SmoothPixmapTransform);
        const auto fg=palette().windowText().color(), mute=palette().placeholderText().color();
        auto line=fg; line.setAlpha(ui::hover);
        p.fillRect(0,0,1,height(),line);
        caption(p,{17,24,239,18},uiText("СЕЙЧАС ИГРАЕТ"),mute,12,true);
        caption(p,{17,300,239,22},first,fg,16,true);
        caption(p,{17,320,239,18},second,mute,13);
        if (ids.size()>1) caption(p,{17,356,239,20},uiText("ДАЛЬШЕ"),mute,12,true);
        for (int i=0;i<ids.size();++i) {
            const QRect art = i ? QRect(17,383+(i-1)*44,36,36) : QRect(17,50,239,239);
            if (art.top()>height()) break;
            auto *tile=lookup(ids[i]);
            if (!tile) continue;
            p.save();
            coverClip(p,art,i ? 6 : 8);
            if (tile->icon.isNull()) {
                noCover(p,art,tile->text.section('\n',0,0),fg.lightness()>128);
            } else p.drawPixmap(art,tile->icon.pixmap(art.size(),devicePixelRatioF()));
            p.restore();
            if (i) {
                caption(p,{63,art.y(),193,18},tile->text.section('\n',0,0),fg,13);
                caption(p,{63,art.y()+18,193,16},tile->text.section('\n',1),mute,12);
            }
        }
    }
};

struct FilePaths {
    QList<QByteArray> names;
    QList<const char *> files;
    explicit FilePaths(const QStringList &paths) {
        names.reserve(paths.size());
        files.reserve(paths.size());
        for (const auto &path : paths) {
            names.append(QDir::cleanPath(path).toUtf8());
            files.append(names.last().constData());
        }
    }
};

static constexpr int restartForLanguage = 42;

class Window : public QWidget {
    FrameClock frames;
    QSplitter body;
    QTimer splitSettled;
    QWidget header, panel, rail{this};
    Deck deck{this};
    Knob gridButton, searchButton, like, mute;
    QToolButton minimize, maximize, closeWindow;
    QLabel counter;
    // Одинаковое начало строки с раскрытием и без него, независимо от метрик кнопки Qt.
    class HeaderButton final : public QToolButton {
    public:
        QSize sizeHint() const override {
            // Не терять последний пиксель при дробной ширине букв.
            return {qCeil(QFontMetricsF(font()).horizontalAdvance(text()))+1+(isEnabled() ? 20 : 0),28};
        }
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            const auto ink=palette().windowText().color();
            if (isEnabled() && (underMouse() || hasFocus())) {
                auto color=ink;
                color.setAlpha(ui::hover);
                p.setRenderHint(QPainter::Antialiasing);
                p.setPen(Qt::NoPen);
                p.setBrush(color);
                p.drawRoundedRect(rect(),8,8);
            }
            const auto label=rect().adjusted(0,0,isEnabled() ? -20 : 0,0);
            p.setPen(ink);
            p.drawText(label,Qt::AlignVCenter|Qt::AlignLeft|Qt::TextSingleLine,
                       fontMetrics().elidedText(text(),Qt::ElideRight,label.width()));
            if (isEnabled()) p.drawPixmap(width()-16,(height()-16)/2,
                                         glyph("expand",palette().placeholderText().color(),16,devicePixelRatioF()));
        }
    };
    HeaderButton heading, libraryName;
    NowPane now{this};
    ViewChange change{this}, headerChange{this};
    int nowRequest=0;
    bool wide=false;
    QBitArray favorites;
    bool darkMode = true;
    QColor fg{"#ebebee"}, muted=ui::secondary(true), panelColor{"#111e2a"};
    // Таблицы стилей меняют палитру виджета. Новые окна берут цвета темы отсюда.
    QPalette themePalette;
    QVBoxLayout *column = nullptr;
    int listWidth = 380, gridOffset = 0, columns = 0, clockMode = 0;
    QAction rowSize, columnCount;
    Tiles tiles;
    TrackList grid;
    QLineEdit query;
    HeaderReveal nameReveal{libraryName,Qt::Horizontal}, searchReveal{query,Qt::Vertical};
    QTimer typing, changes, reclaim;
    QFileSystemWatcher *missing = nullptr;
    QSocketNotifier *watch = nullptr;
    QToolButton sortGrid, listOptions, finishAdd;
    QLabel collage;
    int queryId = 0;
    bool adding = false;
    QString gridSort, listSort;
    bool gridDown = false, listDown = false;
    QLabel status{this}, hint{this}, time, resultsLabel;
    QTimer dismiss, hideHint;
    QPointer<QWidget> hintOwner;
    std::optional<QPoint> dragOrigin;
    Titles title;
    Transport back{uiText("Назад")}, toggle{uiText("Играть")}, next{uiText("Дальше")};
    Knob settings;
    class Preferences;
    Preferences *prefs=nullptr;
    QPointer<Preferences> prepared;
    QAction *about=nullptr;
    QMenu menu{this};
    QPointer<QDialog> welcome;
    QPointer<PanelDialog> activeDialog;
    void present(PanelDialog *dialog,bool dismissOutside=false) {
        hint.hide();
        if (activeDialog && activeDialog->isVisible()) return dialog->open();
        activeDialog=dialog;
        dialog->present(motion,dismissOutside);
    }
    bool online = false;
    QLineEdit *settingsQuery = nullptr;
    QAction appearance{uiText("Облик…")}, tips{uiText("Подсказки при наведении")}, wheel{uiText("Автопрокрутка колёсиком")};
    QAction closeToTray{uiText("Сворачивать в трей при закрытии")};
    QAction journal{uiText("Журнал плеера…")}, clearData{uiText("Очистить данные…")}, reset{uiText("Сбросить все настройки…")};
    QAction sound{uiText("Звук…")}, library{uiText("Ошибки чтения")};
    QAction batch{uiText("Назвать файлы по тегам…")};
    QAction saveCopy{uiText("Экспортировать коллекцию…")}, readCopy{uiText("Импортировать коллекцию…")};
    bool showFolder = true, eraseNow = false;
    QAction step{uiText("Шаг перемотки…")}, keys{uiText("Горячие клавиши…")};
    int beforeMute = 50;
    QPointer<look::Dialog> design;
    QJsonObject theme;
    look::Surface surface;
    QVariantAnimation fill;
    QDate checkedDay;
    QTimer midnight, sleepTimer;
    void checkDate() {
        const auto now = QDateTime::currentDateTime();
        const auto tomorrow = now.date().addDays(1).startOfDay();
        midnight.start(qMax<qint64>(1000,now.msecsTo(tomorrow)));
        if (checkedDay.isValid() && checkedDay!=now.date()) requestLook();
    }
    bool motion = true;

    void paintEvent(QPaintEvent *event) override {
        const int horizon = mini || event->rect().top() >= deck.y() ? 0 : deck.y();
        surface.draw(this,{},horizon);
        if (mini) return;
        QPainter p(this);
        if (panel.isVisible()) {
            p.setPen(darkMode ? QColor(255,255,255,20) : QColor(0,0,0,23));
            auto at = panel.mapTo(this,QPoint(-4,0));
            p.drawLine(at,QPoint(at.x(),height()));
        }
        p.setRenderHint(QPainter::Antialiasing);
        QLinearGradient g(19,24,37,24);
        g.setStops(seek.stops);
        p.setPen(QPen(g,3,Qt::SolidLine,Qt::RoundCap));
        QPainterPath wave;
        wave.moveTo(20,25);
        wave.cubicTo(26,12,30,36,36,22);
        p.drawPath(wave);
        if (settings.text().endsWith("•")) { p.setBrush(g); p.drawEllipse(35,height()-38,8,8); }
    }

    void showControls(const QJsonObject &data) {
        tips.setChecked(data["tips"].toBool(true));
        menu.setToolTipsVisible(tips.isChecked());
        wheel.setChecked(data["wheel"].toBool(true));
        closeToTray.setChecked(data["closeToTray"].toBool());
        grid.wheel = rows.wheel = wheel.isChecked();
        if (!grid.wheel) { grid.stopScroll(); rows.stopScroll(); }
        tips.setEnabled(!data.isEmpty());
        wheel.setEnabled(!data.isEmpty());
        closeToTray.setEnabled(!data.isEmpty());
    }

    bool liked(int row) const { return row >= 0 && row < favorites.size() && favorites.testBit(row); }
    void toggleLike(int row) {
        if (row >= 0 && row < tiles.count) changeList(liked(row) ? "remove" : "add",0,row);
    }
    void icon(QAbstractButton &button, const char *name, QColor color, int size = 20) {
        button.setIcon(QIcon(glyph(name,color,size,devicePixelRatioF())));
        button.setIconSize(QSize(size,size));
    }
    template<class Base>
    void icon(AnimatedButton<Base> &b,const char *name,QColor color,int size = 20) {
        icon(static_cast<QAbstractButton &>(b),name,color,size);
        b.motion=motion;
        const QByteArray id(name);
        b.setSign(id,color,id=="volume" ? volume.value()/100. :
            double(id=="heart-full" || id=="pause" || id=="repeat-one"));
    }
    void updateLike() {
        const bool on = liked(current);
        icon(like,on ? "heart-full" : "heart", on ? fg : muted);
        like.setEnabled(current>=0 && current<tiles.count);
        like.setToolTip(on ? uiText("Убрать из избранного") : uiText("В избранное"));
        like.setAccessibleName(like.toolTip());
    }
    void miniInk() {
        auto pal=themePalette;
        if (mini) pal.setColor(QPalette::WindowText,Qt::white);
        toggle.setPalette(pal);
        const auto color=mini ? QColor(255,255,255,184) : muted;
        icon(mix,"shuffle",color,18);
        icon(back,"skip-previous",color);
        icon(next,"skip-next",color);
        icon(minimize,"minimize",color,16);
        icon(maximize,isMaximized() ? "restore" : "maximize",color,16);
        icon(closeWindow,"close",color,16);
        transportIcons();
    }
    void transportIcons() {
        icon(toggle,playing ? "pause" : "play",mini ? QColor("#141518") : panelColor);
        icon(loop,repeat == 2 ? "repeat-one" : "repeat",mini ? QColor(255,255,255,repeat ? 255 : 184) : repeat ? fg : muted,18);
    }
    static QString trackCount(int n) {
        auto unit = language::active->first ? (n==1 ? uiText("трек") : uiText("треков")) :
            n%100>=11 && n%100<=14 ? uiText("треков") : n%10==1 ? uiText("трек") : n%10>=2 && n%10<=4 ? uiText("трека") : uiText("треков");
        return QString::number(n)+" "+unit;
    }
    int playingSource=-1;
    QString queueTitle() const {
        if (playingSource==-2) return uiText("Сейчас играет");
        if (playingSource==-1) return uiText("Играет из: библиотеки");
        if (playingSource==0) return uiText("Играет из: избранного");
        return QString(uiText("Играет из: плейлист «%1»")).arg(source.itemText(playingSource+1));
    }
    class Choices : public QMenu {
    protected:
        Window &w;
        Fade opening{this,110};
        void surface(QPainter &p,int hidden=0) {
            p.setRenderHint(QPainter::Antialiasing);
            const auto t=opening.t();
            p.setOpacity(t);
            p.translate(0,qRound(5*(1-t)));
            auto edge=w.fg;
            edge.setAlpha(ui::hover);
            p.setBrush(w.panelColor);
            p.setPen(edge);
            p.drawRoundedRect(rect().adjusted(0,0,-1,-1-hidden),12,12);
        }
        QColor row(QPainter &p,QAction *a,QRect bounds) {
            auto shade=w.fg;
            if (a->isSeparator()) {
                shade.setAlpha(ui::hover);
                p.fillRect(bounds.x()+8,bounds.center().y(),bounds.width()-16,1,shade);
            } else if (a->isChecked() || (a->isEnabled() && a==activeAction())) {
                shade.setAlpha(a->isChecked() ? ui::selected : ui::hover);
                p.setPen(Qt::NoPen);
                p.setBrush(shade);
                p.drawRoundedRect(bounds,8,8);
            }
            if (!a->isEnabled()) return w.muted;
            return a->objectName()=="danger" ? ui::danger(w.darkMode) : w.fg;
        }
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            surface(p);
            for (auto *a : actions()) {
                if (!a->isVisible()) continue;
                const auto bounds=actionGeometry(a);
                const auto ink=row(p,a,bounds);
                if (a->isSeparator()) continue;
                const int y=bounds.center().y();
                int left=bounds.x()+12;
                if (!a->icon().isNull()) {
                    p.drawPixmap(left,y-look::directionSize.height()/2,a->icon().pixmap(look::directionSize,devicePixelRatioF()));
                    left+=look::directionSize.width()+12;
                }
                const bool mark=a->isChecked() || a->menu();
                caption(p,{left,y-12,bounds.right()-left-(mark ? 36 : 10),24},a->text(),ink,14,a->isChecked());
                if (mark) p.drawPixmap(bounds.right()-28,y-9,glyph(a->menu() ? "chevron" : "check",ink,18,devicePixelRatioF()));
            }
        }
    public:
        void below(QWidget *button) {
            auto at=button->mapTo(&w,QPoint(0,button->height()+4));
            const int right=w.width()-qMin(sizeHint().width(),maximumWidth())-8;
            at.setX(qBound(8,at.x(),qMax(8,right)));
            popup(w.mapToGlobal(at));
        }
        Choices(QWidget *owner,Window &window,bool samples=false) : QMenu(owner),w(window) {
            setPalette(w.themePalette);
            connect(this,&QMenu::aboutToShow,this,[this]{opening.restart(w.motion);});
            setWindowFlag(Qt::FramelessWindowHint);
            setAttribute(Qt::WA_TranslucentBackground);
            setStyleSheet(QString("QMenu {padding:4px;border:none;background:transparent}"
                                  "QMenu::separator {height:1px;margin:4px 8px}"
                                  "QMenu::item {font-size:14px;font-weight:500;padding:9px 26px 9px %1px}").arg(samples ? 30 : 12));
        }
    };
    QIcon playlistPlus() const {
        QPixmap tile(QSize(48,48)*devicePixelRatioF());
        tile.setDevicePixelRatio(devicePixelRatioF());
        tile.fill(Qt::transparent);
        QPainter paint(&tile);
        paint.setRenderHint(QPainter::Antialiasing);
        auto edge=fg;
        edge.setAlpha(30);
        paint.setPen(QPen(edge,1.5));
        paint.drawRoundedRect(QRect(1,1,46,46),8,8);
        paint.drawPixmap(13,13,glyph("add",muted,22,devicePixelRatioF()));
        paint.end();
        return QIcon(tile);
    }
    void playlistRow(QPainter &p,QRect r,const QString &text,const QIcon &icon,int pos,int checked=-1) const {
        const QRect tile(r.x()+8,r.y()+8,48,48);
        if (icon.isNull()) noCover(p,tile,text.section('\n',0,0),darkMode);
        else p.drawPixmap(tile,icon.pixmap(tile.size(),devicePixelRatioF()));
        QRect name(r.x()+68,r.y()+(pos ? 15 : 23),r.width()-108,18);
        caption(p,name,text.section('\n',0,0),pos ? fg : muted,14);
        if (!pos) return;
        caption(p,name.translated(0,16),text.section('\n',1),muted,12);
        const QRect indicator(r.right()-34,r.top()+23,18,18);
        if (checked<0) p.drawPixmap(indicator.topLeft(),glyph("chevron",muted,18,devicePixelRatioF()));
        else {
            p.setPen(checked ? QPen(Qt::NoPen) : QPen(muted,1.4));
            p.setBrush(checked ? look::gradient(theme["active"].toObject()["colors"].toArray(),2) : QBrush(Qt::NoBrush));
            p.drawEllipse(indicator.adjusted(-2,-2,2,2));
            if (checked) p.drawPixmap(indicator.topLeft(),glyph("check",look::color(theme["onRun"]),18,devicePixelRatioF()));
        }
    }
    #include "drawer.h"
    Drawer *drawer=nullptr;

    bool searchResults() const { return tiles.filtered && tiles.playlist<0; }

    void dropdown(QToolButton &button) {
        button.setLayoutDirection(Qt::RightToLeft);
        button.setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
        icon(button,"expand",muted,16);
    }
    void showHeading() {
        const bool searching=searchResults();
        resultsLabel.setVisible(searching && !adding);
        if (searching) resultsLabel.setText(tiles.rowCount() ? uiText("Результаты поиска") : uiText("Ничего не найдено"));
        source.setVisible(!searching || adding);
        listOptions.setVisible(!searching || adding);
        const int list = source.currentIndex()-1;
        const bool playlist = list >= 0 && !adding && !searching;
        libraryName.setText(playlist ? source.currentText() : QString(uiText("Библиотека")));
        libraryName.setEnabled(source.count()>1);
        nameReveal.show(!view.isChecked() && !adding && !searching && width()>760,
                        motion && header.isVisible() && !prefs);
        const auto by = gridSort=="title" ? uiText("Название") : gridSort=="album" ? uiText("Альбом") :
            gridSort=="own" ? uiText("Свой") : gridSort=="added" ? uiText("Дата добавления") : uiText("Исполнитель");
        heading.setText(searching ? uiText("Найдено") : playlist ? uiText("Как в плейлисте") : QString::fromUtf8(by));
        heading.setEnabled(!playlist && !searching);
        counter.setText(trackCount(playlist ? order.rowCount() : tiles.rowCount()));
        heading.setCursor(!playlist && !searching ? Qt::PointingHandCursor : Qt::ArrowCursor);
        sortGrid.setVisible(!playlist && !searching && !mini && gridSort!="own");
        sortGrid.setToolTip(gridSort=="added" ? (gridDown ? uiText("Старые первыми") : uiText("Новые первыми"))
                                            : (gridDown ? uiText("От Я до А") : uiText("От А до Я")));
        sortGrid.setAccessibleName(sortGrid.toolTip());
        icon(sortGrid,gridDown ? "arrow-down" : "arrow-up",muted,15);
    }
    QString accentStyle() const {
        QString grad="qlineargradient(x1:0,y1:0,x2:1,y2:0";
        for (const auto &stop : seek.stops)
            grad+=",stop:"+QString::number(stop.first)+" "+stop.second.name();
        return grad+")";
    }
    void styleControls(QPalette pal) {
        fg = pal.windowText().color();
        darkMode = fg.lightness()>128;
        muted = ui::secondary(darkMode);
        panelColor = pal.window().color();
        deck.background = panelColor;
        deck.update();
        pal.setColor(QPalette::PlaceholderText,muted);
        themePalette=pal;
        const auto line = ui::rule(darkMode);
        // Qt не наследует палитру дочерних виджетов при локальной таблице стилей.
        setStyleSheet(QString(R"(
            QWidget {color:%1; font-size:14px; selection-color:%2; selection-background-color:%4}
            QDialog,QMenu,QMessageBox,QToolTip,QComboBox QAbstractItemView {background:%2; color:%1}
            QDialog QPushButton {background:%5; padding:5px 12px; border-radius:8px; font-size:13px; font-weight:600}
            QMenu {padding:4px;border:1px solid %5;border-radius:12px}
            QMenu::item {padding:9px 12px;border-radius:8px;font-size:14px;font-weight:500}
            QMenu::separator {height:1px;margin:4px 8px;background:%5}
            QMenu::item:disabled {color:%3}
            QMenu::item:selected, QToolButton:hover, QComboBox:hover, QDialog QPushButton:hover {background:%5}
            QFileDialog QTreeView,QFileDialog QListView,QDialog QTableView,QDialog QListWidget,QDialog QPlainTextEdit {
                background:%2; color:%1; alternate-background-color:%5; border:1px solid %5; border-radius:8px;
            }
            QDialog QHeaderView::section,QDialog QTableCornerButton::section {background:%2;color:%3;border:none;padding:6px}
            QDialog QCheckBox::indicator {width:15px;height:15px;border-radius:4px;border:1px solid %3}
            QDialog QCheckBox::indicator:checked {background:%6;border:3px solid %2}
            QLineEdit,QPlainTextEdit,QSpinBox {background:%5;border:1px solid transparent;padding:5px 12px;border-radius:8px}
            QLineEdit:focus,QPlainTextEdit:focus,QSpinBox:focus {border:1px solid %4}
            QToolButton,QComboBox {background:transparent; border:none; padding:0}
            QToolButton {border-radius:8px}
            QToolButton:focus {border:1px solid %4}
            QToolButton::menu-indicator {image:none;width:0}
            QComboBox {font-weight:600; padding-left:8px}
            QComboBox::drop-down {width:0;border:none}
            QListView,QSplitter::handle {background:transparent;border:none;outline:none}
            QScrollBar:vertical {width:5px; background:transparent;margin:0}
            QScrollBar::handle:vertical {background:%5; min-height:24px; border-radius:2px}
            QScrollBar::add-line:vertical,QScrollBar::sub-line:vertical {height:0}
            QScrollBar::add-page:vertical,QScrollBar::sub-page:vertical {background:none}
            #rail {border-right:1px solid %5}
            #hint,#toast {background:%2; border:1px solid %5; border-radius:8px; padding:5px 10px; font-size:12px}
            #toast {border-radius:12px; padding:8px 14px; font-size:14px}
            #header {border-bottom:1px solid %5; background:rgba(0,0,0,15)}
            #heading {font-weight:600;font-size:14px}
            #heading:disabled {color:%1;background:transparent}
            #counter {font-size:13px;font-weight:500;color:%3}
            #notice {font-size:13px;font-weight:600;padding:4px 12px}
            #time,#sub {font-size:12px; color:%3}
            QDialog QPushButton:default {background:%1;color:%2}
            QDialog QPushButton:disabled {background:%5;color:%3}
            #volume::groove:horizontal,QDialog QSlider::groove:horizontal {height:4px; background:%5; border-radius:2px}
            #volume::sub-page:horizontal,QDialog QSlider::sub-page:horizontal {background:%6;border-radius:2px}
            #volume::handle:horizontal,QDialog QSlider::handle:horizontal {background:%1; width:14px; margin:-5px 0; border-radius:7px}
        )").arg(fg.name(),panelColor.name(),muted.name(),pal.link().color().name(),line,accentStyle()));
        setPalette(pal);
        menu.setPalette(pal);
        heading.setPalette(pal);
        libraryName.setPalette(pal);
        for (auto *w : {&grid,&rows}) { w->setPalette(pal); w->dragColor=panelColor; }
        title.setPalette(pal);
        art.setPalette(pal);
        small.setPalette(pal);
        seek.setPalette(pal);
        now.setPalette(pal);
        for (auto *b : {&back,&toggle,&next}) { b->motion=motion; b->setPalette(pal); }
        for (auto *b : {&settings,&gridButton,&view,&searchButton,&sidebar,&like,&mute,&mix,&loop}) b->setPalette(pal);
        icon(settings,"settings",muted);
        icon(gridButton,"grid",muted);
        icon(view,"album",muted);
        icon(searchButton,"search",searchReveal.open ? fg : muted);
        icon(sidebar,"play-last",muted);
        icon(mute,volume.value() ? "volume" : "mute",muted);
        updateLike();
        miniInk();
        showHeading();
    }

    void positionDeck() {
        const bool tall = width()>=1000 && height()>=700;
        deck.overlay(mini);
        art.mini=title.mini=mini;
        const int edge = mini ? 0 : 56;
        const int space = width()-(wide ? 272 : 0);
        const int w = mini ? width() : qMin(880,space-edge-32);
        const int h = mini ? (width()>=400 ? 66 : 108) : (tall ? 86 : 66) + seek.height();
        const int y = height()-h-(mini ? 0 : 12);
        deck.setGeometry(edge+(space-edge-w)/2,y,w,h);
        int x=width()-128;
        for (auto *b : {&minimize,&maximize,&closeWindow}) {
            b->setFixedHeight(mini ? 28 : 40);
            b->move(x,mini ? 8 : 4);
            b->show();
            b->raise();
            x+=40;
        }
        if (header.layout()) header.layout()->setContentsMargins(16,0,wide ? 8 : 128,0);
        rail.setGeometry(0,0,56,height());
        rail.setVisible(!mini);
        const int floor = mini ? 0 : (tall ? 124 : 104);
        art.floor = floor;
        grid.bottomSpace = rows.bottomSpace = floor;
        if (column) column->setContentsMargins(0,4,0,0);
        now.setGeometry(width()-272,0,272,height());
        now.setVisible(wide);
        if (wide) for (auto *b : {&minimize,&maximize,&closeWindow}) b->raise();
        if (wide && current>=0) loadNow();
        const int picture = tall ? 56 : 40;
        toggle.setFixedSize(tall ? 48 : 40,tall ? 48 : 40);
        small.setFixedSize(picture,picture);
        small.setIconSize(QSize(picture,picture));
        like.setVisible(!mini);
        mute.setVisible(!mini && width()>=(clockMode==2 ? 720 : 640));
        volume.setVisible(!mini && width()>=(clockMode==2 ? 720 : 640));
        if (mini) {
            const bool room=w>=400;
            const int start=room ? w-198 : 14;
            title.setGeometry(14,room ? 1 : 0,room ? start-22 : w-28,40);
            title.artistOnly=!room;
            int pos=start;
            for (auto *b : QList<QWidget *>{&mix,&back,&toggle,&next,&loop}) {
                b->move(pos,h-46-b->height()/2);
                pos+=b->width()+(room ? 0 : (w-212)/4);
            }
            seek.setGeometry(9,h-16-seek.height()/2,w-18,seek.height());
        }
        deck.stack();
        if (!status.isHidden()) positionStatus();
        if (drawer) {
            if (mini) sidebar.click();
            else { drawer->resize(size()); drawer->raise(); }
        }
        if (prefs) {
            prefs->resize(size());
            prefs->raise();
            for (auto *b : {&minimize,&maximize,&closeWindow}) b->raise();
        }
        if (activeDialog && activeDialog->isVisible()) activeDialog->position();
    }

    void displayLook(QJsonObject data) {
        const auto shade = data["shade"].toString();
        const bool dark = shade=="dark" || (shade=="system" && qApp->palette().window().color().lightness()<128);
        const auto colors = data[dark ? "dark" : "light"].toObject();
        const auto old = theme.value(dark ? "dark" : "light").toObject();
        const bool sceneChanged = data["scene"]!=theme.value("scene");
        const bool paletteChanged=data["active"]!=theme.value("active");
        const bool animate = !old.isEmpty() && data["motion"].toBool() && isVisible() &&
            (sceneChanged || old["back"]!=colors["back"] || (colors["back"].toArray().size()>1 && theme["slope"]!=data["slope"]));
        fill.stop();
        surface.progress = animate ? 0 : 1;
        theme = data;
        motion = data["motion"].toBool();
        seek.play(playing && motion && !prefs,motion && !prefs);
        const int slope = data["slope"].toInt();
        auto picture = surface.current.scene;
        if (sceneChanged) {
            picture = {};
            const int id = data["scene"].toInt(-1);
            if (id >= 0) {
                const auto png = blik_scene(id);
                if (!picture.loadFromData(reinterpret_cast<const uchar *>(png.data),png.len,"PNG"))
                    showMessage(uiText("Не удалось открыть рисунок сезонной темы"));
            }
            if (!mini) { seek.decorate(picture); positionDeck(); }
        }
        surface.previous = animate ? surface.current : look::Background{};
        surface.current = {look::gradient(colors["back"].toArray(),slope),
            look::gradient(colors["glass"].toArray(),slope),slope,picture,colors["artAlpha"].toInt()/255.};
        deck.slope=slope;
        deck.glass=data["blur"].toBool() && data["veil"].toDouble(1)<1 ? surface.current.glass : QBrush{};
        deck.update();
        auto pal = themePalette;
        for (auto role : {QPalette::WindowText,QPalette::Text,QPalette::ButtonText,QPalette::HighlightedText})
            pal.setColor(role,look::color(colors["text"]));
        for (auto role : {QPalette::Base,QPalette::Button,QPalette::Window})
            pal.setColor(role,look::color(colors["panel"]));
        pal.setColor(QPalette::Highlight,look::color(colors["selection"]));
        const auto line = data["active"].toObject()["colors"].toArray();
        seek.stops.clear();
        for (int i=0; i<line.size(); ++i)
            seek.stops.append({double(i)/qMax(1,int(line.size())-1),look::color(line.at(i))});
        pal.setColor(QPalette::Link,look::color(line.first()));
        pal.setColor(QPalette::BrightText,look::color(data["onRun"]));
        for (auto *b : {&settings,&gridButton,&view,&searchButton,&sidebar,&like,&mute,&mix,&loop})
            b->stops=seek.stops;
        grid.smooth=rows.smooth=motion;
        const bool changedPalette=paletteChanged || old.isEmpty() || pal!=themePalette;
        if (changedPalette) styleControls(pal);
        else {
            for (auto *b : {&back,&toggle,&next}) b->motion=motion;
            for (auto *b : {&settings,&gridButton,&view,&searchButton,&sidebar,&like,&mute,&mix,&loop}) b->motion=motion;
        }
        if (design) { design->setPalette(pal); design->display(data); }
        if (prepared) { prepared->deleteLater(); prepared=nullptr; }
        if (prefs) prefs->refresh(changedPalette || paletteChanged);
        appearance.setEnabled(true);
        if (animate) fill.start();
        update();
    }

    void requestLook(QJsonObject patch = {}) {
        const auto day = QDate::currentDate();
        QMetaObject::invokeMethod(&worker,[this,day,patch] {
            if (!session) return;
            auto raw = takeString(blik_look(session,viewOf(QJsonDocument(patch).toJson(QJsonDocument::Compact)),
                                            day.year(),day.dayOfYear()));
            const auto data = QJsonDocument::fromJson(raw).object();
            QMetaObject::invokeMethod(this,[this,day,data,error = raw.isEmpty() ? QString::fromUtf8(pereliv_error()) : QString{}] {
                showControls(data.isEmpty() ? theme : data);
                if (data.isEmpty()) {
                    if (prefs) prefs->refresh();
                    if (design) { design->display(theme); QMessageBox::warning(design,uiText("Облик"),error); }
                    else showMessage(error);
                    return;
                }
                const bool newDay = checkedDay!=day;
                checkedDay = day;
                // Настройки поведения не требуют пересборки палитры.
                if (!theme.isEmpty()) {
                    theme["tips"] = data["tips"];
                    theme["wheel"] = data["wheel"];
                    theme["closeToTray"] = data["closeToTray"];
                }
                if (theme!=data) displayLook(data);
                if (newDay) checkDate();
            });
        });
    }
    QAction portable{uiText("Портативный режим")}, moveDropped{uiText("Перемещать файлы при перетаскивании")};
    QAction autostart{uiText("Автозапуск плеера")};
    QAction network{uiText("Сеть…")};
    QAction presence{"Discord…"}, releases{uiText("Обновления…")};
    QPointer<QDialog> updateDialog;
    QJsonObject updateView;
    QString announced;
    QToolButton notice;
    QPointer<QDialog> discordDialog;
    QActionGroup opening{this};
    BlikWindow initial{};
    QSize startup;
    bool restored = false;
    QThreadPool transfers;
    QString currentPath;
    int gridVersion = 0;
    bool showShops = false;
    quint64 searchId = 0;
    Wave seek;
    Knob view, sidebar, mix, loop;
    CoverButton small;
    Slider volume;
    class SourceBox final : public QComboBox {
        Window &w;
        void showPopup() override { w.showSources(this); }
        void wheelEvent(QWheelEvent *event) override { event->ignore(); }
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            if (underMouse() || hasFocus()) {
                auto color=w.fg;
                color.setAlpha(ui::hover);
                p.setRenderHint(QPainter::Antialiasing);
                p.setPen(Qt::NoPen);
                p.setBrush(color);
                p.drawRoundedRect(rect(),8,8);
            }
            const auto text=currentText();
            caption(p,rect().adjusted(8,0,-28,0),text,w.fg,14,true);
            if (count()>1 && width()>36) {
                const int x=qMin(width()-24,12+p.fontMetrics().horizontalAdvance(text));
                p.drawPixmap(x,(height()-16)/2,glyph("expand",w.muted,16,devicePixelRatioF()));
            }
        }
    public:
        explicit SourceBox(Window &owner):w(owner) {}
    } source{*this};

    void showSources(QWidget *button) {
        if (source.count()<=1) return;
        auto *menu=new Choices(button,*this);
        menu->setMinimumWidth(qBound(160,button->width(),320));
        menu->setMaximumWidth(qMin(360,width()-16));
        menu->setAttribute(Qt::WA_DeleteOnClose);
        for (int i=0;i<source.count();++i) {
            const auto name=source.itemText(i);
            auto *item=menu->addAction(name,this,[this,i,name] {
                if (i==source.currentIndex() || name!=source.itemText(i)) return;
                if (motion && !mini && !prefs && !adding) {
                    headerChange.begin(header,false,ViewChange::Mode::Text);
                    if (view.isChecked()) change.begin(panel,false,ViewChange::Mode::Text);
                    else change.begin(grid,false,ViewChange::Mode::Blend);
                    deck.stack();
                }
                source.setCurrentIndex(i);
                send(BLIK_SOURCE,i-1);
            });
            item->setCheckable(true);
            item->setChecked(i==source.currentIndex());
        }
        menu->below(button);
    }
    Artwork art;
    Order order;
    TrackList rows;
    QHash<int, int> hints;
    bool mini = false, expanded = false;
    int repeat = 0, orderRequest = 0;
    quint64 revision = 0, artKey = 0;
    QByteArray artPath;
    bool embedded = false, loadingArt = false;
    QSet<int> pending;
    int loading = -1;
    qint64 current = -1;
    bool playing = false;
    int displayedSecond = -1;
    const QString program = programPath();
    const QByteArray beside = QFile::encodeName(QFileInfo(program).absolutePath());

    // Только worker обращается к Rust. Таймер и команды идут через одну очередь.
    QThread thread;
    QObject worker;
    QTimer *timer = new QTimer(&worker);
    Blik *session = nullptr;
    QPointer<Catalog> catalog;
    std::unique_ptr<Mpris> mpris;
    std::unique_ptr<Discord> discord;
    std::unique_ptr<Updates> updates;
    QByteArray cache, musicPath;
    QString profileFolder;
    bool refreshLists = true;
    int libraryVersion = 0;
    qint64 last = -1;

    void saveLayout(QByteArray key, int value) {
        QMetaObject::invokeMethod(&worker, [this, key, value] {
            if (session && !blik_set_layout(session, viewOf(key), value))
                QMetaObject::invokeMethod(this, [this, error = QString::fromUtf8(pereliv_error())] {
                    showMessage(uiText("Вид библиотеки не сохранён. ") + error);
                });
        });
    }

    void restore(BlikWindow size, bool first = false, BlikLayout prefs = {56,0,0,380,false}) {
        listWidth = prefs.width;
        clockMode = prefs.clock;
        view.setChecked(prefs.listening);
        setRows(prefs.row);
        setColumns(prefs.columns);
        initial = size;
        restored = true;
        opening.actions().at(size.opening)->setChecked(true);
        const QSize normal = size.width ? QSize(size.width, size.height) : QSize(1280, 720);
        startup = normal.boundedTo(screen()->availableSize()).expandedTo(minimumSize());
        resize(startup);
        if (size.opening == 1 || (size.opening == 0 && size.maximized)) showMaximized();
        else show();
        frames.watch(windowHandle());
        if (!first) return;
        auto *introSheet = new Sheet(this);
        welcome = introSheet;
        introSheet->intro();
        welcome->setWindowTitle(uiText("Перелив"));
        welcome->setAttribute(Qt::WA_DeleteOnClose);
        welcome->setFixedWidth(qMin(440,screen()->availableSize().width()-24));
        auto *box=new QVBoxLayout(welcome);
        box->setContentsMargins(21,16,21,12);
        box->setSpacing(6);
        auto *heading=new QLabel(uiText("ПЕРЕЛИВ"));
        heading->setStyleSheet("font-size:12px;font-weight:600;letter-spacing:1px;color:"+muted.name());
        box->addWidget(heading);
        auto *intro=new QLabel(uiText("Плеер для музыки из своих файлов: библиотека, плейлисты, избранное и темы."));
        intro->setStyleSheet("font-size:14px;font-weight:500");
        intro->setWordWrap(true);
        box->addWidget(intro);
        auto *help=new QLabel(uiText("Меню трека — правая кнопка мыши. Настройки — шестерёнка внизу слева."));
        help->setWordWrap(true);
        help->setStyleSheet("font-size:13px;color:"+muted.name());
        box->addWidget(help);
        box->addSpacing(10);
        auto *begin=new QPushButton(uiText("Начать"));
        begin->setDefault(true);
        begin->setStyleSheet("padding:0");
        begin->setFixedSize(78,24);
        box->addWidget(begin,0,Qt::AlignRight);
        connect(begin,&QPushButton::clicked,welcome,&QDialog::accept);
        present(introSheet);
    }

    void showAutostart(bool on, const QString &error) {
        QMetaObject::invokeMethod(this, [this, on, error] {
            autostart.setChecked(on);
            if (!error.isEmpty()) showMessage(error);
        });
    }

    void open(const QStringList &paths) {
        bool on;
        const auto error = readAutostart(on, program);
        showAutostart(on, error);
        auto music = QStandardPaths::writableLocation(QStandardPaths::MusicLocation);
        if (music.isEmpty() || QDir(music) == QDir::home()) music = QDir::home().filePath("Music");
        const auto system = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);
        cache = QFile::encodeName(QStandardPaths::writableLocation(QStandardPaths::CacheLocation) + "/covers");
        bool resume = false;
        musicPath = QFile::encodeName(music);
        const auto day=QDate::currentDate();
        session = blik_open(musicPath, QFile::encodeName(system), beside, &resume, day.year(), day.dayOfYear(),
            [](void *context, BlikWindow size, bool first, BlikLayout prefs, BlikText look) {
                auto *window = static_cast<Window *>(context);
                const auto data=QJsonDocument::fromJson(QByteArray::fromRawData(look.data,look.len)).object();
                QMetaObject::invokeMethod(window, [window, size, first, prefs, data] {
                    if (!data.isEmpty()) {
                        window->showControls(data);
                        window->displayLook(data);
                    }
                    window->restore(size, first, prefs);
                });
            }, this);
        if (!session) {
            QMetaObject::invokeMethod(this, [this, error = QString::fromUtf8(pereliv_error())] {
                if (!restored) restore({});
                heading.setText(uiText("Не удалось открыть библиотеку"));
                showMessage(error);
            });
            return;
        }
        QMetaObject::invokeMethod(this,[this,day] {
            checkedDay=day;
            checkDate();
        });
        BlikNetwork net{};
        const bool shops = blik_network(session, &net) && net.online && net.shops;
        discord = std::make_unique<Discord>(session, &transfers, cache);
        discord->report = [this](const QString &message) {
            QMetaObject::invokeMethod(this, [this, message] { showMessage(message); });
        };
        discord->consent = [this] {
            QMetaObject::invokeMethod(this, [this] { askDiscord(); });
        };
        updates = std::make_unique<Updates>(session, program);
        updates->changed = [this](QJsonObject view) {
            QMetaObject::invokeMethod(this, [this, view] { displayUpdates(view); });
        };
        updates->quit = [] { QMetaObject::invokeMethod(qApp, []{ QCoreApplication::exit(0); }); };
        discord->network(net.online);
        QMetaObject::invokeMethod(this, [this, on = blik_move_dropped(session), shops, online = net.online,
                                         seconds = blik_seek_step(session), folder = blik_show_folder(session), permanent = blik_erase_now(session),
                                         dir = textOf(blik_profile_dir(session)), fd = blik_watch(session)] {
            profileFolder=dir;
            if (fd >= 0) observeMusic(fd);
            setStep(seconds);
            showFolder = folder;
            eraseNow = permanent;
            library.setEnabled(true);
            batch.setEnabled(true);
            saveCopy.setEnabled(true);
            readCopy.setEnabled(true);
            sound.setEnabled(true);
            journal.setEnabled(true);
            clearData.setEnabled(true);
            reset.setEnabled(true);
            rowSize.setEnabled(true);
            columnCount.setEnabled(true);
            showShops = shops;
            setOnline(online);
            if (qEnvironmentVariableIntValue("PERELIV_UPDATE_BACK") == 1)
                showMessage(uiText("Новая версия не запустилась. Восстановлена прежняя"));
            moveDropped.setChecked(on);
            moveDropped.setEnabled(true);
            network.setEnabled(true);
            opening.setEnabled(true);
            setAcceptDrops(true);
        });
        updates->network(net.online);
        if (char *issues = blik_issues(session)) {
            QMetaObject::invokeMethod(this, [this, text = QString::fromUtf8(issues)] { showMessage(text); });
            pereliv_free_string(issues);
        }
        mpris = std::make_unique<Mpris>(session);
        mpris->command = [this](BlikAction action, qint64 value) { return apply(action, value); };
        mpris->volumeChanged = [this](double value) {
            QMetaObject::invokeMethod(this, [this, value] {
                if (!volume.isSliderDown()) volume.setValue(qRound(value * 100));
            });
        };
        mpris->volumeChanged(blik_slider(session));
        mpris->openFiles = [this](const QStringList &files) { openFiles(files); };
        if (paths.isEmpty()) apply(resume ? BLIK_TOGGLE : BLIK_POLL);
        else openFiles(paths);
    }

    void openFiles(const QStringList &paths) {
        if (!session) return;
        FilePaths input(paths);
        BlikState state{};
        const bool ok = blik_open_files(session, input.files.constData(), input.files.size(), &state);
        publish(state, BLIK_POLL, ok);
    }

    QString apply(BlikAction action, qint64 value = 0) {
        BlikState state{};
        const bool ok = blik_apply(session, action, value, &state);
        return publish(state, action == BLIK_NUDGE ? BLIK_SEEK : action, ok);
    }

    void loadNow() {
        const int request = ++nowRequest;
        if (!wide || current<0) { now.ids.clear(); now.update(); return; }
        const int room = qBound(3,(height()-372)/44,100);
        QMetaObject::invokeMethod(&worker,[this,request,room] {
            size_t count = 0;
            const auto *ids = blik_order(session,-1,&count);
            const size_t at = blik_cursor(session);
            QList<int> visible;
            for (size_t i=at; i<count && i<=at+room; ++i) visible.append(int(ids[i]));
            QMetaObject::invokeMethod(this,[this,request,visible,at] {
                if (request!=nowRequest) return;
                now.ids=visible;
                now.offset=int(at);
                now.first=title.first; now.second=title.second;
                now.update();
            });
        });
    }

    QImage listImage(int list,const size_t *ids,size_t count) {
        QImage picture;
        if (list > 0) {
            const auto file = takeString(blik_list_cover(session, list));
            if (!file.isEmpty()) picture = QImage(QString::fromUtf8(file)).scaled(64,64,Qt::KeepAspectRatio,Qt::SmoothTransformation);
            if (picture.isNull() && count > 0) {
                const int n = count >= 4 ? 4 : 1, size = n == 4 ? 32 : 64;
                picture = QImage(64,64,QImage::Format_ARGB32_Premultiplied);
                picture.fill(Qt::transparent);
                QPainter p(&picture);
                p.setRenderHint(QPainter::Antialiasing);
                p.setRenderHint(QPainter::SmoothPixmapTransform);
                for (int i = 0; i < n; ++i) {
                    BlikTrack track{};
                    const QRect rect(i%2*size, i/2*size, size, size);
                    if (!blik_track(session, ids[i], &track)) continue;
                    const auto image = track.cover ? thumbnail(ids[i], side) : QImage{};
                    p.save();
                    coverClip(p,rect,7);
                    if (!image.isNull()) p.drawImage(rect, image);
                    else noCover(p,rect,textOf(track.title),true);
                    p.restore();
                }
            }
        }
        return picture;
    }

    // После записи тегов модель заполняется заново. Для поиска и плейлиста
    // диапазон прокрутки известен лишь после ответа рабочего потока.
    struct BrowsePosition { TrackList::ScrollPosition grid, rows; };
    std::optional<BrowsePosition> browsePosition;
    void restoreBrowsePosition() {
        if (!browsePosition) return;
        const auto pos=*browsePosition;
        browsePosition.reset();
        grid.restoreScrollPosition(pos.grid);
        rows.restoreScrollPosition(pos.rows);
    }

    void loadOrder(bool reveal) {
        const int request = ++orderRequest;
        hints.clear();
        collage.clear();
        collage.hide();
        const int list = source.currentIndex()-1;
        if (searchResults() && !adding && !query.text().trimmed().isEmpty()) {
            if (order.library>=0 || order.ids!=tiles.matches) order.reset(tiles.matches);
            rows.setEnabled(true);
            return;
        }
        if (list < 0 || adding) syncGrid();
        // В библиотеке номер строки совпадает с индексом трека. Очередь нужна только в выдвижной панели.
        if (list<0) {
            const int size=panel.isHidden() ? -1 : tiles.count;
            if (order.library!=size || !order.ids.isEmpty()) order.reset({},size);
            rows.setEnabled(true);
            if (reveal) revealCurrent();
            else restoreBrowsePosition();
            return;
        }
        rows.setEnabled(false);
        QMetaObject::invokeMethod(&worker, [this, request, list, reveal, needImage=adding] {
            size_t count = 0;
            auto *ids = blik_order(session, list, &count);
            QList<int> orderIds;
            orderIds.reserve(count);
            for (size_t i = 0; i < count; ++i) orderIds.append(int(ids[i]));
            const auto picture = list>0 && needImage ? listImage(list,ids,count) : QImage{};
            QMetaObject::invokeMethod(this, [this, request, reveal, orderIds, picture] {
                if (orderRequest != request) return;
                const int offset = rows.verticalScrollBar()->value();
                hints.clear();
                order.reset(orderIds);
                syncGrid();
                collage.setPixmap(QPixmap::fromImage(picture));
                collage.setVisible(!view.isChecked() && !picture.isNull());
                rows.setEnabled(true);
                if (browsePosition) restoreBrowsePosition();
                else if (!reveal) {
                    rows.setCurrentIndex(order.index(order.position(current)));
                    rows.verticalScrollBar()->setValue(offset);
                } else {
                    rows.verticalScrollBar()->setValue(offset);
                    revealCurrent();
                }
            });
        });
    }

    void revealCurrent() {
        if (current < 0) return;
        if (!panel.isHidden() && rows.isEnabled()) {
            const auto idx = order.index(order.position(current));
            rows.reveal(idx,motion && !prefs);
        }
    }

    void changeOrder(const Order &model, int list, int from, int to) {
        const int first = model.ids.at(from), lastId = model.ids.value(to);
        QMetaObject::invokeMethod(&worker, [this, list, from, to, first, lastId, version = gridVersion] {
            if (version != libraryVersion) return;
            BlikState state{};
            const bool ok = blik_row_action(session, list, from, to, first, lastId, &state);
            if (list >= 0 && to >= 0) refreshLists = true;
            publish(state, BLIK_POLL, ok);
            if (list >= 0 && to >= 0) QMetaObject::invokeMethod(this, [this, list] {
                if (list == source.currentIndex()-1) loadOrder(false);
                if (drawer) drawer->changed("move",list);
            });
        });
    }

    // Крупный кадр нужен только в «Прослушивании» и мини-виде.
    void loadArt() {
        if ((art.isHidden() && !(prefs && prefs->needsArt())) || artPath.isEmpty() || loadingArt || !art.image.isNull()) return;
        loadingArt = true;
        auto *job = new QFutureWatcher<QImage>(this);
        connect(job, &QFutureWatcher<QImage>::finished, this, [this, job, key = artKey, path = artPath] {
            loadingArt = false;
            if (key == artKey && path == artPath && (!art.isHidden() || (prefs && prefs->needsArt()))) {
                art.setImage(job->result());
                if (prefs) prefs->sync();
            }
            else loadArt();
            job->deleteLater();
        });
        job->setFuture(QtConcurrent::run(&transfers, [path = artPath, key = artKey, inside = embedded, dir = cache] {
            size_t len = 0;
            auto *data = blik_share_image(path, inside, key, dir, &len);
            if (!data) { qWarning("%s", pereliv_error()); return QImage{}; }
            auto image = coverFrame(data, len, 512);
            pereliv_free_bytes(data, len);
            return image;
        }));
    }

    void sizeGrid() {
        const auto area = grid.viewport()->size();
        const int count = columns ? columns : qMax(1,(area.width()-16+195)/196);
        const int width = qMax(20,(area.width()-1)/count);
        const int icon = qMax(16,width-16);
        const QSize cell(width,qMax(icon+48,qRound(icon/.76))+24);
        if (cell != tiles.cellSize) {
            tiles.cellSize = cell;
            grid.setIconSize(QSize(icon,icon));
            grid.setGridSize(tiles.cellSize);
        }
        // Сетка и список делят кэш. В скрытой панели нет видимых строк.
        const int cells = grid.isHidden() ? 0 : (area.width()/width+2) * (area.height()/tiles.cellSize.height()+2);
        const int limit = cells + (wide ? height()/44+1 : 0) + (panel.isHidden() ? 0 : height()/order.height+2) + (drawer ? height()/52+3 : 0) + 1;
        if (tiles.cache.totalCost() > limit) {
            // После закрытия очереди её строки новее тех, что под ней. Перед
            // сокращением LRU отмечаем видимые записи, не запрашивая их заново.
            auto keep = [this](QListView &view, const auto &model, int step, int across) {
                if (!view.isVisible()) return;
                const int y = view.verticalScrollBar()->value();
                const int end = qMin(model.rowCount(), ((y+view.viewport()->height()+step-1)/step)*across);
                for (int i = y/step*across; i < end; ++i) tiles.cache.object(model.id(i));
            };
            keep(grid,tiles,cell.height(),qMax(1,area.width()/width));
            keep(rows,order,order.height,1);
            if (wide) for (int id : now.ids) tiles.cache.object(id);
            tiles.cache.object(current);
        }
        tiles.cache.setMaxCost(limit);
    }

    void setRows(int height) {
        rowSize.setText(QString(uiText("Высота строки · %1…")).arg(height));
        order.height = height;
        rows.setIconSize(QSize(height-12,height-12));
        rows.doItemsLayout();
        sizeGrid();
    }

    void setColumns(int n) {
        columns = n;
        grid.setVerticalScrollBarPolicy(n ? Qt::ScrollBarAlwaysOn : Qt::ScrollBarAsNeeded);
        columnCount.setText(QString(uiText("Столбцы сетки · %1…")).arg(n ? QString::number(n) : uiText("автоматически")));
        sizeGrid();
    }

    void layoutViews() {
        const bool listening = view.isChecked();
        const bool showPanel = !mini && !expanded && (listening || adding);
        wide=!mini && !listening && !showPanel && width()>=1100;
        layout()->setContentsMargins(mini ? 0 : 56,0,wide ? 272 : 0,0);
        header.setVisible(!mini);
        if (mini && searchReveal.open) setSearch(false);
        if (adding && (listening || !showPanel)) setAdding(false);
        const bool showGrid = !mini && !listening;
        if (!showGrid && !grid.isHidden()) {
            gridOffset = grid.verticalScrollBar()->value();
            if (grid.isVisible()) reclaim.start();
        }
        const bool returning = showGrid && grid.isHidden();
        grid.setVisible(showGrid);
        art.setVisible(mini || (listening && (expanded || width()-56>=1000)));
        if (art.isHidden() && !(prefs && prefs->needsArt())) art.setImage({});
        else loadArt();
        if (showPanel == panel.isHidden()) {
            panel.setVisible(showPanel);
            if (current >= 0) loadOrder(true);
        }
        // При выходе из широкой сетки QSplitter ещё имеет ширину без правой колонки.
        const int total = width()-layout()->contentsMargins().left()-layout()->contentsMargins().right()
            -(showPanel ? body.handleWidth() : 0);
        const int right = !showPanel ? 0 : (!showGrid && art.isHidden()) ? total
            : qMin(listWidth, qMax(260, total - 206));
        body.setSizes({showGrid ? total-right : 0, showGrid ? 0 : total-right, right});
        sizeGrid();
        if (returning) {
            reclaim.stop();
            grid.doItemsLayout();
            grid.verticalScrollBar()->setValue(gridOffset);
        }
        if (!mini && small.isHidden() && current >= 0 && small.icon().isNull()) {
            if (auto *tile = tiles.cache.object(current)) small.setIcon(tile->icon);
            else tiles.request(current);
        }
        small.setVisible(!mini);
        small.setToolTip(listening ? uiText("Показать текущий трек") : uiText("Открыть «Прослушивание»"));
        small.setAccessibleName(small.toolTip());
        view.setText(uiText("Прослушивание"));
        icon(gridButton,"grid",listening ? muted : fg);
        icon(view,"album",listening ? fg : muted);
        gridButton.light(!listening);
        view.light(listening);
        sidebar.light(sidebar.isChecked());
        sidebar.setVisible(true);
        showHeading();
        positionDeck();
        update();
        time.setVisible(!mini);
    }

    QSystemTrayIcon *tray = nullptr;
    QAction *trayPlay = nullptr;

    void hideToTray() {
        if (!tray) {
            QIcon mark(QCoreApplication::applicationDirPath()+"/../../ru.pereliv.blik.png");
            if (mark.isNull()) mark=QIcon::fromTheme(QGuiApplication::desktopFileName(),
                QIcon(glyph("album",QColor("#8795ff"),32,1)));
            tray=new QSystemTrayIcon(mark,this);
            tray->setToolTip(uiText("Перелив"));
            auto *commands=new Choices(this,*this);
            commands->addAction(uiText("Открыть"),this,[this]{ activate({}); });
            commands->addSeparator();
            commands->addAction(uiText("Предыдущий трек"),this,[this]{ send(BLIK_PREVIOUS); });
            trayPlay=commands->addAction(toggle.text(),this,[this]{ send(BLIK_TOGGLE); });
            commands->addAction(uiText("Следующий трек"),this,[this]{ send(BLIK_NEXT); });
            commands->addSeparator();
            commands->addAction(uiText("Закрыть плеер"),this,[]{ QCoreApplication::exit(0); });
            tray->setContextMenu(commands);
            connect(tray,&QSystemTrayIcon::activated,this,[this](QSystemTrayIcon::ActivationReason reason) {
                if (reason==QSystemTrayIcon::Trigger || reason==QSystemTrayIcon::DoubleClick) activate({});
            });
        }
        tray->show();
        hide();
    }

    void closeEvent(QCloseEvent *event) override {
        if (activeDialog && activeDialog->isVisible()) {
            event->ignore();
            activeDialog->reject();
            return;
        }
        if (closeToTray.isChecked() && !qApp->isSavingSession() && QSystemTrayIcon::isSystemTrayAvailable()) {
            event->ignore();
            return hideToTray();
        }
        QWidget::closeEvent(event);
    }

    void resizeEvent(QResizeEvent *event) override {
        QWidget::resizeEvent(event);
        const bool wasMini = mini;
        mini = width() < 520 || height() < 340;
        if (wasMini!=mini) {
            seek.decorate(mini ? QPixmap{} : surface.current.scene);
            miniInk();
        }
        layoutViews();
    }

    bool event(QEvent *e) override {
        if (e->type()==QEvent::WindowDeactivate || e->type()==QEvent::Hide) {
            hint.hide();
            dragOrigin.reset();
        }
        const bool changed = e->type()==QEvent::ApplicationPaletteChange;
        const bool result = QWidget::event(e);
        if (changed && theme.value("shade")=="system") displayLook(theme);
        return result;
    }

    void changeEvent(QEvent *event) override {
        QWidget::changeEvent(event);
        if (event->type() == QEvent::WindowStateChange) {
            seek.play(playing && motion && !prefs,motion && !prefs);
            icon(maximize,isMaximized() ? "restore" : "maximize",muted,16);
            maximize.setToolTip(isMaximized() ? uiText("Восстановить") : uiText("Развернуть"));
            maximize.setAccessibleName(maximize.toolTip());
        }
        if (event->type()==QEvent::ActivationChange) {
            if (isActiveWindow() && checkedDay.isValid()) checkDate();
            if (!isActiveWindow()) { grid.stopScroll(); rows.stopScroll(); }
        }
    }

    QString publish(BlikState state, BlikAction action, bool ok) {
        const auto error = ok ? QString{} : QString::fromUtf8(pereliv_error());
        QString name, path;
        if (state.playing != timer->isActive()) {
            if (state.playing) timer->start(200);
            else timer->stop();
        }
        BlikTrack track{};
        const bool changed = last != qint64(state.index) && blik_track(session, state.index, &track);
        if (changed) {
            name = label(track, " · ");
            path = textOf(track.path);
            last = state.index;
        }
        QStringList names;
        if (refreshLists) {
            refreshLists = false;
            bool down, listReverse;
            const auto by = textOf(blik_sorting(session, false, &down));
            const auto listBy = textOf(blik_sorting(session, true, &listReverse));
            size_t count = 0;
            const auto *ids = blik_order(session,0,&count);
            QBitArray liked(state.count);
            for (size_t i=0; i<count; ++i) if (ids[i]<state.count) liked.setBit(ids[i]);
            QMetaObject::invokeMethod(this, [this, by, down, listBy, listReverse, liked] {
                favorites = liked;
                updateLike();
                gridSort = by; gridDown = down; listSort = listBy; listDown = listReverse;
                showHeading();
            });
            for (size_t i = 0; ; ++i) {
                const auto list = blik_list_name(session, i);
                if (!list.len) break;
                names.append(i==0 ? QString(uiText("Избранное")) : textOf(list));
            }
        }
        QMetaObject::invokeMethod(this, [this, state, name, path, error, names, hasTrack = last >= 0,
                first = textOf(track.title), artist = textOf(track.artist), album = textOf(track.album),
                key = track.cover_key, image = QByteArray(track.cover_path.data, track.cover_path.len), inside = track.embedded] {
            if (!names.isEmpty()) {
                const int before = source.currentIndex();
                QSignalBlocker block(source);
                source.clear();
                source.addItem(uiText("Библиотека"));
                source.addItems(names);
                const int chosen=current<0 && !browsePosition && state.source>=0 ? state.source+1 : before;
                if (chosen>=0 && chosen<source.count()) source.setCurrentIndex(chosen);
                showHeading();
            }
            if (!path.isEmpty()) {
                title.change(first,artist + (!artist.isEmpty() && !album.isEmpty() ? " · " : "") + album,motion);
                currentPath = path;
                small.setTitle(first);
                art.name=first;
                art.update();
                embedded = inside;
                if (artKey != key || artPath != image) {
                    artKey = key;
                    artPath = image;
                    art.prepare(motion && !artPath.isEmpty() && art.isVisible());
                    loadArt();
                }
            }
            const bool updateSample=prefs && (!path.isEmpty() || state.playing!=playing ||
                repeat!=state.repeat || mix.isChecked()!=state.shuffled || seek.maximum()!=state.duration);
            display(state, name, hasTrack);
            if (updateSample) prefs->sync();
            if (!error.isEmpty()) showMessage(error);
        });
        if (mpris && !mpris->update(state, action, changed ? &track : nullptr, cache, side))
            mpris.reset();
        discord->update(state, changed, last >= 0);
        return error;
    }

    void send(BlikAction action, qint64 value = 0) {
        QMetaObject::invokeMethod(&worker, [this, action, value, version = gridVersion] {
            if (version == libraryVersion || (action != BLIK_SELECT && action != BLIK_PLAY_NEXT
                    && action != BLIK_APPEND && action != BLIK_REMOVE && action != BLIK_SOURCE)) apply(action, value);
        });
    }

    QImage thumbnail(int row, int requested) const {
        size_t size = 0;
        auto *bytes = loadThumbnail(session, row, cache, requested, &size);
        if (!bytes) {
            qWarning("%s", pereliv_error());
            return {};
        }
        auto image = coverFrame(bytes, size, requested);
        pereliv_free_bytes(bytes, size);
        return image;
    }

    // Не ставить всю сетку перед командами плеера. После прокрутки пропустить ушедшие плитки.
    void loadNext() {
        if (loading >= 0) return;
        while (!pending.isEmpty()) {
            int row = pending.contains(current) ? current : *pending.begin();
            pending.remove(row);
            const int pos = hints.value(row, -1);
            const bool inGrid = !grid.isHidden() && grid.visualRect(tiles.locate(row)).intersects(grid.viewport()->rect());
            const int preview = wide ? now.ids.indexOf(row) : -1;
            if (preview < 0 && !(drawer && drawer->wants(row)) && !inGrid && (row != current || small.isHidden())
                && (panel.isHidden() || pos < 0 || !rows.visualRect(order.index(pos)).intersects(rows.viewport()->rect())))
            {
                hints.remove(row);
                continue;
            }
            loading = row;
            int requested = inGrid ? tiles.pixels : qBound(56,qRound(56*devicePixelRatioF()),side);
            if (preview == 0) requested=qMax(requested,qMin(600,qRound(240*devicePixelRatioF())));
            QMetaObject::invokeMethod(&worker, [this, row, requested, version = gridVersion] {
                if (version != libraryVersion) return;
                BlikTrack track{};
                QString text, path;
                QImage image;
                if (blik_track(session, row, &track)) {
                    text = label(track, "\n");
                    path = textOf(track.path);
                    if (track.cover) image = thumbnail(row, requested);
                }
                QMetaObject::invokeMethod(this, [this, row, text, path, image, requested, seconds = track.seconds] {
                    loading = -1;
                    tiles.loaded(row, text, path, image, requested, seconds);
                    if (row == current && tiles.cache.contains(row)) {
                        small.setIcon(tiles.cache.object(row)->icon);
                        if (prefs && !prefs->needsArt()) prefs->sync();
                    }
                    if (wide && now.ids.contains(row)) now.update();
                    if (drawer) drawer->loaded(row);
                    auto hint = hints.find(row);
                    if (hint != hints.end()) {
                        const int pos = *hint;
                        hints.erase(hint);
                        if (order.id(pos) == row)
                            emit order.dataChanged(order.index(pos), order.index(pos), {Qt::DisplayRole, Qt::DecorationRole, Qt::UserRole});
                    }
                    loadNext();
                });
            });
            return;
        }
    }

    bool eventFilter(QObject *object, QEvent *event) override {
        const auto type=event->type();
        if (type==QEvent::ToolTip) {
            auto *target=static_cast<QWidget *>(object);
            hint.hide();
            if (!tips.isChecked() || !target->underMouse() || target->toolTip().isEmpty()) return true;
            hintOwner=target;
            hint.setText(hint.fontMetrics().elidedText(target->toolTip(),Qt::ElideRight,width()-40));
            hint.adjustSize();
            const auto top=target->mapTo(this,QPoint(target->width()/2,0));
            const int below=top.y()+target->height()+6;
            const int edge=deck.isAncestorOf(target) ? deck.y() : top.y();
            const int above=edge-hint.height()-6;
            hint.move(qBound(6,top.x()-hint.width()/2,qMax(6,width()-hint.width()-6)),
                      above>=6 && (top.y()>height()/2 || below+hint.height()>=height()) ? above : below);
            hint.show();
            hint.raise();
            hideHint.start(3500);
            return true;
        }
        if (!hint.isHidden() && (type==QEvent::MouseButtonPress || type==QEvent::Wheel ||
                type==QEvent::KeyPress || type==QEvent::WindowDeactivate ||
                (object==hintOwner && (type==QEvent::Leave || type==QEvent::Hide)))) hint.hide();
        if (object==&header || (mini && object==&art)) {
            if (type==QEvent::MouseButtonDblClick || type==QEvent::MouseButtonRelease || type==QEvent::Hide)
                dragOrigin.reset();
            if (type==QEvent::MouseButtonDblClick) return true;
            if (type==QEvent::MouseButtonPress) {
                auto *mouse=static_cast<QMouseEvent *>(event);
                dragOrigin.reset();
                if (mouse->button()==Qt::LeftButton && (object!=&header || !header.childAt(mouse->pos())))
                    dragOrigin=mouse->globalPosition().toPoint();
            }
            if (type==QEvent::MouseMove && dragOrigin) {
                auto *mouse=static_cast<QMouseEvent *>(event);
                if (!(mouse->buttons() & Qt::LeftButton)) dragOrigin.reset();
                else if ((mouse->globalPosition().toPoint()-*dragOrigin).manhattanLength()>=QApplication::startDragDistance()) {
                    dragOrigin.reset();
                    if (windowHandle()) windowHandle()->startSystemMove();
                }
            }
        }
        if (!prefs && event->type()==QEvent::KeyPress && object == focusWidget() &&
            shortcut(static_cast<QWidget *>(object),static_cast<QKeyEvent *>(event))) return true;
        if (!prefs && type==QEvent::MouseButtonPress && object!=&query) setFocus(Qt::MouseFocusReason);
        if (event->type() == QEvent::MouseButtonRelease
            && static_cast<QMouseEvent *>(event)->button() == Qt::LeftButton) {
            if (object == &time && current >= 0) {
                clockMode = (clockMode+1)%3;
                saveLayout("clock", clockMode);
                positionDeck();
                displayTime(displayedSecond == -2, true);
            }
            if (object == &art && !mini && art.bounds().contains(static_cast<QMouseEvent *>(event)->pos())) {
                if (motion) change.begin(body,expanded);
                expanded = !expanded;
                layoutViews();
            }
            if (object == &title && current >= 0) {
                revealCurrent();
                if (current < tiles.count) grid.scrollTo(tiles.locate(current), QAbstractItemView::PositionAtCenter);
            }
        }
        if (object == grid.viewport()) {
            if (event->type() == QEvent::Resize) {
                sizeGrid();
            } else if (event->type() == QEvent::Paint) {
                // На Qt 6.4 нет DevicePixelRatioChange. Смена экрана возможна без resize.
                // Несколько размеров миниатюр вместо отдельного файла на каждый пиксель окна.
                const int wanted = qRound(grid.iconSize().width() * grid.devicePixelRatioF());
                tiles.pixels = qBound(56,(wanted+15)/16*16,600);
            }
        }
        return QWidget::eventFilter(object, event);
    }

    void positionStatus() {
        status.setMaximumWidth(qMax(80,width()-32));
        status.adjustSize();
        status.move((width()-status.width())/2,qMax(6,deck.y()-status.height()-8));
        status.raise();
    }
    void showMessage(const QString &message) {
        const auto line=message.section('\n',0,0);
        if (prefs) return prefs->notify(line);
        status.setText(line);
        positionStatus();
        status.show();
        dismiss.start(4000);
    }

    void updateAction(const QByteArray &action) {
        QMetaObject::invokeMethod(&worker, [this, action] { updates->run(action); });
    }

    void displayUpdates(const QJsonObject &view) {
        updateView = view;
        const auto news = view["news"].toObject();
        const auto version = news["version"].toString();
        settings.setText(view["mark"].toBool() ? uiText("Настройки •") : uiText("Настройки"));
        notice.setVisible(view["strip"].toBool());
        if (view["strip"].toBool()) notice.setText(uiText("Обновление ") + version);
        if (!updateDialog && view["ring"].toBool() && announced != version) {
            announced = version;
            updateAction("shown");
            auto *box = new Sheet(this);
            box->setAttribute(Qt::WA_DeleteOnClose);
            box->setWindowTitle(uiText("Вышло срочное обновление"));
            box->question(version + "\n" + news["notes"].toString(), uiText("К обновлению"), nullptr, uiText("Позже"));
            connect(box, &QDialog::accepted, this, &Window::openUpdates, Qt::QueuedConnection);
            present(box);
        }
        if (!updateDialog) {
            if (!view["error"].toString().isEmpty() && view["version"].isUndefined())
                showMessage(view["error"].toString());
            return;
        }
        if (view["mark"].toBool() && !view["busy"].toBool()) updateAction("seen");
        auto *autoCheck = updateDialog->findChild<QCheckBox *>();
        autoCheck->setChecked(view["auto"].toBool());
        const bool busy = view["busy"].toBool(), ready = view["ready"].toBool();
        autoCheck->setEnabled(!busy && !ready && !view["version"].isUndefined());
        auto *check = updateDialog->findChild<QPushButton *>("check");
        check->setEnabled(!busy && !ready);
        auto *install = updateDialog->findChild<QPushButton *>("install");
        install->setVisible(view["install"].toBool() || ready);
        install->setText(ready ? uiText("Установить и перезапустить") : uiText("Скачать обновление"));
        install->setEnabled(!busy);
        QStringList lines;
        if (!version.isEmpty()) lines << uiText("Доступна версия ") + version << news["notes"].toString().left(1024);
        const auto progress = view["progress"].toInt(-1);
        if (ready) lines << uiText("Обновление проверено");
        else if (progress >= 0) lines << QString(uiText("Загрузка · %1 %")).arg(progress);
        else if (busy) lines << uiText("Проверка обновлений…");
        else if (!view["error"].toString().isEmpty()) lines << view["error"].toString();
        else if (!view["reached"].toBool()) lines << uiText("Проверка не удалась");
        else if (!view["checked"].isDouble()) lines << uiText("Проверки ещё не было");
        else {
            if (version.isEmpty()) lines << uiText("Обновлений нет");
            lines << uiText("Проверено ") + QDateTime::fromSecsSinceEpoch(view["checked"].toInteger()).toString("dd.MM.yyyy HH:mm");
        }
        updateDialog->findChild<QLabel *>("status")->setText(lines.join('\n'));
    }

    void openUpdates() {
        if (updateDialog || !online) return;
        auto *dialog = new Sheet(this);
        dialog->setAttribute(Qt::WA_DeleteOnClose);
        dialog->setWindowTitle(uiText("Обновления · ") + updateView["version"].toString());
        updateDialog = dialog;
        auto *box = new QVBoxLayout(dialog);
        auto *autoCheck = new QCheckBox(uiText("Проверять автоматически каждые 12–23 часа"));
        box->addWidget(autoCheck);
        auto *line = new QLabel;
        line->setObjectName("status");
        line->setTextFormat(Qt::PlainText);
        line->setWordWrap(true);
        box->addWidget(line);
        auto *check = new QPushButton(uiText("Проверить"));
        check->setObjectName("check");
        box->addWidget(check);
        auto *install = new QPushButton;
        install->setObjectName("install");
        box->addWidget(install);
        auto *github = new QPushButton(uiText("Выпуски на GitHub"));
        box->addWidget(github);
        connect(autoCheck, &QCheckBox::clicked, this, [this](bool on) { updateAction(on ? "auto" : "manual"); });
        connect(check, &QPushButton::clicked, this, [this] { updateAction("check"); });
        connect(install, &QPushButton::clicked, this, [this] { updateAction(updateView["ready"].toBool() ? "restart" : "install"); });
        connect(github, &QPushButton::clicked, this, [this] {
            if (online && !QDesktopServices::openUrl(QUrl("https://github.com/tomon-one/pereliv/releases")))
                showMessage(uiText("Не удалось открыть страницу выпусков"));
        });
        displayUpdates(updateView);
        present(dialog);
    }

    void setDiscord(const QJsonObject &changes) {
        QMetaObject::invokeMethod(&worker, [this, changes] {
            discord->configure(changes);
            QMetaObject::invokeMethod(this,[this,options=discord->options()] {
                if (prefs) prefs->updateDiscord(options);
            });
        });
    }

    void askDiscord() {
        if (discordDialog || !online) return;
        if (welcome && welcome->isVisible()) {
            connect(welcome, &QDialog::finished, this, &Window::askDiscord, Qt::SingleShotConnection);
            return;
        }
        auto *box = new Sheet(this);
        discordDialog = box;
        box->setAttribute(Qt::WA_DeleteOnClose);
        box->setWindowTitle(uiText("Показывать текущий трек в Discord?"));
        box->question(uiText("Друзья увидят название трека и исполнителя. Это можно изменить в настройках Discord."),
                      uiText("Показывать"), nullptr, uiText("Не показывать"));
        connect(box, &QDialog::finished, this, [this](int result) {
            setDiscord({{"show", result==QDialog::Accepted}});
        });
        present(box);
    }

    // Одинаковая рамка и заголовок у небольших окон плеера.
    class Sheet final : public PanelDialog {
        QLabel caption;
        QToolButton close;
        QPixmap backdrop;
        void paintEvent(QPaintEvent *) override {
            const auto &w=*static_cast<Window *>(parentWidget());
            QPainter p(this);
            p.setRenderHint(QPainter::Antialiasing);
            auto border=w.fg;
            border.setAlpha(25);
            auto panel=w.panelColor;
            if (!backdrop.isNull()) panel.setAlphaF(w.theme["veil"].toDouble(1));
            glassPanel(p,rect().adjusted(0,0,-1,-1),16,panel,border,backdrop);
        }
    public:
        QPushButton *question(const QString &details,const QString &action,QWidget *choices=nullptr,
                              const QString &alternative={}) {
            auto *owner=static_cast<Window *>(parentWidget());
            bottom=true;
            customHeader();
            setFixedWidth(qMin(620,owner->width()-32));
            auto *layout=new QVBoxLayout(this);
            layout->setContentsMargins(17,17,17,17);
            layout->setSpacing(8);
            auto *title=new QLabel(windowTitle());
            title->setObjectName("sheetHeader");
            title->setWordWrap(true);
            layout->addWidget(title);
            auto *body=new QWidget;
            auto *stack=new QVBoxLayout(body);
            stack->setContentsMargins(0,0,0,0);
            stack->setSpacing(10);
            auto *description=new QLabel(details);
            description->setTextFormat(Qt::PlainText);
            description->setWordWrap(true);
            description->setStyleSheet("font-size:13px;color:"+owner->muted.name());
            description->setFixedHeight(description->heightForWidth(width()-36)+2);
            stack->addWidget(description);
            if (choices) { choices->ensurePolished(); stack->addWidget(choices); }
            auto *scroll=new SmoothView<QScrollArea>;
            scroll->smooth=owner->motion;
            scroll->setWidgetResizable(true);
            scroll->setWidget(body);
            body->setAutoFillBackground(false);
            scroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
            const int content=stack->sizeHint().height();
            scroll->setFixedHeight(qBound(26,content+4,qMax(26,owner->height()-132)));
            layout->addWidget(scroll);
            auto *buttons=new QHBoxLayout;
            auto *cancel=new QPushButton(alternative.isEmpty() ? uiText("Отмена") : alternative);
            auto *yes=new QPushButton(action);
            for (auto *b : {cancel,yes}) {
                b->setFixedHeight(24);
                b->setAutoDefault(false);
                buttons->addWidget(b,1);
            }
            cancel->setDefault(true);
            cancel->setFocus();
            cancel->setStyleSheet("QPushButton {padding:0;background:rgba(128,128,128,58);color:"+owner->fg.name()+"}");
            if (!alternative.isEmpty()) yes->setStyleSheet("padding:0");
            else yes->setStyleSheet(QString("QPushButton {padding:0;color:%1;background:rgba(238,100,100,38)}"
                                       "QPushButton:hover {background:rgba(238,100,100,64)}"
                                       "QPushButton:disabled {background:transparent;color:%2}")
                                .arg(ui::danger(owner->darkMode).name(),owner->muted.name()));
            connect(cancel,&QPushButton::clicked,this,&QDialog::reject);
            connect(yes,&QPushButton::clicked,this,&QDialog::accept);
            layout->addLayout(buttons);
            return yes;
        }
        bool confirmed() {
            QEventLoop wait;
            connect(this,&QDialog::finished,&wait,&QEventLoop::quit);
            static_cast<Window *>(parentWidget())->present(this,true);
            if (isVisible()) wait.exec(QEventLoop::DialogExec);
            return result()==QDialog::Accepted;
        }
        void customHeader() {
            close.hide();
            caption.hide();
            setContentsMargins(0,0,0,0);
        }
        void intro() {
            customHeader();
            dim=205;
        }
        explicit Sheet(Window *owner):PanelDialog(owner,Qt::FramelessWindowHint),caption(this),close(this) {
            setAttribute(Qt::WA_TranslucentBackground);
            setObjectName("sheet");
            setMinimumWidth(qMin(360,owner->width()-24));
            setContentsMargins(10,44,10,8);
            setStyleSheet(QString(R"(
                QDialog#sheet {background:transparent}
                #sheetHeader {font-size:16px;font-weight:600}
                QPushButton {font-weight:600;font-size:13px;border-radius:8px}
                QPushButton:default {background:%3;color:%1}
                QPushButton:disabled {color:%4;background:%2}
                #danger {color:%5}
                QCheckBox {min-height:28px;spacing:10px}
                QScrollArea {border:none;background:transparent}
                QLineEdit {min-height:24px}
            )").arg(owner->panelColor.name(),ui::rule(owner->darkMode),
                    owner->fg.name(),owner->muted.name(),ui::danger(owner->darkMode).name()));
            caption.setObjectName("sheetHeader");
            caption.setTextFormat(Qt::PlainText);
            connect(this,&QWidget::windowTitleChanged,&caption,&QLabel::setText);
            close.setAccessibleName(uiText("Закрыть"));
            close.setIcon(glyph("close",owner->muted,18,devicePixelRatioF()));
            close.setGeometry(7,8,32,32);
            close.setFocusPolicy(Qt::ClickFocus);
            connect(&close,&QToolButton::clicked,this,&QDialog::reject);
        }
        void resizeEvent(QResizeEvent *event) override {
            PanelDialog::resizeEvent(event);
            caption.setGeometry(44,8,width()-60,32);
        }
        void showEvent(QShowEvent *event) override {
            QDialog::showEvent(event);
            auto *owner=static_cast<Window *>(parentWidget());
            if (owner->theme["blur"].toBool() && owner->theme["veil"].toDouble(1)<1) {
                QRect area(QPoint(),size());
                area.moveCenter(owner->rect().center());
                if (bottom) area.moveBottom(owner->height()-17);
                backdrop=owner->grab(area).scaled((size()/48).expandedTo({1,1}),Qt::IgnoreAspectRatio,Qt::SmoothTransformation);
            }
        }
    };

    void setOnline(bool on, bool refresh=true) {
        bool changed=online!=on;
        online = on;
        presence.setVisible(on);
        releases.setVisible(on);
        if (changed && refresh && prefs) prefs->refresh();
        if (settingsQuery && !settingsQuery->text().isEmpty()) filterSettings();
    }

    void filterSettings() {
        const auto words = settingsQuery->text().toLower().replace(u'ё',u'е').split(' ', Qt::SkipEmptyParts);
        bool found = false;
        const auto entries = menu.actions();
        for (int i = 1; i < entries.size()-1; ++i) {
            auto *action = entries.at(i);
            bool match = online || (action != &releases && action != &presence);
            if (match && !words.isEmpty()) {
                const auto text = action->data().toString();
                for (auto &word : words) if (!text.contains(word)) { match = false; break; }
            }
            action->setVisible(match);
            found |= match;
        }
        entries.last()->setVisible(!found);
    }

    bool confirmRemoval(QString title, QString text, QString action) {
        Sheet prompt(this);
        prompt.setWindowTitle(title);
        prompt.question(text,action);
        return prompt.confirmed();
    }

    void resetSettings() {
        if (!acceptDrops() || !confirmRemoval(uiText("Сбросить все настройки?"),
                uiText("Музыка, очередь, списки и темы сохранятся. Доступ к интернету и запись ReplayGain включатся."),
                uiText("Сбросить"))) return;
        reset.setEnabled(false);
        if (prefs) prefs->setEnabled(false);
        QMetaObject::invokeMethod(&worker, [this] {
            const bool ok = blik_reset_settings(session);
            auto error = ok ? setAutostart(false, program) : QString::fromUtf8(pereliv_error());
            if (ok) {
                discord->resetSettings();
                updates->network(true);
                requestLook();
            }
            QMetaObject::invokeMethod(this, [this, ok, error]() mutable {
                reset.setEnabled(true);
                if (prefs) prefs->setEnabled(true);
                if (ok) {
                    if (error.isEmpty()) autostart.setChecked(false);
                    if (language::preference && !language::save(0)) error+=uiText("Не удалось сохранить язык");
                    opening.actions().first()->setChecked(true);
                    setRows(56);
                    setColumns(0);
                    clockMode = 0;
                    displayTime(displayedSecond == -2, true);
                    setStep(5);
                    eraseNow = showShops = false;
                    showFolder = true;
                    moveDropped.setChecked(false);
                    setOnline(true,false);
                    if (prefs) {
                        prefs->refreshStorage();
                        prefs->read(true);
                    }
                }
                showMessage(error.isEmpty() ? uiText("Настройки сброшены") : uiText("Не все настройки сброшены. ") + error);
            });
        });
    }

    void clearThumbnails() {
        transfers.start([this] {
            QDir folder(QFile::decodeName(cache));
            bool ok = !QFileInfo(folder.path()).isSymLink() && (!folder.exists() || folder.isReadable());
            if (ok) for (const auto &name : folder.entryList({"*.thumb"}, QDir::Files | QDir::NoSymLinks))
                ok &= folder.remove(name);
            QMetaObject::invokeMethod(this, [this,ok] {
                tiles.cache.clear();
                grid.viewport()->update();
                rows.viewport()->update();
                if (prefs) prefs->refreshStorage();
                showMessage(ok ? uiText("Данные очищены") : uiText("Не удалось очистить весь кэш обложек"));
            });
        });
    }

    void chooseData() {
        if (!acceptDrops()) return;
        Sheet dialog(this);
        dialog.setWindowTitle(uiText("Очистить данные"));
        class Choice final : public QCheckBox {
            Window &owner;
            bool hitButton(const QPoint &p) const override { return rect().contains(p); }
            void paintEvent(QPaintEvent *) override {
                QPainter p(this);
                p.setRenderHint(QPainter::Antialiasing);
                if (underMouse() || hasFocus()) {
                    auto color=owner.fg;
                    color.setAlpha(hasFocus() ? 24 : 12);
                    p.setPen(Qt::NoPen);
                    p.setBrush(color);
                    p.drawRoundedRect(rect(),8,8);
                }
                caption(p,{0,7,width()-38,18},text(),owner.fg,14);
                caption(p,{0,24,width()-38,16},accessibleDescription(),owner.muted,12);
                const QRectF mark(width()-25,15,18,18);
                p.setPen(QPen(isChecked() ? owner.fg : owner.muted,1.3));
                p.setBrush(isChecked() ? QBrush(owner.fg) : Qt::NoBrush);
                p.drawRoundedRect(mark,4,4);
                if (isChecked()) p.drawPixmap(mark.topLeft().toPoint(),glyph("check",owner.panelColor,18,devicePixelRatioF()));
            }
        public:
            Choice(Window &w,QString name,QString note) : QCheckBox(name),owner(w) {
                setAccessibleDescription(note);
                setStyleSheet("min-height:48px;max-height:48px");
                setSizePolicy(QSizePolicy::Ignored,QSizePolicy::Fixed);
                setCursor(Qt::PointingHandCursor);
            }
        };
        auto *items=new QWidget;
        auto *list=new QVBoxLayout(items);
        list->setContentsMargins(0,0,0,0);
        list->setSpacing(0);
        int mask=1;
        const QStringList labels{uiText("Кэш обложек"),uiText("Замеры громкости"),uiText("Свой порядок"),uiText("Избранное"),uiText("Плейлисты")};
        const QStringList notes{uiText("Обложки будут загружены заново"),uiText("Громкость треков будет измерена заново"),
            uiText("Удалится порядок, заданный вручную"),uiText("Список избранного будет очищен"),uiText("Удалятся только списки треков")};
        for (int i=0;i<labels.size();++i) {
            auto *box=new Choice(*this,labels[i],notes[i]);
            box->setChecked(i==0);
            list->addWidget(box);
        }
        auto *yes=dialog.question(uiText("Будут удалены выбранные данные. Музыкальные файлы сохранятся."),uiText("Сбросить"),items);
        for (int i=0;i<labels.size();++i) {
            auto *box=static_cast<Choice *>(list->itemAt(i)->widget());
            connect(box,&QCheckBox::toggled,&dialog,[&,i](bool on) {
                if (on) mask|=1<<i; else mask&=~(1<<i);
                yes->setEnabled(mask!=0);
            });
        }
        if (!dialog.confirmed()) return;
        if (mask & 28) {
            QStringList picked;
            for (int i = 0; i < labels.size(); ++i) if (mask & (1 << i)) picked.append(labels[i]);
            if (!confirmRemoval(uiText("Удалить безвозвратно?"), picked.join("\n"), uiText("Удалить"))) return;
        }
        if (mask == 1) clearThumbnails(); else changeList("clear", mask);
    }

    void waitForMusic() {
        const QFileInfo dir(QFile::decodeName(musicPath));
        if (dir.isDir()) {
            delete missing;
            missing = nullptr;
        } else if (!missing) {
            missing = new QFileSystemWatcher(this);
            connect(missing, &QFileSystemWatcher::directoryChanged, this, [this, dir] {
                if (QFileInfo(dir.filePath()).isDir()) changes.start();
            });
            if (!missing->addPath(dir.absolutePath())) showMessage(uiText("Папка музыки недоступна. Обнови библиотеку вручную"));
            else if (QFileInfo(dir.filePath()).isDir()) changes.start();
        }
    }

    void observeMusic(int fd) {
        changes.setSingleShot(true);
        changes.setInterval(300);
        connect(&changes, &QTimer::timeout, this, [this] {
            if (!acceptDrops() || QApplication::activeModalWidget() || (activeDialog && activeDialog->isVisible())) changes.start();
            else refreshLibrary(false, true);
        });
        watch = new QSocketNotifier(fd, QSocketNotifier::Read, this);
        connect(watch, &QSocketNotifier::activated, this, [this,fd] {
            alignas(inotify_event) char buffer[16384];
            const auto count = ::read(fd, buffer, sizeof(buffer));
            if (count < 0 && errno != EAGAIN && errno != EINTR) {
                watch->setEnabled(false);
                showMessage(uiText("Автообновление библиотеки недоступно"));
            }
            for (ssize_t pos = 0; pos < count;) {
                const auto *event = reinterpret_cast<const inotify_event *>(buffer + pos);
                pos += sizeof(*event) + event->len;
                if (event->mask & IN_IGNORED) continue;
                if (!event->len || (event->mask & IN_ISDIR) ||
                    (!(event->mask & IN_CREATE) && blik_watched_file(event->name))) {
                    changes.start();
                    break;
                }
            }
        });
        waitForMusic();
    }

    void refreshLibrary(bool reread, bool automatic = false) {
        library.setEnabled(false);
        setAcceptDrops(false);
        if (!automatic) showMessage(reread ? uiText("Чтение тегов…") : uiText("Обновление библиотеки…"));
        QMetaObject::invokeMethod(&worker, [this, reread, automatic, rows = cachedRows()]() mutable {
            BlikState state{};
            bool refresh = false;
            const bool ok = blik_refresh(session, reread, rows.data(), rows.size(), &state, &refresh);
            QString message;
            if (!ok) message = QString::fromUtf8(pereliv_error());
            else {
                if (!automatic) message = reread ? uiText("Теги перечитаны") : uiText("Библиотека обновлена");
                if (auto count = blik_issue_count(session)) {
                    if (!message.isEmpty()) message += " · ";
                    message += QString(uiText("Ошибок чтения: %1")).arg(count);
                }
            }
            if (refresh) reload(state, rows, true);
            QMetaObject::invokeMethod(this, [this, message] {
                library.setEnabled(true);
                setAcceptDrops(true);
                if (watch) waitForMusic();
                if (!message.isEmpty()) showMessage(message);
            });
        });
    }

    void libraryDialog(const QString &summary, const QJsonArray &issues) {
        if (issues.isEmpty()) { showMessage(summary); return; }
        auto *dialog = new Sheet(this);
        dialog->setAttribute(Qt::WA_DeleteOnClose);
        dialog->setWindowTitle(uiText("Ошибки чтения"));
        auto *box = new QVBoxLayout(dialog);
        box->addWidget(new QLabel(summary));
        auto *files = new QPlainTextEdit;
        files->setUndoRedoEnabled(false);
        auto cursor=files->textCursor();
        QTextCharFormat header, detail;
        header.setFontWeight(QFont::DemiBold);
        header.setForeground(fg);
        detail.setForeground(muted);
        cursor.beginEditBlock();
        int number=0;
        for (const auto &value : issues) {
            const auto text=value.toString();
            const auto split=text.indexOf(": ");
            if (number) cursor.insertText("\n\n");
            cursor.insertText(QString::number(++number)+". "+text.left(split),header);
            if (split>=0) cursor.insertText("\n"+text.mid(split+2),detail);
        }
        cursor.endEditBlock();
        files->moveCursor(QTextCursor::Start);
        files->setAccessibleName(uiText("Ошибки чтения"));
        files->setWordWrapMode(QTextOption::WrapAtWordBoundaryOrAnywhere);
        files->setReadOnly(true);
        box->addWidget(files);
        auto *done = new QPushButton(uiText("Закрыть"));
        connect(done,&QPushButton::clicked,dialog,&QDialog::accept);
        box->addWidget(done,0,Qt::AlignRight);
        dialog->resize(520,360);
        present(dialog);
    }

    void directEffect(QAbstractButton *direct, QWidget *control, bool on, QWidget *row=nullptr) {
        // У отдельного диалога уже есть эффект появления. Qt не совмещает его с вложенным.
        auto *fade=row ? new QGraphicsOpacityEffect(row) : nullptr;
        if (row) row->setGraphicsEffect(fade);
        auto *blend=dynamic_cast<Slider *>(control);
        auto *item=row ? row : control;
        auto display=[fade,blend](double active){
            if (fade) {
                fade->setEnabled(active<1.);
                fade->setOpacity(.55+.45*active);
            }
            if (blend) { blend->strength=active; blend->update(); }
        };
        display(on ? 0. : 1.);
        item->setDisabled(on);
        if (!direct) return;
        connect(direct,&QAbstractButton::toggled,item,&QWidget::setDisabled);
        if (!fade && !blend) return;
        auto *move=new QVariantAnimation(item);
        move->setDuration(150);
        move->setEasingCurve(QEasingCurve::OutCubic);
        connect(move,&QVariantAnimation::valueChanged,item,[display](QVariant t){ display(t.toDouble()); });
        connect(direct,&QAbstractButton::toggled,item,[this,move,display](bool lock){
            const double start=move->state()==QAbstractAnimation::Running ? move->currentValue().toDouble() : double(lock);
            move->stop();
            if (!motion) return display(lock ? 0. : 1.);
            move->setStartValue(start);
            move->setEndValue(lock ? 0. : 1.);
            move->start();
        });
    }

    void soundDialog(BlikSound settings) {
        auto *dialog = new Sheet(this);
        dialog->setAttribute(Qt::WA_DeleteOnClose);
        dialog->setWindowTitle(uiText("Звук"));
        auto *box = new QVBoxLayout(dialog);
        // Дробное значение старого профиля получает отдельное деление между целыми.
        auto step = [](uint32_t ms) { return int((ms + 999) / 1000); };
        auto value = [step](int n, uint32_t old) -> uint32_t {
            if (old % 1000 == 0 || n < step(old)) return n * 1000;
            return n == step(old) ? old : (n - 1) * 1000;
        };
        auto description=[box](const QString &text) {
            auto *label=new QLabel(text);
            label->setObjectName("sub");
            label->setWordWrap(true);
            box->addWidget(label);
        };
        auto *direct = new QCheckBox(QStringLiteral("Bit-perfect"));
        direct->setChecked(settings.direct);
        auto seconds = [&](QString title, QString hint, uint32_t ms, int maximum) {
            auto *label = new QLabel;
            auto *bar = new Slider;
            bar->setRange(0, maximum + (ms % 1000 != 0));
            bar->setPageStep(1);
            bar->setAccessibleName(title);
            bar->setAccessibleDescription(hint);
            bar->setValue(step(ms));
            auto display = [label,title,ms,value](int n) {
                auto text = QString::number(value(n, ms) / 1000.).replace('.', ',');
                label->setText(title + " · " + (n ? text + uiText(" с") : QString(uiText("выкл."))));
            };
            display(maximum==12 && settings.direct ? 0 : bar->value());
            connect(bar, &QSlider::valueChanged, label, display);
            if (maximum==12) connect(direct,&QAbstractButton::toggled,label,[bar,display](bool on){ display(on ? 0 : bar->value()); });
            box->addWidget(label);
            box->addWidget(bar);
            description(hint);
            box->addSpacing(8);
            return bar;
        };
        box->addWidget(direct);
        description(uiText("Отключает перелив и нормализацию. Для точной передачи нужна громкость плеера 100%. Если трек записан на 44,1 кГц, устройство тоже должно работать на 44,1 кГц. При 48 кГц звук будет пересчитан."));
        auto *blend = seconds(uiText("Перелив треков"), uiText("Конец трека звучит вместе с началом следующего"), settings.blendMs, 12);
        auto *back = seconds(uiText("Кнопка «Назад»"), uiText("После этого времени кнопка вернёт к началу трека"), settings.backMs, 10);
        auto *level = new QCheckBox(uiText("Нормализация громкости"));
        level->setChecked(!settings.direct && settings.leveling);
        level->setProperty("preferred",settings.leveling);
        connect(level,&QAbstractButton::clicked,level,[level](bool on){ level->setProperty("preferred",on); });
        connect(direct,&QAbstractButton::toggled,level,[level](bool on){
            level->setChecked(!on && level->property("preferred").toBool());
        });
        directEffect(direct,blend,settings.direct);
        directEffect(direct,level,settings.direct);
        box->addWidget(level);
        description(uiText("Тихие и громкие треки звучат примерно на одном уровне"));
        box->addSpacing(8);
        auto *write = new QCheckBox(uiText("Сохранять ReplayGain в файлах"));
        write->setChecked(settings.writeGain);
        box->addWidget(write);
        description(uiText("Другие плееры смогут использовать эти теги"));
        auto *buttons = new QDialogButtonBox;
        buttons->addButton(uiText("Применить"), QDialogButtonBox::AcceptRole);
        buttons->addButton(uiText("Отмена"), QDialogButtonBox::RejectRole);
        box->addWidget(buttons);
        connect(buttons, &QDialogButtonBox::rejected, dialog, &QDialog::reject);
        connect(buttons, &QDialogButtonBox::accepted, dialog, [=] {
            const BlikSound next{value(blend->value(), settings.blendMs), value(back->value(), settings.backMs),
                                 level->property("preferred").toBool(), write->isChecked(), direct->isChecked()};
            saveSound(next);
            dialog->accept();
        });
        present(dialog);
    }

    void saveFileOptions(bool visible,bool permanent) {
        library.setEnabled(false);
        showFolder=visible;
        eraseNow=permanent;
        QMetaObject::invokeMethod(&worker, [this, visible, permanent] {
            const bool ok = blik_set_file_options(session, visible, permanent);
            const auto error=ok ? QString{} : QString::fromUtf8(pereliv_error());
            QMetaObject::invokeMethod(this, [this,error,folder=blik_show_folder(session),erase=blik_erase_now(session)] {
                library.setEnabled(true);
                if (!error.isEmpty()) {
                    showFolder=folder;
                    eraseNow=erase;
                    if (prefs) prefs->refresh();
                    showMessage(error);
                }
            });
        });
    }

    void saveSound(BlikSound next) {
        QMetaObject::invokeMethod(&worker, [this,next] {
            if (session && !blik_set_sound(session, next))
                QMetaObject::invokeMethod(this, [this, error = QString::fromUtf8(pereliv_error())] {
                    if (prefs) prefs->read();
                    showMessage(uiText("Настройки звука не сохранены. ") + error);
                });
        });
    }

    void saveStep(int seconds) {
        step.setEnabled(false);
        QMetaObject::invokeMethod(&worker,[this,seconds] {
            const bool saved = blik_set_seek_step(session,seconds);
            QMetaObject::invokeMethod(this,[this,value=blik_seek_step(session),
                    error=saved ? QString{} : QString::fromUtf8(pereliv_error())] {
                setStep(value);
                if (!error.isEmpty()) showMessage(error);
            });
        });
    }

    void saveNetwork(bool on,bool ask,bool links,QString address,NetworkDialog *dialog=nullptr) {
        if (!dialog) {
            ++searchId;
            QMetaObject::invokeMethod(&worker,[this]{ delete catalog.data(); });
        }
        QMetaObject::invokeMethod(&worker, [this, guard=QPointer<NetworkDialog>(dialog),
                bytes=address.toUtf8(),on,ask,links] {
            const bool ok = blik_set_network(session, {{bytes.constData(), size_t(bytes.size())}, on, ask, links});
            const auto error = ok ? QString{} : QString::fromUtf8(pereliv_error());
            if (ok) discord->network(on);
            QMetaObject::invokeMethod(this, [this, guard, ok, error, on, shops = on && links] {
                if (ok) {
                    showShops = shops;
                    setOnline(on);
                    if (!on) {
                        updateView = {};
                        notice.hide();
                        settings.setText(uiText("Настройки"));
                        if (updateDialog) updateDialog->reject();
                    }
                    if (!on && discordDialog) discordDialog->reject();
                }
                if (prefs) prefs->read();
                if (!guard) { if (!ok) showMessage(error); return; }
                if (ok) guard->accept();
                else guard->failed(error);
            });
            if (ok) updates->network(on);
        });
    }

    void networkDialog(bool enabled, bool apple, bool shops, const QString &address) {
        ++searchId;
        QMetaObject::invokeMethod(&worker, [this] { delete catalog.data(); });
        auto *dialog = new NetworkDialog(this, enabled, apple, shops, address);
        connect(&dialog->buttons, &QDialogButtonBox::accepted, dialog, [this, dialog] {
            dialog->setEnabled(false);
            saveNetwork(dialog->online.isChecked(),dialog->apple,dialog->shops,dialog->proxy.text(),dialog);
        });
        dialog->open();
    }

    void findShop(qint64 row, const QString &path, int version) {
        QMetaObject::invokeMethod(&worker, [this, row, path, version, id = ++searchId] {
            delete catalog.data();
            BlikTrack track{};
            if (version != libraryVersion || !blik_track(session, row, &track) || textOf(track.path) != path) return;
            catalog = new Catalog(session, &worker);
            catalog->search(textOf(track.artist).toUtf8(), textOf(track.title).toUtf8(), true,
                [this, id, version, row, path](QByteArray page, QString error) {
                    catalog->deleteLater();
                    BlikTrack current{};
                    if (version != libraryVersion || !blik_track(session, row, &current) || textOf(current.path) != path) return;
                    QMetaObject::invokeMethod(this, [this, id, version, page, error] {
                        if (id != searchId || version != gridVersion || !showShops) return;
                        if (!error.isEmpty()) showMessage(error);
                        else if (!QDesktopServices::openUrl(QUrl::fromEncoded(page, QUrl::StrictMode)))
                            showMessage(uiText("Не удалось открыть страницу трека"));
                    });
                });
        });
    }

    QList<BlikCachedRow> cachedRows() const {
        QList<BlikCachedRow> rows;
        for (int row : tiles.cache.keys()) rows.append({row, -1});
        std::sort(rows.begin(), rows.end(), [](auto a, auto b) { return a.before < b.before; });
        return rows;
    }

    void reload(BlikState state, const QList<BlikCachedRow> &rows, bool keepPlace=false) {
        last = -1;
        refreshLists = true;
        ++libraryVersion;
        QMetaObject::invokeMethod(this, [this, rows, count = state.count, keepPlace] {
            browsePosition.reset();
            if (keepPlace) {
                browsePosition=BrowsePosition{grid.takeScrollPosition(),this->rows.takeScrollPosition()};
            }
            ++gridVersion;
            pending.clear();
            loading = current = -1;
            tiles.reset(count, rows);
            ++queryId;
            if (!query.text().trimmed().isEmpty()) typing.start();
            order.reset({});
            ++orderRequest;
        });
        publish(state, BLIK_POLL, true);
    }

    void writeFiles(TrackEditor *dialog, std::function<BlikChanges *()> write, QString success = {}) {
        setAcceptDrops(false);
        library.setEnabled(false);
        transfers.start([this, guard = QPointer<TrackEditor>(dialog), write, success, rows = cachedRows()] {
            bool resume = false;
            QMetaObject::invokeMethod(&worker, [this, &resume] { resume = blik_pause_sweep(session); },
                                      Qt::BlockingQueuedConnection);
            auto *changes = write();
            auto error = changes ? QString{} : QString::fromUtf8(pereliv_error());
            QMetaObject::invokeMethod(&worker, [this, guard, changes, resume, rows = rows, error, success]() mutable {
                BlikState state{};
                bool refresh = false;
                if (!blik_finish_edit(session, changes, resume, rows.data(), rows.size(), &state, &refresh))
                    error = QString::fromUtf8(pereliv_error());
                if (refresh) reload(state, rows, true);
                QMetaObject::invokeMethod(this, [this, guard, error, refresh, success] {
                    setAcceptDrops(true);
                    library.setEnabled(true);
                    if (guard && !refresh && !error.isEmpty()) return guard->failed(error);
                    if (guard) guard->accept();
                    if (!error.isEmpty()) showMessage(error);
                    else if (!success.isEmpty()) showMessage(success);
                });
            });
        });
    }

    void renameFiles() {
        if (!acceptDrops()) return showMessage(uiText("Дождись обновления библиотеки"));
        batch.setEnabled(false);
        transfers.start([this, version = gridVersion] {
            size_t len = 0;
            QString error;
            std::shared_ptr<BlikPlan> plan;
            QMetaObject::invokeMethod(&worker, [&] {
                plan.reset(blik_rename_plan(session, &len), blik_free_plan);
                if (!plan) error = QString::fromUtf8(pereliv_error());
            }, Qt::BlockingQueuedConnection);
            QByteArray flags(len, char(0));
            if (plan && len && !blik_check_plan(plan.get(), flags.data(), len))
                error = QString::fromUtf8(pereliv_error());
            QMetaObject::invokeMethod(this, [this, version, plan, flags, error]() mutable {
                batch.setEnabled(true);
                if (!error.isEmpty()) return showMessage(error);
                if (version != gridVersion || !acceptDrops()) return showMessage(uiText("Библиотека изменилась. Открой список заново"));
                if (flags.isEmpty()) return showMessage(uiText("Нет файлов для переименования"));
                Sheet dialog(this);
                dialog.setWindowTitle(uiText("Назвать файлы по тегам"));
                dialog.resize(qMin(600,width()-24),qMin(height()-32,136+48*qMin(10,int(flags.size()))));
                QVBoxLayout layout(&dialog);
                layout.setContentsMargins(6,0,6,8);
                layout.setSpacing(8);
                QLabel note(uiText("Новое имя сверху, текущее под ним. Нажми на строку, чтобы пропустить файл."));
                note.setStyleSheet("padding:0 8px;font-size:12px;color:"+muted.name());
                note.setWordWrap(true);
                layout.addWidget(&note);
                FileNames names(plan.get(), std::move(flags));
                for (int id : tiles.cache.keys()) {
                    auto *tile=tiles.cache.object(id);
                    if (!tile->icon.isNull()) names.covers.insert(tile->path,tile->icon);
                }
                SmoothView<QListView> list;
                list.smooth=motion;
                list.setSelectionMode(QAbstractItemView::NoSelection);
                new EditRows(list,themePalette,true);
                list.setModel(&names);
                layout.addWidget(&list);
                QDialogButtonBox buttons;
                auto *apply = buttons.addButton(uiText("Переименовать"), QDialogButtonBox::AcceptRole);
                buttons.addButton(uiText("Отмена"), QDialogButtonBox::RejectRole)->setDefault(true);
                layout.addWidget(&buttons);
                auto update = [&] {
                    apply->setText(QString(uiText("Переименовать · %1")).arg(names.count));
                    apply->setEnabled(names.count > 0);
                };
                update();
                connect(&names, &QAbstractItemModel::dataChanged, &buttons, update);
                connect(&buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
                connect(&buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
                if (!dialog.confirmed()) return;
                if (version != gridVersion || !acceptDrops()) return showMessage(uiText("Библиотека изменилась. Открой список заново"));
                list.setModel(nullptr); // Дальше снимок принадлежит только фоновой операции.
                writeFiles(nullptr, [plan, selected = names.selected] {
                    return blik_rename(plan.get(), viewOf(selected));
                }, QString(uiText("Переименовано: %1")).arg(names.count));
            });
        });
    }

    void editTrack(qint64 row, const QString &path, int version) {
        const auto *tile = tiles.cache.object(row);
        const auto icon = tile ? tile->icon : QIcon{};
        QMetaObject::invokeMethod(&worker, [this, row, path, version, icon, id = ++searchId] {
            delete catalog.data();
            BlikTrack track{};
            if (version != libraryVersion || !blik_track(session, row, &track) || textOf(track.path) != path) return;
            auto snapshot = takeString(blik_editor(session, row));
            if (snapshot.isEmpty()) {
                QMetaObject::invokeMethod(this, [this, error = QString::fromUtf8(pereliv_error())] { showMessage(error); });
                return;
            }
            BlikNetwork net{};
            const bool online = blik_network(session, &net) && net.online;
            auto image = icon.isNull() && track.cover ? thumbnail(row, side) : QImage{};
            auto *requests = online ? new Catalog(session, &worker) : nullptr;
            QMetaObject::invokeMethod(this, [this, id, version, snapshot, icon, image, requests, apple = net.apple, seconds=track.seconds] {
                if (version != gridVersion || id != searchId || !acceptDrops()) {
                    if (requests) requests->deleteLater();
                    return;
                }
                auto *dialog = new TrackEditor(this, themePalette, requests, transfers, snapshot,
                    image.isNull() ? icon : QIcon(QPixmap::fromImage(image)), apple, tips.isChecked(), motion, seconds,
                    theme["blur"].toBool() ? theme["veil"].toDouble(1) : 1,accentStyle());
                dialog->save = [this, dialog, snapshot](QByteArray values) {
                    writeFiles(dialog, [snapshot, values, jpeg = dialog->jpeg] {
                        return blik_write_track(viewOf(snapshot), viewOf(values), jpeg.isNull() ? BlikText{} : viewOf(jpeg));
                    });
                };
                present(dialog);
            });
        });
    }

    void syncGrid() {
        if (!query.text().trimmed().isEmpty()) return;
        const int list = adding ? -1 : source.currentIndex()-1;
        if (tiles.playlist!=list || (list<0 ? tiles.filtered : tiles.matches!=order.ids)) {
            const int pos = tiles.playlist==list ? grid.verticalScrollBar()->value() : 0;
            tiles.filter(list>=0, list>=0 ? order.ids : QList<int>{}, list);
            grid.setCurrentIndex(tiles.locate(current));
            grid.verticalScrollBar()->setValue(pos);
        }
        showHeading();
    }

    void setSearch(bool on) {
        if (on && mini) return;
        if (on && drawer) {
            sidebar.click();
            if (drawer) return;
        }
        searchReveal.show(on,motion && header.isVisible() && !prefs);
        searchButton.light(on);
        icon(searchButton,"search",on ? fg : muted);
        if (on) {
            if (expanded) { expanded=false; layoutViews(); }
            query.setFocus();
            query.selectAll();
        } else {
            query.clear();
            setFocus();
        }
    }

    void searchLibrary() {
        QMetaObject::invokeMethod(&worker, [this, value = query.text().toUtf8(), request = queryId, version = gridVersion] {
            if (!session || version != libraryVersion) return;
            QList<int> matches;
            const bool ok = blik_search(session, viewOf(value), &matches, [](void *out, const int *ids, size_t count) {
                if (count) *static_cast<QList<int> *>(out) = QList<int>(ids, ids+count);
            });
            QMetaObject::invokeMethod(this, [this, request, matches, error = ok ? QString{} : QString::fromUtf8(pereliv_error())] {
                if (request != queryId) return;
                if (!error.isEmpty()) { browsePosition.reset(); return showMessage(error); }
                tiles.filter(true, matches);
                if (browsePosition) {
                    if (!adding) loadOrder(false);
                    restoreBrowsePosition();
                    showHeading();
                    return;
                }
                if (!adding) {
                    loadOrder(false);
                    rows.setCurrentIndex(order.index(order.position(current)));
                    rows.scrollToTop();
                }
                grid.setCurrentIndex(tiles.locate(current));
                grid.scrollToTop();
                showHeading();
            });
        });
    }

    void setAdding(bool on) {
        if (adding == on) return;
        adding = on;
        finishAdd.setVisible(on);
        if (on) {
            view.setChecked(false);
            if (drawer) sidebar.click();
            layoutViews();
            setSearch(true);
            showMessage(uiText("Выбери треки в библиотеке"));
        } else { setSearch(false); layoutViews(); }
    }

    void transferCollection(bool importing, bool m3u = false, QString playlist = {}) {
        if (!acceptDrops()) return showMessage(uiText("Дождись обновления библиотеки"));
        QFileDialog dialog(this, m3u ? (importing ? uiText("Импортировать плейлист") : uiText("Экспортировать плейлист"))
                                     : (importing ? uiText("Импортировать коллекцию") : uiText("Экспортировать коллекцию")),
                           QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation),
                           m3u ? uiText("Плейлисты (*.m3u8 *.m3u *.M3U8 *.M3U)") : uiText("Коллекция (*.pereliv)"));
        dialog.setDefaultSuffix(m3u ? "m3u8" : "pereliv");
        dialog.setLabelText(QFileDialog::LookIn,uiText("Папка"));
        dialog.setLabelText(QFileDialog::FileName,uiText("Имя файла"));
        dialog.setLabelText(QFileDialog::FileType,uiText("Тип файла"));
        dialog.setLabelText(QFileDialog::Accept,importing ? uiText("Открыть") : uiText("Сохранить"));
        dialog.setLabelText(QFileDialog::Reject,uiText("Отмена"));
        if (importing) dialog.setFileMode(QFileDialog::ExistingFile);
        else {
            dialog.setAcceptMode(QFileDialog::AcceptSave);
            auto filename = playlist==QStringLiteral("Избранное") ? QString(uiText("Избранное")) : playlist;
            filename.replace('/', '_').replace(QChar(92), '_');
            dialog.selectFile(m3u ? filename + ".m3u8" : uiText("Перелив — коллекция.pereliv"));
        }
        if (!dialog.exec()) return;
        const auto path = dialog.selectedFiles().first();
        if (m3u && !path.endsWith(".m3u", Qt::CaseInsensitive) && !path.endsWith(".m3u8", Qt::CaseInsensitive))
            return showMessage(uiText("Выбери файл M3U или M3U8"));
        if (!m3u && !path.endsWith(".pereliv", Qt::CaseInsensitive)) return showMessage(uiText("Выбери файл с расширением .pereliv"));
        if (!acceptDrops()) return showMessage(uiText("Дождись обновления библиотеки"));
        setAcceptDrops(false);
        library.setEnabled(false);
        auto done = [this](const QString &message) {
            QMetaObject::invokeMethod(this, [this, message] {
                setAcceptDrops(true);
                library.setEnabled(true);
                showMessage(message);
            });
        };
        // Выбранный каталог может быть на сетевом диске. Чтение и запись вне потока команд.
        transfers.start([this, importing, path, done, m3u, playlist, rows = importing && !m3u ? cachedRows() : QList<BlikCachedRow>{}] {
            constexpr int limit = 64 << 20;
            if (!importing) {
                size_t len = 0;
                uint8_t *data = nullptr;
                QString error;
                QMetaObject::invokeMethod(&worker, [&] {
                    data = blik_export_collection(session, &len, viewOf(playlist.toUtf8()), viewOf(path.toUtf8()));
                    if (!data) error = QString::fromUtf8(pereliv_error());
                }, Qt::BlockingQueuedConnection);
                if (!data) return done(error);
                QSaveFile file(path);
                if (QFileInfo(path).isSymLink()) error = uiText("Выбери файл вместо символической ссылки");
                else if (len > limit) error = uiText("Файл больше 64 МиБ");
                else if (!file.open(QIODevice::WriteOnly)
                         || file.write(reinterpret_cast<const char *>(data), len) != qint64(len) || !file.commit())
                    error = uiText("Не удалось записать файл. ") + file.errorString();
                pereliv_free_bytes(data, len);
                return done(error.isEmpty() ? QString(m3u ? uiText("Плейлист сохранён") : uiText("Коллекция сохранена")) : error);
            }
            QFile file(path);
            if (!QFileInfo(path).isFile()) return done(uiText("Выбери обычный файл"));
            if (file.size() > limit) return done(uiText("Файл больше 64 МиБ"));
            if (!file.open(QIODevice::ReadOnly)) return done(file.errorString());
            auto bytes = file.read(limit + 1);
            if (file.error() != QFileDevice::NoError) return done(file.errorString());
            if (bytes.size() > limit) return done(uiText("Файл больше 64 МиБ"));
            QMetaObject::invokeMethod(&worker, [this, bytes, rows = rows, done, m3u, path]() mutable {
                bool refresh = false;
                const auto message = takeString(blik_import_collection(session, viewOf(bytes), m3u ? viewOf(path.toUtf8()) : BlikText{}, rows.data(), rows.size(), &refresh));
                if (!m3u) requestLook(); // Темы могли сохраниться даже при ошибке списков.
                if (message.isEmpty()) return done(QString::fromUtf8(pereliv_error()));
                refreshLists = true;
                BlikState state{};
                const bool ok = blik_apply(session, BLIK_POLL, 0, &state);
                const auto error = ok ? QString{} : QString::fromUtf8(pereliv_error());
                if (refresh) reload(state, rows);
                else {
                    publish(state, BLIK_POLL, ok);
                    QMetaObject::invokeMethod(this, [this] { if (source.currentIndex() > 0) loadOrder(false); });
                }
                done(ok ? QString::fromUtf8(message) : error);
            });
        });
    }

    void changeList(QByteArray op, int list, int row = -1, QString value = {}, QByteArray jpeg = {}) {
        if (!acceptDrops()) return;
        QMetaObject::invokeMethod(&worker, [this, op, list, row, text = value.toUtf8(), jpeg,
                                          version = gridVersion, offset = grid.verticalScrollBar()->value(),
                                          kept = op == "move" || (op == "clear" && (list & 4)) || (op == "sort" && list < 0) ? cachedRows() : QList<BlikCachedRow>{}]() mutable {
            if (version != libraryVersion) return;
            bool refresh = false;
            if (!blik_collection(session, viewOf(op), list, row, viewOf(text), viewOf(jpeg), kept.data(), kept.size(), &refresh)) {
                QMetaObject::invokeMethod(this, [this, error = QString::fromUtf8(pereliv_error())] { showMessage(error); });
                return;
            }
            refreshLists = op != "add" && op != "remove" && op != "cover";
            if (refresh) {
                BlikState state{};
                const bool ok = blik_apply(session, BLIK_POLL, 0, &state);
                const auto error = ok ? QString{} : QString::fromUtf8(pereliv_error());
                reload(state, kept, op=="move");
                if (!ok) QMetaObject::invokeMethod(this, [this, error] { showMessage(error); });
            } else apply(BLIK_POLL);
            QMetaObject::invokeMethod(this, [this, list, op, offset, row] {
                if (drawer) drawer->changed(op=="new_with_track" ? "new" : op,list);
                if (op == "clear") {
                    if (list & 24) { source.setCurrentIndex(0); loadOrder(true); }
                    if (list & 1) clearThumbnails(); else showMessage(uiText("Данные очищены"));
                    return;
                }
                if (op == "sort" && list < 0) grid.scrollToTop();
                if (op == "move") grid.verticalScrollBar()->setValue(offset);
                if ((op == "new" || op == "save") && !drawer) source.setCurrentIndex(source.count()-1);
                else if (op == "delete") { source.setCurrentIndex(0); loadOrder(true); }
                else if (list >= 0 && op != "move" && source.currentIndex() == list+1) loadOrder(false);
                if ((op == "add" || op == "remove") && list == 0) {
                    if (row >= 0 && row < favorites.size()) favorites.setBit(row,op == "add");
                    updateLike();
                    rows.viewport()->update();
                    grid.viewport()->update();
                }
                if (op == "add") showMessage(list ? uiText("В плейлисте") : uiText("В избранном"));
                if (op == "remove") showMessage(uiText("Трек убран из списка"));
            });
        });
    }

    void sortMenu(QMenu *menu, int list) {
        const auto by = list < 0 ? gridSort : listSort;
        const bool down = list < 0 ? gridDown : listDown;
        auto item = [&](QString key, QString name) {
            auto *action = menu->addAction(name, this, [this, list, key, by, down] {
                changeList("sort", list, key == by && !down, key);
            });
            action->setCheckable(true);
            action->setChecked(key == by);
        };
        item("title", uiText("Название"));
        item("artist", uiText("Исполнитель"));
        item("album", uiText("Альбом"));
        item("added", uiText("Дата добавления"));
        item("own", uiText("Свой порядок"));
        menu->addSeparator();
        menu->addAction(uiText("В обратном порядке"), this, [this, list, down, by] {
            changeList("sort", list, !down, by);
        })->setCheckable(true);
        menu->actions().last()->setChecked(down);
    }

    std::optional<QString> textPrompt(QString title,QString hint,QString value,QString accept,bool allowEmpty=false,bool secret=false) {
        Sheet dialog(this);
        dialog.setWindowTitle(title);
        QVBoxLayout layout(&dialog);
        QLineEdit name(value);
        if (secret) name.setEchoMode(QLineEdit::Password);
        name.setPlaceholderText(hint);
        name.setAccessibleName(hint);
        layout.addWidget(&name);
        QDialogButtonBox buttons;
        buttons.addButton(uiText("Отмена"),QDialogButtonBox::RejectRole);
        auto *submit=buttons.addButton(accept,QDialogButtonBox::AcceptRole);
        submit->setDefault(true);
        submit->setEnabled(allowEmpty || !name.text().trimmed().isEmpty());
        layout.addWidget(&buttons);
        if (!allowEmpty) connect(&name,&QLineEdit::textChanged,submit,[submit](const QString &text){submit->setEnabled(!text.trimmed().isEmpty());});
        connect(&buttons,&QDialogButtonBox::accepted,&dialog,&QDialog::accept);
        connect(&buttons,&QDialogButtonBox::rejected,&dialog,&QDialog::reject);
        name.setFocus();
        if (!dialog.confirmed()) return std::nullopt;
        return name.text().trimmed();
    }
    void newPlaylist(QByteArray op="new",int list=-1,int track=-1) {
        const int version=gridVersion;
        const bool rename=op=="rename";
        const auto value=textPrompt(rename ? uiText("Переименовать плейлист") : uiText("Новый плейлист"),uiText("Имя плейлиста"),
                                    rename ? source.itemText(list+1) : QString{},rename ? uiText("Сохранить") : uiText("Создать"));
        if (value && version==gridVersion) changeList(op,list,track,*value);
    }
    void deletePlaylist(int list) {
        const auto name=source.itemText(list+1);
        if (list<=0 || name.isEmpty()) return;
        if (confirmRemoval(uiText("Удалить плейлист?"),QString(uiText("«%1» исчезнет из плейлистов. Файлы останутся в библиотеке.")).arg(name),
                uiText("Удалить")) && source.itemText(list+1)==name)
            changeList("delete",list);
    }
    void listMenu(int list,QWidget *button) {
        auto *menu = new Choices(this,*this);
        menu->setAttribute(Qt::WA_DeleteOnClose);
        const auto name = source.itemText(list+1);
        menu->addAction(uiText("Новый плейлист…"), this, [this] { newPlaylist(); });
        menu->addAction(uiText("Сохранить очередь как плейлист…"), this, [this] { newPlaylist("save"); });
        menu->addAction(uiText("Импорт M3U / M3U8…"), this, [this] { transferCollection(true, true); });
        if (list >= 0) menu->addAction(uiText("Экспорт M3U / M3U8…"), this, [this, name, list] {
            transferCollection(false, true, list == 0 ? QStringLiteral("Избранное") : name);
        });
        if (list >= 0) {
            menu->addAction(uiText("Добавить треки…"), this, [this,list] { source.setCurrentIndex(list+1); setAdding(true); });
            auto *sort=new Choices(menu,*this);
            sort->setTitle(uiText("Порядок"));
            menu->addMenu(sort);
            sortMenu(sort,list);
        }
        if (list > 0) {
            menu->addAction(uiText("Переименовать…"), this, [this,list] { newPlaylist("rename",list); });
            menu->addAction(uiText("Выбрать обложку…"), this, [this, list, name] {
                const auto file = QFileDialog::getOpenFileName(this, uiText("Выбрать обложку"), {}, uiText("Обложки (*.jpg *.jpeg *.png *.webp)"));
                if (file.isEmpty()) return;
                transfers.start([this, list, name, file] {
                    readPicture(file, {}, [this, list, name](QByteArray jpeg, QString error) {
                        QMetaObject::invokeMethod(this, [this, list, name, jpeg, error] {
                            if (!error.isEmpty()) return showMessage(error);
                            if (source.itemText(list+1) == name) changeList("cover", list, -1, {}, jpeg);
                        });
                    });
                });
            });
            menu->addAction(uiText("Вернуть коллаж"), this, [this, list] { changeList("cover", list); });
            menu->addAction(uiText("Удалить плейлист…"),this,[this,list]{ deletePlaylist(list); })->setObjectName("danger");
        }
        menu->below(button);
    }

    void removeFile(qint64 row, const QString &path, int version) {
        QMetaObject::invokeMethod(&worker, [this, row, path, version] {
            BlikTrack track{};
            if (version != libraryVersion || !blik_track(session, row, &track) || textOf(track.path) != path) return;
            auto snapshot = takeString(blik_file_stamp(session, row));
            QMetaObject::invokeMethod(this, [this, snapshot, path, version,
                    error = snapshot.isEmpty() ? QString::fromUtf8(pereliv_error()) : QString{}] {
                if (!error.isEmpty()) return showMessage(error);
                if (version != gridVersion || !acceptDrops()) return;
                const bool permanent = eraseNow;
                if (!confirmRemoval(permanent ? uiText("Удалить файл навсегда?") : uiText("Переместить файл в корзину?"),
                        path,permanent ? uiText("Удалить навсегда") : uiText("В корзину")) ||
                        version != gridVersion || !acceptDrops()) return;
                writeFiles(nullptr, [snapshot, permanent] { return blik_remove_file(viewOf(snapshot), permanent); },
                           permanent ? uiText("Файл удалён") : uiText("Файл в корзине"));
            });
        });
    }

    void choosePlaylists(int row,const QString &track) {
        Sheet dialog(this);
        dialog.setWindowTitle(uiText("В плейлист"));
        dialog.customHeader();
        dialog.setFixedWidth(qMin(380,width()-24));
        QVBoxLayout layout(&dialog);
        layout.setContentsMargins(17,17,17,13);
        layout.setSpacing(8);
        auto *header=new QHBoxLayout;
        auto *cover=new CoverButton;
        cover->setFixedSize(44,44);
        cover->setFocusPolicy(Qt::NoFocus);
        cover->setAttribute(Qt::WA_TransparentForMouseEvents);
        auto *tile=tiles.cache.object(row);
        const auto name=tile ? tile->text.section('\n',0,0) : track;
        cover->setTitle(name);
        if (tile) cover->setIcon(tile->icon);
        else if (row==current) cover->setIcon(small.icon());
        header->setSpacing(12);
        header->addWidget(cover);
        auto *text=new QVBoxLayout;
        text->setSpacing(2);
        auto *group=new QLabel(uiText("В ПЛЕЙЛИСТ"));
        group->setStyleSheet("font-size:12px;font-weight:600;letter-spacing:1px;color:"+muted.name());
        text->addWidget(group);
        auto *label=new QLabel;
        label->setTextFormat(Qt::PlainText);
        label->setStyleSheet("font-size:14px;font-weight:600");
        label->ensurePolished();
        label->setText(label->fontMetrics().elidedText(name,Qt::ElideRight,dialog.width()-96));
        text->addWidget(label);
        header->addLayout(text,1);
        layout.addLayout(header);
        SmoothView<QListWidget> lists;
        lists.smooth=motion;
        lists.setMouseTracking(true);
        lists.setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
        lists.setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        lists.setFrameShape(QFrame::NoFrame);
        lists.setStyleSheet("QListWidget {background:transparent;border:none}");
        lists.setUniformItemSizes(true);
        lists.addItem(uiText("Новый плейлист"));
        lists.item(0)->setIcon(playlistPlus());
        for (int i=2;i<source.count();++i) lists.addItem(source.itemText(i));
        lists.setFixedHeight(qMin(64*lists.count(),qMax(64,height()-190)));
        layout.addWidget(&lists);
        QPushButton done(uiText("Готово"));
        done.setStyleSheet("padding:0");
        done.setFixedSize(76,24);
        done.setDefault(true);
        layout.addWidget(&done,0,Qt::AlignRight);
        connect(&done,&QPushButton::clicked,&dialog,&QDialog::accept);
        const int version=gridVersion;
        auto load=[this,&lists,row,version](int list) {
            auto *item=lists.item(list);
            if (!list || item->data(Qt::UserRole).isValid()) return;
            item->setData(Qt::UserRole,-1);
            QMetaObject::invokeMethod(&worker,[this,guard=QPointer<QListWidget>(&lists),list,row,version]{
                if (version!=libraryVersion) return;
                size_t count=0;
                const auto *ids=blik_order(session,list,&count);
                const bool on=count && std::find(ids,ids+count,size_t(row))!=ids+count;
                const auto image=listImage(list,ids,count);
                const auto name=textOf(blik_list_name(session,list));
                QMetaObject::invokeMethod(this,[guard,list,name,image,on,count]{
                    if (!guard) return;
                    auto *item=guard->item(list);
                    if (!item || name!=item->text().section('\n',0,0)) return;
                    item->setText(name+"\n"+trackCount(count));
                    item->setIcon(QIcon(QPixmap::fromImage(image)));
                    item->setData(Qt::UserRole,int(on));
                });
            });
        };
        struct Rows final : QStyledItemDelegate {
            Window &w;
            std::function<void(int)> load;
            explicit Rows(Window &owner):w(owner){}
            QSize sizeHint(const QStyleOptionViewItem &,const QModelIndex &) const override { return {100,64}; }
            void paint(QPainter *p,const QStyleOptionViewItem &opt,const QModelIndex &idx) const override {
                load(idx.row());
                p->save();
                p->setRenderHint(QPainter::Antialiasing);
                p->setPen(Qt::NoPen);
                if (opt.state & (QStyle::State_MouseOver|QStyle::State_HasFocus)) {
                    auto shade=w.fg;
                    shade.setAlpha(ui::hover);
                    p->setBrush(shade);
                    p->drawRoundedRect(opt.rect,8,8);
                }
                w.playlistRow(*p,opt.rect,idx.data().toString(),idx.data(Qt::DecorationRole).value<QIcon>(),
                              idx.row(),idx.data(Qt::UserRole).toInt()>0);
                p->restore();
            }
        } painter(*this);
        painter.load=load;
        lists.setItemDelegate(&painter);
        bool create=false;
        auto choose=[&](QListWidgetItem *item) {
            if (version!=gridVersion || !acceptDrops()) { dialog.reject(); return; }
            const int list=lists.row(item);
            if (!list) { create=true; dialog.accept(); return; }
            const int on=item->data(Qt::UserRole).toInt();
            if (on<0 || !item->data(Qt::UserRole).isValid() ||
                item->text().section('\n',0,0)!=source.itemText(list+1)) return;
            changeList(on ? "remove" : "add",list,row);
            item->setData(Qt::UserRole,QVariant{});
            load(list);
        };
        connect(&lists,&QListWidget::itemClicked,&dialog,choose);
        for (auto key : {Qt::Key_Space,Qt::Key_Return,Qt::Key_Enter}) {
            auto *shortcut=new QShortcut(QKeySequence(key),&lists);
            shortcut->setContext(Qt::WidgetShortcut);
            connect(shortcut,&QShortcut::activated,&dialog,[&]{ if (auto *item=lists.currentItem()) choose(item); });
        }
        done.setFocus();
        dialog.confirmed();
        if (create && version==gridVersion) newPlaylist("new_with_track",-1,row);
    }

    class TrackMenu final : public Choices {
        QAction *queue=nullptr;
        QList<QAction *> commands;
        QVariantAnimation reveal;
        bool expanded=false;
        void showCommands(bool on) {
            for (auto *action:commands) action->setVisible(on && !action->property("pending").toBool());
            resize(sizeHint());
        }
        void expand(bool on) {
            if (expanded==on) return;
            expanded=on;
            reveal.stop();
            if (!w.motion) { showCommands(on); update(); return; }
            if (on) showCommands(true);
            reveal.setStartValue(reveal.currentValue().toDouble());
            reveal.setEndValue(on ? 1. : 0.);
            reveal.start();
        }
        void mouseReleaseEvent(QMouseEvent *e) override {
            auto *hit=actionAt(e->pos());
            if (queue && hit==queue && e->button()==Qt::LeftButton) {
                expand(!expanded);
                return;
            }
            // Продолжающий двигаться пункт под курсором не должен выполнить чужую команду.
            if (reveal.state()==QAbstractAnimation::Running && hit && e->pos().y()>actionGeometry(queue).bottom()) return;
            QMenu::mouseReleaseEvent(e);
        }
        void keyPressEvent(QKeyEvent *e) override {
            const int key=e->key();
            if (key==Qt::Key_Home || key==Qt::Key_End) {
                auto entries=actions();
                if (key==Qt::Key_End) std::reverse(entries.begin(),entries.end());
                for (auto *action:entries) if (action->isVisible() && action->isEnabled() && !action->isSeparator()) {
                    setActiveAction(action);
                    break;
                }
                return;
            }
            if (queue && activeAction()==queue && (key==Qt::Key_Return || key==Qt::Key_Enter ||
                key==Qt::Key_Space || key==Qt::Key_Right)) {
                if (!e->isAutoRepeat()) expand(key==Qt::Key_Right || !expanded);
                return;
            }
            if (expanded && key==Qt::Key_Left) {
                setActiveAction(queue);
                expand(false);
                return;
            }
            QMenu::keyPressEvent(e);
        }
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            int hidden=0,total=0;
            if (reveal.state()==QAbstractAnimation::Running) {
                for (auto *action:commands) if (action->isVisible()) total+=actionGeometry(action).height();
                hidden=qRound(total*(1-reveal.currentValue().toDouble()));
            }
            surface(p,hidden);
            for (auto *a : actions()) {
                if (!a->isVisible() || qobject_cast<QWidgetAction *>(a)) continue;
                auto r=actionGeometry(a);
                if (r.isEmpty()) continue;
                const bool child=commands.contains(a);
                if (child) r.adjust(14,0,0,0);
                if (hidden && r.top()>actionGeometry(queue).bottom()) {
                    if (child) {
                        const int cut=actionGeometry(commands.first()).top()+total-hidden;
                        p.setClipRect(0,0,width(),cut);
                    } else r.translate(0,-hidden);
                }
                const auto color=row(p,a,r);
                if (a->isSeparator()) continue;
                const auto y=r.center().y();
                if (!a->icon().isNull()) p.drawPixmap(r.x()+12,y-9,a->icon().pixmap({18,18},devicePixelRatioF()));
                caption(p,r.adjusted(42,0,a==queue ? -31 : -10,0),a->text(),color,14);
                if (a==queue) {
                    p.save();
                    p.translate(r.right()-16,y);
                    p.rotate(90+180*(w.motion ? reveal.currentValue().toDouble() : double(expanded)));
                    p.drawPixmap(-7,-7,glyph("chevron",w.muted,14,devicePixelRatioF()));
                    p.restore();
                }
                if (child && hidden) p.setClipping(false);
            }
        }
    public:
        void openAt(QPoint pos) {
            // Wayland может оставить уже открытое меню на месте при изменении высоты.
            for (auto *action:commands) action->setVisible(true);
            const auto bounds=QRect(w.mapToGlobal(QPoint()),w.size()).adjusted(8,8,-8,-8);
            const int room=qMin(bounds.height(),w.screen()->availableGeometry().height()-16);
            auto full=sizeHint();
            // На низком экране Qt переносит хвост во второй столбец. Уменьшаем только поля строк.
            if (columnCount()>1 || full.height()>room) {
                int height=8, items=0;
                for (auto *a : actions()) {
                    height+=actionGeometry(a).height();
                    if (!a->isSeparator() && !qobject_cast<QWidgetAction *>(a)) ++items;
                }
                if (items && height>room) {
                    const int pad=qMax(1,9-qCeil((height-room)/(2.*items)));
                    setStyleSheet(styleSheet()+QString("QMenu::item {padding:%1px 26px %1px 12px}").arg(pad));
                    full=sizeHint();
                }
            }
            for (auto *action:commands) action->setVisible(false);
            setMinimumWidth(full.width());
            pos.setY(qMax(bounds.top(),qMin(pos.y(),bounds.bottom()+1-full.height())));
            pos.setX(qMax(bounds.left(),qMin(pos.x(),bounds.right()+1-full.width())));
            popup(pos);
        }
        void queueSection(const QIcon &icon) { queue=addAction(icon,uiText("Очередь")); }
        void child(QAction *action) {
            commands.append(action);
            action->setVisible(false);
        }
        void available(QAction *action) {
            action->setProperty("pending",false);
            if (expanded) showCommands(true);
        }
        TrackMenu(Window &window,QWidget *owner):Choices(owner,window) {
            reveal.setDuration(110);
            reveal.setEasingCurve(pageCurve());
            connect(&reveal,&QVariantAnimation::valueChanged,this,[this]{update();});
            connect(&reveal,&QVariantAnimation::finished,this,[this]{ if (!expanded) showCommands(false); });
        }
    };

    void fileMenu(QWidget &owner, QPoint at, const QString &path, qint64 row) {
        if (path.isEmpty()) return;
        auto *menu = new TrackMenu(*this,&owner);
        menu->setAttribute(Qt::WA_DeleteOnClose);
        menu->setMinimumWidth(250);
        auto mark=[this](const char *name) { return QIcon(glyph(name,muted,18,devicePixelRatioF())); };
        const auto *tile=tiles.cache.object(row);
        const auto caption=tile ? QString(tile->text).replace('\n'," — ") : title.first;
        auto *label=new QLabel;
        label->setTextFormat(Qt::PlainText);
        label->setStyleSheet("font-size:12px;padding:10px 12px;color:"+muted.name());
        label->setText(label->fontMetrics().elidedText(caption,Qt::ElideRight,245));
        auto *head=new QWidgetAction(menu);
        head->setDefaultWidget(label);
        head->setEnabled(false);
        menu->addAction(head);
        const bool local=row>=0 && row<tiles.count;
        const int version=gridVersion;
        if (local) {
            menu->addAction(mark("edit"),uiText("Изменить трек…"),this,[this,row,path,version] {
                editTrack(row,path,version);
            })->setEnabled(acceptDrops());
            menu->addSeparator();
        }
        if (local && source.count()>1) {
            const bool on=liked(row);
            menu->addAction(mark(on ? "heart-full" : "heart"),on ? uiText("Убрать из избранного") : uiText("В избранное"),this,
                [this,row,version] { if (version==gridVersion) toggleLike(row); });
            menu->addAction(mark("playlist-add"),uiText("В плейлист…"),this,[this,row,caption,version] {
                if (version==gridVersion) choosePlaylists(row,caption);
            });
            if (((&owner==rows.viewport() && (!searchResults() || adding)) || (&owner==grid.viewport() && tiles.playlist>0)) && source.currentIndex()>1)
                menu->addAction(mark("minus-circle"),uiText("Убрать из плейлиста"),this,[this,row,list=source.currentIndex()-1,version] {
                    if (version==gridVersion) changeList("remove",list,row);
                });
        }
        if (local && row==current) {
            menu->addAction(mark("playlist"),uiText("Показать очередь"),this,[this] {
                if (drawer) drawer->showQueue();
                else sidebar.click();
            });
        }
        if (local && row!=current) {
            menu->queueSection(mark("playlist"));
            auto command=[this,menu,row,version,&mark](const char *icon,QString name,BlikAction action) {
                menu->child(menu->addAction(mark(icon),name,this,[this,row,version,action] {
                    if (gridVersion==version) send(action,row);
                }));
            };
            command("play-next",uiText("Играть следующим"),BLIK_PLAY_NEXT);
            command("play-last",uiText("В конец очереди"),BLIK_APPEND);
            command("minus-circle",uiText("Убрать из очереди"),BLIK_REMOVE);
            auto *remove=menu->actions().last();
            remove->setProperty("pending",true);
            QMetaObject::invokeMethod(&worker,[this,row,menu,guard=QPointer<QAction>(remove),version] {
                if (version!=libraryVersion || !session) return;
                size_t count=0;
                const auto *ids=blik_order(session,-1,&count);
                if (count && std::find(ids,ids+count,size_t(row))!=ids+count)
                    QMetaObject::invokeMethod(this,[menu,guard]{ if (guard) menu->available(guard); });
            });
        }
        if (showFolder) menu->addAction(mark("folder-open"),uiText("Показать в папке"), this, [this, path] {
            const QString service = "org.freedesktop.FileManager1";
            auto msg = QDBusMessage::createMethodCall(service, "/org/freedesktop/FileManager1", service, "ShowItems");
            msg << QStringList{QUrl::fromLocalFile(path).toString(QUrl::FullyEncoded)} << QString();
            auto *call = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(msg, 3000), this);
            connect(call, &QDBusPendingCallWatcher::finished, this, [this, path](auto *reply) {
                reply->deleteLater();
                if (!reply->isError()) return;
                const auto folder = QFileInfo(path).absolutePath();
                if (!QDesktopServices::openUrl(QUrl::fromLocalFile(folder)))
                    showMessage(uiText("Не удалось открыть папку ") + folder);
            });
        });
        if (showShops) menu->addAction(mark("store"),uiText("Где поддержать исполнителя"),this,[this,row,path,version] {
            findShop(row,path,version);
        });
        if (local) {
            menu->addSeparator();
            auto *remove=menu->addAction(QIcon(glyph("trash",ui::danger(darkMode),18,devicePixelRatioF())),
                uiText("Удалить файл…"),this,[this,row,path,version]{ removeFile(row,path,version); });
            remove->setObjectName("danger");
            remove->setEnabled(acceptDrops());
        }
        menu->openAt(owner.mapToGlobal(at));
    }

    static QStringList dropPaths(const QMimeData *data) {
        QStringList paths;
        for (const auto &url : data->urls()) {
            const auto path = localPath(url.toString(QUrl::FullyEncoded));
            if (!path.isEmpty() && !path.contains("/../") && !path.endsWith("/..")) paths.append(path);
        }
        return paths;
    }

    void dragMoveEvent(QDragMoveEvent *event) override {
        // Перемещение выполняем сами. Источник не должен удалять пропущенные файлы.
        if (!(event->possibleActions() & Qt::CopyAction)) return event->ignore();
        event->setDropAction(Qt::CopyAction);
        event->accept();
    }

    void dragEnterEvent(QDragEnterEvent *event) override {
        // Wayland может отдать список путей только при отпускании кнопки.
        if ((activeDialog && activeDialog->isVisible()) || !event->mimeData()->hasUrls()) return event->ignore();
        dragMoveEvent(event);
        if (!event->isAccepted()) return;
        heading.setEnabled(false);
        heading.setText(moveDropped.isChecked() ? uiText("Отпусти, чтобы переместить в папку музыки")
                                                : uiText("Отпусти, чтобы скопировать в папку музыки"));
    }

    void dragLeaveEvent(QDragLeaveEvent *) override {
        showHeading();
    }

    void dropEvent(QDropEvent *event) override {
        dragLeaveEvent(nullptr);
        if (activeDialog && activeDialog->isVisible()) return event->ignore();
        const auto paths = dropPaths(event->mimeData());
        if (paths.isEmpty() || !(event->possibleActions() & Qt::CopyAction)) return event->ignore();
        event->setDropAction(Qt::CopyAction);
        event->accept();
        setAcceptDrops(false);
        const bool moving = moveDropped.isChecked();
        showMessage(moving ? uiText("Перенос файлов…") : uiText("Копирование файлов…"));
        transfers.start([this, paths, moving, rows = cachedRows()] {
            FilePaths input(paths);
            auto *result = blik_drop_files(musicPath, input.files.constData(), input.files.size(), moving);
            if (!result) {
                QMetaObject::invokeMethod(this, [this, error = QString::fromUtf8(pereliv_error())] {
                    showMessage(error);
                    setAcceptDrops(true);
                });
                return;
            }
            QMetaObject::invokeMethod(&worker, [this, result, rows = rows]() mutable {
                BlikState state{};
                bool refresh = false;
                char *summary = blik_finish_drop(session, result, rows.data(), rows.size(), &state, &refresh);
                const auto message = QString::fromUtf8(summary ? summary : pereliv_error());
                if (summary) pereliv_free_string(summary);
                if (refresh) reload(state, rows);
                QMetaObject::invokeMethod(this, [this, message] {
                    showMessage(message);
                    setAcceptDrops(true);
                });
            });
        });
    }

    void displayTime(bool lost, bool force = false) {
        const int seconds = lost ? -2 : (clockMode == 0 ? seek.maximum()-seek.value() : seek.value()) / 1000;
        if (!force && displayedSecond == seconds) return;
        displayedSecond = seconds;
        time.setMinimumWidth(clockMode==2 ? 80 : 44);
        auto clock = [](int s) {
            return s < 3600 ? QString::asprintf("%d:%02d", s/60, s%60)
                            : QString::asprintf("%d:%02d:%02d", s/3600, s/60%60, s%60);
        };
        if (lost) time.setText(uiText("Нет выхода звука"));
        else if (clockMode == 0) time.setText("−" + clock(seconds));
        else if (clockMode == 1) time.setText(clock(seconds));
        else time.setText(clock(seconds) + " / " + clock(seek.maximum()/1000));
    }

    void display(BlikState state, const QString &name, bool hasTrack) {
        const bool queueChanged=current!=qint64(state.index) || revision!=state.revision || playingSource!=state.source;
        playingSource=state.source;
        if (drawer && queueChanged) drawer->queueChanged(current!=qint64(state.index),current<0 || revision!=state.revision);
        const bool updateNow = wide && queueChanged;
        if (current == -1) {
            if (tiles.count != int(state.count)) tiles.reset(state.count);
            showHeading();
            for (auto *button : {&back, &toggle, &next}) button->setEnabled(hasTrack);
            for (auto *button : QList<QToolButton *>{&view, &sidebar, &loop, &mix, &small}) button->setEnabled(hasTrack);
            seek.setEnabled(hasTrack);
            volume.setEnabled(hasTrack);
            if (!hasTrack) {
                browsePosition.reset();
                currentPath.clear();
                small.setTitle({});
                art.name.clear();
                title.clear();
                title.first.clear();
                title.second.clear();
                title.update();
                title.setToolTip({});
                time.clear();
                displayedSecond = -1;
                artKey = 0;
                artPath.clear();
                art.setImage({});
                small.setIcon({});
                seek.play(false,motion && !prefs);
                seek.setValue(0);
                playing = false;
                toggle.setText(uiText("Играть"));
                if (trayPlay) trayPlay->setText(toggle.text());
                transportIcons();
                return;
            }
        }
        const bool restoring=browsePosition.has_value();
        if (current<0 && (restoring || !panel.isHidden() || source.currentIndex()>0) &&
            (!restoring || query.text().trimmed().isEmpty())) loadOrder(!restoring);
        revision = state.revision;
        if (current != qint64(state.index)) {
            const auto prior = current;
            current = state.index;
            updateLike();
            const bool follow=!restoring && (prior<0 || (!prefs && !drawer && !adding && !searchReveal.open &&
                !QApplication::activePopupWidget() && !QApplication::activeModalWidget() &&
                !(activeDialog && activeDialog->isVisible())));
            if (follow && (prior<0 || grid.follows(tiles.locate(prior))))
                grid.setCurrentIndex(state.index < state.count ? tiles.locate(current) : QModelIndex{});
            if (follow && (prior<0 || rows.follows(order.index(order.position(prior))))) revealCurrent();
            if (prior>=0) {
                for (auto *list : {&grid,&rows}) if (list->isVisible()) {
                    auto rect = [&](int id) {
                        auto idx = list==&grid ? tiles.locate(id) : order.index(order.position(id));
                        return list->visualRect(idx).intersected(list->viewport()->rect());
                    };
                    if (motion) static_cast<TrackPainter *>(list->itemDelegate())->select(prior,rect(prior),rect(current));
                    else list->viewport()->update(QRegion(rect(prior))+rect(current));
                }
            }
            title.setText(name);
            title.setToolTip(name);
            if (auto *tile = tiles.cache.object(current)) small.setIcon(tile->icon);
            else {
                small.setIcon({});
                if (!mini) tiles.request(current);
            }
        }
        if (updateNow) loadNow();
        const int length = std::clamp<qint64>(state.duration, 0, INT_MAX);
        if (seek.maximum() != length) {
            seek.setRange(0, length);
            displayedSecond = -1;
        }
        if (state.playing != playing) {
            playing = state.playing;
            seek.play(playing && motion && !prefs,motion && !prefs);
            toggle.setText(playing ? uiText("Пауза") : uiText("Играть"));
            if (trayPlay) trayPlay->setText(toggle.text());
            transportIcons();
        }
        if (repeat != state.repeat || loop.isChecked() != (state.repeat != 0)) {
            repeat = state.repeat;
            loop.setText(repeat == 2 ? "↻1" : "↻");
            loop.setChecked(repeat != 0);
            transportIcons();
            loop.setToolTip(repeat == 2 ? uiText("Повтор трека") : repeat ? uiText("Повтор очереди") : uiText("Повтор выключен"));
            loop.setAccessibleName(loop.toolTip());
        }
        mix.setChecked(state.shuffled);
        mix.light(state.shuffled);
        loop.light(repeat!=0);
        if (!seek.isSliderDown()) {
            const bool nextFrame = seek.position(qMin<qint64>(INT_MAX, state.position),state.level);
            if (!nextFrame || state.lost || displayedSecond<0) displayTime(state.lost);
        }
    }

    // Справка и обработка используют одну таблицу. Коды XKB сохраняют сочетания в другой раскладке.
    struct Key {
        int key;
        bool ctrl;
        quint32 scan;
        const char *label, *description;
        void (*run)(Window &);
    };
    static const auto &shortcuts() {
        static const Key bindings[] = {
            {Qt::Key_Space,false,0,uiText("Пробел"),uiText("Воспроизведение или пауза"),[](Window &w){ w.toggle.click(); }},
            {Qt::Key_Left,false,0,"←",uiText("Назад на %1 с"),[](Window &w){ w.send(BLIK_NUDGE,-w.seek.singleStep()); }},
            {Qt::Key_Right,false,0,"→",uiText("Вперёд на %1 с"),[](Window &w){ w.send(BLIK_NUDGE,w.seek.singleStep()); }},
            {Qt::Key_Up,false,0,"↑",uiText("Громче"),[](Window &w){ w.adjustVolume(5); }},
            {Qt::Key_Down,false,0,"↓",uiText("Тише"),[](Window &w){ w.adjustVolume(-5); }},
            {Qt::Key_Left,true,0,"Ctrl + ←",uiText("Предыдущий трек"),[](Window &w){ w.back.click(); }},
            {Qt::Key_Right,true,0,"Ctrl + →",uiText("Следующий трек"),[](Window &w){ w.next.click(); }},
            {Qt::Key_M,false,58,"M",uiText("Выключить или вернуть звук"),[](Window &w){ w.adjustVolume(0); }},
            {Qt::Key_S,false,39,"S",uiText("Случайный порядок"),[](Window &w){ w.mix.click(); }},
            {Qt::Key_R,false,27,"R",uiText("Сменить режим повтора"),[](Window &w){ w.loop.click(); }},
            {Qt::Key_Q,false,24,"Q",uiText("Очередь, избранное и плейлисты"),[](Window &w){
                w.sidebar.click();
            }},
            {Qt::Key_F,true,41,uiText("Ctrl + F или /"),uiText("Поиск по библиотеке"),[](Window &w){
                w.setSearch(true);
            }},
        };
        return bindings;
    }

    void adjustVolume(int delta) {
        if (volume.isSliderDown()) return;
        const int value = volume.value();
        if (!delta && value) beforeMute = value;
        volume.setSliderPosition(delta ? value+delta : (value ? 0 : beforeMute));
    }

    void keyHelp() {
        Sheet dialog(this);
        dialog.setWindowTitle(uiText("Горячие клавиши"));
        auto *box = new QVBoxLayout(&dialog);
        auto *scroll = new QScrollArea;
        scroll->setWidgetResizable(true);
        auto *page = new QWidget;
        auto *form = new QFormLayout(page);
        form->setRowWrapPolicy(QFormLayout::WrapLongRows);
        for (auto &k : shortcuts()) {
            QString text(k.description);
            if (text.contains("%1")) text = text.arg(seek.singleStep()/1000);
            form->addRow(k.label, new QLabel(text));
        }
        form->addRow("Tab",new QLabel(uiText("Перейти к следующей области")));
        form->addRow(uiText("Стрелки"),new QLabel(uiText("Навигация в выбранной области")));
        form->addRow(uiText("Enter, пробел"),new QLabel(uiText("Нажать кнопку или включить трек")));
        form->addRow(uiText("Меню, Shift + F10"),new QLabel(uiText("Открыть меню трека")));
        form->addRow("Esc",new QLabel(uiText("Выйти из поиска или снять фокус")));
        scroll->setWidget(page);
        box->addWidget(scroll);
        auto *close = new QPushButton(uiText("Понятно"));
        connect(close,&QPushButton::clicked,&dialog,&QDialog::accept);
        box->addWidget(close);
        dialog.resize(440,580);
        dialog.confirmed();
    }

    bool shortcut(QWidget *target, QKeyEvent *e) {
        const auto key = e->key();
        const auto mods = e->modifiers();
        if (key == Qt::Key_Escape && !mods) {
            grid.stopScroll();
            rows.stopScroll();
            if (drawer) sidebar.click();
            else if (searchReveal.open) setSearch(false);
            setFocus();
            return true;
        }
        if (target==&query) {
            if (e->matches(QKeySequence::Find)) { query.selectAll(); return true; }
            return false;
        }
        if (target == &grid || target == &rows) {
            auto *list = static_cast<TrackList *>(target);
            const auto index = list->currentIndex();
            if (index.isValid()) {
                if (!mods && (key == Qt::Key_Return || key == Qt::Key_Enter || key == Qt::Key_Space)) {
                    if (!e->isAutoRepeat()) list->action(index.row(),-1);
                    return true;
                }
                if ((key == Qt::Key_Menu && !mods) || (key == Qt::Key_F10 && mods == Qt::ShiftModifier)) {
                    list->customContextMenuRequested(list->visualRect(index).center());
                    return true;
                }
            }
        }
        if (auto *button = qobject_cast<QAbstractButton *>(target);
            button && !mods && (key == Qt::Key_Return || key == Qt::Key_Enter)) {
            if (!e->isAutoRepeat()) button->click();
            return true;
        }
        const bool slash = (!mods && (key == Qt::Key_Slash || e->nativeScanCode()==61)) ||
            (mods == Qt::ShiftModifier && e->text()=="/");
        for (auto &k : shortcuts()) {
            if (!toggle.isEnabled() && k.key!=Qt::Key_F) continue;
            if (slash) {
                if (k.key!=Qt::Key_F) continue;
            } else {
                if (mods != (k.ctrl ? Qt::ControlModifier : Qt::NoModifier)) continue;
                if (k.scan && e->nativeScanCode() ? k.scan!=e->nativeScanCode() : key!=k.key) continue;
            }
            if (mini && (k.key==Qt::Key_Q || k.key==Qt::Key_F)) return false;
            const bool arrows = !k.ctrl && !k.scan && key!=Qt::Key_Space;
            if ((arrows || key==Qt::Key_Space) && target!=this) return false;
            if (!e->isAutoRepeat() || arrows) k.run(*this);
            return true;
        }
        return false;
    }

    void setStep(int seconds) {
        seek.setSingleStep(seconds*1000);
        step.setText(QString(uiText("Шаг перемотки · %1 с…")).arg(seconds));
        step.setEnabled(true);
    }

    void keyPressEvent(QKeyEvent *event) override {
        if (activeDialog && activeDialog->isVisible()) return;
        if (!prefs && (hasFocus() || !focusWidget()) && shortcut(this,event)) return;
        if (toggle.isEnabled() && !event->isAutoRepeat()) {
            switch (event->key()) {
            case Qt::Key_MediaPlay: return send(BLIK_PLAY);
            case Qt::Key_MediaTogglePlayPause: return send(BLIK_TOGGLE);
            case Qt::Key_MediaPause: return send(BLIK_PAUSE);
            case Qt::Key_MediaStop: return send(BLIK_STOP);
            case Qt::Key_MediaPrevious: return send(BLIK_MEDIA_PREVIOUS);
            case Qt::Key_MediaNext: return send(BLIK_MEDIA_NEXT);
            }
        }
        QWidget::keyPressEvent(event);
    }

    #include "preferences.h"

    bool focusNextPrevChild(bool next) override {
        QWidget *scope=prefs;
        if (!scope) scope=drawer;
        if (!scope || !scope->isVisible()) return QWidget::focusNextPrevChild(next);
        QWidget *start=focusWidget();
        if (!start) start=scope;
        auto *item=start;
        do {
            item=next ? item->nextInFocusChain() : item->previousInFocusChain();
            if (scope->isAncestorOf(item) && item->isVisible() && item->isEnabled()
                && (item->focusPolicy() & Qt::TabFocus)) {
                item->setFocus(next ? Qt::TabFocusReason : Qt::BacktabFocusReason);
                break;
            }
        } while (item!=start);
        return true;
    }

    void showPreferences(int page=0) {
        if (prefs || theme.isEmpty()) return;
        if (drawer) sidebar.click();
        reclaim.stop();
        seek.play(false,false);
        status.hide();
        hint.hide();
        if (!page && prepared && prepared->size()==size()) {
            prefs=prepared;
            prepared=nullptr;
        } else prefs=new Preferences(*this);
        prefs->open(page);
        for (auto *b : {&minimize,&maximize,&closeWindow}) b->raise();
    }

public:
    explicit Window(const QStringList &paths = {}) {
        setWindowTitle(uiText("Перелив · Луч"));
        setMinimumSize(240, 150);
        for (auto *line : {static_cast<QLabel *>(&title), &status})
            line->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        setAttribute(Qt::WA_OpaquePaintEvent);
        // Дождаться удаления виджетов и конца перехода. Повторный вход отменяет очистку.
        reclaim.setSingleShot(true);
        reclaim.setInterval(400);
        connect(&reclaim,&QTimer::timeout,this,[this] {
            if (prefs) return;
            if (grid.isHidden()) {
                // У Qt остаются масштабированные копии уже скрытых плиток.
                const int limit=QPixmapCache::cacheLimit();
                if (limit>512) {
                    QPixmapCache::setCacheLimit(512);
                    QPixmapCache::setCacheLimit(limit);
                }
            }
#ifdef __GLIBC__
            malloc_trim(0);
#endif
        });
        sleepTimer.setSingleShot(true);
        sleepTimer.setTimerType(Qt::PreciseTimer);
        connect(&sleepTimer,&QTimer::timeout,this,[this]{ send(BLIK_PAUSE); });
        midnight.setSingleShot(true);
        midnight.setTimerType(Qt::PreciseTimer);
        connect(&midnight,&QTimer::timeout,this,&Window::checkDate);
        fill.setDuration(320);
        fill.setStartValue(0.);
        fill.setEndValue(1.);
        fill.setEasingCurve(QEasingCurve::InOutCubic);
        connect(&fill,&QVariantAnimation::valueChanged,this,[this](QVariant t) {
            surface.progress = t.toDouble();
            if (surface.progress>=1) surface.previous = {};
            if (design) design->update();
            if (prefs) prefs->update();
            update();
        });
        auto *box = new QVBoxLayout(this);
        box->setContentsMargins(56,0,0,0);
        box->setSpacing(0);
        setWindowFlag(Qt::FramelessWindowHint);
        header.setObjectName("header");
        header.setAttribute(Qt::WA_StyledBackground);
        header.setFixedHeight(48);
        header.installEventFilter(this);
        auto *top = new QHBoxLayout(&header);
        top->setContentsMargins(16,0,8,0);
        top->setSpacing(0);
        heading.setObjectName("heading");
        heading.setSizePolicy(QSizePolicy::Preferred,QSizePolicy::Preferred);
        heading.setCursor(Qt::PointingHandCursor);
        heading.setText(uiText("Открытие библиотеки…"));
        heading.setFixedHeight(28);
        heading.setEnabled(false);
        connect(&heading,&QToolButton::clicked,this,[this] {
            auto *menu=new Choices(this,*this);
            menu->setAttribute(Qt::WA_DeleteOnClose);
            sortMenu(menu,-1);
            menu->below(&heading);
        });
        counter.setObjectName("counter");
        time.setObjectName("time");
        volume.setObjectName("volume");
        deck.setObjectName("deck");

        rail.setObjectName("rail");
        rail.setAttribute(Qt::WA_StyledBackground);
        top->addWidget(&heading);
        query.setPlaceholderText(uiText("Поиск по библиотеке"));
        query.setClearButtonEnabled(true);
        query.setMinimumWidth(60);
        query.setMaximumWidth(440);
        query.setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
        typing.setSingleShot(true);
        typing.setInterval(65);
        connect(&query, &QLineEdit::textChanged, this, [this] {
            browsePosition.reset();
            ++queryId;
            typing.stop();
            if (!query.text().trimmed().isEmpty()) typing.start();
            else if (searchResults() && !adding) {
                tiles.filter(false,{});
                loadOrder(true);
                showHeading();
            } else syncGrid();
        });
        connect(&typing, &QTimer::timeout, this, &Window::searchLibrary);
        sortGrid.setText(uiText("Порядок"));
        sortGrid.setFixedSize(24,32);
        top->addWidget(&sortGrid);
        top->addSpacing(12);
        top->addWidget(&counter);
        libraryName.setObjectName("heading");
        libraryName.setFixedHeight(28);
        libraryName.setMaximumWidth(240);
        connect(&libraryName,&QToolButton::clicked,this,[this]{showSources(&libraryName);});
        top->addSpacing(12);
        top->addWidget(&libraryName);
        top->addSpacing(12);
        top->addWidget(&query,1);
        top->addStretch();
        connect(&sortGrid, &QToolButton::clicked, this, [this] {
            changeList("sort",-1,!gridDown,gridSort);
        });
        finishAdd.setText(uiText("Готово"));
        top->addWidget(&finishAdd);
        finishAdd.hide();
        connect(&finishAdd, &QToolButton::clicked, this, [this] { setAdding(false); });
        settings.setText(uiText("Настройки"));
        settings.setMenu(&menu);
        settings.setPopupMode(QToolButton::DelayedPopup);
        // Пока кнопка нажата, готовим только «Облик». Долгое нажатие открывает меню.
        connect(&settings,&QToolButton::pressed,this,[this]{
            QTimer::singleShot(1,this,[this]{
                if (!settings.isDown() || prefs || prepared || theme.isEmpty() || !motion) return;
                prepared=new Preferences(*this);
                prepared->prepare();
            });
        });
        auto discard=[this]{
            if (prepared) { prepared->deleteLater(); prepared=nullptr; }
        };
        connect(&settings,&QToolButton::released,this,discard,Qt::QueuedConnection);
        connect(&menu,&QMenu::aboutToShow,this,discard);
        connect(&settings,&QToolButton::clicked,this,[this]{ showPreferences(); });
        for (auto *b : {&minimize,&maximize,&closeWindow}) {
            b->setFixedSize(40,40);
            b->setParent(this);
        }
        minimize.setToolTip(uiText("Свернуть"));
        maximize.setToolTip(uiText("Развернуть"));
        closeWindow.setToolTip(uiText("Закрыть"));
        connect(&minimize,&QToolButton::clicked,this,&QWidget::showMinimized);
        connect(&maximize,&QToolButton::clicked,this,[this] { isMaximized() ? showNormal() : showMaximized(); });
        connect(&closeWindow,&QToolButton::clicked,this,&QWidget::close);
        auto *nav = new QVBoxLayout(&rail);
        nav->setContentsMargins(8,38,8,10);
        nav->setSpacing(4);
        for (auto *b : {&gridButton,&view,&searchButton,&sidebar,&settings}) {
            b->setFixedSize(40,40);
            if (b==&settings) nav->addStretch(1);
            nav->addWidget(b);
        }
        gridButton.setToolTip(uiText("Сетка"));
        view.setToolTip(uiText("Прослушивание"));
        searchButton.setToolTip(uiText("Поиск по библиотеке · Ctrl+F"));
        sidebar.setToolTip(uiText("Очередь, избранное и плейлисты · Q"));
        settings.setToolTip(uiText("Настройки"));
        connect(&gridButton,&QToolButton::clicked,this,[this] {
            if (!view.isChecked()) return;
            if (motion) change.begin(body,false);
            view.setChecked(false);
            expanded=false;
            layoutViews();
            saveLayout("view",0);
        });
        connect(&searchButton,&QToolButton::clicked,this,[this] {
            setSearch(!searchReveal.open);
        });
        auto *modes = menu.addMenu(uiText("Размер окна при запуске"));
        for (auto name : {uiText("Как при закрытии"), uiText("Развёрнутое"), uiText("Обычное")}) {
            auto *action = modes->addAction(name);
            action->setCheckable(true);
            opening.addAction(action);
        }
        opening.setEnabled(false);
        for (auto *option : {&autostart, &portable, &moveDropped}) {
            option->setCheckable(true);
            menu.addAction(option);
        }
        appearance.setEnabled(false);
        menu.addAction(&appearance);
        connect(&appearance,&QAction::triggered,this,[this] {
            if (design) { design->raise(); return; }
            design = new look::Dialog(this,surface);
            design->setPalette(themePalette);
            design->submit = [this](QJsonObject changes) { requestLook(changes); };
            design->display(theme);
            design->open();
        });
        rowSize.setEnabled(false);
        columnCount.setEnabled(false);
        menu.addAction(&rowSize);
        menu.addAction(&columnCount);
        connect(&rowSize, &QAction::triggered, this, [this] { showPreferences(3); });
        connect(&columnCount, &QAction::triggered, this, [this] { showPreferences(3); });
        clearData.setEnabled(false);
        reset.setEnabled(false);
        menu.addAction(&clearData);
        menu.addAction(&reset);
        connect(&clearData, &QAction::triggered, this, &Window::chooseData);
        connect(&reset, &QAction::triggered, this, &Window::resetSettings);
        journal.setEnabled(false);
        menu.addAction(&journal);
        connect(&journal, &QAction::triggered, &worker, [this] {
            auto raw = takeString(blik_journal(session, -1));
            if (raw.isEmpty()) {
                QMetaObject::invokeMethod(this, [this, error = QString::fromUtf8(pereliv_error())] { showMessage(error); });
                return;
            }
            const auto path=QJsonDocument::fromJson(raw).object()["path"].toString();
            QMetaObject::invokeMethod(this,[this,path] {
                if (path.isEmpty() || !QDesktopServices::openUrl(QUrl::fromLocalFile(path)))
                    showMessage(uiText("Не удалось открыть журнал"));
            });
        });
        about = menu.addAction(uiText("О программе…"), this, [this] {
            auto *dialog = new Sheet(this);
            dialog->setWindowTitle(uiText("О программе"));
            dialog->setAttribute(Qt::WA_DeleteOnClose);
            auto *layout = new QVBoxLayout(dialog);
            layout->addWidget(new QLabel(uiText("Перелив · Луч 0.3.0\nСобрано задолго до рассвета")));
            auto *source = new QLabel(QString(uiText("<a style='color:%1' href='https://github.com/tomon-one/pereliv'>Исходный код</a> · GPL 3.0 или новее")).arg(fg.name()));
            source->setOpenExternalLinks(true);
            layout->addWidget(source);
            auto *licenses = new QPushButton(uiText("Лицензии"));
            layout->addWidget(licenses);
            connect(licenses, &QPushButton::clicked, dialog, [layout, licenses, dialog] {
                auto *text = new QPlainTextEdit;
                text->setReadOnly(true);
                text->setUndoRedoEnabled(false);
                text->setPlainText("Qt " + QString::fromLatin1(qVersion()) + " · LGPL 3.0 · https://www.qt.io/licensing/\n\n"
                                   + textOf(blik_notices()));
                QFile bundled(QCoreApplication::applicationDirPath() + "/../share/licenses.txt");
                if (bundled.open(QIODevice::ReadOnly)) text->appendPlainText(QString::fromUtf8(bundled.readAll()));
                text->moveCursor(QTextCursor::Start);
                layout->addWidget(text);
                licenses->hide();
                dialog->resize(QSize(680,520).boundedTo(dialog->parentWidget()->size()));
            });
            present(dialog);
        });
        menu.addAction(&keys);
        connect(&keys,&QAction::triggered,this,&Window::keyHelp);
        library.setEnabled(false);
        auto *libraryPage=menu.addAction(uiText("Библиотека…"),this,[this]{ showPreferences(3); });
        menu.addAction(&library);
        connect(&library, &QAction::triggered, &worker, [this] {
            auto summary = takeString(blik_library_summary(session));
            auto issues = QJsonDocument::fromJson(takeString(blik_issue_list(session))).array();
            QMetaObject::invokeMethod(this, [this, summary, issues] {
                libraryDialog(QString::fromUtf8(summary), issues);
            });
        });
        batch.setEnabled(false);
        menu.addAction(&batch);
        connect(&batch, &QAction::triggered, this, &Window::renameFiles);
        for (auto *action : {&saveCopy, &readCopy}) {
            action->setEnabled(false);
            menu.addAction(action);
            connect(action, &QAction::triggered, this, [this, action] { transferCollection(action == &readCopy); });
        }
        sound.setEnabled(false);
        menu.addAction(&sound);
        connect(&sound, &QAction::triggered, &worker, [this] {
            if (session) QMetaObject::invokeMethod(this, [this, prefs = blik_sound(session)] { soundDialog(prefs); });
        });
        step.setEnabled(false);
        seek.setSingleStep(5000);
        menu.addAction(&step);
        connect(&step, &QAction::triggered, this, [this] { showPreferences(2); });
        wheel.setToolTip(uiText("Нажми среднюю кнопку мыши и сдвинь курсор вверх или вниз. Чем дальше, тем быстрее прокрутка"));
        closeToTray.setToolTip(uiText("Если трей недоступен, плеер закроется"));
        for (auto [option,key] : {std::pair{&tips,"tips"}, {&wheel,"wheel"}, {&closeToTray,"closeToTray"}}) {
            option->setCheckable(true);
            menu.addAction(option);
            connect(option,&QAction::triggered,this,[this,option,key](bool on) {
                option->setEnabled(false);
                requestLook({{key,on}});
            });
        }
        showControls({});
        network.setEnabled(false);
        menu.addAction(&network);
        presence.setVisible(false);
        menu.addAction(&presence);
        releases.setVisible(false);
        menu.addAction(&releases);
        connect(&releases, &QAction::triggered, this, &Window::openUpdates);
        notice.setObjectName("notice");
        notice.setCursor(Qt::PointingHandCursor);
        notice.hide();
        top->addWidget(&notice);
        connect(&notice, &QToolButton::clicked, this, [this] {
            updateAction("closed");
            openUpdates();
        });
        connect(&presence,&QAction::triggered,this,[this] {
            showPreferences();
            if (prefs) prefs->openNetwork();
        });
        connect(&network, &QAction::triggered, &worker, [this] {
            BlikNetwork net{};
            if (!blik_network(session, &net)) {
                QMetaObject::invokeMethod(this, [this, error = QString::fromUtf8(pereliv_error())] { showMessage(error); });
                return;
            }
            QMetaObject::invokeMethod(this, [this, address = textOf(net.proxy),
                    on = net.online, apple = net.apple, shops = net.shops] {
                networkDialog(on, apple, shops, address);
            });
        });
        connect(&menu, &QMenu::aboutToShow, this, [this,modes,libraryPage] {
            if (!settingsQuery) {
                auto index = [](QAction *row, QString words) {
                    row->setData((row->text() + " " + words).toLower().replace(u'ё',u'е'));
                };
                index(modes->menuAction(), uiText("развёрнутое обычное как при закрытии"));
                index(&autostart, autostart.toolTip());
                index(&portable, uiText("папка с данными рядом с плеером"));
                index(&moveDropped, moveDropped.toolTip());
                index(&appearance, uiText("цвет темы фон градиент направление палитра светлая тёмная система своя тема сезонные темы коллекция календарь размытие непрозрачность стекла анимации"));
                index(&rowSize, uiText("прослушивание список компактные строки"));
                index(&columnCount, uiText("колонки библиотека"));
                index(&library, uiText("ошибки чтения"));
                index(libraryPage, uiText("обновить перечитать теги всех файлов удаление в корзину навсегда показать в папке"));
                index(&batch, uiText("массовое переименование имена файлов исполнитель название"));
                index(&saveCopy, uiText("перенос сохранить pereliv плейлисты избранное темы"));
                index(&readCopy, uiText("перенос загрузить pereliv плейлисты избранное темы"));
                index(&clearData,uiText("кэш обложек замеры громкости свой порядок избранное плейлисты"));
                index(&reset,uiText("данные по умолчанию"));
                index(&journal,uiText("подробность имена файлов адреса запросов поделиться данные"));
                index(about,uiText("версия лицензии исходный код GPL"));
                index(&keys, uiText("сочетания клавиатура справка управление"));
                index(&sound, uiText("воспроизведение перелив переход между треками кнопка назад начало трека нормализация громкости сохранять ReplayGain в файлах теги"));
                index(&step, uiText("секунды клавиши стрелки"));
                index(&tips, uiText("всплывающие"));
                index(&closeToTray, closeToTray.toolTip());
                index(&wheel, uiText("средняя кнопка мыши скорость прокрутки"));
                index(&network, uiText("доступ к интернету http прокси поиск в Apple Music купить трек"));
                index(&presence, uiText("дискорд текущий трек карточка пауза значок избранное обложки хранилище Deezer Imgur Catbox Litterbox 0x0.st"));
                index(&releases, uiText("проверять автоматически проверка версия выпуски GitHub"));
                auto *entry = new QWidgetAction(&menu);
                settingsQuery = new QLineEdit;
                settingsQuery->setPlaceholderText(uiText("Поиск по настройкам"));
                settingsQuery->setClearButtonEnabled(true);
                entry->setDefaultWidget(settingsQuery);
                menu.insertAction(menu.actions().first(), entry);
                auto *empty = menu.addAction(uiText("Ничего не найдено"));
                empty->setEnabled(false);
                empty->setVisible(false);
                connect(settingsQuery, &QLineEdit::textChanged, this, &Window::filterSettings);
                connect(&menu, &QMenu::aboutToHide, settingsQuery, &QLineEdit::clear);
            }
            QTimer::singleShot(0, settingsQuery, [this] { settingsQuery->setFocus(); });
        });
        autostart.setToolTip(uiText("При входе в систему. В Hyprland автозапуск задаётся в настройках сеанса"));
        connect(&menu, &QMenu::aboutToShow, &worker, [this] {
            bool on;
            const auto error = readAutostart(on);
            showAutostart(on, error);
        });
        connect(&autostart, &QAction::triggered, &worker, [this](bool on) {
            const auto error = setAutostart(on, program);
            if (!error.isEmpty()) readAutostart(on);
            showAutostart(on, error);
        });
        view.setCheckable(true);
        connect(&view,&QToolButton::clicked,this,[this] {
            if (!view.isChecked()) { view.setChecked(true); revealCurrent(); return; }
            if (motion && isVisible() && !prefs) change.begin(body,true);
            expanded=false;
            layoutViews();
            saveLayout("view",1);
        });
        sidebar.setCheckable(true);
        connect(&sidebar,&QToolButton::clicked,this,[this](bool on) {
            sidebar.light(on);
            if (on) {
                drawer=new Drawer(*this);
                for (auto *button : drawer->findChildren<QAbstractButton *>())
                    if (!button->toolTip().isEmpty()) button->installEventFilter(this);
            } else if (drawer) { drawer->dismiss(); drawer=nullptr; setFocus(); }
            sizeGrid();
        });
        sidebar.setText(uiText("Очередь"));
        box->addWidget(&header);
        transfers.setExpiryTimeout(0);
        moveDropped.setEnabled(false);
        moveDropped.setToolTip(uiText("Если выключено, файлы копируются в папку музыки"));
        connect(&moveDropped, &QAction::triggered, &worker, [this](bool on) {
            if (!blik_set_move_dropped(session, on))
                QMetaObject::invokeMethod(this, [this, on, error = QString::fromUtf8(pereliv_error())] {
                    moveDropped.setChecked(!on);
                    showMessage(error);
                });
        });
        portable.setChecked(QFileInfo(QFile::decodeName(beside) + "/портативный.txt").isFile());
        connect(&portable, &QAction::triggered, &worker, [this](bool on) {
            const bool ok = blik_portable(beside, on);
            auto text = ok ? QString(uiText("Изменения вступят в силу после перезапуска")) : QString::fromUtf8(pereliv_error());
            QMetaObject::invokeMethod(this, [this, ok, on, text] {
                if (!ok) portable.setChecked(!on);
                if (prefs) prefs->refresh();
                showMessage(text);
            });
        });
        title.setTextFormat(Qt::PlainText);
        status.setObjectName("toast");
        hint.setObjectName("hint");
        status.setWordWrap(true);
        status.setAlignment(Qt::AlignCenter);
        for (auto *label : {&status,&hint}) {
            label->setTextFormat(Qt::PlainText);
            label->setAttribute(Qt::WA_TransparentForMouseEvents);
            label->hide();
        }
        dismiss.setSingleShot(true);
        hideHint.setSingleShot(true);
        connect(&dismiss,&QTimer::timeout,&status,&QWidget::hide);
        connect(&hideHint,&QTimer::timeout,&hint,&QWidget::hide);
        grid.viewport()->installEventFilter(this);
        grid.setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Ignored);
        grid.setViewMode(QListView::IconMode);
        grid.setMovement(QListView::Static);
        grid.setResizeMode(QListView::Adjust);
        grid.setUniformItemSizes(true);
        grid.setGridSize(tiles.cellSize);
        grid.setIconSize(QSize(side, side));
        grid.setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
        grid.inset();
        tiles.request = [this](int row) {
            if (row == loading || row<0) return;
            if (loading < 0 && pending.isEmpty()) QTimer::singleShot(0, this, &Window::loadNext);
            pending.insert(row);
        };
        now.setCursor(Qt::PointingHandCursor);
        now.lookup=[this](int row) {
            auto *tile=tiles.cache.object(row);
            if (!tile || (current==row && tile->pixels<qMin(600,qRound(240*devicePixelRatioF())))) tiles.request(row);
            return tile;
        };
        now.activate=[this](int pos) {
            if (!pos) { if (!view.isChecked()) view.click(); return; }
            QMetaObject::invokeMethod(&worker,[this,at=now.offset+pos,id=now.ids[pos],version=gridVersion] {
                if (version!=libraryVersion) return;
                BlikState state{};
                const bool ok=blik_row_action(session,-1,at,-1,id,0,&state);
                publish(state,BLIK_POLL,ok);
            });
        };
        grid.setModel(&tiles);
        grid.setContextMenuPolicy(Qt::CustomContextMenu);
        connect(&grid, &QWidget::customContextMenuRequested, this, [this](QPoint at) {
            const int row = tiles.id(grid.indexAt(at).row());
            if (auto *tile = tiles.cache.object(row)) fileMenu(*grid.viewport(), at, tile->path, row);
        });
        title.setContextMenuPolicy(Qt::CustomContextMenu);
        connect(&title, &QWidget::customContextMenuRequested, this, [this](QPoint at) {
            fileMenu(title, at, currentPath, current);
        });
        body.addWidget(&grid);
        body.addWidget(&art);
        body.addWidget(&panel);
        panel.setMinimumWidth(260);
        panel.setMaximumWidth(720);
        body.setChildrenCollapsible(false);
        body.setOpaqueResize(true);
        splitSettled.setSingleShot(true);
        splitSettled.setInterval(160);
        connect(&splitSettled, &QTimer::timeout, this, [this] {
            sizeGrid();
            saveLayout("listWidth", listWidth);
        });
        connect(&body, &QSplitter::splitterMoved, this, [this] {
            if (panel.width() == listWidth) return;
            listWidth = panel.width();
            splitSettled.start();
        });
        box->addWidget(&body, 1);
        art.installEventFilter(this);
        title.installEventFilter(this);
        title.setCursor(Qt::PointingHandCursor);
        art.setCursor(Qt::PointingHandCursor);
        column = new QVBoxLayout(&panel);
        column->setSpacing(0);
        body.setHandleWidth(9);
        column->setContentsMargins(0,4,0,104);
        auto *line = new QHBoxLayout;
        line->setContentsMargins(8,0,8,4);
        line->addWidget(&collage);
        collage.hide();
        source.setFixedHeight(28);
        source.setAccessibleName(uiText("Источник воспроизведения"));
        connect(&source,&QComboBox::activated,this,[this](int i){send(BLIK_SOURCE,i-1);});
        line->addWidget(&source, 1);
        line->addWidget(&resultsLabel,1);
        resultsLabel.setObjectName("heading");
        resultsLabel.hide();
        line->addWidget(&listOptions);
        listOptions.setText("⋯");
        listOptions.setFixedSize(28,28);
        listOptions.setToolTip(uiText("Действия со списком"));
        connect(&listOptions,&QToolButton::clicked,this,[this]{ listMenu(source.currentIndex()-1,&listOptions); });
        column->addLayout(line);
        source.addItem(uiText("Библиотека"));
        source.setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
        connect(&source, &QComboBox::currentIndexChanged, this, [this] { browsePosition.reset(); setAdding(false); loadOrder(true); });
        column->addWidget(&rows);
        order.cell = [this](int id, int pos, int role) -> QVariant {
            if (auto *tile = tiles.cache.object(id)) {
                if (role == Qt::UserRole) return tile->duration;
                if (role != Qt::DisplayRole) return tile->icon;
                if (order.height < qMax(40,2*rows.fontMetrics().height()+6))
                    return QString(tile->text).replace('\n'," · ");
                return tile->text;
            }
            hints.insert(id, pos);
            tiles.request(id);
            return {};
        };
        rows.setUniformItemSizes(true);
        rows.setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
        rows.setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        rows.setIconSize(QSize(44,44));
        rows.setModel(&order);
        rows.setItemDelegate(new TrackPainter(&rows,false,[this](int i){ return order.id(i); },favorites,current,seek.stops,motion));
        grid.setItemDelegate(new TrackPainter(&grid,true,[this](int i){ return tiles.id(i); },favorites,current,seek.stops,motion));
        seek.onBeat=[this](double phase,double level) {
            // Обновление часов и волны уходит композитору одним кадром.
            if (displayedSecond>=0 && !seek.isSliderDown()) displayTime(false);
            if (!grid.isVisible() || prefs) return;
            auto &p=*static_cast<TrackPainter *>(grid.itemDelegate());
            if (!p.level && !level) return;
            p.phase=phase;
            p.level=level;
            if (!p.playing.isValid()) return;
            const auto cell=grid.visualRect(p.playing);
            const QRect badge(cell.x()+16,cell.y()+cell.width()-43,26,26);
            if (grid.viewport()->rect().intersects(badge)) grid.viewport()->update(badge);
        };
        rows.favorite = [this](int pos) { toggleLike(order.id(pos)); };
        grid.favorite = [this](int pos) { toggleLike(tiles.id(pos)); };
        rows.action = [this](int from, int to) {
            if (searchResults() && !adding) grid.action(from,to);
            else if (source.currentIndex()>0) changeOrder(order,source.currentIndex()-1,from,to);
            else if (to<0) send(BLIK_SELECT,from);
            else changeList("move",from,to);
        };
        rows.setContextMenuPolicy(Qt::CustomContextMenu);
        connect(&rows, &QWidget::customContextMenuRequested, this, [this](QPoint at) {
            const int row = order.id(rows.indexAt(at).row());
            if (auto *tile = tiles.cache.object(row)) fileMenu(*rows.viewport(), at, tile->path, row);
        });
        for (auto *button : {&view, &sidebar, &loop, &mix}) button->setEnabled(false);
        panel.hide();
        volume.setEnabled(false);
        small.setEnabled(false);
        seek.setEnabled(false);
        seek.setTracking(false);
        auto *bar = new QVBoxLayout(&deck);
        bar->setContentsMargins(1,1,1,1);
        bar->setSpacing(0);
        bar->addWidget(&seek);
        auto *controls = new QHBoxLayout;
        controls->setSpacing(0);
        controls->setContentsMargins(12,0,16,4);
        back.setFixedSize(36,36);
        next.setFixedSize(36,36);
        for (auto *b : {&like,&mute,&loop,&mix}) b->setFixedSize(36,36);
        for (auto *button : {&back, &toggle, &next}) {
            button->setEnabled(false);
            if (button==&toggle) controls->addSpacing(4);
            controls->addWidget(button);
            if (button==&toggle) controls->addSpacing(4);
        }
        mix.setText("⇄");
        mix.setToolTip(uiText("Случайный порядок"));
        loop.setText("↻");
        loop.setToolTip(uiText("Повтор выключен"));
        for (auto *button : {&mix, &loop}) {
            button->setCheckable(true);
            controls->addWidget(button);
        }
        connect(&mix, &QToolButton::clicked, this, [this] { send(BLIK_SHUFFLE); });
        connect(&loop, &QToolButton::clicked, this, [this] { send(BLIK_REPEAT, (repeat+1)%3); });
        small.setToolTip(uiText("Показать текущий трек"));
        small.setIconSize(QSize(36,36));
        small.setFixedSize(40,40);
        connect(&small, &QToolButton::clicked, this, [this] {
            if (!view.isChecked()) view.click();
            else { expanded = false; layoutViews(); revealCurrent(); }
        });
        controls->addSpacing(12);
        controls->addWidget(&small);
        controls->addSpacing(12);
        controls->addWidget(&title, 1);
        controls->addWidget(&like);
        controls->addWidget(&mute);
        connect(&like,&QToolButton::clicked,this,[this] { toggleLike(current); });
        mute.setToolTip(uiText("Без звука · M"));
        connect(&mute,&QToolButton::clicked,this,[this] { adjustVolume(0); });
        connect(&volume,&QSlider::valueChanged,this,[this](int n) { icon(mute,n ? "volume" : "mute",muted); });
        volume.setAccessibleName(uiText("Громкость"));
        volume.setRange(0, 100);
        volume.setToolTip(uiText("Громкость · M выключает и возвращает звук"));
        toggle.setToolTip(uiText("Воспроизведение или пауза · Пробел"));
        back.setToolTip(uiText("Предыдущий трек · Ctrl + ←"));
        next.setToolTip(uiText("Следующий трек · Ctrl + →"));
        query.setToolTip(uiText("Поиск по библиотеке · Ctrl + F или /"));
        volume.setSingleStep(5);
        volume.setPageStep(5);
        volume.setFixedWidth(96);
        controls->addWidget(&volume);
        connect(&volume, &QSlider::actionTriggered, this, [this] {
            QMetaObject::invokeMethod(&worker, [this, value = volume.sliderPosition()/100.] {
                const bool ok = mpris ? mpris->setVolume(value) : blik_set_slider(session, value);
                if (!ok) QMetaObject::invokeMethod(this, [this, message = QString::fromUtf8(pereliv_error())] {
                    showMessage(message);
                });
            });
        });
        time.setToolTip(uiText("Сменить формат времени"));
        for (QWidget *control : QList<QWidget *>{&gridButton,&view,&searchButton,&sidebar,&settings,
                &small,&mute,&volume,&toggle,&back,&next,&mix,&loop,&time,&minimize,&maximize,&closeWindow})
            control->setAccessibleName(control->toolTip().section(" · ",0,0));
        time.setCursor(Qt::PointingHandCursor);
        time.setAlignment(Qt::AlignRight|Qt::AlignVCenter);
        time.setMinimumWidth(62);
        controls->addSpacing(16);
        controls->addWidget(&time);
        controls->addSpacing(4);
        bar->addLayout(controls,1);
        // До привязки к панели setVisible(true) создаёт отдельные окна Wayland.
        layoutViews();
        grid.action = [this](int from, int to) {
            if (tiles.playlist>=0) {
                if (rows.isEnabled() && tiles.playlist==source.currentIndex()-1 && from>=0 && from<order.rowCount())
                    changeOrder(order,tiles.playlist,from,to);
                return;
            }
            if (to >= 0) {
                if (tiles.filtered || adding) return showMessage(uiText("Для перестановки открой всю библиотеку"));
                changeList("move", from, to);
            } else if (adding) changeList("add", source.currentIndex()-1, tiles.id(from));
            else if (!tiles.filtered) send(BLIK_SELECT, from);
            else QMetaObject::invokeMethod(&worker, [this, version = gridVersion, id = tiles.id(from), ids = tiles.matches] {
                if (version != libraryVersion) return;
                BlikState state{};
                const bool ok = blik_play_found(session, id, ids.constData(), ids.size(), &state);
                publish(state, BLIK_SELECT, ok);
            });
        };
        connect(&back, &QPushButton::clicked, this, [this] { send(BLIK_PREVIOUS); });
        connect(&toggle, &QPushButton::clicked, this, [this] { send(BLIK_TOGGLE); });
        connect(&next, &QPushButton::clicked, this, [this] { send(BLIK_NEXT); });
        connect(&seek, &QSlider::actionTriggered, this, [this] { send(BLIK_SEEK, seek.sliderPosition()); });
        setFocusPolicy(Qt::ClickFocus);
        setFocus();
        for (auto *control : findChildren<QWidget *>()) {
            if (control->window()!=this) continue;
            if (control->focusPolicy()!=Qt::NoFocus && control!=&query) control->setFocusPolicy(Qt::TabFocus);
            if (control->focusPolicy()!=Qt::NoFocus || !control->toolTip().isEmpty() || control==&sortGrid)
                control->installEventFilter(this);
        }
        rows.viewport()->installEventFilter(this);
        worker.moveToThread(&thread);
        connect(timer, &QTimer::timeout, &worker, [this] { apply(BLIK_POLL); });
        thread.start();
        QMetaObject::invokeMethod(&worker, [this, paths] { open(paths); });
    }

    void activate(const QStringList &paths) {
        if (isHidden()) show();
        if (tray) tray->hide();
        if (isMinimized()) setWindowState(windowState() & ~Qt::WindowMinimized);
        raise();
        activateWindow();
        if (!paths.isEmpty()) QMetaObject::invokeMethod(&worker, [this, paths] { openFiles(paths); });
    }

    ~Window() override {
        if (splitSettled.isActive()) saveLayout("listWidth", listWidth);
        delete drawer;
        delete prepared;
        delete prefs;
        prefs=nullptr;
        delete watch;
        transfers.waitForDone();
        auto normal = normalGeometry().size();
        // В плитке Hyprland Qt иногда возвращает развёрнутый размер за обычный.
        if (isMaximized() && normal == size()) normal = startup;
        // На меньшем экране сохраняем исходный размер, пока окно не растянули вручную.
        if (normal == startup && initial.width) normal = QSize(initial.width, initial.height);
        const BlikWindow size{normal.width(), normal.height(), int(opening.actions().indexOf(opening.checkedAction())), isMaximized()};
        const bool changed = restored && (initial.width != size.width || initial.height != size.height
            || initial.opening != size.opening || initial.maximized != size.maximized);
        QMetaObject::invokeMethod(&worker, [this, size, changed] {
            timer->stop();
            delete catalog.data();
            updates.reset();
            discord.reset();
            mpris.reset();
            if (session && changed && !blik_save_window(session, size)) qWarning("%s", pereliv_error());
            if (session && !blik_close(session)) qWarning("%s", pereliv_error());
            worker.moveToThread(qApp->thread());
        }, Qt::BlockingQueuedConnection);
        thread.quit();
        thread.wait();
    }
};

// Отдельное имя для «Блика». MPRIS может принадлежать установленной версии 0.1.1.
class Launcher final : public QDBusVirtualObject {
public:
    const QString service = QCoreApplication::applicationName(), path = "/ru/pereliv/blik";
    Window *window = nullptr;

    QString introspect(const QString &) const override {
        return "<interface name=\"" + service +
            R"("><method name="Open"><arg type="as" direction="in"/></method></interface>)";
    }
    bool handleMessage(const QDBusMessage &msg, const QDBusConnection &bus) override {
        if (msg.interface() != service || msg.member() != "Open") return false;
        if (msg.signature() != "as") return bus.send(msg.createErrorReply(QDBusError::InvalidArgs, "Open"));
        const auto files = msg.arguments().first().toStringList();
        for (const auto &file : files)
            if (!file.startsWith('/')) return bus.send(msg.createErrorReply(QDBusError::InvalidArgs, "Open"));
        if (window && bus.interface()->isServiceRegistered(msg.service()).value())
            window->activate(files);
        return bus.send(msg.createReply());
    }
};

// В обработчике сигнала допустима только запись. Сессию закроет обычный выход из Qt.
static volatile std::sig_atomic_t exitFd = -1;
static void requestExit(int) {
    const int saved = errno;
    const uint64_t value = 1;
    const auto result = ::write(exitFd, &value, sizeof(value));
    (void)result;
    errno = saved;
}

static int runPlayer(int argc, char **argv) {
#ifdef __GLIBC__
    // Полноразмерные кадры переходов живут доли секунды. Не оставлять их в куче после закрытия панели.
    if (!qEnvironmentVariableIsSet("MALLOC_MMAP_THRESHOLD_")) mallopt(M_MMAP_THRESHOLD,512*1024);
#endif
    QApplication app(argc, argv);
    auto font=app.font();
    font.setFamilies({"Adwaita Sans","Inter",font.family()});
    font.setHintingPreference(QFont::PreferNoHinting);
    font.setLetterSpacing(QFont::AbsoluteSpacing,.22);
    app.setFont(font);
    app.setApplicationName("ru.pereliv.blik");
    blik_set_language(viewOf(language::init()));
    app.setDesktopFileName(qEnvironmentVariable("PERELIV_DESKTOP_FILE",app.applicationName()));
    QStringList paths;
    bool options = true;
    for (int i = 1; i < argc; ++i) {
        const auto raw = QByteArray::fromRawData(argv[i], std::strlen(argv[i]));
        if (options && raw == "--") { options = false; continue; }
        if (raw.isEmpty() || (options && raw.startsWith('-'))) continue;
        if (!raw.isValidUtf8()) {
            qWarning("%s",uiText("Имя файла не в UTF-8"));
            continue;
        }
        const auto arg = QString::fromUtf8(raw);
        const auto path = !arg.startsWith('/') && arg.contains("://") ? localPath(arg) : QFileInfo(arg).absoluteFilePath();
        if (!path.isEmpty()) paths.append(path);
        else qWarning("%s",uiText("Перелив открывает только локальные файлы"));
    }
    Launcher launcher;
    auto bus = QDBusConnection::sessionBus();
    if (bus.isConnected() && bus.registerVirtualObject(launcher.path, &launcher)
        && !bus.registerService(launcher.service)) {
        auto msg = QDBusMessage::createMethodCall(launcher.service, launcher.path, launcher.service, "Open");
        const auto reply = bus.call(msg << paths, QDBus::Block, 3000);
        if (reply.type() == QDBusMessage::ReplyMessage) return 0;
        qWarning(uiText("Не удалось передать файлы плееру: %s"), qPrintable(reply.errorMessage()));
        return 1;
    }
    // Вторая копия может быть запущена без сессионной шины.
    QLockFile lock(QStandardPaths::writableLocation(QStandardPaths::RuntimeLocation) + "/ru.pereliv.blik.lock");
    if (!lock.tryLock()) {
        qWarning(uiText("Не удалось занять файл блокировки плеера (%d)"), int(lock.error()));
        return 1;
    }
    // Запускатель 0.1.1 держит этот flock даже на другой шине D-Bus.
    // Файл не удаляем: обе версии должны блокировать один и тот же inode.
    const auto runtime = qgetenv("XDG_RUNTIME_DIR");
    const auto legacyPath = (runtime.isEmpty() ? QByteArray("/tmp") : runtime)
        + "/pereliv-" + QByteArray::number(getuid()) + ".lock";
    const int legacy = ::open(legacyPath.constData(), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (legacy < 0) {
        qWarning(uiText("Не удалось открыть файл блокировки 0.1.1: %s"), std::strerror(errno));
        return 1;
    }
    const auto releaseLegacy = qScopeGuard([legacy] { ::close(legacy); });
    if (::flock(legacy, LOCK_EX | LOCK_NB) != 0) {
        qWarning(uiText("Не удалось занять профиль. Закрой другой плеер: %s"), std::strerror(errno));
        return 1;
    }
    const int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (fd >= 0) {
        auto *stop = new QSocketNotifier(fd, QSocketNotifier::Read, &app);
        QObject::connect(stop, &QSocketNotifier::activated, &app, [stop] {
            stop->setEnabled(false);
            QCoreApplication::exit(0);
        });
        exitFd = fd;
        std::signal(SIGTERM, requestExit);
    } else qWarning(uiText("Не удалось подготовить сохранение при SIGTERM: %s"), std::strerror(errno));
    Window window(paths);
    launcher.window = &window;
    const int result = app.exec();
    launcher.window = nullptr;
    return result;
}

// Сначала деструкторы сохраняют сессию и отпускают блокировки. Тот же процесс
// сохраняет монтирование AppImage. Не открываем повторно файлы из аргументов.
int main(int argc, char **argv) {
    const int result = runPlayer(argc, argv);
    if (result != restartForLanguage) return result;
    ::execl("/proc/self/exe", argv[0], static_cast<char *>(nullptr));
    qWarning("%s: %s", uiText("Не удалось перезапустить плеер"), std::strerror(errno));
    return 1;
}
