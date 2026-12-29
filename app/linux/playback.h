#pragma once
#include "language.h"
#include <QAccessible>
#include <QApplication>
#include <QDialog>
#include <QKeyEvent>
#include <QListView>
#include <QStyle>
#include <QMouseEvent>
#include <QPainter>
#include <QPainterPath>
#include <QSlider>
#include <QStyleOptionSlider>
#include <QScrollBar>
#include <QBasicTimer>
#include <QTimer>
#include <QScreen>
#include <QWindow>
#include <QRasterWindow>
#include <QPointer>
#include <QElapsedTimer>
#include <QRegularExpression>
#include <QToolButton>
#include <cmath>
#include <utility>
#include <QBitArray>
#include <QStyledItemDelegate>
#include <QPixmapCache>
#include <QBuffer>
#include <QGraphicsOpacityEffect>
#include <QVariantAnimation>
#include <QImageReader>
#include <QPushButton>
#include <QLabel>

namespace ui {
inline QColor secondary(bool dark) { return dark ? QColor("#b6b9c3") : QColor("#50525c"); }
inline QColor danger(bool dark) { return dark ? QColor("#ff7777") : QColor("#b72222"); }
inline QString rule(bool dark) { return dark ? "rgba(255,255,255,20)" : "rgba(0,0,0,23)"; }
inline constexpr int hover=23, selected=38;
}

// SVG и размеры из «Искры». В кэше только нужные цвета и масштаб экрана.
inline QPixmap glyph(QByteArray name, QColor color, int size, qreal scale) {
    const auto key = QString::fromLatin1(name) + color.name() + QString::number(size) + "/" + QString::number(scale);
    QPixmap icon;
    if (QPixmapCache::find(key, &icon)) return icon;
    const auto raw = blik_glyph({name.constData(),size_t(name.size())});
    QByteArray svg(raw.data,raw.len);
    if (name.startsWith("repeat")) svg.replace("</svg>", "<path d='M9 4.3L11.5 6.5 9 8.7 M15 15.3L12.5 17.5 15 19.7'/></svg>");
    svg.replace("currentColor",color.name().toLatin1());
    QBuffer bytes(&svg);
    bytes.open(QIODevice::ReadOnly);
    QImageReader reader(&bytes,"svg");
    int n = qRound(scale*size);
    reader.setScaledSize({n,n});
    icon = QPixmap::fromImage(reader.read());
    icon.setDevicePixelRatio(scale);
    QPixmapCache::insert(key,icon);
    return icon;
}

inline void caption(QPainter &p, QRect rect, const QString &text, QColor color, int size, bool bold = false, int align = Qt::AlignLeft) {
    if (rect.width() <= 0) return;
    auto font = p.font();
    font.setPixelSize(size);
    font.setWeight(bold ? QFont::DemiBold : QFont::Medium);
    p.setFont(font);
    p.setPen(color);
    p.drawText(rect, align | Qt::AlignVCenter | Qt::TextSingleLine, p.fontMetrics().elidedText(text,Qt::ElideRight,rect.width()));
}

inline void coverClip(QPainter &p, QRect bounds, int r) {
    QPainterPath clip;
    clip.addRoundedRect(bounds,r,r);
    p.setClipPath(clip,Qt::IntersectClip);
}

inline void glassPanel(QPainter &p,QRect area,int radius,QColor panel,QColor edge,const QPixmap &backdrop) {
    if (!backdrop.isNull()) {
        p.save();
        coverClip(p,area,radius);
        p.setRenderHint(QPainter::SmoothPixmapTransform);
        p.drawPixmap(area,backdrop);
        p.restore();
    }
    p.setPen(edge);
    p.setBrush(panel);
    p.drawRoundedRect(area,radius,radius);
}

// NoCover из home/covers.dart. Цвет одинаков для всех размеров одной записи.
inline QColor coverColor(const QString &title, bool dark) {
    quint32 hash = 0x811c9dc5;
    for (QChar ch : title.toLower()) hash = (hash ^ ch.unicode()) * 0x01000193u;
    return QColor::fromHslF((hash%360)/360.,.45,dark ? .32 : .62);
}
inline QString coverLetter(const QString &title) {
    static const QRegularExpression first(R"([\p{L}\p{N}]\p{M}*)");
    const auto letter=first.match(title).captured();
    return letter.isEmpty() ? QStringLiteral("♪") : letter.toUpper();
}
inline void noCover(QPainter &p, QRect bounds, const QString &title, bool dark) {
    p.fillRect(bounds,coverColor(title,dark));
    caption(p,bounds,coverLetter(title),
            QColor(255,255,255,230),qRound(bounds.width()*.42),true,Qt::AlignCenter);
}

class CoverButton final : public QToolButton {
    QString name;
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        p.setRenderHint(QPainter::Antialiasing);
        p.setRenderHint(QPainter::SmoothPixmapTransform);
        coverClip(p,rect(),6);
        if (!icon().isNull()) p.drawPixmap(rect(),icon().pixmap(size(),devicePixelRatioF()));
        else noCover(p,rect(),name,palette().windowText().color().lightness()>128);
    }
public:
    void setTitle(QString title) { name=title; update(); }
};

// Один короткий переход. В покое ни кадров, ни сохранённого слоя.
inline int frameInterval(QScreen *screen) {
    const auto hz=screen ? screen->refreshRate() : 0;
    return hz>0 ? qBound(1,qRound(1000./hz),33) : 16;
}

// Один таймер для активных анимаций Qt. На паузе без движения он спит.
class FrameClock final : public QAnimationDriver {
    QTimer tick;
    QMetaObject::Connection rateChanged;
    void follow(QScreen *screen) {
        disconnect(rateChanged);
        tick.setInterval(frameInterval(screen));
        if (screen) rateChanged=connect(screen,&QScreen::refreshRateChanged,this,[this,screen] {
            tick.setInterval(frameInterval(screen));
        });
    }
public:
    FrameClock() {
        tick.setTimerType(Qt::PreciseTimer);
        follow(QApplication::primaryScreen());
        connect(this,&QAnimationDriver::started,this,[this]{ tick.start(); });
        connect(this,&QAnimationDriver::stopped,&tick,&QTimer::stop);
        connect(&tick,&QTimer::timeout,this,[this]{ advanceAnimation(); });
        install();
    }
    ~FrameClock() override { uninstall(); }
    void watch(QWindow *window) {
        follow(window->screen());
        connect(window,&QWindow::screenChanged,this,&FrameClock::follow);
    }
};

class Fade : public QVariantAnimation {
public:
    explicit Fade(QWidget *owner,int ms) {
        setDuration(ms);
        setStartValue(0.);
        setEndValue(1.);
        setEasingCurve(QEasingCurve::OutCubic);
        connect(this,&QVariantAnimation::valueChanged,owner,[owner]{ owner->update(); });
    }
    void restart(bool animate) {
        stop();
        if (animate) start();
    }
    double t() const { return state()==Running ? currentValue().toDouble() : 1.; }
};

inline QEasingCurve pageCurve() {
    QEasingCurve curve(QEasingCurve::BezierSpline);
    curve.addCubicBezierSegment({.215,.61},{.355,1},{1,1});
    return curve;
}

inline QEasingCurve tabCurve() {
    QEasingCurve curve(QEasingCurve::BezierSpline);
    curve.addCubicBezierSegment({.25,.1},{.25,1},{1,1});
    return curve;
}

