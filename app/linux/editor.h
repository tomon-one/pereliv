#pragma once
#include "language.h"
#include "catalog.h"
#include <QApplication>
#include <QBuffer>
#include <QCheckBox>
#include <QDesktopServices>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFormLayout>
#include <QImageReader>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QPointer>
#include <QPushButton>
#include <QThreadPool>
#include <QStackedWidget>
#include <QTabBar>
#include <QScrollArea>
#include <QGraphicsOpacityEffect>

inline void readPicture(const QString &file, const QByteArray &image, std::function<void(QByteArray,QString)> done) {
    QByteArray raw = image;
    if (!file.isEmpty()) {
        QFile input(file);
        if (!input.open(QIODevice::ReadOnly)) return done({}, input.errorString());
        raw = input.read((32 << 20) + 1);
        if (input.error() != QFileDevice::NoError) return done({}, input.errorString());
    }
    size_t size = 0;
    auto *bytes = blik_prepare_cover(viewOf(raw), &size);
    if (!bytes) return done({}, QString::fromUtf8(pereliv_error()));
    QByteArray data(reinterpret_cast<const char *>(bytes), size);
    pereliv_free_bytes(bytes, size);
    done(data, {});
}

// Храним один снимок Rust и байт выбора на строку. Имена нужны только видимым строкам.
inline void editMark(QPainter &p,QRect mark,const QPalette &palette,bool on) {
    const auto ink=palette.windowText().color();
    p.setPen(QPen(on ? ink : ui::secondary(ink.lightness()>128),1.2));
    p.setBrush(on ? QBrush(ink) : Qt::NoBrush);
    p.drawRoundedRect(mark,4,4);
    if (on) p.drawPixmap(mark.topLeft(),glyph("check",ink.lightness()>128 ? QColor("#111e2a") : QColor(Qt::white),18,p.device()->devicePixelRatioF()));
}

// Одинаковые две строки в каталоге и предпросмотре переименования.
class EditRows final : public QStyledItemDelegate {
    const QPalette colors;
    const bool files;
public:
    EditRows(QListView &view,const QPalette &palette,bool rename=false)
        : QStyledItemDelegate(&view),colors(palette),files(rename) {
        view.setItemDelegate(this);
        view.setMouseTracking(true);
        view.setUniformItemSizes(true);
        view.setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        view.setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
        view.setStyleSheet("QListView {background:transparent;border:none;outline:none}");
    }
    QSize sizeHint(const QStyleOptionViewItem &,const QModelIndex &) const override { return {80,files ? 48 : 52}; }
    bool editorEvent(QEvent *e,QAbstractItemModel *model,const QStyleOptionViewItem &opt,const QModelIndex &i) override {
        if (files && e->type()==QEvent::MouseButtonRelease &&
            static_cast<QMouseEvent *>(e)->button()==Qt::LeftButton && opt.rect.contains(static_cast<QMouseEvent *>(e)->pos()))
            return model->setData(i,i.data(Qt::CheckStateRole)==Qt::Checked ? Qt::Unchecked : Qt::Checked,Qt::CheckStateRole);
        return QStyledItemDelegate::editorEvent(e,model,opt,i);
    }
    void paint(QPainter *p,const QStyleOptionViewItem &opt,const QModelIndex &i) const override {
        const auto fg=colors.windowText().color();
        const bool dark=fg.lightness()>128;
        const auto muted=ui::secondary(dark);
        const auto check=i.data(Qt::CheckStateRole);
        const bool blocked=files && !check.isValid();
        const bool selected=!files && (opt.state & QStyle::State_Selected);
        const auto r=opt.rect.adjusted(0,1,0,-1);
        p->save();
        p->setRenderHint(QPainter::Antialiasing);
        if (!blocked && (selected || opt.state & (QStyle::State_MouseOver|QStyle::State_HasFocus))) {
            auto tint=fg;
            tint.setAlpha(selected ? ui::selected : ui::hover);
            p->setPen(Qt::NoPen);
            p->setBrush(tint);
            p->drawRoundedRect(r,8,8);
        }
        const int cy=r.y()+r.height()/2;
        if (check.isValid()) {
            const QRect mark(r.right()-28,cy-9,18,18);
            const bool on=check.toInt()==Qt::Checked;
            editMark(*p,mark,colors,on);
            if (!on) p->setOpacity(.55);
        }
        const int side=files ? 32 : 40;
        const QRect art(r.x()+8,cy-side/2,side,side);
        const auto icon=i.data(Qt::DecorationRole).value<QIcon>();
        const auto title=i.data().toString();
        p->save();
        coverClip(*p,art,5);
        if (icon.isNull()) noCover(*p,art,title,dark);
        else icon.paint(p,art);
        p->restore();
        const int x=art.right()+11, width=r.right()-x-(files ? 38 : 6);
        auto ink=colors.link().color();
        if (qAbs(ink.lightness()-colors.window().color().lightness())<90) ink=fg;
        caption(*p,{x,cy-17,width,18},title,selected ? ink : fg,13,selected || files);
        auto note=i.data(Qt::UserRole).toString();
        const auto source=i.data(Qt::UserRole+1).toString();
        if (!source.isEmpty()) {
            auto font=opt.font;
            font.setPixelSize(12);
            font.setWeight(QFont::Medium);
            const QFontMetrics metrics(font);
            const auto suffix=" · "+source;
            note=metrics.elidedText(note,Qt::ElideRight,qMax(0,width-metrics.horizontalAdvance(suffix)-3));
            note=note.isEmpty() ? source : note+suffix;
        }
        caption(*p,{x,cy,width,17},note,blocked ? ui::danger(dark) : muted,12);
        p->restore();
    }
};

