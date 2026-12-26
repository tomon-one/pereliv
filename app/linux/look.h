#pragma once
#include "language.h"
#include <QCheckBox>
#include <QLineEdit>
#include <QDate>
#include <QDialogButtonBox>
#include <QFormLayout>
#include <QJsonArray>
#include <QJsonObject>
#include <QPainter>
#include <QPainterPath>
#include <QVariantAnimation>
#include <QWidgetAction>

namespace look {
inline QColor color(QJsonValue v) { return QColor::fromRgb(QRgb(v.toInteger())); }

inline QBrush gradient(QJsonArray colors, int slope) {
    if (colors.size() < 2) return color(colors.first());
    static const QPointF from[]{{.5,1},{.5,0},{0,.5},{1,.5},{0,1},{0,0},{.5,.5}};
    const auto a = from[slope];
    QGradient g = slope == 6 ? QGradient(QRadialGradient(a,.9))
                             : QGradient(QLinearGradient(a,QPointF(1,1)-a));
    g.setCoordinateMode(QGradient::ObjectBoundingMode);
    for (int i=0; i<colors.size(); ++i) g.setColorAt(double(i)/(colors.size()-1),color(colors.at(i)));
    return g;
}

inline constexpr QSize directionSize{40,22};

inline QIcon sample(QJsonArray colors, int slope, qreal dpr, QColor ink, QColor arrow={}) {
    QPixmap icon(directionSize*dpr);
    icon.setDevicePixelRatio(dpr);
    icon.fill(Qt::transparent);
    QPainter p(&icon);
    p.setRenderHint(QPainter::Antialiasing);
    const QRectF bounds(QPointF(),directionSize);
    ink.setAlpha(23);
    p.setPen(ink);
    p.setBrush(fit(gradient(colors,slope),slope,bounds));
    p.drawRoundedRect(bounds.adjusted(.5,.5,-.5,-.5),7,7);
    if (arrow.isValid()) p.drawPixmap(11,2,glyph("expand",arrow,18,dpr));
    return QIcon(icon);
}

struct Background {
    QBrush back{QColor(20,21,24)}, glass;
    int slope = 0;
    QPixmap scene;
    double opacity = 0;
    void paint(QPainter &p, QRect rect, QRect panel, int horizon, double t) const {
        p.save();
        if (t < 1) {
            const double w = rect.width(), h = rect.height();
            QPainterPath clip;
            switch (slope) {
            case 0: clip.addRect(0,h*(1-t),w,h*t); break;
            case 1: clip.addRect(0,0,w,h*t); break;
            case 2: clip.addRect(0,0,w*t,h); break;
            case 3: clip.addRect(w*(1-t),0,w*t,h); break;
            case 4: case 5: {
                const double y = slope == 4 ? h : 0;
                clip.moveTo(0,y);
                clip.lineTo(2*w*t,y);
                clip.lineTo(0,y+(slope == 4 ? -2 : 2)*h*t);
                clip.closeSubpath();
                break;
            }
            default: clip.addEllipse(QPointF(w/2,h/2),w*t,h*t);
            }
            p.setClipPath(clip);
        }
        p.fillRect(rect,fit(back,slope,rect));
        if (!scene.isNull() && horizon > 0) {
            // Полоса времени ниже панорамы. Её кадры не требуют масштабировать рисунок.
            const int w = panel.isEmpty() ? rect.width() : panel.left();
            const int h = w*224/768;
            const QRect dst(0, horizon-h, w, h);
            p.save();
            p.setRenderHint(QPainter::SmoothPixmapTransform);
            p.setClipRect(QRect(0,qMax(0,horizon-h),w,horizon),Qt::IntersectClip);
            p.setOpacity(opacity);
            p.drawPixmap(dst,scene,QRect(0,0,768,224));
            p.restore();
        }
        if (!panel.isEmpty()) {
            QPainterPath area;
            area.addRoundedRect(panel,12,12);
            p.setClipPath(area,Qt::IntersectClip);
            p.fillRect(rect,fit(glass,slope,rect));
        }
        p.restore();
    }
};

struct Surface {
    Background previous, current;
    double progress = 1;
    void draw(QWidget *w, QRect panel = {}, int horizon = 0) const {
        QPainter p(w);
        if (progress < 1) previous.paint(p,w->rect(),panel,horizon,1);
        current.paint(p,w->rect(),panel,horizon,progress);
    }
};

inline const QStringList slopes{"up","down","right","left","rise","fall","round"};
inline const QStringList shades{"system","light","dark"};
inline const QStringList tints{"none","light","fair","strong"};

// Редактор находится внутри карточки. На диск уходит только подтверждённая палитра.
class Palette final : public QWidget {
    QJsonArray colors;
    QList<QToolButton *> swatches;
    QLabel description;
    QWidget line;
    Slider hue, saturation, value;
    QLineEdit hex, name;
    QPushButton save{uiText("Сохранить тему")}, apply{uiText("Готово")};
    QToolButton plus, minus;
    int index=0;
    bool updating=false;
    QColor ink;
    void refresh(bool sliders,bool updateText) {
        const auto c=color(colors.at(index));
        if (sliders) {
            updating=true;
            if (c.hsvHue()>=0) hue.setValue(c.hsvHue());
            saturation.setValue(c.hsvSaturation());
            value.setValue(c.value());
            updating=false;
        }
        if (updateText) hex.setText(c.name().toUpper());
        QStringList stops;
        for (int i=0;i<5;++i) {
            auto *b=swatches[i];
            b->setVisible(i<colors.size());
            if (i>=colors.size()) continue;
            const auto part=color(colors.at(i));
            stops.append(QString("stop:%1 %2").arg(double(i)/qMax(1,int(colors.size())-1)).arg(part.name()));
            b->setStyleSheet(QString("QToolButton {background:%1;border-radius:17px;border:2px solid %2}")
                .arg(part.name(),i==index ? ink.name() : "transparent"));
        }
        const auto brush=colors.size()==1 ? c.name() : "qlineargradient(x1:0,y1:0,x2:1,y2:0,"+stops.join(',')+")";
        line.setStyleSheet("#ramp {border-radius:10px;background:"+brush+"}");
        plus.setVisible(colors.size()<5);
        minus.setVisible(colors.size()>1);
        description.setText(index ? uiText("Цвет градиента") : uiText("Основной цвет"));
        if (preview) preview(colors,brush);
    }
    void closeEvent(QCloseEvent *event) override {
        if (preview) preview({},{});
        QWidget::closeEvent(event);
    }
public:
    std::function<void(QJsonArray,QString)> preview;
    Palette(QWidget *parent,QJsonObject active,bool custom,std::function<void(QJsonObject)> submit)
        : QWidget(parent),colors(active["colors"].toArray()) {
        const auto pal=parent->window()->palette();
        ink=pal.windowText().color();
        setObjectName("editorPalette");
        setAttribute(Qt::WA_StyledBackground);
        apply.setObjectName("usePalette");
        setStyleSheet(QString(R"(
            #editorPalette {background:%1;border:1px solid %1;border-radius:12px}
            #editorPalette QPushButton {background:transparent;color:%2;border-radius:8px;padding:5px 12px;font-size:13px;font-weight:600}
            #editorPalette QPushButton:hover {background:%1}
            #editorPalette QPushButton:disabled {color:%3;border:1px solid %1}
            #editorPalette #usePalette:enabled {background:%2;color:%4}
        )").arg(ink.lightness()>128 ? "rgba(255,255,255,15)" : "rgba(0,0,0,15)",ink.name(),
                 pal.placeholderText().color().name(),pal.window().color().name()));
        auto *box=new QVBoxLayout(this);
        box->setContentsMargins(12,10,12,10);
        box->setSpacing(6);
        auto *row=new QHBoxLayout;
        box->addLayout(row);
        for (int i=0;i<5;++i) {
            auto *b=new QToolButton(this);
            b->setFixedSize(34,34);
            b->setAccessibleName(QString(uiText("Цвет %1")).arg(i+1));
            swatches.append(b);
            row->addWidget(b);
            connect(b,&QToolButton::clicked,this,[this,i]{index=i;refresh(true,true);});
        }
        for (auto *b : {&plus,&minus}) {
            b->setIcon(glyph(b==&plus ? "plus-circle" : "minus-circle",ink,20,devicePixelRatioF()));
            b->setIconSize(QSize(20,20));
            b->setAccessibleName(b==&plus ? uiText("Добавить цвет") : uiText("Удалить цвет"));
            b->setFixedSize(30,30);
            row->addWidget(b);
        }
        row->addStretch();
        connect(&plus,&QToolButton::clicked,this,[this] {
            auto c=QColor::fromHsv((hue.value()+40)%360,saturation.value(),value.value());
            colors.append(qint64(c.rgb()));
            index=colors.size()-1;
            refresh(true,true);
        });
        connect(&minus,&QToolButton::clicked,this,[this] {
            colors.removeAt(index);
            index=qMin(index,int(colors.size())-1);
            refresh(true,true);
        });
        box->addWidget(&description);
        line.setFixedHeight(20);
        line.setObjectName("ramp");
        line.setAttribute(Qt::WA_StyledBackground);
        box->addWidget(&line);
        auto *form=new QFormLayout;
        box->addLayout(form);
        form->setVerticalSpacing(0);
        form->addRow(uiText("Тон"),&hue);
        form->addRow(uiText("Насыщенность"),&saturation);
        form->addRow(uiText("Яркость"),&value);
        for (auto *bar : {&hue,&saturation,&value}) {
            bar->setRange(0,bar==&hue ? 359 : 255);
            bar->setFixedHeight(20);
            connect(bar,&QSlider::valueChanged,this,[this] {
                if (updating) return;
                colors[index]=qint64(QColor::fromHsv(hue.value(),saturation.value(),value.value()).rgb());
                refresh(false,true);
            });
        }
        auto *code=new QLabel(uiText("Код цвета"));
        code->setObjectName("sub");
        code->setBuddy(&hex);
        box->addWidget(code);
        box->addWidget(&hex);
        hex.setAccessibleName(uiText("Код цвета"));
        hex.setMinimumHeight(36);
        name.setMinimumHeight(36);
        hex.setMaxLength(7);
        hex.setPlaceholderText("#RRGGBB");
        auto validate=[this] {
            auto text=hex.text();
            if (!text.startsWith('#')) text.prepend('#');
            QColor c(text);
            const bool valid=c.isValid() && text.size()==7;
            apply.setEnabled(valid);
            save.setEnabled(valid && !name.text().trimmed().isEmpty());
            if (valid && c!=color(colors.at(index))) {
                colors[index]=qint64(c.rgb());
                refresh(true,false);
            }
        };
        connect(&hex,&QLineEdit::textChanged,this,validate);
        connect(&name,&QLineEdit::textChanged,this,validate);
        auto *title=new QHBoxLayout;
        box->addLayout(title);
        if (custom) name.setText(active["name"].toString());
        name.setPlaceholderText(uiText("Название темы"));
        title->addWidget(&name);
        title->addWidget(&save);
        auto *buttons=new QDialogButtonBox;
        buttons->setLayoutDirection(Qt::RightToLeft);
        buttons->setSizePolicy(QSizePolicy::Maximum,QSizePolicy::Fixed);
        buttons->addButton(uiText("Отменить"),QDialogButtonBox::RejectRole);
        buttons->addButton(&apply,QDialogButtonBox::AcceptRole);
        box->addWidget(buttons,0,Qt::AlignRight|Qt::AlignAbsolute);
        connect(buttons,&QDialogButtonBox::rejected,this,[submit]{ submit({}); });
        connect(buttons,&QDialogButtonBox::accepted,this,[this,submit] {
            submit({{"palette",colors}});
        });
        connect(&save,&QPushButton::clicked,this,[this,submit] {
            submit({{"custom",QJsonObject{{"name",name.text().trimmed()},{"colors",colors}}}});
        });
        refresh(true,true);
    }
};