// Карточки живут в окне плеера. Композитор не добавляет к ним второй переход.
class PanelDialog : public QDialog {
    class Dimmer final : public QWidget {
    public:
        using QWidget::QWidget;
        int opacity=102;
        double level=1;
        void paintEvent(QPaintEvent *) override {
            QPainter(this).fillRect(rect(),QColor(0,0,0,qRound(opacity*level)));
        }
    };
    class Reveal final : public QGraphicsEffect {
    public:
        double level=0;
        bool bottom=false;
        QRectF boundingRectFor(const QRectF &rect) const override {
            return rect.adjusted(0,0,0,bottom ? 12 : 5);
        }
        void draw(QPainter *p) override {
            if (level<=0) return;
            if (level>=1) return drawSource(p);
            QPoint pos;
            const auto frame=sourcePixmap(Qt::LogicalCoordinates,&pos,NoPad);
            const auto center=sourceBoundingRect().center();
            const auto scale=1.-.025*(1.-level);
            p->save();
            p->setRenderHint(QPainter::SmoothPixmapTransform);
            p->setOpacity(level);
            p->translate(center);
            p->scale(scale,scale);
            p->translate(-center);
            p->translate(0,(bottom ? 12 : 5)*(1.-level));
            p->drawPixmap(pos,frame);
            p->restore();
        }
    };
    QPointer<Dimmer> shade;
    QPointer<QWidget> previous;
    QVariantAnimation progress;
    int outcome=0;
    void animate(bool entering) {
        const double start=shade->level;
        progress.stop();
        auto *effect=new Reveal;
        effect->bottom=bottom;
        effect->level=start;
        setGraphicsEffect(effect);
        connect(&progress,&QVariantAnimation::valueChanged,effect,[this,effect](QVariant t) {
            shade->level=effect->level=t.toDouble();
            shade->update();
            effect->update();
        });
        progress.setStartValue(start);
        progress.setEndValue(entering ? 1. : 0.);
        progress.setDuration(entering ? 145 : qRound(105*start));
        progress.setEasingCurve(entering ? QEasingCurve::OutCubic : QEasingCurve::InQuad);
        progress.start();
    }
protected:
    bool bottom=false, closing=false;
    int dim=102;
    void resizeEvent(QResizeEvent *event) override {
        QDialog::resizeEvent(event);
        position();
    }
    bool focusNextPrevChild(bool next) override {
        auto *at=focusWidget();
        if (isWindow()) return QDialog::focusNextPrevChild(next);
        if (!at) at=this;
        auto *item=at;
        do {
            item=next ? item->nextInFocusChain() : item->previousInFocusChain();
            if (isAncestorOf(item) && item->isVisible() && item->isEnabled() && (item->focusPolicy() & Qt::TabFocus)) {
                item->setFocus(next ? Qt::TabFocusReason : Qt::BacktabFocusReason);
                break;
            }
        } while (item!=at);
        return true;
    }
public:
    using QDialog::QDialog;
    void position() {
        if (!shade) return;
        auto *owner=parentWidget();
        if (width()>owner->width() || height()>owner->height())
            resize(size().boundedTo(owner->size()));
        shade->setGeometry(owner->rect());
        shade->raise();
        const int space=owner->height()-height();
        move(qMax(0,(owner->width()-width())/2),qMax(0,bottom ? space-16 : space/2));
        raise();
    }
    void present(bool motion,bool dismissOutside) {
        auto *owner=parentWidget();
        if (minimumWidth()==maximumWidth() || !testAttribute(Qt::WA_Resized)) adjustSize();
        // В мини-режиме сохраняем доступ ко всем полям большого диалога.
        if (height()>owner->height() || width()>owner->width()) return QDialog::open();
        auto *initial=focusWidget();
        previous=owner->focusWidget();
        setParent(owner,Qt::Widget);
        shade=new Dimmer(owner);
        shade->opacity=dim;
        shade->setAttribute(Qt::WA_NoMousePropagation);
        if (dismissOutside) shade->installEventFilter(this);
        connect(this,&QObject::destroyed,shade,&QObject::deleteLater);
        connect(this,&QDialog::finished,this,[this] {
            shade->hide();
            if (previous && previous->isVisible()) previous->setFocus(Qt::OtherFocusReason);
        });
        position();
        if (!motion) progress.setDuration(0);
        else {
            shade->level=0;
            connect(&progress,&QVariantAnimation::finished,this,[this] {
                setGraphicsEffect(nullptr);
                if (closing) QDialog::done(outcome);
            });
        }
        shade->show();
        show();
        if (initial) initial->setFocus(Qt::OtherFocusReason);
        else setFocus(Qt::OtherFocusReason);
        if (motion) animate(true);
    }
    bool eventFilter(QObject *object,QEvent *event) override {
        if (object==shade && event->type()==QEvent::MouseButtonPress) { reject(); return true; }
        return QDialog::eventFilter(object,event);
    }
    void done(int result) override {
        if (closing) return;
        if (!shade || !isVisible() || !progress.duration()) return QDialog::done(result);
        closing=true;
        outcome=result;
        setAttribute(Qt::WA_TransparentForMouseEvents);
        animate(false);
    }
};

// Размер шапки постоянный. Поле получает фокус сразу, ещё до конца раскрытия.
class HeaderReveal final : public QVariantAnimation {
    QWidget &field;
    QGraphicsOpacityEffect *opacity=nullptr;
    void finish() {
        field.setVisible(open);
        field.clearMask();
        field.setGraphicsEffect(nullptr);
        opacity=nullptr;
    }
public:
    bool open=false;
    HeaderReveal(QWidget &widget,Qt::Orientation axis) : field(widget) {
        field.hide();
        setDuration(260);
        setEasingCurve(QEasingCurve::InOutCubic);
        setStartValue(0.);
        setEndValue(1.);
        connect(this,&QVariantAnimation::valueChanged,this,[this,axis](QVariant value) {
            if (!opacity) return;
            const auto t=value.toDouble();
            auto clip=field.rect();
            if (axis==Qt::Horizontal) clip.setWidth(qRound(clip.width()*t));
            else clip.setHeight(qRound(clip.height()*t));
            field.setMask(clip);
            opacity->setOpacity(t);
        });
        connect(this,&QVariantAnimation::finished,this,&HeaderReveal::finish);
    }
    void show(bool on,bool animate) {
        if (open==on && (animate || !opacity)) return;
        open=on;
        field.setAttribute(Qt::WA_TransparentForMouseEvents,!on);
        if (!animate) { stop(); finish(); return; }
        setDirection(on ? Forward : Backward);
        if (state()==Running) return;
        opacity=new QGraphicsOpacityEffect;
        opacity->setOpacity(on ? 0. : 1.);
        field.setGraphicsEffect(opacity);
        field.show();
        start();
    }
};

class ViewChange : public QWidget {
public:
    enum class Mode { Move, Blend, Text };
private:
    Mode mode=Mode::Move;
    Fade fade{this,260};
    QPixmap previous;
    int offset = 0;
    const bool sliding;
    class Incoming final : public QGraphicsEffect {
        ViewChange &transition;
        void draw(QPainter *p) override {
            const double t=transition.fade.t();
            if (t>=1) { drawSource(p); return; }
            if (transition.mode==Mode::Text && t<=.5) return;
            QPoint pos;
            const auto frame=sourcePixmap(Qt::LogicalCoordinates,&pos,NoPad);
            p->save();
            if (!transition.sliding) p->setOpacity(transition.mode==Mode::Text ? 2*t-1 : t);
            const auto dx=qRound(transition.offset*t)-transition.offset;
            p->drawPixmap(pos+QPoint(dx,0),frame);
            p->restore();
        }
    public:
        explicit Incoming(ViewChange &view) : transition(view) {
            connect(&view.fade,&QVariantAnimation::valueChanged,this,&QGraphicsEffect::update);
        }
    };
    QPointer<QWidget> target;
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        if (mode==Mode::Text && fade.t()>=.5) return;
        if (!sliding) p.setOpacity(mode==Mode::Text ? 1-2*fade.t() : 1-fade.t());
        p.drawPixmap(qRound(offset*fade.t()),0,previous);
    }