class FileNames final : public QAbstractListModel {
    const BlikPlan *plan;
public:
    QHash<QString,QIcon> covers;
    QByteArray selected;
    int count;

    FileNames(const BlikPlan *plan, QByteArray flags)
        : plan(plan), selected(std::move(flags)), count(selected.count(char(1))) {}

    int rowCount(const QModelIndex &parent = {}) const override { return parent.isValid() ? 0 : selected.size(); }
    Qt::ItemFlags flags(const QModelIndex &i) const override {
        if (!i.isValid() || selected.at(i.row()) == 2) return Qt::NoItemFlags;
        return Qt::ItemIsEnabled | Qt::ItemIsSelectable | Qt::ItemIsUserCheckable;
    }
    QVariant data(const QModelIndex &i, int role) const override {
        if (!i.isValid()) return {};
        if (role == Qt::CheckStateRole && selected.at(i.row()) != 2)
            return selected.at(i.row()) ? Qt::Checked : Qt::Unchecked;
        if (role!=Qt::DisplayRole && role!=Qt::ToolTipRole && role!=Qt::DecorationRole && role!=Qt::UserRole) return {};
        const auto row = blik_plan_row(plan, i.row());
        const auto path = QString::fromUtf8(row.path.data, row.path.len);
        if (role==Qt::DecorationRole) return covers.value(path);
        const auto file=path.section('/',-1);
        const auto dest=QString::fromUtf8(row.stem.data,row.stem.len)+"."+file.section('.',-1);
        const auto reason=QString::fromUtf8(row.error.data,row.error.len);
        if (role==Qt::ToolTipRole) return (path+" → "+(row.error.len ? reason : dest)).toHtmlEscaped();
        if (role==Qt::UserRole) return row.error.len ? reason : file;
        return row.error.len ? file : dest;
    }
    bool setData(const QModelIndex &i, const QVariant &value, int role) override {
        if (role != Qt::CheckStateRole || !(flags(i) & Qt::ItemIsUserCheckable)) return false;
        const char on = value.toInt() == Qt::Checked;
        if (selected.at(i.row()) == on) return false;
        selected[i.row()] = on;
        count += on ? 1 : -1;
        emit dataChanged(i, i, {role});
        return true;
    }
};