class Dialog final : public QDialog {
    const Surface &surface;
    QComboBox *shade, *choice, *tint, *slope;
    QCheckBox *runs, *motion, *blur;
    QSlider *veil;
    QLabel *amount;
    QPushButton *remove, *seasons;
    QJsonArray calendar;
    QPointer<QMenu> collection;
    void updateCalendar() {
        if (!collection) return;
        const auto actions = collection->actions();
        for (int i=0; i<calendar.size(); ++i) {
            const auto entry = calendar[i].toObject();
            auto *action = actions.at(i+1);
            action->setText(language::themeName(entry["name"].toString())+"\t"+entry["dates"].toString());
            action->setEnabled(entry["available"].toBool());
            action->setChecked(active["name"]==entry["name"]);
        }
    }
    QJsonObject active;
    bool loading = false;
    void paintEvent(QPaintEvent *) override { surface.draw(this,rect().adjusted(16,54,-16,-16)); }
    void change(QString key, QJsonValue value) {
        if (!loading) submit({{key,value}});
    }
public:
    static void edit(QWidget *parent,QJsonObject active,bool custom,std::function<void(QJsonObject)> submit) {
        QDialog dialog(parent);
        dialog.setWindowTitle(uiText("Своя тема"));
        QVBoxLayout layout(&dialog);
        Palette editor(&dialog,active,custom,[&](QJsonObject changes){
            if (changes.isEmpty()) { dialog.reject(); return; }
            submit(changes);
            dialog.accept();
        });
        layout.addWidget(&editor);
        dialog.exec();
    }
public:
    std::function<void(QJsonObject)> submit;
    Dialog(QWidget *parent, const Surface &bg) : QDialog(parent), surface(bg) {
        setWindowTitle(uiText("Настройки · Облик"));
        setAttribute(Qt::WA_DeleteOnClose);
        setAttribute(Qt::WA_OpaquePaintEvent);
        auto *form = new QFormLayout(this);
        form->setContentsMargins(34,18,34,32);
        form->setVerticalSpacing(14);
        seasons = new QPushButton;
        form->addRow(new QLabel(uiText("<b>Облик</b>")),seasons);
        connect(seasons,&QPushButton::clicked,this,[this] {
            auto *menu = new QMenu(this);
            menu->setAttribute(Qt::WA_DeleteOnClose);
            collection = menu;
            auto *intro = new QWidgetAction(menu);
            auto *label = new QLabel(uiText("Коллекция · открой плеер в любой из указанных дней.\nОбе даты включены, время местное. Тема останется навсегда."));
            label->setMargin(10);
            intro->setDefaultWidget(label);
            menu->addAction(intro);
            for (auto v : calendar) {
                const auto name = v.toObject()["name"].toString();
                auto *action = menu->addAction(language::themeName(name));
                action->setCheckable(true);
                connect(action,&QAction::triggered,this,[this,name] { change("choose",name); });
            }
            updateCalendar();
            menu->popup(seasons->mapToGlobal(QPoint(0,seasons->height())));
        });
        auto combo = [&](QString title, QStringList labels, QStringList keys, QString key) {
            auto *c = new QComboBox;
            c->setAccessibleName(title);
            c->addItems(labels);
            c->setIconSize(directionSize);
            form->addRow(title,c);
            connect(c,&QComboBox::activated,this,[=](int i) {
                change(key,keys.isEmpty() ? c->currentData().toString() : keys.at(i));
            });
            return c;
        };
        shade = combo(uiText("Тема"),{uiText("Система"),uiText("Светлая"),uiText("Тёмная")},shades,"shade");
        choice = combo(uiText("Палитра"),{},{}, "choose");
        auto *actions = new QHBoxLayout;
        auto *custom = new QPushButton(uiText("Своя тема…"));
        remove = new QPushButton(uiText("Удалить"));
        actions->addWidget(custom);
        actions->addWidget(remove);
        form->addRow("",actions);
        connect(custom,&QPushButton::clicked,this,[this]{ edit(this,active,remove->isEnabled(),submit); });
        connect(remove,&QPushButton::clicked,this,[this] {
            auto name = active["name"].toString();
            if (QMessageBox::question(this,uiText("Облик"),QString(uiText("Удалить тему «%1»?")).arg(name)) == QMessageBox::Yes)
                change("remove",name);
        });
        tint = combo(uiText("Цвет темы на фоне"),{uiText("нет"),uiText("слегка"),uiText("заметно"),uiText("сильно")},tints,"tint");
        auto check = [&](QString title, QString key) {
            auto *box = new QCheckBox(title);
            form->addRow(box);
            connect(box,&QCheckBox::clicked,this,[=](bool on) { change(key,on); });
            return box;
        };
        runs = check(uiText("Градиент фона"),"runs");
        slope = combo(uiText("Направление"),{uiText("снизу вверх"),uiText("сверху вниз"),uiText("слева направо"),uiText("справа налево"),
            uiText("из угла вверх"),uiText("из угла вниз"),uiText("из середины")},slopes,"slope");
        blur = check(uiText("Размытие стекла"),"blur");
        auto *opacity = new QHBoxLayout;
        veil = new QSlider(Qt::Horizontal);
        veil->setAccessibleName(uiText("Непрозрачность стекла"));
        veil->setRange(85,100);
        veil->setTracking(false);
        amount = new QLabel;
        opacity->addWidget(veil);
        opacity->addWidget(amount);
        form->addRow(uiText("Непрозрачность"),opacity);
        connect(veil,&QSlider::sliderMoved,this,[this](int n) { amount->setText(QString::number(n)+" %"); });
        connect(veil,&QSlider::valueChanged,this,[this](int n) { change("veil",n/100.); });
        motion = check(uiText("Анимации"),"motion");
        auto *done = new QPushButton(uiText("Готово"));
        form->addRow("",done);
        connect(done,&QPushButton::clicked,this,&QDialog::accept);
        resize(480,sizeHint().height());
    }