public:
    explicit ViewChange(QWidget *parent,bool slide=false) : QWidget(parent),sliding(slide) {
        hide();
        setAttribute(Qt::WA_TransparentForMouseEvents,!sliding);
        if (sliding) {
            fade.setDuration(300);
            fade.setEasingCurve(tabCurve());
        }
        connect(&fade,&QVariantAnimation::finished,this,[this]{
            hide(); previous={};
            if (target) { target->setGraphicsEffect(nullptr); target=nullptr; }
        });
    }
    ~ViewChange() override { if (target) target->setGraphicsEffect(nullptr); }
    void duration(int ms) { fade.setDuration(ms); }
    void begin(QWidget &body,bool forward,Mode kind=Mode::Move) {
        mode=kind;
        if (!sliding) fade.setEasingCurve(mode==Mode::Text ? QEasingCurve::InOutSine : QEasingCurve::InOutCubic);
        setGeometry(QRect(body.mapTo(parentWidget(),QPoint()),body.size()));
        offset=sliding ? width() : mode==Mode::Move ? qRound(width()*.035) : 0;
        if (forward) offset=-offset;
        if (target) target->setGraphicsEffect(nullptr);
        const auto scale=body.devicePixelRatioF();
        previous=QPixmap(body.size()*scale);
        previous.setDevicePixelRatio(scale);
        previous.fill(Qt::transparent);
        body.render(&previous,{},QRegion(),QWidget::DrawChildren);
        target=&body;
        body.setGraphicsEffect(new Incoming(*this));
        raise();
        show();
        fade.restart(true);
    }
};

namespace look {
// У диагонали концы лежат в углах окна. Радиус зависит от короткой стороны.
inline QBrush fit(const QBrush &brush, int slope, QRectF area) {
    if (slope<4 || !brush.gradient() || area.isEmpty()) return brush;
    QGradient g=slope==6 ? QGradient(QRadialGradient(area.center(),.9*qMin(area.width(),area.height())))
        : QGradient(QLinearGradient(slope==4 ? area.bottomLeft() : area.topLeft(),
                                    slope==4 ? area.topRight() : area.bottomRight()));
    g.setStops(brush.gradient()->stops());
    return g;
}
}

class Deck final : public QWidget {
    // Отдельная подложка. Движение волны не должно пересчитывать тень панели.
    class Shadow final : public QWidget {
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            p.setRenderHint(QPainter::Antialiasing);
            p.setPen(Qt::NoPen);
            const auto body=rect().adjusted(40,40,-40,-40);
            for (int i=39;i>=0;i-=2) {
                const int alpha=qRound(6*std::exp(-i*i/(2.*18*18)));
                p.setBrush(QColor(0,0,0,alpha));
                p.drawRoundedRect(body.adjusted(-i,-i,i,i),18+i,18+i);
            }
        }
    public:
        explicit Shadow(QWidget *owner) : QWidget(owner) { setAttribute(Qt::WA_TransparentForMouseEvents); }
    } shadow;
    bool mini=false;
    void resizeEvent(QResizeEvent *) override {
        if (mini) { clearMask(); return; }
        QPainterPath outline;
        outline.addRoundedRect(rect(),18,18);
        setMask(QRegion(outline.toFillPolygon().toPolygon()));
    }
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        if (mini) return;
        p.fillRect(rect(),background);
        if (glass.style()!=Qt::NoBrush) {
            const auto area=window()->rect().translated(-pos());
            p.fillRect(area,look::fit(glass,slope,area));
            QLinearGradient shade(0,0,0,height());
            shade.setColorAt(0,QColor(0,0,0,4));
            shade.setColorAt(.65,QColor(0,0,0,14));
            shade.setColorAt(1,QColor(0,0,0,11));
            p.fillRect(rect(),shade);
        }
        p.setRenderHint(QPainter::Antialiasing);
        p.setPen(QColor(160,170,190,40));
        p.drawRoundedRect(rect().adjusted(0,0,-1,-1),18,18);
    }
public:
    void overlay(bool on) {
        if (mini==on) return;
        mini=on;
        setAttribute(Qt::WA_OpaquePaintEvent,!on);
        layout()->setEnabled(!on);
        resizeEvent(nullptr);
        if (!on) { layout()->invalidate(); layout()->activate(); }
        update();
    }
    QColor background{"#111e2a"};
    QBrush glass;
    int slope=0;
    void stack() {
        shadow.setVisible(!mini);
        if (!mini) {
            shadow.setGeometry(geometry().adjusted(-40,-30,40,50));
            shadow.raise();
        }
        raise();
    }
    explicit Deck(QWidget *owner) : QWidget(owner),shadow(owner) { setAttribute(Qt::WA_OpaquePaintEvent); }
};

class Titles final : public QLabel {
    Fade fade{this,260};
    QString was, under;
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        auto top = rect();
        top.setHeight(18);
        top.moveTop(height()/2-17);
        const auto ink=mini ? QColor(Qt::white) : palette().windowText().color();
        const auto muted=mini ? QColor(255,255,255,184) : palette().placeholderText().color();
        const auto t=fade.t();
        if (t<1) {
            p.setOpacity(1-t);
            auto out=top.translated(0,-qRound(t*12));
            caption(p,out,was,ink,mini ? 15 : titleSize,true);
            caption(p,out.translated(0,16),under,muted,12);
            top.translate(0,qRound(12*(1-t)));
            p.setOpacity(t);
        }
        caption(p,top,first,ink,mini ? 15 : titleSize,true);
        caption(p,top.translated(0,16),mini && artistOnly ? second.section(" · ",0,0) : second,muted,12);
    }
public:
    int titleSize=13;
    bool mini=false, artistOnly=false;
    QString first, second;
    void change(QString name,QString desc,bool motion) {
        was=first; under=second;
        first=name; second=desc;
        fade.restart(motion && !was.isEmpty() && isVisible());
        update();
    }
};

#include "glyphs.h"