class TrackEditor final : public PanelDialog {
    class Surface final : public QWidget {
        QPixmap backdrop;
        QColor panel;
    public:
        Surface(QWidget *owner,QSize size,QColor color,double veil) : panel(color) {
            if (veil>=1) return;
            QRect area(QPoint(),size);
            area.moveCenter(owner->rect().center());
            backdrop=owner->grab(area).scaled(size/48,Qt::IgnoreAspectRatio,Qt::SmoothTransformation);
            panel.setAlphaF(qBound(0.,veil,1.));
        }
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            p.setRenderHint(QPainter::Antialiasing);
            const auto r=rect().adjusted(0,0,-1,-1);
            auto border=palette().windowText().color();
            border.setAlpha(25);
            glassPanel(p,r,16,panel,border,backdrop);
        }
    };
    Catalog *catalog;
    QThreadPool &pool;
    QIcon original;
    Artwork picture;
    QLabel message;
    QPushButton restore{uiText("Вернуть обложку")}, remove{uiText("Убрать обложку")};
    bool embedded=false;
    void showPicture(const QImage &image) {
        picture.name=fields[0].text();
        picture.setImage(image);
        restore.setVisible(!jpeg.isNull());
        remove.setVisible(jpeg.isNull() ? embedded : !jpeg.isEmpty());
    }
    // Надпись поднимается над полем. Высота строки и положение текста не меняются.
    class Field final : public QWidget {
        QLineEdit &edit;
        QVariantAnimation lift;
        const bool motion;
        void sync() {
            const bool raised=edit.hasFocus() || !edit.text().isEmpty();
            const int end=raised ? lift.duration() : 0;
            lift.setDirection(raised ? QAbstractAnimation::Forward : QAbstractAnimation::Backward);
            if (!motion || !isVisible()) lift.setCurrentTime(end);
            else if (lift.currentTime()!=end && lift.state()!=QAbstractAnimation::Running) lift.start();
            update();
        }
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            p.setRenderHint(QPainter::Antialiasing);
            auto ink=palette().windowText().color();
            auto fill=ink;
            fill.setAlpha(16);
            p.setBrush(fill);
            const auto t=lift.currentValue().toDouble();
            const auto active=palette().link();
            const auto label=edit.accessibleName();
            p.setPen(Qt::NoPen);
            const QRectF box(.5,8.5,width()-1,35);
            p.drawRoundedRect(box,8,8);
            if (edit.hasFocus()) {
                p.save();
                auto f=font();
                f.setPixelSize(12);
                f.setWeight(QFont::DemiBold);
                const int gap=qRound(t*(QFontMetrics(f).horizontalAdvance(label)+8));
                p.setClipRegion(QRegion(rect()).subtracted(QRect(12,6,gap,5)));
                p.setBrush(Qt::NoBrush);
                p.setPen(QPen(active,1));
                p.drawRoundedRect(box,8,8);
                p.restore();
            }
            const auto hint=palette().placeholderText().color();
            const QColor labelColor(qRound(hint.red()+(ink.red()-hint.red())*t),
                                    qRound(hint.green()+(ink.green()-hint.green())*t),
                                    qRound(hint.blue()+(ink.blue()-hint.blue())*t));
            caption(p,{16,qRound(16*(1-t)),width()-32,qRound(20-4*t)},label,
                    labelColor,qRound(16-4*t),t>.5);
        }
    public:
        Field(QLineEdit &line,bool animate,const QString &suffix) : edit(line),motion(animate) {
            setFixedHeight(44);
            setObjectName("field");
            auto *layout=new QHBoxLayout(this);
            layout->setContentsMargins(0,8,0,0);
            layout->addWidget(&edit,1);
            if (!suffix.isEmpty()) {
                auto *ext=new QLabel(suffix);
                ext->setTextFormat(Qt::PlainText);
                ext->setObjectName("extension");
                ext->setMaximumWidth(110);
                layout->addWidget(ext);
            }
            lift.setStartValue(0.);
            lift.setEndValue(1.);
            lift.setDuration(150);
            lift.setEasingCurve(QEasingCurve::OutCubic);
            connect(&lift,&QVariantAnimation::valueChanged,this,[this]{update();});
            connect(&edit,&QLineEdit::textChanged,this,[this]{sync();});
            connect(qApp,&QApplication::focusChanged,this,[this](QWidget *old,QWidget *now){
                if (old==&edit || now==&edit) sync();
            });
            sync();
        }
    };
    QLineEdit fields[6];
    QVariantAnimation searching, settleSearch;
    QPointF searchOffset;
    QPushButton search, apply{uiText("Применить")}, buy{uiText("Где купить")};
    SmoothView<QListWidget> results;
    class FieldChoice final : public QCheckBox {
        bool hitButton(const QPoint &at) const override { return rect().contains(at); }
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            p.setRenderHint(QPainter::Antialiasing);
            auto ink=palette().windowText().color();
            if (hasFocus() || underMouse()) {
                auto tint=ink;
                tint.setAlpha(ui::hover);
                p.setPen(Qt::NoPen);
                p.setBrush(tint);
                p.drawRoundedRect(rect(),8,8);
            }
            editMark(p,{8,(height()-18)/2,18,18},palette(),isChecked());
            caption(p,rect().adjusted(36,0,-6,0),text().replace("&&","&"),ink,13);
        }
    } take[5];
    QDialogButtonBox buttons;
    QJsonArray rows;
    QJsonObject choice;
    const QStringList keys{"title", "artist", "album", "year"};
    const QStringList names{uiText("Название"), uiText("Исполнитель"), uiText("Альбом"), uiText("Год"), uiText("Жанр"), uiText("Имя файла")};
    int query = 0, selection = 0;
    bool saving = false;
    const bool animateSearch;
    const bool tips;

    // Ответы сети и преобразования приходят на разных потоках. Окно проверяем только на GUI.
    template<class F> Catalog::Done reply(F callback) {
        return [guard = QPointer<TrackEditor>(this), callback](QByteArray data, QString error) {
            QMetaObject::invokeMethod(qApp, [guard, callback = callback, data, error]() mutable {
                if (guard) callback(data, error);
            });
        };
    }

    void detail(qint64 album, const QString &image, bool full, Catalog::Done done) {
        QMetaObject::invokeMethod(catalog, [net = catalog, album, image, full, done] {
            net->detail(album, image.toUtf8(), full, done);
        });
    }

    void applyFields() {
        for (int i = 0; i < 4; ++i)
            if (take[i].isChecked()) fields[i].setText(choice[keys[i]].toString());
        results.clearSelection();
    }

    static QPixmap preview(QByteArray data, QSize target, int limit) {
        if (!data.startsWith("\xff\xd8") && !data.startsWith("\x89PNG") &&
            !(data.startsWith("RIFF") && data.mid(8, 4) == "WEBP")) return {};
        QBuffer buffer(&data);
        buffer.open(QIODevice::ReadOnly);
        QImageReader reader(&buffer);
        const auto size = reader.size();
        if (size.isEmpty() || size.width() > limit || size.height() > limit) return {};
        reader.setScaledSize(size.scaled(target, Qt::KeepAspectRatio));
        return QPixmap::fromImage(reader.read());
    }

    void prepare(const QByteArray &image, const QString &file = {}) {
        setEnabled(false);
        message.setText(uiText("Подготовка обложки…"));
        auto done = reply([this, file](QByteArray data, QString error) {
            setEnabled(true);
            message.setText(error);
            if (!error.isEmpty()) return;
            jpeg = data;
            showPicture(preview(data,picture.size(),1000).toImage());
            if (file.isEmpty()) applyFields();
        });
        pool.start([done, file, image] {
            readPicture(file, image, done);
        });
    }

    void clearChoice() {
        ++selection;
        for (auto &check : take) { check.hide(); check.setChecked(false); }
        apply.hide();
        buy.hide();
        choice = {};
    }

    void choose(QJsonObject row) {
        choice = row;
        bool any = false;
        for (int i = 0; i < 4; ++i) {
            const auto value = row[keys[i]].toString();
            if (value.isEmpty() || value == fields[i].text().trimmed()) continue;
            const auto label = names[i] + " — " + value;
            take[i].setText(QString(label).replace("&","&&"));
            if (tips) take[i].setToolTip(label);
            take[i].setChecked(true);
            take[i].show();
            any = true;
        }
        take[4].setVisible(row["cover"].isString());
        apply.setVisible(any || row["cover"].isString());
        buy.setVisible(row["page"].isString());
        message.setText(any ? "" : uiText("Теги совпадают"));
    }

    void find() {
        clearChoice();
        results.clear();
        search.setEnabled(false);
        if (animateSearch) searching.start();
        message.setText(uiText("Поиск в каталогах…"));
        auto done = reply([this, id = ++query](QByteArray data, QString error) {
            if (animateSearch) {
                searching.stop();
                settleSearch.setStartValue(searchOffset);
                settleSearch.start();
            } else search.setEnabled(true);
            if (!error.isEmpty()) return message.setText(error);
            const auto result = QJsonDocument::fromJson(data).object();
            rows = result["rows"].toArray();
            if (rows.isEmpty()) return message.setText(uiText("В каталогах трек не нашёлся"));
            message.setText(result["remixes"].toBool() ? uiText("В каталогах только ремиксы и переделки") : "");
            QHash<QString, QList<int>> thumbs;
            for (int i = 0; i < rows.size(); ++i) {
                const auto row = rows.at(i).toObject();
                QStringList info;
                for (auto key : {"album", "year"})
                    if (row[key].isString()) info.append(row[key].toString());
                auto *item=new QListWidgetItem(row["title"].toString()+" — "+row["artist"].toString(),&results);
                item->setData(Qt::UserRole,info.join(" · "));
                item->setData(Qt::UserRole+1,row["source"].toString());
                info.append(row["source"].toString());
                item->setData(Qt::AccessibleDescriptionRole,info.join(" · "));
                if (tips) item->setToolTip((item->text()+"\n"+info.join(" · ")).toHtmlEscaped());
                if (row["thumb"].isString()) thumbs[row["thumb"].toString()].append(i);
            }
            for (auto it = thumbs.cbegin(); it != thumbs.cend(); ++it) {
                detail(0, it.key(), false, reply([this, id, indices = it.value()](QByteArray data, QString) {
                    if (query != id || data.isEmpty()) return;
                    const QIcon icon(preview(data, results.iconSize(), 512));
                    for (int i : indices) results.item(i)->setIcon(icon);
                }));
            }
        });
        auto artist = fields[1].text().trimmed().toUtf8(), title = fields[0].text().trimmed().toUtf8();
        if (artist.isEmpty() && title.isEmpty()) title = fields[5].text().toUtf8();
        QMetaObject::invokeMethod(catalog, [net = catalog, artist, title, done] {
            net->search(artist, title, false, done);
        });
    }