    void display(const QJsonObject &data) {
        loading = true;
        shade->setCurrentIndex(shades.indexOf(data["shade"].toString()));
        calendar = data["seasons"].toArray();
        const auto &picture = surface.current.scene;
        seasons->setIcon(picture.isNull() ? QIcon() : QIcon(picture.copy(768,0,128,128)));
        seasons->setIconSize(QSize(30,30));
        seasons->setText(QString(uiText("Сезонные темы · %1 из %2"))
            .arg(data["own"].toInt()-data["builtins"].toInt()).arg(calendar.size()));
        auto choices = data["choices"].toArray();
        if (choice->property("palettes").toJsonArray()!=choices) {
            choice->setProperty("palettes",choices);
            choice->clear();
            for (int i=0; i<choices.size(); ++i) {
                auto item = choices.at(i).toObject();
                const auto label=item["name"].toString();
                choice->addItem(sample(item["colors"].toArray(),5,devicePixelRatioF(),palette().windowText().color()),
                                i<data["own"].toInt() ? language::themeName(label) : label,label);
                choice->setItemData(i,i<data["builtins"].toInt() ? uiText("Готовая") :
                    i<data["own"].toInt() ? uiText("Сезонная") : uiText("Своя"),Qt::ToolTipRole);
            }
        }
        if (active!=data["active"].toObject()) {
            active = data["active"].toObject();
            auto colors = active["colors"].toArray();
            if (colors.size()==1) colors.prepend(data["dark"].toObject()["panel"]);
            for (int i=0; i<slope->count(); ++i) slope->setItemIcon(i,sample(colors,i,devicePixelRatioF(),palette().windowText().color()));
        }
        updateCalendar();
        // В 0.1.1 можно применить палитру без добавления в список своих тем.
        choice->setPlaceholderText(language::themeName(active["name"].toString()));
        choice->setCurrentIndex(choice->findData(active["name"].toString()));
        remove->setEnabled(choice->currentIndex()>=data["own"].toInt());
        tint->setCurrentIndex(data["tint"].toInt());
        slope->setCurrentIndex(data["slope"].toInt());
        runs->setChecked(data["runs"].toBool());
        slope->setEnabled(runs->isChecked());
        blur->setChecked(data["blur"].toBool());
        veil->setEnabled(blur->isChecked());
        if (!veil->isSliderDown()) {
            veil->setValue(qRound(data["veil"].toDouble()*100));
            amount->setText(QString::number(veil->value())+" %");
        }
        motion->setChecked(data["motion"].toBool());
        loading = false;
        update();
    }
};
}