class TrackPainter final : public QStyledItemDelegate {
    QListView *view;
    const bool &motion;
    QPersistentModelIndex hovered, fading;
    QPoint pointer{-1,-1};
    QVariantAnimation hover;
    double from=0, remaining=0;
    double hoverLevel(const QModelIndex &index) const {
        if (!index.isValid()) return 0;
        const double t=hover.state()==QAbstractAnimation::Running ? hover.currentValue().toDouble() : 1.;
        return index==hovered ? from+(1-from)*t : index==fading ? remaining*(1-t) : 0.;
    }
    void repaintHover() {
        if (fading.isValid()) view->update(fading);
        if (hovered.isValid()) view->update(hovered);
    }
    void hoverAt(QPoint pos) {
        pointer=pos;
        const auto next=view->viewport()->rect().contains(pos) ? view->indexAt(pos) : QModelIndex{};
        if (next==hovered) return;
        const auto level=hoverLevel(next);
        remaining=hoverLevel(hovered);
        from=level;
        if (fading.isValid()) view->update(fading);
        hover.stop();
        fading=hovered;
        hovered=next;
        if (motion && view->isVisible()) hover.start();
        repaintHover();
    }
    bool eventFilter(QObject *object,QEvent *event) override {
        if (object==view->viewport()) {
            if (event->type()==QEvent::HoverMove || event->type()==QEvent::HoverEnter)
                hoverAt(static_cast<QHoverEvent *>(event)->position().toPoint());
            else if (event->type()==QEvent::HoverLeave || event->type()==QEvent::Hide)
                hoverAt({-1,-1});
            return false;
        }
        return QStyledItemDelegate::eventFilter(object,event);
    }
public:
    bool grid;
    std::function<int(int)> id;
    const QBitArray &favorites;
    const qint64 &current;
    int previous=-1;
    const QGradientStops &stops;
    double level=0, phase=0;
    mutable QPersistentModelIndex playing;
    QVariantAnimation focus;
    QRegion dirty;
    void select(int old, QRect from, QRect to) {
        focus.stop();
        previous = old;
        dirty = QRegion(from) + to;
        if (!dirty.isEmpty() && old>=0) focus.start();
    }
    TrackPainter(QListView *list, bool grid, std::function<int(int)> id, const QBitArray &fav, const qint64 &current,const QGradientStops &line,const bool &motion)
        : QStyledItemDelegate(list), view(list), motion(motion), grid(grid), id(id), favorites(fav), current(current), stops(line) {
        list->viewport()->setAttribute(Qt::WA_Hover);
        list->viewport()->installEventFilter(this);
        hover.setDuration(150);
        hover.setStartValue(0.);
        hover.setEndValue(1.);
        hover.setEasingCurve(QEasingCurve::OutCubic);
        connect(&hover,&QVariantAnimation::valueChanged,this,[this]{ repaintHover(); });
        auto refreshHover=[this] { if (pointer.x()>=0) hoverAt(pointer); };
        connect(list->verticalScrollBar(),&QScrollBar::valueChanged,this,refreshHover);
        connect(list->model(),&QAbstractItemModel::modelReset,this,refreshHover,Qt::QueuedConnection);
        focus.setDuration(220);
        focus.setStartValue(0.);
        focus.setEndValue(1.);
        focus.setEasingCurve(QEasingCurve::OutCubic);
        connect(&focus,&QVariantAnimation::valueChanged,list,[this,list]{ list->viewport()->update(dirty); });
    }
    QSize sizeHint(const QStyleOptionViewItem &, const QModelIndex &idx) const override {
        return idx.data(Qt::SizeHintRole).toSize();
    }
    static constexpr int gridInset = 8;
    static constexpr int rowInset = 8;
    static int rowPadding(int height) {
        // У двух строк подписи верхний край на 17 пикселей выше центра.
        return height < 40 ? rowInset : qMin(rowInset, height/2-17);
    }
    static QRect heart(QRect r, bool grid) {
        return grid ? QRect(r.right()-47,r.top()+10,36,36) : QRect(r.right()-79,r.center().y()-17,36,36);
    }
    void paint(QPainter *painter, const QStyleOptionViewItem &opt, const QModelIndex &idx) const override {
        auto &p = *painter;
        const int row = id(idx.row());
        const bool active = row == current;
        const bool liked = row >= 0 && row < favorites.size() && favorites.testBit(row);
        const auto text = idx.data().toString();
        const auto icon = idx.data(Qt::DecorationRole).value<QIcon>();
        const auto r = opt.rect;
        const auto fg = opt.palette.windowText().color(), muted = opt.palette.placeholderText().color();
        const auto accent = opt.palette.link().color();
        const int side = grid ? r.width()-2*gridInset : qBound(20,r.height()-2*rowInset,48);
        const int digits = QString::number(idx.model()->rowCount()).size();
        const auto art = grid ? QRect(r.x()+gridInset,r.y()+gridInset,side,side)
            : QRect(r.x()+30+8*digits,r.y()+(r.height()-side)/2,side,side);
        const auto mark = heart(r,grid);
        auto glass = fg;
        const auto t=focus.state()==QAbstractAnimation::Running ? focus.currentValue().toDouble() : 1.;
        const double selected=active ? t : row==previous ? 1-t : 0;
        const double over=hoverLevel(idx);
        const double lit=(opt.state & QStyle::State_HasFocus) && !active ? 1. : over;
        p.save();
        p.setRenderHint(QPainter::Antialiasing);
        p.setRenderHint(QPainter::SmoothPixmapTransform);
        p.setPen(Qt::NoPen);
        if (lit>0 || (!grid && selected>0)) {
            glass.setAlpha(qRound(ui::hover*lit+(grid ? 0 : 26*selected)));
            p.setBrush(glass);
            if (grid) p.drawRoundedRect(r.adjusted(2,2,-2,-2),12,12);
            else {
                p.drawRoundedRect(r.adjusted(8,3,-4,-3),8,8);
                if (active) p.fillRect(r.x()+8,r.y()+r.height()/4+3,2,r.height()/2-6,accent);
            }
        }
        glass.setAlpha(15);
        p.save();
        coverClip(p,art,grid ? 8 : 5);
        if (icon.isNull()) {
            if (text.isEmpty()) p.fillRect(art,glass);
            else noCover(p,art,text.section('\n',0,0),fg.lightness()>128);
        } else {
            auto pix = icon.pixmap(QSize(side,side),p.device()->devicePixelRatioF());
            p.drawPixmap(art,pix);
        }
        if (grid && over>0) p.fillRect(art,QColor(255,255,255,qRound(16*over)));
        p.restore();
        if (grid) {
            if (active) {
                if (playing!=idx) playing=idx;
                QLinearGradient border(art.topLeft(),art.bottomRight());
                border.setStops(stops);
                p.setPen(QPen(QBrush(border),3));
                p.setBrush(Qt::NoBrush);
                p.drawRoundedRect(QRectF(art).adjusted(1.5,1.5,-1.5,-1.5),7,7);
                p.setPen(Qt::NoPen);
                auto badge = QRect(art.x()+8,art.bottom()-34,26,26);
                QLinearGradient fill(badge.topLeft(),badge.topRight());
                fill.setStops(stops);
                p.setBrush(fill);
                p.drawRoundedRect(badge,8,8);
                const auto ink=view->palette().color(QPalette::BrightText);
                p.setPen(QPen(ink,1.3,Qt::SolidLine,Qt::RoundCap));
                for (int i=0;i<5;++i) {
                    const double h=(1.4+(2-qAbs(i-2))*1.3)*(.8+level*(.5+.35*std::sin(phase*4-i)));
                    const double x=badge.x()+13+(i-2)*16./6, mid=badge.y()+13;
                    p.drawLine(QPointF(x,mid-h),QPointF(x,mid+h));
                }
            }
            caption(p,{art.x(),art.bottom()+8,side,18},text.section('\n',0,0),fg,13,true);
            caption(p,{art.x(),art.bottom()+25,side,16},text.section('\n',1),muted,12);
        } else {
            const int x=art.right()+12, y=r.y()+r.height()/2;
            caption(p,{r.x()+10,r.y(),art.x()-r.x()-20,r.height()},QString::number(idx.row()+1),muted,12,false,Qt::AlignRight);
            const int span=mark.left()-x;
            if (r.height() >= 40) {
                caption(p,{x,y-17,span,18},text.section('\n',0,0),fg,13,active);
                caption(p,{x,y+1,span,16},text.section('\n',1),muted,12);
            } else caption(p,{x,y-9,span,18},text,fg,13,active);
            caption(p,{r.right()-53,y-10,42,20},idx.data(Qt::UserRole).toString(),muted,12,false,Qt::AlignRight);
        }
        if (liked || over>0) {
            if (!liked) p.setOpacity(over);
            if (grid) {
                p.setPen(Qt::NoPen); p.setBrush(QColor(10,18,30,190));
                p.drawRoundedRect(mark,8,8);
            }
            p.drawPixmap(mark.topLeft()+QPoint(10,10),glyph(liked ? "heart-full" : "heart",grid?QColor("#ebebee"):muted,16,p.device()->devicePixelRatioF()));
        }
        p.restore();
    }
};