public:
    QByteArray jpeg; // null — оставить, пустая строка — убрать
    std::function<void(QByteArray)> save;

    TrackEditor(QWidget *parent, const QPalette &pal, Catalog *net, QThreadPool &pool, const QByteArray &snapshot,
                const QIcon &icon, bool apple, bool tips,bool motion,int seconds,double veil,const QString &accent)
        : PanelDialog(parent), catalog(net), pool(pool), original(icon), animateSearch(motion), tips(tips) {
        setWindowTitle(uiText("Изменить трек"));
        setAttribute(Qt::WA_DeleteOnClose);
        if (net) connect(this, &QObject::destroyed, net, &QObject::deleteLater);
        const auto info = QJsonDocument::fromJson(snapshot).object();
        setWindowFlag(Qt::FramelessWindowHint);
        setAttribute(Qt::WA_TranslucentBackground);
        const bool wide=parent->width()>=720;
        const QFileInfo path(info["path"].toString());
        const auto tagsArray=info["fields"].toArray();
        const auto title=tagsArray.at(0).toString().isEmpty() ? path.completeBaseName() : tagsArray.at(0).toString();
        setStyleSheet(QString(R"(
            QDialog {background:transparent}
            #save {background:%2;color:%1;font-size:13px;font-weight:600;padding:3px 12px}
            #title {font-size:16px;font-weight:600}
            #editorHint {color:%3;font-size:12px}
            #field QLineEdit {background:transparent;border:none;padding:0 14px;font-size:16px;font-weight:500;letter-spacing:0.35px}
            #extension {color:%3;padding-right:16px}
            #fact {color:%3}
            QTabBar {border-bottom:1px solid %4}
            QTabBar::tab {background:transparent;border:none;padding:12px 0;margin:0 12px;color:%3;font-weight:600}
            QTabBar::tab:!selected {background:transparent;border-bottom:2px solid transparent;color:%3}
            QPushButton:disabled {color:%3;background:transparent;border:1px solid %4}
            QToolButton:focus {border:none}
            QToolButton:hover {background:%4}
            QPushButton#pick {border:1px solid %4;background:transparent;padding:2px 15px}
            QPushButton#pick:disabled {color:%6}
            QPushButton:flat {background:transparent;padding:3px 15px}
            QPushButton#pick:hover {background:%4}
            QTabBar::tab:selected {border-bottom:2px solid %5;color:%2}
            QScrollArea,QStackedWidget {background:transparent;border:0}
            #divider {background:%4}
            QPushButton {font-weight:600;font-size:13px}
        )").arg(pal.window().color().name(),pal.windowText().color().name(),
                 pal.placeholderText().color().name(),
                 ui::rule(pal.windowText().color().lightness()>128),accent,pal.window().color().lightness()<128 ? "#747984" : "#86888c"));
        setPalette(pal);
        auto *outer=new QVBoxLayout(this);
        outer->setContentsMargins(0,0,0,0);
        resize(qMin(wide ? 760 : 520,parent->width()-32),qMin(620,parent->height()-48));
        auto *surface=new Surface(parent,size(),pal.window().color(),veil);
        outer->addWidget(surface);
        auto *box=new QVBoxLayout(surface);
        box->setContentsMargins(8,10,8,8);
        box->setSpacing(0);
        auto *header=new QHBoxLayout;
        auto *close=new QToolButton;
        close->setFixedSize(32,32);
        close->setIcon(glyph("close",pal.placeholderText().color(),18,devicePixelRatioF()));
        close->setAccessibleName(uiText("Закрыть"));
        connect(close,&QToolButton::clicked,this,&TrackEditor::reject);
        header->addWidget(close);
        header->addSpacing(5);
        auto *labels=new QVBoxLayout;
        labels->setSpacing(2);
        auto *name=new QLabel;
        name->setObjectName("title");
        name->setTextFormat(Qt::PlainText);
        name->setText(name->fontMetrics().elidedText(title,Qt::ElideRight,qMax(90,qMin(parent->width()-270,400))));
        labels->addWidget(name);
        auto *caption=new QLabel(uiText("Изменить трек"));
        caption->setObjectName("editorHint");
        labels->addWidget(caption);
        header->addLayout(labels,1);
        auto *saveButton=buttons.addButton(uiText("Сохранить"),QDialogButtonBox::AcceptRole);
        saveButton->setObjectName("save");
        saveButton->setFixedHeight(24);
        header->addWidget(&buttons);
        saveButton->ensurePolished();
        saveButton->setFixedWidth(qMax(110,saveButton->fontMetrics().horizontalAdvance(saveButton->text())+32));
        header->addSpacing(4);
        box->addLayout(header);
        box->addSpacing(11);
        auto *tabs=new QTabBar;
        tabs->setExpanding(false);
        tabs->setDrawBase(false);
        tabs->addTab(uiText("Теги"));
        tabs->addTab(uiText("Файл"));
        box->addWidget(tabs);
        auto *pages=new QStackedWidget;
        box->addWidget(pages,1);
        auto page=[pages,motion] {
            auto *scroll=new SmoothView<QScrollArea>;
            scroll->smooth=motion;
            auto *body=new QWidget;
            scroll->setWidgetResizable(true);
            scroll->setWidget(body);
            scroll->viewport()->setAutoFillBackground(false);
            body->setAutoFillBackground(false);
            pages->addWidget(scroll);
            return body;
        };
        auto *tagPage=page();
        auto *filePage=page();
        auto *transition=new ViewChange(surface);
        transition->duration(150);
        connect(tabs,&QTabBar::currentChanged,pages,[pages,transition,motion](int i) {
            if (motion) transition->begin(*pages,i>pages->currentIndex());
            pages->setCurrentIndex(i);
        });
        auto *columns=new QBoxLayout(wide ? QBoxLayout::LeftToRight : QBoxLayout::TopToBottom,tagPage);
        columns->setContentsMargins(13,20,13,12);
        columns->setSpacing(12);
        auto *left=new QVBoxLayout;
        left->setSpacing(6);
        columns->addLayout(left,1);
        auto *coverRow=new QWidget;
        coverRow->setFixedHeight(96);
        auto *art=new QHBoxLayout(coverRow);
        art->setContentsMargins(0,0,0,0);
        left->addWidget(coverRow);
        left->addSpacing(4);
        picture.setFixedSize(96,96);
        picture.setPalette(pal);
        art->addWidget(&picture);
        art->setSpacing(0);
        art->addSpacing(12);
        auto *actions=new QVBoxLayout;
        actions->setSpacing(3);
        art->addLayout(actions);
        auto *pick=new QPushButton(uiText("Выбрать обложку…"));
        pick->setIcon(glyph("image",pal.windowText().color(),18,devicePixelRatioF()));
        pick->setIconSize(QSize(18,18));
        for (auto *button : {pick,&remove,&restore}) actions->addWidget(button,0,Qt::AlignLeft);
        actions->addStretch();
        pick->setObjectName("pick");
        remove.setFlat(true);
        restore.setFlat(true);
        art->addStretch();
        embedded=info["embedded"].toBool();
        connect(pick, &QPushButton::clicked, this, [this] {
            auto *file = new QFileDialog(this, uiText("Выбрать обложку"), {}, uiText("Обложки (*.jpg *.jpeg *.png *.webp)"));
            file->setAttribute(Qt::WA_DeleteOnClose);
            file->setFileMode(QFileDialog::ExistingFile);
            connect(file, &QFileDialog::fileSelected, this, [this](const QString &path) { prepare({}, path); });
            file->open();
        });
        connect(&remove,&QPushButton::clicked,this,[this]{ jpeg=""; showPicture({}); });
        connect(&restore,&QPushButton::clicked,this,[this]{
            jpeg=QByteArray();
            showPicture(original.pixmap(picture.size()).toImage());
        });
        auto tags=tagsArray;
        tags.append(path.completeBaseName());
        auto field=[this,&tags,motion,&path,&pal](int i) {
            const auto value=tags.at(i).toString();
            fields[i].setAccessibleName(names[i]);
            fields[i].setMaxLength(qMax(32767,int(value.size())));
            fields[i].setText(value);
            const auto suffix=i==5 && !path.suffix().isEmpty() ? "."+path.suffix() : QString{};
            auto *frame=new Field(fields[i],motion,suffix);
            frame->setPalette(pal);
            return frame;
        };
        for (int i=0;i<3;++i) left->addWidget(field(i));
        auto *details=new QHBoxLayout;
        details->setSpacing(8);
        auto *year=field(3);
        year->setFixedWidth(104);
        details->addWidget(year);
        details->addWidget(field(4),1);
        left->addLayout(details);
        showPicture(icon.pixmap(picture.size()).toImage());
        if (picture.name.isEmpty()) picture.name=title;
        connect(&fields[0],&QLineEdit::textChanged,this,[this](QString text){ picture.name=text; picture.update(); });
        left->addStretch();
        auto *file=new QVBoxLayout(filePage);
        file->setContentsMargins(8,10,8,12);
        file->setSpacing(0);
        file->addWidget(field(5));
        auto *suggest=new QPushButton(uiText("По тегам"));
        suggest->setFlat(true);
        suggest->setIcon(glyph("wand",pal.windowText().color(),18,devicePixelRatioF()));
        suggest->setIconSize(QSize(18,18));
        suggest->setFixedHeight(24);
        file->addWidget(suggest,0,Qt::AlignRight);
        file->addSpacing(14);
        auto *facts=new QFormLayout;
        facts->setVerticalSpacing(15);
        facts->setHorizontalSpacing(0);
        facts->setLabelAlignment(Qt::AlignLeft|Qt::AlignTop);
        file->addLayout(facts);
        auto fact=[facts](QString name,QString value) {
            auto *label=new QLabel;
            label->setTextFormat(Qt::PlainText);
            label->setText(value);
            label->setWordWrap(true);
            label->setMinimumHeight(17);
            label->setTextInteractionFlags(Qt::TextSelectableByMouse);
            auto *key=new QLabel(name);
            key->setObjectName("fact");
            key->setFixedWidth(110);
            facts->addRow(key,label);
        };
        fact(uiText("Папка"),path.absolutePath()+"/");
        fact(uiText("Формат"),path.suffix().toUpper());
        fact(uiText("Размер"),info["size_label"].toString());
        if (seconds>0) fact(uiText("Длительность"),QString::asprintf("%d:%02d",seconds/60,seconds%60));
        file->addStretch();
        connect(suggest, &QPushButton::clicked, this, [this] {
            fields[5].setText(QString::fromUtf8(takeString(blik_name_by_tags(
                viewOf(fields[1].text().toUtf8()), viewOf(fields[0].text().toUtf8())))));
        });
        auto *divider=new QWidget;
        divider->setObjectName("divider");
        divider->setAttribute(Qt::WA_StyledBackground);
        if (wide) divider->setFixedWidth(1); else divider->setFixedHeight(1);
        columns->addWidget(divider);
        auto *right=new QVBoxLayout;
        columns->addLayout(right,1);
        search.setText(uiText("Найти оригинал в каталогах"));
        search.setEnabled(net);
        search.setObjectName("pick");
        search.setIconSize(QSize(20,20));
        search.setFixedHeight(26);
        pick->setFixedHeight(24);
        right->setSpacing(8);
        right->addWidget(&search,0,Qt::AlignLeft);
        auto *hint=new QLabel(!net ? uiText("Интернет отключён в настройках") :
            apple ? uiText("Apple Music и Deezer: название, альбом, год и обложка оригинала.") :
                    uiText("Deezer: название, альбом, год и обложка оригинала."));
        hint->setObjectName("editorHint");
        hint->setWordWrap(true);
        right->addWidget(hint);
        auto frame=[this,ink=pal.windowText().color()](QPointF offset) {
            const auto ratio=search.devicePixelRatioF();
            // Субпиксельное движение на обычном экране, включая последние кадры.
            const auto scale=4*ratio;
            const auto globe=glyph("globe-search",ink,16,scale);
            QPixmap pix(qRound(20*scale),qRound(20*scale));
            pix.setDevicePixelRatio(scale);
            pix.fill(Qt::transparent);
            {
                QPainter p(&pix);
                p.setRenderHint(QPainter::SmoothPixmapTransform);
                p.drawPixmap(QPointF(2,2)+offset,globe);
            }
            pix=pix.scaled(qRound(20*ratio),qRound(20*ratio),Qt::IgnoreAspectRatio,Qt::SmoothTransformation);
            pix.setDevicePixelRatio(ratio);
            search.setIcon(pix);
        };
        frame({});
        if (net) {
            if (motion) {
                searching.setDuration(900);
                searching.setLoopCount(-1);
                searching.setStartValue(0.);
                searching.setEndValue(1.);
                connect(&searching,&QVariantAnimation::valueChanged,this,[this,frame](const QVariant &value) {
                    const double angle=value.toDouble()*6.28318530718;
                    searchOffset={2*std::sin(angle),1-std::cos(angle)};
                    frame(searchOffset);
                });
                settleSearch.setDuration(150);
                settleSearch.setEasingCurve(QEasingCurve::InOutSine);
                settleSearch.setEndValue(QPointF{});
                connect(&settleSearch,&QVariantAnimation::valueChanged,this,[frame](const QVariant &value) {
                    frame(value.toPointF());
                });
                connect(&settleSearch,&QVariantAnimation::finished,this,[this] {
                    searchOffset={};
                    search.setEnabled(true);
                });
            }
            connect(&search,&QPushButton::clicked,hint,&QWidget::hide);
            results.smooth=motion;
            results.setIconSize(QSize(40,40));
            new EditRows(results,pal);
            results.setMinimumHeight(104);
            right->addWidget(&results,1);
            for (auto &check : take) {
                check.setFixedHeight(24);
                check.setSizePolicy(QSizePolicy::Ignored,QSizePolicy::Fixed);
                right->addWidget(&check);
            }
            take[4].setText(uiText("Взять обложку"));
            right->addWidget(&apply);
            right->addWidget(&buy);
            clearChoice();
            connect(&search, &QPushButton::clicked, this, &TrackEditor::find);
            connect(&results, &QListWidget::itemSelectionChanged, this, [this] {
                clearChoice();
                auto *item = results.selectedItems().value(0);
                if (!item) return;
                auto row = rows.at(results.row(item)).toObject();
                const auto album = row["album_id"].toInteger();
                if (album <= 0) return choose(row);
                message.setText(uiText("Загрузка года выпуска…"));
                detail(album, {}, false, reply([this, id = selection, row](QByteArray year, QString) mutable {
                    if (id != selection) return;
                    if (!year.isEmpty()) row["year"] = QString::fromUtf8(year);
                    choose(row);
                }));
            });
            connect(&buy, &QPushButton::clicked, this, [this] {
                if (!QDesktopServices::openUrl(QUrl(choice["page"].toString(), QUrl::StrictMode)))
                    message.setText(uiText("Не удалось открыть страницу трека"));
            });
            connect(&apply, &QPushButton::clicked, this, [this] {
                if (!take[4].isChecked()) return applyFields();
                setEnabled(false);
                message.setText(uiText("Загрузка обложки…"));
                detail(0, choice["cover"].toString(), true, reply([this](QByteArray data, QString error) {
                    if (error.isEmpty()) return prepare(data);
                    setEnabled(true);
                    message.setText(uiText("Обложка из каталога — ") + error);
                }));
            });
        }
        else right->addStretch();
        message.setTextFormat(Qt::PlainText);
        message.setWordWrap(true);
        box->addWidget(&message);
        connect(&buttons, &QDialogButtonBox::accepted, this, [this, tags] {
            if (closing || saving) return;
            QJsonArray values;
            for (auto &field : fields) values.append(field.text());
            // Не прерывать расчёт ReplayGain, если ничего не поменялось.
            if (jpeg.isNull() && values == tags) return accept();
            saving = true;
            setEnabled(false);
            message.setText(uiText("Сохранение…"));
            save(QJsonDocument(values).toJson(QJsonDocument::Compact));
        });
        tabs->setFocus();
    }
    void reject() override { if (!saving) QDialog::reject(); }
    void failed(const QString &error) {
        saving = false;
        setEnabled(true);
        message.setText(error);
    }
};