// Таймер принадлежит только полосе. Позиция и доступность остаются у QSlider.
// Позиция задаётся по точке нажатия. При отключённом tracking значение меняется на отпускании.
class Slider final : public QSlider {
    void initStyleOption(QStyleOptionSlider *option) const override {
        QSlider::initStyleOption(option);
        // Qt может записать sliderPosition в value при блокировке. Двигаем только рисунок.
        if (strength<1. && maximum()>minimum()) {
            option->minimum=0;
            option->maximum=1000;
            option->sliderPosition=option->sliderValue=qRound(1000*strength*(sliderPosition()-minimum())/(maximum()-minimum()));
        }
    }
    void point(QMouseEvent *e) {
        const int half=objectName()=="sampleLine" ? 0 : 7;
        setSliderPosition(QStyle::sliderValueFromPosition(minimum(),maximum(),qRound(e->position().x())-half,
                                                         qMax(1,width()-2*half),invertedAppearance()));
    }
    void mousePressEvent(QMouseEvent *e) override {
        if (e->button()!=Qt::LeftButton) return e->ignore();
        setSliderDown(true);
        point(e);
    }
    void mouseMoveEvent(QMouseEvent *e) override { if (isSliderDown()) point(e); }
    void mouseReleaseEvent(QMouseEvent *e) override {
        if (isSliderDown() && e->button()==Qt::LeftButton) {
            point(e);
            setSliderDown(false);
        }
    }
public:
    double strength=1.;
    Slider() : QSlider(Qt::Horizontal) {}
};

class Wave : public QSlider {
    // В Qt 6.4 при смене буфера Wayland копируется вся поверхность.
    // У движущейся линии своя поверхность размером с полоску перемотки.
    class Strip final : public QRasterWindow {
        Wave &wave;
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            p.setCompositionMode(QPainter::CompositionMode_Source);
            p.fillRect(QRect(QPoint(),size()),Qt::transparent);
            p.setCompositionMode(QPainter::CompositionMode_SourceOver);
            const auto mask=wave.parentWidget()->mask();
            if (!mask.isEmpty()) p.setClipRegion(mask.translated(-wave.pos()));
            wave.draw(p,true);
        }
    public:
        Strip(Wave &owner,QWindow *parent) : QRasterWindow(parent),wave(owner) {
            setFlags(Qt::FramelessWindowHint|Qt::WindowTransparentForInput|Qt::WindowDoesNotAcceptFocus);
            auto fmt=format();
            fmt.setAlphaBufferSize(8);
            setFormat(fmt);
            // На Wayland в Qt 6.4 одного WindowTransparentForInput мало.
            // Область ввода вне полосы оставляет события мыши у слайдера.
            setMask(QRegion(-1,-1,1,1));
        }
    };
    QPointer<Strip> strip;
    const bool wayland=QGuiApplication::platformName().startsWith("wayland");
    // Дочернее окно всегда поверх виджетов. Под выезжающей панелью,
    // подсказкой или затемнением рисуем линию в самом слайдере.
    bool covered(const QRect &area) const {
        const auto &siblings=window()->children();
        for (auto it=siblings.crbegin(); it!=siblings.crend() && *it!=parentWidget(); ++it) {
            const auto *widget=qobject_cast<QWidget *>(*it);
            if (widget && !widget->isWindow() && widget->isVisible() && widget->geometry().intersects(area))
                return true;
        }
        return false;
    }
    void dropStrip() {
        if (strip) { delete strip; update(); }
    }
    void syncStrip() {
        if (!wayland) return;
        auto *host=window()->windowHandle();
        const QRect area(mapTo(window(),QPoint()),size());
        if (!running || !pulse.isActive() || !host || underMouse()
            || isSliderDown() || knob.currentValue().toDouble()>0 || covered(area)) return dropStrip();
        if (!strip) {
            strip=new Strip(*this,host);
            strip->setGeometry(area);
            strip->show();
            update();
        } else if (strip->geometry()!=area) strip->setGeometry(area);
        strip->update();
    }
    QTimer pulse;
    bool running = false, motionEnabled = true;
    bool deferPaint = false;
    void sliderChange(SliderChange change) override {
        // Очередной отсчёт позиции попадёт в ближайший кадр волны.
        if (deferPaint && change == SliderValueChange) return;
        QSlider::sliderChange(change);
    }
    QVariantAnimation knob;
    void hover() {
        const bool show=underMouse() || isSliderDown() || hasFocus();
        if (show) dropStrip();
        const int to=show ? knob.duration() : 0;
        knob.setDirection(show ? QAbstractAnimation::Forward : QAbstractAnimation::Backward);
        if (!motionEnabled) knob.setCurrentTime(to);
        else if (knob.state()!=QAbstractAnimation::Running && knob.currentTime()!=to) knob.start();
    }
    void enterEvent(QEnterEvent *e) override { QSlider::enterEvent(e); hover(); }
    void leaveEvent(QEvent *e) override { QSlider::leaveEvent(e); hover(); }
    void focusInEvent(QFocusEvent *e) override { QSlider::focusInEvent(e); hover(); }
    void focusOutEvent(QFocusEvent *e) override { QSlider::focusOutEvent(e); hover(); }
    QElapsedTimer clock, sample;
    double phase = 0, amplitude = 0, beat = 0, peak = .05, hit = 0;
    void animate() {
        if ((running || amplitude>0) && isVisible() && !window()->isMinimized()) {
            if (!pulse.isActive()) { clock.start(); pulse.start(); }
        } else pulse.stop();
        syncStrip();
    }
    void showEvent(QShowEvent *e) override { QSlider::showEvent(e); animate(); }
    void hideEvent(QHideEvent *e) override { QSlider::hideEvent(e); pulse.stop(); dropStrip(); }
    QPixmap token;
    QImage ribbon, ramp;
    int length() const { return qMax(1, width()-10-(token.isNull() ? 0 : 42)); }
    void paintEvent(QPaintEvent *) override {
        if (strip) syncStrip();
        QPainter p(this);
        draw(p,false);
    }
    void draw(QPainter &p,bool layer) {
        const double mid = height() / 2.;
        const double span = length();
        const double elapsed = running && sample.isValid() && !isSliderDown() ? qMin<qint64>(250,sample.elapsed()) : 0;
        const double end = maximum() ? qMin(span,span*(sliderPosition()+elapsed)/maximum()) : 0;
        if (!token.isNull() && (layer || !strip)) {
            p.save();
            p.setRenderHint(QPainter::SmoothPixmapTransform);
            p.translate(width()-19,mid);
            if (running) p.rotate(6*std::sin(phase));
            p.drawPixmap(-17,-17,token);
            p.restore();
        }
        p.translate(5, mid);
        p.setRenderHint(QPainter::Antialiasing);
        auto track = palette().windowText().color();
        track.setAlpha(24);
        p.setPen(QPen(track,2));
        if (!layer) p.drawLine(QPointF(),QPointF(span,0));
        if (!layer && strip) return;
        if (end>0 && !stops.isEmpty()) {
            QLinearGradient colors(0,0,end,0);
            const double last = 1-qMin(.5,8/end);
            for (const auto &stop : stops) colors.setColorAt(stop.first*last,stop.second);
            auto clear = stops.last().second;
            clear.setAlpha(0);
            colors.setColorAt(1,clear);
            // Те же два периода и касательные, что у _WavePaint в 0.1.1.
            constexpr double tau = 6.283185307179586;
            const double amp = (.9 + .55*beat)*amplitude*amplitude*(3-2*amplitude);
            auto at = [&](double x) {
                const double a = tau*(x/32-phase/3.8), b = tau*(x/52-phase/4.7);
                return std::pair{amp*(std::sin(a)+.24*std::sin(b)),
                                 amp*tau*(std::cos(a)/32+.24*std::cos(b)/52)};
            };
            // Для каждого столбца нужны только пиксели двухточечной линии.
            // Разворачиваем те же кубические сегменты, без обводки длинного пути в Qt.
            const double scale=devicePixelRatioF();
            const int pad=qCeil(2*scale), midY=qCeil(4*scale);
            const int pixels=qCeil(span*scale)+pad;
            if (ribbon.size()!=QSize(pixels,2*midY) || ribbon.devicePixelRatioF()!=scale || ramp.isNull()) {
                ribbon=QImage(pixels,2*midY,QImage::Format_ARGB32_Premultiplied);
                ribbon.setDevicePixelRatio(scale);
                ramp=QImage(pixels,1,QImage::Format_ARGB32);
            }
            if (ribbon.isNull() || ramp.isNull()) return;
            const int n=qMin(pixels,pad+qCeil(end*scale));
            {
                QPainter tint(&ramp);
                tint.setCompositionMode(QPainter::CompositionMode_Source);
                tint.translate(pad,0);
                tint.scale(scale,1);
                tint.fillRect(QRectF(-pad/scale,0,n/scale,1),colors);
            }
            const auto *ink=reinterpret_cast<const QRgb *>(ramp.constBits());
            ribbon.fill(Qt::transparent);
            auto *out=reinterpret_cast<QRgb *>(ribbon.bits());
            const int stride=ribbon.bytesPerLine()/sizeof(QRgb);
            auto left=at(-1);
            int i=0;
            for (double x=-1; x<end-1; x+=8) {
                const double next=qMin(x+8,end-1), dx=next-x;
                const auto right=at(next);
                const double a=2*(left.first-right.first)+dx*(left.second+right.second);
                const double b=3*(right.first-left.first)-dx*(2*left.second+right.second);
                const int limit=next>=end-1 ? n : qRound(pad+next*scale);
                for (; i<limit; ++i) {
                    const double px=(i+.5-pad)/scale;
                    const double t=qBound(0.,(px-x)/dx,1.);
                    const double y=midY+scale*(left.first+t*(dx*left.second+t*(b+t*a)));
                    const double cap=qMax(-1-px,px-end+1);
                    const double r=cap<=0 ? scale : scale*std::sqrt(qMax(0.,1-cap*cap));
                    const int top=qMax(0,int(y-r)), bottom=qMin(midY*2,qCeil(y+r));
                    const QRgb c=ink[i];
                    for (int j=top;j<bottom;++j) {
                        const double overlap=qMin(j+1.,y+r)-qMax(double(j),y-r);
                        const int alpha=qRound(qAlpha(c)*overlap);
                        out[j*stride+i]=qPremultiply(qRgba(qRed(c),qGreen(c),qBlue(c),alpha));
                    }
                }
                left=right;
            }
            p.drawImage(QPointF(-pad/scale,-midY/scale),ribbon,QRectF(0,0,n,2*midY));
        }
        const auto radius=knob.currentValue().toDouble();
        if (radius>0) {
            p.setPen(Qt::NoPen);
            p.setBrush(palette().windowText());
            p.drawEllipse(QPointF(qBound(5.,end,qMax(5.,span-5)), 0),radius,radius);
        }
    }
    void drag(QMouseEvent *e) {
        setSliderPosition(QStyle::sliderValueFromPosition(0, maximum(), qRound(e->position().x())-5, length()));
    }
    void mousePressEvent(QMouseEvent *e) override {
        if (!token.isNull() && e->position().x()>width()-42) return;
        if (e->button() == Qt::LeftButton) { setSliderDown(true); drag(e); }
    }
    void mouseMoveEvent(QMouseEvent *e) override { if (isSliderDown()) drag(e); }
    void mouseReleaseEvent(QMouseEvent *e) override {
        if (isSliderDown() && e->button() == Qt::LeftButton) { drag(e); setSliderDown(false); }
    }
public:
    QGradientStops stops{{0,QColor("#6fa8dc")},{1,QColor("#8b7cf6")}};
    std::function<void(double,double)> onBeat;
    ~Wave() override { delete strip; }
    Wave() : QSlider(Qt::Horizontal) {
        setFixedHeight(12);
        setAccessibleName(uiText("Позиция"));
        knob.setDuration(180);
        knob.setStartValue(0.);
        knob.setEndValue(5.);
        knob.setEasingCurve(QEasingCurve::OutCubic);
        connect(&knob,&QVariantAnimation::valueChanged,this,[this]{update();});
        connect(this,&QSlider::sliderReleased,this,&Wave::hover);
        pulse.setTimerType(Qt::PreciseTimer);
        pulse.setInterval(50);
        connect(&pulse,&QTimer::timeout,this,[this] {
            const double dt = clock.nsecsElapsed()*1e-9;
            clock.restart();
            phase += dt;
            amplitude = qBound(0.,amplitude+(running ? 2 : -2)*dt,1.);
            beat += (hit-beat)*(1-std::exp(-dt/(hit>beat ? .12 : .5)));
            if (onBeat) onBeat(phase,running && beat>.01 ? beat : 0.);
            if (!running && amplitude==0) pulse.stop();
            syncStrip();
            if (strip) return;
            if (token.isNull() && knob.currentValue().toDouble()==0)
                update(0,height()/2-4,width(),8);
            else update();
        });
    }
    bool position(int ms, double level) {
        const double dt = sample.isValid() ? qMin(.25,sample.elapsed()/1000.) : 0;
        sample.start();
        peak = std::max({.02,level,peak*std::exp(-dt/4)});
        hit = std::pow(qBound(0.,(level/peak-.45)/.55,1.),2);
        // Опрос каждые 200 мс, устройство может отдавать позицию целыми блоками.
        deferPaint = running && pulse.isActive() && dt > 0 && ms >= value() && ms - value() <= 500;
        setValue(ms);
        return std::exchange(deferPaint,false);
    }
    void decorate(const QPixmap &scene) {
        token = scene.isNull() ? QPixmap() : scene.copy(768,0,128,128).scaled(34,34,Qt::IgnoreAspectRatio,Qt::SmoothTransformation);
        setFixedHeight(token.isNull() ? 12 : 38);
        update();
    }
    void play(bool on, bool motion) {
        motionEnabled=motion;
        if (!motion) amplitude=0;
        if (running != on) { running = on; sample.invalidate(); update(); }
        animate();
    }
};

class Artwork : public QWidget {
    Fade fade{this,250};
    QImage previous;
    QPainterPath initial;
    QString initialName;
    QFont initialFont;
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        const auto &picture = image.isNull() ? previous : image;
        if (mini) {
            p.setRenderHint(QPainter::SmoothPixmapTransform);
            if (picture.isNull()) {
                const int side=qMin(width(),height());
                p.fillRect(rect(),coverColor(name,true));
                noCover(p,QRect((width()-side)/2,(height()-side)/2,side,side),name,true);
            } else {
                const auto bounds=[this](const QImage &frame) {
                    const auto size=frame.size().scaled(this->size(),Qt::KeepAspectRatioByExpanding);
                    return QRect(QPoint((width()-size.width())/2,(height()-size.height())/2),size);
                };
                if (!previous.isNull() && !image.isNull()) {
                    p.drawImage(bounds(previous),previous);
                    p.setOpacity(fade.t());
                }
                p.drawImage(bounds(picture),picture);
                p.setOpacity(1.);
            }
            QLinearGradient shadow(0,height()*.3,0,height());
            shadow.setColorAt(0,Qt::transparent);
            shadow.setColorAt(1,QColor(10,10,12,235));
            p.fillRect(rect(),shadow);
            p.setRenderHint(QPainter::Antialiasing);
            p.setBrush(QColor(0,0,0,100));
            p.setPen(Qt::NoPen);
            p.drawRoundedRect(width()-128,8,120,28,8,8);
            return;
        }
        const QRect bounds=this->bounds();
        if (bounds.isEmpty()) return;
        p.setRenderHint(QPainter::SmoothPixmapTransform);
        p.setRenderHint(QPainter::Antialiasing);
        coverClip(p,bounds,6);
        if (picture.isNull()) {
            // Контур буквы не зависит от того, какую часть обложки открыла панель.
            auto font=p.font();
            font.setPixelSize(qMax(1,qRound(bounds.width()*.42)));
            font.setWeight(QFont::DemiBold);
            if (initialName!=name || initialFont!=font) {
                initialFont=font;
                initialName=name;
                initial.clear();
                const auto letter=coverLetter(name);
                const QFontMetricsF metrics(font);
                initial.addText(-metrics.horizontalAdvance(letter)/2,
                    (metrics.ascent()-metrics.descent())/2,font,letter);
            }
            p.fillRect(bounds,coverColor(name,palette().windowText().color().lightness()>128));
            p.translate(QRectF(bounds).center());
            p.fillPath(initial,QColor(255,255,255,230));
            return;
        }
        if (!previous.isNull() && !image.isNull()) {
            p.drawImage(bounds,previous);
            p.setOpacity(fade.t());
        }
        p.drawImage(bounds,picture);
    }
public:
    QRect bounds() const {
        const QRect area=floor ? rect().adjusted(24,16,-24,-floor-24) : rect();
        if (area.isEmpty()) return {};
        const auto &picture=image.isNull() ? previous : image;
        const QSize size=(picture.isNull() ? QSize(1,1) : picture.size()).scaled(area.size(),Qt::KeepAspectRatio);
        return QRect(area.topLeft()+QPoint((area.width()-size.width())/2,(area.height()-size.height())/2),size);
    }
    Artwork() {
        connect(&fade,&QVariantAnimation::finished,this,[this]{ previous={}; });
    }
    QString name;
    int floor = 0;
    bool mini=false;
    QImage image;
    void prepare(bool moving) {
        fade.stop();
        if (moving && !image.isNull()) previous=image;
        if (!moving) previous={};
        image={};
        update();
    }
    void setImage(const QImage &next) {
        image=next;
        if (image.isNull()) previous={};
        fade.restart(!previous.isNull());
        update();
    }
};

// Список хранит только номера. Данные и миниатюры берутся из кэша сетки.
class Order : public QAbstractListModel {
public:
    int height = 56;
    int library = -1;
    QList<int> ids;
    int id(int pos) const { return library<0 ? ids.value(pos,-1) : pos>=0 && pos<library ? pos : -1; }
    int position(int row) const { return library<0 ? int(ids.indexOf(row)) : id(row); }
    std::function<QVariant(int, int, int)> cell;
    int rowCount(const QModelIndex &parent = {}) const override { return parent.isValid() ? 0 : library<0 ? ids.size() : library; }
    QVariant data(const QModelIndex &index, int role) const override {
        if (role == Qt::SizeHintRole) return QSize(100, height);
        if (!index.isValid() || (role != Qt::DisplayRole && role != Qt::DecorationRole && role != Qt::UserRole)) return {};
        return cell(id(index.row()), index.row(), role);
    }
    void reset(QList<int> rows, int size=-1) {
        beginResetModel();
        library=size;
        ids = std::move(rows);
        endResetModel();
    }
};

template<class Base>
class SmoothView : public Base {
protected:
    QVariantAnimation glide;
    void hideEvent(QHideEvent *e) override {
        glide.stop();
        Base::hideEvent(e);
    }
    void wheelEvent(QWheelEvent *e) override {
        auto *bar = this->verticalScrollBar();
        const auto angle = e->angleDelta();
        const auto pixels = e->pixelDelta();
        // Qt Wayland передаёт пиксели и для колеса. Для колеса сохраняем
        // 79,5 точки на деление, для тачпада используем пиксельный сдвиг.
        const bool wheel = e->source()==Qt::MouseEventNotSynthesized && angle.y();
        const double delta = wheel || !pixels.y() ? -angle.y()*(79.5/120) : -pixels.y();
        if (!delta && !angle.x() && !pixels.x()) { e->accept(); return; }
        if (!smooth || !delta || !bar->maximum() || e->modifiers() & Qt::ControlModifier) {
            glide.stop();
            return Base::wheelEvent(e);
        }
        const int from = bar->value();
        const bool moving = glide.state()==QAbstractAnimation::Running && glide.duration()==200;
        const double target = moving ? glide.endValue().toDouble() : from;
        // Даже при развороте учитываем все деления: одинаковый ввод даёт
        // одинаковый сдвиг независимо от момента кадра между событиями.
        const double to = qBound(0.,target+delta,double(bar->maximum()));
        e->accept();
        if (moving && to==target) return;
        glideTo(from,to);
    }
    void glideTo(int from, double to, int duration=200) {
        glide.stop();
        if (to==from) return;
        // Пока меняются границы, Qt пересчитывает значение на времени предыдущего кадра.
        const QSignalBlocker block(glide);
        glide.setDuration(duration);
        glide.setStartValue(double(from));
        glide.setEndValue(to);
        glide.start();
    }
public:
    bool smooth=true;
    void stopGlide() { glide.stop(); }
    struct ScrollPosition { int offset; double target; };
    ScrollPosition takeScrollPosition() {
        const int offset=this->verticalScrollBar()->value();
        const double target=glide.state()==QAbstractAnimation::Running && glide.duration()==200
            ? glide.endValue().toDouble() : offset;
        glide.stop();
        return {offset,target};
    }
    void restoreScrollPosition(ScrollPosition pos) {
        if (!this->isVisible()) return;
        this->doItemsLayout();
        auto *bar=this->verticalScrollBar();
        bar->setValue(pos.offset);
        // Сохраняем и показанный кадр, и дробную цель незаконченной прокрутки.
        glideTo(bar->value(),qBound(0.,pos.target,double(bar->maximum())));
    }
    SmoothView() {
        glide.setDuration(300);
        glide.setEasingCurve(pageCurve());
        QObject::connect(&glide,&QVariantAnimation::valueChanged,this,[this](QVariant t) {
            // Дробную цель сохраняем для серии делений. Внутри траектории берём
            // ближайший пиксель, чтобы последняя точка не ждала завершения таймера.
            const int start=glide.startValue().toInt();
            const int end=start+int(glide.endValue().toDouble()-start);
            this->verticalScrollBar()->setValue(qBound(qMin(start,end),qRound(t.toDouble()),qMax(start,end)));
        });
        QObject::connect(this->verticalScrollBar(),&QSlider::sliderPressed,&glide,&QAbstractAnimation::stop);
    }
};

class TrackList : public SmoothView<QListView> {
    QPersistentModelIndex start;
    QPoint origin;
    bool moving = false;
    QPoint pointer;
    bool scrolling = false, dragged = false, tracked = false;
    QBasicTimer ticker;
    QElapsedTimer scrollTime;
    double speed = 0, fraction = 0;
    QRect mark() const { return QRect(origin-QPoint(13,13), QSize(27,27)); }
    void dataChanged(const QModelIndex &first, const QModelIndex &last, const QList<int> &roles) override {
        // Данные уже в кэше. Пока виден только отступ, их нарисует сама прокрутка.
        if (first==last && roles.contains(Qt::DecorationRole) && isVisible() && !moving && !QAccessible::isActive()) {
            const auto r = visualRect(first);
            if (viewMode()==IconMode) {
                if (r.top()+TrackPainter::gridInset >= viewport()->height()) return;
            } else {
                const int pad = TrackPainter::rowPadding(r.height());
                if (r.bottom()-pad < 0 || r.top()+pad >= viewport()->height()) return;
            }
        }
        QListView::dataChanged(first,last,roles);
    }
    void updateGeometries() override {
        // Qt временно ограничивает позицию концом списка без отступа под плеер.
        const int before=verticalScrollBar()->value();
        QListView::updateGeometries();
        if (!model() || !model()->rowCount()) return;
        // Короткий хвост очереди тоже открывается на текущем треке.
        if (queueCursor>0) {
            const int top=visualRect(model()->index(queueCursor,0)).top()+verticalScrollBar()->value();
            if (top>verticalScrollBar()->maximum()) verticalScrollBar()->setMaximum(top);
        }
        if (!bottomSpace) return;
        auto *bar = verticalScrollBar();
        const auto last = visualRect(model()->index(model()->rowCount()-1,0));
        if (last.isValid()) {
            bar->setMaximum(qMax(0,last.bottom()+1+bar->value()+bottomSpace-viewport()->height()));
            if (before>bar->value()) bar->setValue(before);
        }
    }
    void paintEvent(QPaintEvent *e) override {
        QListView::paintEvent(e);
        if (moving && !pressedHeart && start.isValid()) {
            const bool grid=viewMode()==IconMode;
            const auto target=indexAt(pointer);
            const auto source=visualRect(start);
            const auto at=source.translated(grid ? pointer.x()-origin.x() : 0,pointer.y()-origin.y());
            QPainter p(viewport());
            p.setRenderHint(QPainter::Antialiasing);
            p.setPen(Qt::NoPen);
            auto fill=dragColor;
            fill.setAlpha(255);
            p.setBrush(fill);
            p.drawRoundedRect(at.adjusted(3,0,-3,0),9,9);
            QStyleOptionViewItem opt;
            initViewItemOption(&opt);
            opt.rect=at;
            opt.state|=QStyle::State_MouseOver;
            itemDelegateForIndex(start)->paint(&p,opt,start);
            if (target.isValid() && target!=start && target.row()>queueCursor) {
                const auto r=visualRect(target);
                const bool before=target.row()<start.row();
                p.fillRect(grid ? QRect(before ? r.left() : r.right()-2,r.top()+6,3,r.height()-12)
                                : QRect(r.left()+8,before ? r.top() : r.bottom()-2,r.width()-16,3),palette().link());
            }
        }
        if (!scrolling || !mark().intersects(e->rect())) return;
        QPainter p(viewport());
        p.setRenderHint(QPainter::Antialiasing);
        p.setPen(palette().text().color());
        p.setBrush(palette().window());
        p.drawEllipse(origin,12,12);
        p.drawText(mark(),Qt::AlignCenter,"↕");
    }
    void timerEvent(QTimerEvent *e) override {
        if (e->timerId() != ticker.timerId()) return QListView::timerEvent(e);
        auto *bar = verticalScrollBar();
        fraction += speed*qMin<qint64>(50,scrollTime.restart())/1000.;
        const int pixels = int(fraction);
        fraction -= pixels;
        bar->setValue(bar->value()+pixels);
        if (bar->value() == (speed > 0 ? bar->maximum() : bar->minimum())) ticker.stop();
    }
    bool viewportEvent(QEvent *e) override {
        if (scrolling && e->type()==QEvent::Leave) stopScroll();
        return QListView::viewportEvent(e);
    }
    void hideEvent(QHideEvent *e) override { moving=false; start=QModelIndex{}; stopScroll(); SmoothView<QListView>::hideEvent(e); }
    void wheelEvent(QWheelEvent *e) override {
        stopScroll();
        SmoothView<QListView>::wheelEvent(e);
    }
    bool pressedHeart = false;
    void mousePressEvent(QMouseEvent *e) override {
        glide.stop();
        if (scrolling) { stopScroll(); return; }
        if (wheel && e->buttons()==Qt::MiddleButton && verticalScrollBar()->maximum()>0) {
            start = QModelIndex{};
            origin = e->pos();
            fraction = 0;
            dragged = false;
            scrolling = true;
            tracked = viewport()->hasMouseTracking();
            viewport()->setMouseTracking(true);
            viewport()->setCursor(Qt::SizeVerCursor);
            viewport()->update(mark());
            return;
        }
        moving = false;
        pointer=origin = e->pos();
        start = e->button() == Qt::LeftButton ? indexAt(origin) : QModelIndex{};
        pressedHeart = start.isValid() && (hitAction ? hitAction(start.row(),origin-visualRect(start).topLeft())
            : TrackPainter::heart(visualRect(start),viewMode()==IconMode).contains(origin));
        if (!pressedHeart) QListView::mousePressEvent(e);
    }
    void mouseMoveEvent(QMouseEvent *e) override {
        if (scrolling) {
            const QPoint offset = e->pos()-origin;
            dragged |= QPoint::dotProduct(offset,offset)>24*24;
            const int away = qAbs(offset.y())-12;
            if (away <= 0) ticker.stop();
            else {
                speed = (4.*away + away*away/25.) * (offset.y()>0 ? 1 : -1);
                if (!ticker.isActive()) {
                    scrollTime.start();
                    ticker.start(frameInterval(screen()),Qt::PreciseTimer,this);
                }
            }
            return;
        }
        if (start.isValid() && (origin-e->pos()).manhattanLength() >= QApplication::startDragDistance()) {
            if (start.row()<=queueCursor) { start=QModelIndex{}; return; }
            moving = true;
        }
        if (moving && !pressedHeart && start.isValid()) {
            const auto cell=visualRect(start);
            const auto delta=e->pos()-origin;
            const auto old=pointer-origin;
            const bool grid=viewMode()==IconMode;
            auto dirty=cell.translated(grid ? delta.x() : 0,delta.y());
            dirty|=cell.translated(grid ? old.x() : 0,old.y());
            pointer=e->pos();
            viewport()->update(dirty.adjusted(-cell.width(),-cell.height(),cell.width(),cell.height()));
        }
        QListView::mouseMoveEvent(e);
    }
    void mouseReleaseEvent(QMouseEvent *e) override {
        if (scrolling) {
            if (dragged) stopScroll();
            return;
        }
        const int from = start.row(), to = indexAt(e->pos()).row();
        if (pressedHeart) {
            pressedHeart = false;
            start = QModelIndex{};
            const bool hit=!moving && from>=0 && from==to;
            moving=false;
            if (hit) favorite(from);
            return;
        }
        QListView::mouseReleaseEvent(e);
        if (moving) viewport()->update();
        start = QModelIndex{};
        const bool dropped=moving;
        moving=false;
        if (from >= 0 && to >= 0 && e->button() == Qt::LeftButton) {
            if (dropped && from != to) action(from, to);
            else if (!dropped && from == to) action(from, -1);
        }
    }
public:
    bool follows(QModelIndex prior) const {
        if (!isVisible() || moving || scrolling || start.isValid() || verticalScrollBar()->isSliderDown()) return false;
        if (glide.state()==QAbstractAnimation::Running) return glide.duration()==300;
        return prior.isValid() && visualRect(prior).intersects(viewport()->rect());
    }
    void reveal(QModelIndex idx,bool animate) {
        glide.stop();
        auto *bar=verticalScrollBar();
        const int from=bar->value();
        setCurrentIndex(idx);
        if (!idx.isValid() || scrolling || bar->isSliderDown()) return;
        scrollTo(idx,QAbstractItemView::PositionAtCenter);
        const int to=bar->value();
        // Не запрашивать все промежуточные обложки при далёком переходе.
        if (!animate || from==to || !isVisible() || qAbs(to-from)>viewport()->height()*2) return;
        bar->setValue(from);
        glideTo(from,to,300);
    }
    void inset() { setViewportMargins(8,8,4,0); }
    QColor dragColor;
    int bottomSpace = 0, queueCursor = -1;
    bool wheel = true;
    void stopScroll() {
        if (!scrolling) return;
        scrolling = false;
        ticker.stop();
        viewport()->setMouseTracking(tracked);
        viewport()->unsetCursor();
        viewport()->update(mark());
    }
    std::function<void(int, int)> action;
    std::function<bool(int,QPoint)> hitAction;
    std::function<void(int)> favorite;
};
