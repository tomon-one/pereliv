// Вложенная страница Window. Готовится при нажатии, удаляется при отмене или возврате.
class Preferences final : public QWidget {
    Window &w;
    QVariantAnimation slide;
    QLabel frame;
    QWidget side;
    QScrollArea navigation;
    SmoothView<QScrollArea> scroll;
    struct Sample final : QWidget {
        using QWidget::QWidget;
        QBrush background;
        int slope=0;
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            p.setRenderHint(QPainter::Antialiasing);
            auto ink=palette().windowText().color();
            ink.setAlpha(ui::hover);
            p.setPen(ink);
            p.setBrush(look::fit(background,slope,rect()));
            p.drawRoundedRect(QRectF(rect()).adjusted(.5,.5,-.5,-.5),14,14);
        }
    } sample;
    QLabel sampleCaption{uiText("ОБРАЗЕЦ")};
    QLineEdit search;
    QLabel message;
    QToolButton leave, quit, find;
    QVBoxLayout *list;
    QBoxLayout *tabs;
    ViewChange dissolve{this};
    Artwork picture;
    Titles track;
    Slider progress;
    QList<Knob *> transport;
    QStringList names{uiText("Облик"),uiText("Коллекция"),uiText("Воспроизведение"),uiText("Библиотека"),uiText("Интерфейс"),
                      uiText("Сеть"),uiText("Данные плеера")};
    QList<QToolButton *> buttons;
    int page=0, contentWidth=0;
    bool compact=false;
    QPointer<look::Palette> editor;
    bool folding=false, refreshPending=false;
    QBrush preview;
    QVBoxLayout *paletteBox=nullptr;
    BlikSound audio{};
    bool apple=false, shops=false;
    QString proxy, summary;
    size_t issues=0;
    bool loaded=false, readingLibrary=false;
    QPointer<QLabel> libraryDetails, folderDetails;
    QString profileSize;
    QJsonObject logInfo, discordOptions;
    bool counting=false, readingLog=false;
    QVBoxLayout *box = nullptr;
    QStringList words;
    bool sectionMatch=false;

    class Toggle final : public QAbstractButton {
        Window &w;
        QVariantAnimation move;
        double pos=0;
        void paintEvent(QPaintEvent *) override {
            QPainter p(this);
            p.setRenderHint(QPainter::Antialiasing);
            p.setPen(Qt::NoPen);
            p.setBrush(w.darkMode ? QColor(255,255,255,22) : QColor(0,0,0,25));
            p.drawRoundedRect(rect(),7,7);
            p.setOpacity(isEnabled() ? pos : pos*.45);
            p.setBrush(look::gradient(w.theme["active"].toObject()["colors"].toArray(),2));
            p.drawRoundedRect(rect(),7,7);
            p.setOpacity(isEnabled() ? 1 : .55);
            const auto ink=look::color(w.theme["onRun"]);
            auto blend=[this](int a,int b){ return qRound(a+(b-a)*pos); };
            p.setBrush(QColor(blend(w.muted.red(),ink.red()),blend(w.muted.green(),ink.green()),
                              blend(w.muted.blue(),ink.blue())));
            p.drawRoundedRect(QRectF(3+18*pos,3,16,16),5,5);
            if (hasFocus() && focusPolicy()==Qt::TabFocus) {
                p.setPen(w.fg);
                p.setBrush(Qt::NoBrush);
                p.drawRoundedRect(rect().adjusted(0,0,-1,-1),7,7);
            }
        }
    public:
        Toggle(Window &owner,bool on) : w(owner),pos(on) {
            setFixedSize(40,22);
            setFocusPolicy(Qt::TabFocus);
            setCheckable(true);
            setChecked(on);
            move.setDuration(150);
            move.setEasingCurve(QEasingCurve::OutCubic);
            connect(&move,&QVariantAnimation::valueChanged,this,[this](QVariant t){ pos=t.toDouble(); update(); });
            connect(this,&QAbstractButton::toggled,this,[this](bool on) {
                move.stop();
                if (!w.motion) { pos=on; update(); return; }
                move.setStartValue(pos);
                move.setEndValue(on ? 1. : 0.);
                move.start();
            });
        }
    };

    void paintEvent(QPaintEvent *) override {
        if (preview.style()==Qt::NoBrush) w.surface.draw(this);
        else QPainter(this).fillRect(rect(),look::fit(preview,w.surface.current.slope,rect()));
    }

    void keyPressEvent(QKeyEvent *e) override {
        if (e->key()==Qt::Key_Escape) {
            if (!search.text().isEmpty()) search.clear();
            else if (compact && search.isVisible()) find.click();
            else back();
        } else if (e->matches(QKeySequence::Find)) { if (search.isHidden()) find.click(); search.setFocus(); search.selectAll(); }
        else QWidget::keyPressEvent(e);
    }

    void position() {
        frame.move(qRound(width()*(1-slide.currentValue().toDouble())),0);
    }
    void transition(QAbstractAnimation::Direction direction) {
        const bool opening=direction==QAbstractAnimation::Forward;
        if (!w.motion) {
            if (!opening) finish();
            return;
        }
        slide.setDirection(direction);
        if (slide.state()==QAbstractAnimation::Running) return;
        // SlideOver из 0.1.1. При развороте на ходу оставляем текущую кривую без скачка.
        if (opening) slide.setEasingCurve(pageCurve());
        else {
            QEasingCurve back(QEasingCurve::BezierSpline);
            back.addCubicBezierSegment({.55,.055},{.675,.19},{1,1});
            slide.setEasingCurve(back);
        }
        // Подготовка кадра входит во время перехода. После grab не ждём ещё один тик на нуле.
        QElapsedTimer elapsed;
        elapsed.start();
        if (!opening || frame.pixmap().isNull()) frame.setPixmap(grab());
        frame.resize(size());
        frame.move(opening ? width() : 0,0);
        frame.raise();
        frame.show();
        move(width(),0);
        slide.start();
        const int first=qBound(1,int(elapsed.elapsed()),16);
        slide.setCurrentTime(opening ? first : slide.duration()-first);
    }
    void back() {
        if (slide.direction()!=QAbstractAnimation::Backward) transition(QAbstractAnimation::Backward);
    }
    void finish() {
        hide();
        w.prefs=nullptr;
        if (w.art.isHidden()) w.art.setImage({});
        w.seek.play(w.motion && w.playing,w.motion);
        w.setFocus(Qt::OtherFocusReason);
        deleteLater();
        w.reclaim.start();
    }

    static void transparent(QScrollArea &area,QWidget *content) {
        area.setFrameShape(QFrame::NoFrame);
        area.setWidgetResizable(true);
        area.setWidget(content);
        area.viewport()->setAutoFillBackground(false);
        content->setAutoFillBackground(false);
    }
    bool eventFilter(QObject *object,QEvent *event) override {
        if (compact && object==navigation.viewport() && event->type()==QEvent::Wheel) {
            const auto *wheel=static_cast<QWheelEvent *>(event);
            auto *bar=navigation.horizontalScrollBar();
            const auto delta=wheel->pixelDelta().isNull() ? wheel->angleDelta() : wheel->pixelDelta();
            bar->setValue(bar->value()-(delta.x() ? delta.x() : delta.y()));
            return true;
        }
        return QWidget::eventFilter(object,event);
    }
    void resizeEvent(QResizeEvent *) override {
        compact=width()<860;
        const int x=compact ? 0 : 232;
        const int y=compact ? 108 : 0;
        const int pad=compact ? 12 : 32;
        const int right=width()>=1040 ? 280 : 0;
        side.setGeometry(0,0,compact ? width() : 232,compact ? y : height());
        side.setObjectName(compact ? "compact" : "rail");
        leave.setGeometry(8,6,168,38);
        find.setVisible(compact);
        find.setGeometry(width()-168,4,36,36);
        search.setVisible(!compact || find.isChecked());
        search.setGeometry(8,compact ? 58 : 52,side.width()-16,40);
        navigation.setVisible(!compact || !find.isChecked());
        navigation.setGeometry(compact ? 12 : 8,compact ? 60 : 100,side.width()-(compact ? 24 : 17),
                               compact ? 36 : qMax(36,side.height()-100));
        tabs->setDirection(compact ? QBoxLayout::LeftToRight : QBoxLayout::TopToBottom);
        tabs->setSpacing(compact ? 8 : 3);
        for (auto *b : buttons) {
            if ((b->objectName()=="pill")==compact && b->minimumWidth()>0) continue;
            b->setObjectName(compact ? "pill" : "tab");
            b->style()->unpolish(b);
            b->style()->polish(b);
            b->setFixedWidth(compact ? b->fontMetrics().horizontalAdvance(b->text())+44 : 215);
        }
        const int span=width()-x-right;
        const int area=qMin(760,span-2*pad);
        scroll.setGeometry(x+(span-area)/2,y,area,qMax(0,height()-y-36));
        quit.setGeometry(x+(span-150)/2,height()-36,150,36);
        const bool changed=bool(right)!=(sample.parentWidget()==this && !sample.isHidden());
        sampleCaption.setVisible(right);
        sampleCaption.setGeometry(width()-right+4,12,100,24);

        message.setGeometry(scroll.x(),height()-72,scroll.width(),36);
        if (slide.state()==QAbstractAnimation::Running) {
            slide.stop();
            frame.hide();
            frame.clear();
            if (slide.direction()==QAbstractAnimation::Backward) { finish(); return; }
        }
        if (changed || area!=contentWidth) { contentWidth=area; render(); }
        if (right) w.loadArt();
        else if (w.art.isHidden()) { w.art.setImage({}); sync(); }
        move(0,0);
    }
    void skin(QJsonObject scheme={},QString ramp={}) {
        setStyleSheet(QString(R"(
            #card {background:%1;border:1px solid %2;border-radius:14px}
            #option {color:%3}
            #rule {background:%2;margin:0 10px}
            #settingRow {margin:3px 0;border-radius:8px}
            #settingRow:enabled:hover {background:%2}
            #rowTitle {font-weight:500}
            #action:disabled {color:%3}
            #danger {color:%6;font-weight:500}
            #sub,#heading2 {color:%3;font-size:12px}
            #heading2 {font-weight:600;letter-spacing:1px}
            #action,#exit {font-size:13px;font-weight:600;padding:3px 12px}
            #tab,#option,#tone {color:%3;padding:0 8px;text-align:left}
            #tab:checked,#tone:checked {color:%4;font-weight:600}
            #tab:checked {background:%2}
            #tone:checked {border-bottom:2px solid %5;border-radius:0}
            #tab:focus,#tone:focus,#palette:focus,#option:focus {border:none}
            #tab:checked:hover {background:%2}
            #pill {padding:0 10px;background:%2;color:%4;border:1px solid %2;border-radius:18px;font-weight:600}
            #pill:checked {background:%4;color:%1}
            #future QLabel {color:%3}
            #season {font-size:13px;font-weight:600}
            #tone {padding:0;margin-left:12px}
            #back {font-size:16px;font-weight:600;text-align:left;padding-left:8px}
            #palette {font-size:12px;color:%3;padding:0 0 3px 0}
            #palette:hover {background:%2}
            #palette:checked {color:%4;font-weight:600}
            QSlider::groove:horizontal {height:4px;background:%2;border-radius:2px}
            QSlider::sub-page:horizontal {background:%5;border-radius:2px}
            QSlider::handle:horizontal {background:%4;width:14px;margin:-5px 0;border-radius:7px}
            #sampleLine::handle:horizontal {width:0}
            #error {background:%1;padding:4px;border-radius:8px}
        )").arg(scheme.isEmpty() ? w.panelColor.name() : look::color(scheme["panel"]).name(),ui::rule(w.darkMode),
                 w.muted.name(),w.fg.name(),ramp.isEmpty() ? w.accentStyle() : ramp,
                 ui::danger(w.darkMode).name()));
        sample.slope=w.surface.current.slope;
        sample.background=preview.style()==Qt::NoBrush ? w.surface.current.back : preview;
        sample.update();
        track.setPalette(w.themePalette);
        picture.setPalette(w.themePalette);
        w.icon(leave,"back",w.muted,18);
        w.icon(find,"search",w.muted,18);
        for (auto *b : transport) { b->setPalette(w.themePalette); b->stops=w.seek.stops; }
        sync();
    }
    void buildSample() {
        sampleCaption.setParent(this);
        sampleCaption.setObjectName("heading2");
        track.titleSize=14;
        picture.setParent(&sample);
        track.setParent(&sample);
        progress.setParent(&sample);
        progress.setObjectName("sampleLine");
        progress.setTracking(false);
        connect(&progress,&QSlider::actionTriggered,this,[this]{ w.send(BLIK_SEEK,progress.sliderPosition()); });
        for (QAbstractButton *source : QList<QAbstractButton *>{&w.mix,&w.back,&w.toggle,&w.next,&w.loop}) {
            auto *b=new Knob;
            b->setParent(&sample);
            transport.append(b);
            b->setToolTip(source->toolTip());
            b->installEventFilter(&w);
            connect(b,&QToolButton::clicked,source,&QAbstractButton::click);
        }
        connect(&w.seek,&QSlider::valueChanged,this,[this](int value) {
            if (!progress.isSliderDown() && sample.isVisible()) progress.setValue(value);
        });
    }

    void section(int i) {
        if (i==page && search.text().isEmpty()) { buttons[i]->setChecked(true); return; }
        page=i;
        if (compact) navigation.ensureWidgetVisible(buttons[i],4,0);
        QSignalBlocker block(search);
        search.clear();
        scroll.verticalScrollBar()->setValue(0);
        render(true);
    }

    bool matches(QString text) const {
        text=text.toLower().replace(u'ё',u'е');
        for (const auto &word : words) if (!text.contains(word)) return false;
        return true;
    }

    QLabel *row(QByteArray symbol,QString name,QString desc={},QWidget *control=nullptr) {
        if (!sectionMatch && !matches(name+" "+desc)) { delete control; return nullptr; }
        if (box->count() && box->itemAt(box->count()-1)->widget()) {
            auto *line=new QWidget;
            line->setObjectName("rule");
            line->setFixedHeight(1);
            line->setAttribute(Qt::WA_StyledBackground);
            box->addWidget(line);
        }
        QWidget *item;
        if (auto *button=qobject_cast<QAbstractButton *>(control)) {
            auto *target=new QToolButton;
            target->setObjectName("settingRow");
            target->setFocusPolicy(Qt::NoFocus);
            target->setCursor(Qt::PointingHandCursor);
            target->setAccessibleName(name);
            target->setSizePolicy(QSizePolicy::Expanding,QSizePolicy::Minimum);
            connect(target,&QToolButton::clicked,button,[button] {
                auto *choice=qobject_cast<QToolButton *>(button);
                if (choice && choice->isEnabled() && choice->menu()) choice->showMenu();
                else button->click();
            });
            item=target;
        } else item=new QWidget;
        auto *line=new QHBoxLayout(item);
        line->setContentsMargins(10,3,10,3);
        line->setSpacing(14);
        item->setMinimumHeight(44);
        auto *image=new QLabel;
        image->setPixmap(glyph(symbol,w.muted,18,devicePixelRatioF()));
        image->setAttribute(Qt::WA_TransparentForMouseEvents);
        image->setFixedWidth(20);
        line->addWidget(image);
        auto *labels=new QVBoxLayout;
        labels->setSpacing(0);
        line->addLayout(labels,1);
        QLabel *description=nullptr;
        for (int i=0;i<2;++i) {
            if (i && desc.isEmpty()) break;
            auto *label=new QLabel(i ? desc : name);
            label->setTextFormat(Qt::PlainText);
            label->setObjectName(i ? "sub" : symbol=="reset" ? "danger" : "rowTitle");
            label->setWordWrap(true);
            label->setAttribute(Qt::WA_TransparentForMouseEvents);
            labels->addWidget(label);
            if (i) description=label;
        }
        if (control) {
            control->setAccessibleName(name);
            if (contentWidth<485 && control->sizeHint().width()>100) labels->addWidget(control);
            else line->addWidget(control);
        }
        box->addWidget(item);
        return description;
    }
    QToolButton *button(QString text,QString id="action") {
        auto *b=new QToolButton;
        b->setText(text);
        b->setObjectName(id);
        b->setCursor(Qt::PointingHandCursor);
        b->setMinimumHeight(28);
        return b;
    }
    void action(QByteArray symbol,QString name,QAction &a,QString desc={},QString label={}) {
        auto *b=button(label);
        if (label.isEmpty()) w.icon(*b,"chevron",w.muted,18);
        b->setEnabled(a.isEnabled());
        connect(b,&QToolButton::clicked,&a,&QAction::trigger);
        connect(&a,&QAction::enabledChanged,b,&QWidget::setEnabled);
        row(symbol,name,desc,b);
    }
    void option(QByteArray symbol,QString name,QAction &a,QString desc={}) {
        auto *b=new Toggle(w,a.isChecked());
        b->setEnabled(a.isEnabled());
        connect(b,&QAbstractButton::clicked,&a,&QAction::trigger);
        connect(&a,&QAction::enabledChanged,b,&QWidget::setEnabled);
        connect(&a,&QAction::toggled,b,&QAbstractButton::setChecked);
        row(symbol,name,desc,b);
    }
    template<class Change>
    Toggle *toggle(bool on,Change change) {
        auto *b=new Toggle(w,on);
        connect(b,&QAbstractButton::clicked,this,change);
        return b;
    }
    template<class Change>
    QWidget *scale(int low,int high,int value,QString unit,Change change) {
        auto *control=new QWidget;
        auto *line=new QHBoxLayout(control);
        line->setContentsMargins(0,0,0,0);
        auto *bar=new Slider;
        bar->setRange(low,high);
        bar->setValue(value);
        bar->setTracking(false);
        bar->setFixedWidth(qBound(75,contentWidth-314,200));
        auto *text=new QLabel;
        text->setObjectName("option");
        text->setFixedWidth(56);
        text->setAlignment(Qt::AlignRight|Qt::AlignVCenter);
        line->addWidget(bar);
        line->addWidget(text);
        auto show=[text,unit](int n){ text->setText(!n && unit==uiText(" с") ? uiText("выкл.") : QString::number(n)+unit); };
        show(value);
        connect(bar,&QSlider::sliderMoved,text,show);
        connect(bar,&QSlider::valueChanged,text,show);
        connect(bar,&QSlider::valueChanged,this,change);
        return control;
    }
    // Высота пунктов и место для галочки одинаковы при любом системном стиле.
    template<class Change>
    QToolButton *select(QStringList options,int active,Change change,QJsonArray colors={}) {
        auto *b=button(options.value(active),"option");
        auto *menu=new Choices(b,w,!colors.isEmpty());
        b->setMenu(menu);
        b->setPopupMode(QToolButton::InstantPopup);
        if (colors.isEmpty()) w.dropdown(*b);
        else {
            b->setObjectName("direction");
            b->setFixedSize(look::directionSize);
            b->setIconSize(look::directionSize);
            b->setToolButtonStyle(Qt::ToolButtonIconOnly);
            b->setIcon(look::sample(colors,active,devicePixelRatioF(),w.fg,look::color(w.theme["onRun"])));
            b->setAccessibleDescription(options.value(active));
        }
        auto *group=new QActionGroup(menu);
        auto font=b->font();
        font.setPixelSize(14);
        font.setWeight(QFont::DemiBold);
        const QFontMetrics metrics(font);
        int width=0;
        for (int i=0;i<options.size();++i) {
            width=qMax(width,metrics.horizontalAdvance(options.at(i)));
            auto *a=menu->addAction(options.at(i));
            group->addAction(a);
            a->setCheckable(true);
            a->setChecked(i==active);
            if (!colors.isEmpty()) a->setIcon(look::sample(colors,i,devicePixelRatioF(),w.fg));
            connect(a,&QAction::triggered,b,[=] {
                if (colors.isEmpty()) b->setText(a->text());
                change(i);
            });
        }
        menu->setMinimumWidth(width+58+(colors.isEmpty() ? 0 : look::directionSize.width()+12));
        return b;
    }

    void appearance() {
        auto *tones=new QWidget;
        auto *line=new QHBoxLayout(tones);
        line->setContentsMargins(0,0,0,0); line->setSpacing(0);
        const QStringList labels{uiText("Система"),uiText("Светлая"),uiText("Тёмная")};
        for (int i=0;i<3;++i) {
            auto *b=button(labels[i],"tone");
            b->setCheckable(true);
            b->setAutoExclusive(true);
            b->setChecked(w.theme["shade"]==look::shades[i]);
            connect(b,&QToolButton::clicked,this,[this,i]{ w.requestLook({{"shade",look::shades[i]}}); });
            line->addWidget(b);
        }
        row("contrast",uiText("Тема"),{},tones);
        const auto active=w.theme["active"].toObject();
        auto colors=active["colors"].toArray();
        const auto name=active["name"].toString();
        const auto choices=w.theme["choices"].toArray();
        const auto index=std::find(choices.constBegin(),choices.constEnd(),QJsonValue(active))-choices.constBegin();
        const auto display=index<w.theme["own"].toInt() ? language::themeName(name) : name;
        if (sectionMatch || matches(uiText("Цвет палитра своя ")+display)) {
            auto *selected=button(display,"option");
            connect(selected,&QToolButton::clicked,this,[this]{ editTheme(); });
            row("palette",uiText("Цвет"),{},selected);
            auto *grid=new QGridLayout;
            grid->setContentsMargins(10,0,10,0);
            grid->setSpacing(0);
            const int count=qBound(2,(contentWidth-28)/90,8);
            int cell=0;
            for (int i=0;i<=choices.size();++i) {
                if (i>=w.theme["builtins"].toInt() && i<w.theme["own"].toInt()) continue;
                const bool add=i==choices.size();
                const auto data=add ? QJsonObject{} : choices[i].toObject();
                const auto label=data["name"].toString();
                auto *b=button(add ? uiText("своя") : i<w.theme["own"].toInt() ? language::themeName(label) : label,"palette");
                const bool on=!add && active==data;
                b->setCheckable(on);
                b->setChecked(on);
                b->setToolButtonStyle(Qt::ToolButtonTextUnderIcon);
                b->setSizePolicy(QSizePolicy::Expanding,QSizePolicy::Preferred);
                b->setFixedHeight(56);
                b->setIconSize(QSize(32,32));
                const auto dpr=devicePixelRatioF();
                QPixmap pix(qRound(32*dpr),qRound(32*dpr));
                pix.setDevicePixelRatio(dpr);
                pix.fill(Qt::transparent);
                QPainter p(&pix);
                p.setRenderHint(QPainter::Antialiasing);
                if (add) p.drawPixmap(2,2,glyph("plus-circle",w.muted,28,dpr));
                else {
                    p.setPen(Qt::NoPen);
                    if (on) { p.setBrush(w.fg); p.drawEllipse(QRectF(.5,.5,31,31)); }
                    p.setBrush(look::gradient(data["colors"].toArray(),5));
                    p.drawEllipse(QRectF(4,4,24,24));
                }
                p.end();
                b->setIcon(pix);
                connect(b,&QToolButton::clicked,this,[this,b,on,add,label] {
                    if (on) b->setChecked(true);
                    else if (add) editTheme();
                    else w.requestLook({{"choose",label}});
                });
                grid->addWidget(b,cell/count,cell%count);
                ++cell;
            }
            box->addLayout(grid);
            box->addSpacing(4);
            paletteBox=new QVBoxLayout;
            paletteBox->setContentsMargins(10,0,10,0);
            box->addLayout(paletteBox);
            for (int i=w.theme["own"].toInt();i<choices.size();++i) if (choices[i].toObject()==active) {
                auto *remove=button(uiText("Удалить"));
                connect(remove,&QToolButton::clicked,this,[this,name]{
                    if (w.confirmRemoval(uiText("Удалить тему?"),name,uiText("Удалить"))) w.requestLook({{"remove",name}});
                });
                row("brush",uiText("Своя тема"),name,remove);
            }
        }
        row("bucket",uiText("Цвет темы на фоне"),{},select({uiText("нет"),uiText("слегка"),uiText("заметно"),uiText("сильно")},w.theme["tint"].toInt(),
            [this](int i){ w.requestLook({{"tint",look::tints[i]}}); }));
        if (w.theme["tint"].toInt()) {
            row("gradient",uiText("Градиент фона"),{},toggle(w.theme["runs"].toBool(),[this](bool on){ w.requestLook({{"runs",on}}); }));
            if (w.theme["runs"].toBool()) {
                if (active["seedAt"].toInt()*2>=colors.size()) {
                    QJsonArray reversed;
                    for (auto v:colors) reversed.prepend(v);
                    colors=reversed;
                }
                const auto base=w.panelColor, start=look::color(colors.first());
                auto mix=[](int a,int b){ return qRound(.7*a+.3*b); };
                colors.prepend(qint64(qRgb(mix(base.red(),start.red()),mix(base.green(),start.green()),
                                            mix(base.blue(),start.blue()))));
                row("arrow-out",uiText("Направление градиента"),{},select(
                    {uiText("снизу вверх"),uiText("сверху вниз"),uiText("слева направо"),uiText("справа налево"),uiText("из угла вверх"),uiText("из угла вниз"),uiText("из середины")},
                    w.theme["slope"].toInt(),[this](int i){ w.requestLook({{"slope",look::slopes[i]}}); },colors));
            }
        }
        row("blur",uiText("Размытие стекла"),uiText("Размывает фон за панелями. Может замедлять прокрутку"),
            toggle(w.theme["blur"].toBool(),[this](bool on){w.requestLook({{"blur",on}});}));
        if (w.theme["blur"].toBool())
            row("drop",uiText("Непрозрачность стекла"),{},scale(85,100,qRound(w.theme["veil"].toDouble()*100)," %",
                [this](int n){ w.requestLook({{"veil",n/100.}}); }));
    }
    void editTheme() {
        const auto active=w.theme["active"].toObject();
        if (!paletteBox || folding) return;
        if (!editor) {
            const bool custom=w.theme["choices"].toArray().toVariantList().indexOf(active.toVariantMap())>=w.theme["own"].toInt();
            auto *clip=w.motion ? new QWidget : nullptr;
            auto *reveal=clip ? new QVariantAnimation(clip) : nullptr;
            editor=new look::Palette(this,active,custom,[this,clip,reveal](QJsonObject changes){
                if (folding) return;
                if (!changes.isEmpty()) w.requestLook(changes);
                if (!reveal) { editor->close(); return; }
                folding=true;
                setFocus(Qt::OtherFocusReason);
                editor->setAttribute(Qt::WA_TransparentForMouseEvents);
                reveal->stop();
                {
                    // Смена конечной точки сама посылает valueChanged на старой позиции.
                    QSignalBlocker block(reveal);
                    reveal->setDuration(180);
                    reveal->setStartValue(clip->height());
                    reveal->setEndValue(0);
                }
                reveal->start();
            });
            editor->preview=[this](QJsonArray colors,QString ramp) {
                if (colors.isEmpty()) {
                    setFocus(Qt::OtherFocusReason);
                    preview={};
                    skin();
                } else {
                    const auto bytes=QJsonDocument(colors).toJson(QJsonDocument::Compact);
                    auto data=takeString(blik_preview(viewOf(bytes),w.darkMode,w.theme["tint"].toInt(),w.theme["runs"].toBool()));
                    if (data.isEmpty()) { notify(QString::fromUtf8(pereliv_error())); return; }
                    const auto scheme=QJsonDocument::fromJson(data).object();
                    preview=look::gradient(scheme["back"].toArray(),w.theme["slope"].toInt());
                    skin(scheme,ramp);
                }
                update();
            };
            editor->setAttribute(Qt::WA_DeleteOnClose);
            if (clip) {
                // Меняем видимую область, не сжимая поля и ползунки.
                auto *layout=new QVBoxLayout(clip);
                layout->setContentsMargins(0,0,0,0);
                layout->setSizeConstraint(QLayout::SetNoConstraint);
                layout->addWidget(editor,0,Qt::AlignTop);
                paletteBox->addWidget(clip);
                connect(editor,&QObject::destroyed,clip,&QObject::deleteLater);
                reveal->setDuration(240);
                reveal->setEasingCurve(pageCurve());
                reveal->setStartValue(0);
                editor->setMinimumHeight(editor->sizeHint().height());
                reveal->setEndValue(editor->minimumHeight());
                clip->setMaximumHeight(0);
                connect(reveal,&QVariantAnimation::valueChanged,clip,[this,clip](QVariant height) {
                    clip->setMaximumHeight(height.toInt());
                    if (!folding) scroll.ensureWidgetVisible(clip,8,8);
                });
                connect(reveal,&QVariantAnimation::finished,editor,[this,clip,palette=editor.data()] {
                    if (editor!=palette) return;
                    if (folding) {
                        folding=false;
                        palette->close();
                        if (refreshPending) refresh(true);
                        return;
                    }
                    clip->setMaximumHeight(QWIDGETSIZE_MAX);
                    scroll.ensureWidgetVisible(clip,8,8);
                });
                reveal->start();
                return;
            }
            paletteBox->addWidget(editor);
        }
        editor->show();
        QTimer::singleShot(0,editor,[this]{ if (editor) scroll.ensureWidgetVisible(editor,8,8); });
    }
    void audioCommand(QToolButton *button,QString program,QStringList args,std::function<void(QByteArray)> done) {
        button->setEnabled(false);
        auto *process=new QProcess(qApp);
        auto env=QProcessEnvironment::systemEnvironment();
        env.remove("LD_LIBRARY_PATH");
        process->setProcessEnvironment(env);
        process->setStandardErrorFile(QProcess::nullDevice());
        connect(process,&QProcess::errorOccurred,process,[this,guard=QPointer<QToolButton>(button),process,program](QProcess::ProcessError error){
            if (error!=QProcess::FailedToStart) return;
            process->deleteLater();
            if (!guard) return;
            guard->setEnabled(true);
            notify(QString(uiText("Не удалось запустить %1")).arg(program));
        });
        connect(process,&QProcess::finished,process,&QObject::deleteLater);
        connect(process,&QProcess::finished,button,[this,button,process,done](int code,QProcess::ExitStatus status){
            button->setEnabled(true);
            if (code || status!=QProcess::NormalExit)
                return notify(uiText("Не удалось получить или изменить аудиовыход. Проверьте звуковой сервер"));
            done(process->readAllStandardOutput());
        });
        QTimer::singleShot(2500,process,&QProcess::kill);
        process->start("/usr/bin/"+program,args);
    }
    void outputs(QToolButton *button,QString target={},bool verify=false) {
        audioCommand(button,"pactl",{"-f","json","list"},[this,button,target,verify](QByteArray data){
            if (!button->isVisible()) return;
            auto graph=QJsonDocument::fromJson(data).object();
            const auto sinks=graph["sinks"].toArray();
            if (sinks.isEmpty()) return notify(uiText("Нет доступных аудиовыходов"));
            // В PipeWire PID может быть только у клиента, а у потока — его индекс Pulse.
            const auto pid=QString::number(QCoreApplication::applicationPid());
            const auto owner=[](const QJsonValue &node){
                auto props=node["properties"].toObject();
                auto pid=props.value("pipewire.sec.pid").toVariant().toString();
                return pid.isEmpty() ? props.value("application.process.id").toVariant().toString() : pid;
            };
            QHash<QString,QString> clients;
            for (QJsonValue client:graph["clients"].toArray())
                clients.insert(client["index"].toVariant().toString(),owner(client));
            int stream=-1,current=-1,node=-1;
            for (QJsonValue input:graph["sink_inputs"].toArray()) {
                auto id=input["client"].toVariant().toString();
                if (clients.value(id,owner(input))!=pid) continue;
                if (stream>=0) return notify(uiText("У плеера несколько звуковых потоков"));
                stream=input["index"].toInt(-1);
                current=input["sink"].toInt(-1);
                node=input["properties"]["object.id"].toVariant().toString().toInt();
            }
            if (stream<0) return notify(uiText("Поток плеера не найден. Запустите воспроизведение"));
            const bool pipewire=node>0 && QFileInfo("/usr/bin/pw-metadata").isExecutable();
            const bool system=target=="@DEFAULT_SINK@";
            if (target.isEmpty() || (system && verify)) {
                audioCommand(button,"pactl",{"get-default-sink"},[this,button,sinks,current,node,pipewire,verify](QByteArray data){
                    auto name=QString::fromUtf8(data.trimmed());
                    bool matches=false;
                    for (QJsonValue sink:sinks)
                        if (sink["name"].toString()==name && sink["index"].toInt(-1)==current) matches=true;
                    if (verify) {
                        if (!matches) notify(uiText("Звуковой сервер не переключил выход"));
                        return;
                    }
                    // Совпадение выходов не означает, что поток следует за системой.
                    if (pipewire && matches) {
                        audioCommand(button,"pw-metadata",{"-n","default",QString::number(node)},[this,button,sinks,current,name](QByteArray meta){
                            auto key=meta.contains("key:'target.object'") ? "target.object" : "target.node";
                            auto prefix=QByteArray("key:'")+key+"' value:'";
                            outputMenu(button,sinks,current,name,!meta.contains(prefix) || meta.contains(prefix+"-1'"));
                        });
                    } else outputMenu(button,sinks,current,name,matches);
                });
                return;
            }
            // За время показа меню устройство или поток могли исчезнуть.
            QString serial;
            if (system) serial="-1"; // WirePlumber снимает привязку даже при совпадении выходов.
            else {
                QJsonValue device;
                for (QJsonValue sink:sinks) if (sink["name"].toString()==target) device=sink;
                if (!device.isObject()) return notify(uiText("Устройство отключено. Выберите другой выход"));
                if (verify) {
                    if (device["index"].toInt(-1)!=current) notify(uiText("Звуковой сервер не переключил выход"));
                    return;
                }
                serial=device["properties"]["object.serial"].toVariant().toString();
            }
            auto check=[this,button,target](QByteArray){
                button->setEnabled(false);
                QTimer::singleShot(400,button,[this,button,target]{ outputs(button,target,true); });
            };
            // PipeWire может подтвердить move-sink-input, оставив прежний маршрут.
            if (pipewire && (system || serial.toULongLong()))
                audioCommand(button,"pw-metadata",{"-n","default","--",QString::number(node),"target.object",serial,"Spa:Id"},check);
            else
                audioCommand(button,"pactl",{"move-sink-input",QString::number(stream),target},check);
        });
    }
    void outputMenu(QToolButton *button,const QJsonArray &sinks,int current,const QString &system,bool follows) {
        if (!button->isVisible()) return;
        auto *menu=new Choices(button,w);
        menu->setAttribute(Qt::WA_DeleteOnClose);
        menu->setMaximumWidth(qMin(360,w.width()-16));
        const QString title=uiText("Системный");
        auto *automatic=menu->addAction(title,button,[this,button]{ outputs(button,"@DEFAULT_SINK@"); });
        automatic->setCheckable(true);
        automatic->setChecked(follows);
        menu->addSeparator();
        for (QJsonValue sink:sinks) {
            auto name=sink["name"].toString();
            if (name.isEmpty() || sink["index"].toInt(-1)<0) continue;
            auto label=sink["properties"]["node.nick"].toString();
            if (label.isEmpty()) label=sink["description"].toString();
            if (label.isEmpty() || label.contains("(null)")) label=name;
            if (name==system) automatic->setText(title+" · "+label);
            auto *item=menu->addAction(label,button,[this,button,name]{ outputs(button,name); });
            item->setCheckable(true);
            item->setChecked(!follows && sink["index"].toInt()==current);
        }
        menu->below(button);
    }
    void sound() {
        auto *output=button(uiText("Выбрать…"),"option");
        w.dropdown(*output);
        connect(output,&QToolButton::clicked,output,[this,output]{ outputs(output); });
        row("volume",uiText("Аудиовыход"),uiText("Только для текущего потока плеера"),output);
        auto *direct=toggle(audio.direct,[this](bool on){ audio.direct=on; w.saveSound(audio); });
        auto *blend=scale(0,12,qRound(audio.blendMs/1000.),uiText(" с"),[this](int n){ audio.blendMs=n*1000; w.saveSound(audio); });
        auto *level=toggle(!audio.direct && audio.leveling,[this](bool on){ audio.leveling=on; w.saveSound(audio); });
        // Поиск может убрать любую из трёх строк.
        if (!row("album",QStringLiteral("Bit-perfect"),uiText("Отключает перелив и нормализацию. Для точной передачи нужна громкость плеера 100%. Если трек записан на 44,1 кГц, устройство тоже должно работать на 44,1 кГц. При 48 кГц звук будет пересчитан."),direct)) direct=nullptr;
        if (auto *desc=row("animation",uiText("Перелив треков"),uiText("Конец трека звучит вместе с началом следующего"),blend)) {
            auto *bar=blend->findChild<QSlider *>();
            auto *text=blend->findChild<QLabel *>();
            w.directEffect(direct,bar,audio.direct,desc->parentWidget());
            if (audio.direct) text->setText(uiText("выкл."));
            if (direct) connect(direct,&QAbstractButton::toggled,bar,[text,bar](bool on){
                const int seconds=on ? 0 : bar->value();
                text->setText(seconds ? QString::number(seconds)+uiText(" с") : uiText("выкл."));
            });
        }
        if (auto *desc=row("levels",uiText("Нормализация громкости"),uiText("Тихие и громкие треки звучат примерно на одном уровне"),level)) {
            w.directEffect(direct,level,audio.direct,desc->parentWidget());
            if (direct) connect(direct,&QAbstractButton::toggled,level,[this,level](bool on){ level->setChecked(!on && audio.leveling); });
        }
        const QList<int> minutes{0,1,5,15,30,45,60,90,120};
        QStringList labels;
        for (int n:minutes) labels << (n ? QString(uiText("%1 мин")).arg(n) : uiText("выкл."));
        const int active=w.sleepTimer.isActive() ? minutes.indexOf(w.sleepTimer.interval()/60000) : 0;
        auto *sleep=select(labels,active,[this,minutes](int index){
            if (index) w.sleepTimer.start(minutes[index]*60000);
            else w.sleepTimer.stop();
        });
        connect(&w.sleepTimer,&QTimer::timeout,sleep,[sleep]{
            sleep->menu()->actions().first()->setChecked(true);
            sleep->setText(uiText("выкл."));
        });
        row("moon",uiText("Таймер сна"),{},sleep);
        row("levels",uiText("Сохранять ReplayGain в файлах"),uiText("Другие плееры смогут использовать теги ReplayGain"),
            toggle(audio.writeGain,[this](bool on){ audio.writeGain=on; w.saveSound(audio); }));
        row("fast-forward",uiText("Шаг перемотки"),uiText("Для клавиш ← и →"),
            scale(1,30,w.seek.singleStep()/1000,uiText(" с"),[this](int n){ w.saveStep(n); }));
        row("skip-previous",uiText("Кнопка «Назад»"),uiText("После этого времени кнопка возвращает к началу трека"),
            scale(0,10,qRound(audio.backMs/1000.),uiText(" с"),[this](int n){ audio.backMs=n*1000; w.saveSound(audio); }));
    }
    void readLibrary() {
        if (readingLibrary || !w.library.isEnabled()) return;
        readingLibrary=true;
        QMetaObject::invokeMethod(&w.worker,[owner=&w,guard=QPointer<Preferences>(this)]{
            auto text=QString::fromUtf8(takeString(blik_library_summary(owner->session)));
            auto errors=blik_issue_count(owner->session);
            QMetaObject::invokeMethod(owner,[guard,text,errors]{
                if (!guard) return;
                guard->readingLibrary=false;
                const bool changed=guard->issues!=errors;
                guard->issues=errors;
                guard->summary=text;
                if (changed && (guard->page==3 || !guard->words.isEmpty())) guard->render();
                else if (guard->libraryDetails) guard->libraryDetails->setText(text);
            });
        });
    }
    void library() {
        if (summary.isEmpty()) readLibrary();
        auto *refresh=button(uiText("Обновить"));
        connect(refresh,&QToolButton::clicked,this,[this]{ w.refreshLibrary(false); });
        if (issues) action("alert",QString(uiText("Ошибок чтения: %1")).arg(issues),
                                      w.library,uiText("Открыть список файлов и причины ошибок"));
        refresh->setEnabled(w.library.isEnabled());
        connect(&w.library,&QAction::enabledChanged,refresh,&QWidget::setEnabled);
        libraryDetails=row("library",uiText("В библиотеке"),summary.isEmpty() ? QString(uiText("Треков — %1")).arg(w.tiles.count) : summary,refresh);
        row("line-spacing",uiText("Высота строки в «Прослушивании»"),uiText("В компактных строках название и исполнитель стоят рядом"),
            scale(36,60,w.order.height,{},[this](int n){ w.setRows(n); w.saveLayout("rowHeight",n); }));
        row("grid",uiText("Столбцы сетки"),{},select({uiText("автоматически"),"2","3","4","5","6","7","8"},qMax(0,w.columns-1),
            [this](int i){ int n=i ? i+1 : 0; w.setColumns(n); w.saveLayout("columns",n); }));
        option("file-move",uiText("Перемещать файлы при перетаскивании"),w.moveDropped,w.moveDropped.toolTip());
        row("trash",uiText("Удаление файлов"),uiText("При удалении из меню трека"),select({uiText("в корзину"),uiText("навсегда")},w.eraseNow,
            [this](int i){ w.saveFileOptions(w.showFolder,i==1); }));
        row("folder-open",uiText("Пункт «Показать в папке»"),uiText("В меню трека"),
            toggle(w.showFolder,[this](bool on){ w.saveFileOptions(on,w.eraseNow); }));
        auto *tags=button({});
        w.icon(*tags,"chevron",w.muted,18);
        connect(tags,&QToolButton::clicked,this,[this]{ w.refreshLibrary(true); });
        row("refresh",uiText("Перечитать теги всех файлов"),uiText("После изменений в другой программе"),tags);
        action("rename",uiText("Переименовать файлы по тегам…"),w.batch,uiText("«Исполнитель - Название»"));
    }
    void interface() {
        QStringList languages{uiText("Система")};
        for (auto &entry : language::locales) languages.append(QString::fromUtf8(entry.nativeName));
        row("globe",uiText("Язык интерфейса"),uiText("Изменения вступят в силу после перезапуска"),
            select(languages,language::preference,[this](int i) {
                if (!language::save(i)) return notify(uiText("Не удалось сохранить язык"));
                const auto *selected=language::resolve(i);
                if (selected==language::active) return;
                Sheet prompt(&w);
                prompt.setWindowTitle(uiText("Перезапустить плеер?"));
                prompt.question(QString(uiText("Новый язык — %1. Если отложить, он применится при следующем запуске."))
                    .arg(QString::fromUtf8(selected->nativeName)),uiText("Перезапустить"),nullptr,uiText("Позже"));
                if (prompt.confirmed()) QCoreApplication::exit(restartForLanguage);
            }));
        const auto actions=w.opening.actions();
        row("open-full",uiText("Размер окна при запуске"),{},select({uiText("как при закрытии"),uiText("развёрнутое"),uiText("обычное")},
            actions.indexOf(w.opening.checkedAction()),[actions](int i){ actions[i]->trigger(); }));
        option("terminal",uiText("Автозапуск плеера"),w.autostart,w.autostart.toolTip());
        option("minimize",w.closeToTray.text(),w.closeToTray,w.closeToTray.toolTip());
        action("keyboard",uiText("Горячие клавиши"),w.keys);
        option("bulb",uiText("Подсказки при наведении"),w.tips);
        row("animation",uiText("Анимации"),uiText("Переходы, эффекты кнопок и анимация полосы воспроизведения"),
            toggle(w.motion,[this](bool on){ w.requestLook({{"motion",on}}); }));
        option("mouse",uiText("Автопрокрутка колёсиком"),w.wheel,uiText("Скорость зависит от расстояния курсора до точки нажатия"));
    }
    void network() {
        row("globe",uiText("Доступ к интернету"),uiText("Для онлайн-поиска, каталогов, обновлений и Discord"),
            toggle(w.online,[this](bool on){ w.saveNetwork(on,apple,shops,proxy); }));
        auto *edit=button(uiText("Задать"));
        edit->setEnabled(w.online);
        connect(edit,&QToolButton::clicked,this,[this]{
            auto address=w.textPrompt(uiText("HTTP-прокси"),uiText("Адрес и порт"),proxy,uiText("Сохранить"),true);
            if (address) w.saveNetwork(w.online,apple,shops,*address);
        });
        row("globe",uiText("HTTP-прокси"),!w.online ? uiText("Интернет отключён") : proxy.isEmpty() ? uiText("Системный прокси") : proxy,edit);
        auto *ask=toggle(w.online && apple,[this](bool on){ w.saveNetwork(w.online,on,shops,proxy); });
        ask->setEnabled(w.online);
        row("globe-search",uiText("Поиск в Apple Music"),uiText("Для поиска тегов и обложек передаются исполнитель и название"),ask);
        auto *buy=toggle(w.online && shops,[this](bool on){ w.saveNetwork(w.online,apple,on,proxy); });
        buy->setEnabled(w.online);
        row("store",uiText("Показывать, где купить трек"),uiText("В меню трека"),buy);
    }

    bool confirmUpload(bool automatic) {
        Sheet prompt(&w);
        prompt.setWindowTitle(uiText("Публиковать обложки?"));
        prompt.question(
            uiText("Уменьшенная копия станет доступна всем по ссылке.")+
            (automatic ? QString(uiText(" При автовыборе копия может попасть в несколько сервисов.")) : QString{}),
            uiText("Публиковать"));
        return prompt.confirmed();
    }
    void discordCard() {
        const auto &data=discordOptions;
        auto flag=[&](QByteArray icon,QString label,QString key,QString desc={}) {
            auto *b=toggle(data[key].toBool(),[this,key](bool on) { w.setDiscord({{key,on}}); });
            b->setProperty("discordFlag",key);
            row(icon,label,desc,b);
        };
        flag("chat",uiText("Показывать текущий трек"),"show",uiText("В карточке активности Discord"));
        flag("clock",uiText("Скрывать карточку на паузе"),"hideOnPause",uiText("Через 10 секунд"));
        flag("badge",uiText("Значок плеера на карточке"),"appIcon");
        flag("heart",uiText("Отмечать избранное сердцем"),"heart");
        flag("globe-search",uiText("Обложки из Deezer"),"catalogImages",uiText("Для поиска передаются исполнитель и название трека"));
        const auto key=data["host"].toString();
        const bool automatic=data["autoHost"].toBool();
        const bool saved=data["hasId"].toBool();
        auto *share=new Toggle(w,data["covers"].toBool());
        connect(share,&QAbstractButton::clicked,this,[this,automatic,key,saved](bool on) {
            if (on && !confirmUpload(automatic)) { render(); return; }
            QJsonObject changes{{"covers",on}};
            if (on && !automatic && key=="imgur" && !saved) {
                auto id=clientId();
                if (!id) { render(); return; }
                changes["imgurKey"]=*id;
            }
            w.setDiscord(changes);
        });
        share->setProperty("discordFlag","covers");
        row("cloud-up",uiText("Публиковать обложки из тегов и папок"),uiText("Копия будет доступна всем по ссылке"),share);
        if (data["covers"].toBool()) {
            const auto *selected=hostNamed(key);
            QStringList names{selected ? uiText("Автоматически · ")+QString(selected->name) : uiText("Автоматически")};
            int current=0;
            for (const auto &host : hosts) {
                names.append(host.name);
                if (!automatic && key==host.key) current=names.size()-1;
            }
            row("globe",uiText("Сервис загрузки обложек"),{},select(names,current,[this,automatic,saved](int i) {
                if (!i && !automatic && !confirmUpload(true)) { render(); return; }
                QJsonObject changes{{"autoHost",!i}};
                if (i) changes["host"]=QString(hosts[i-1].key);
                if (changes.value("host")=="imgur" && !saved) {
                    auto id=clientId();
                    if (!id) { render(); return; }
                    changes["imgurKey"]=*id;
                }
                w.setDiscord(changes);
            }));
            if (automatic || key=="imgur") {
                auto *edit=button(saved ? uiText("Изменить") : uiText("Задать"));
                connect(edit,&QToolButton::clicked,this,[this] {
                    if (auto id=clientId()) w.setDiscord({{"imgurKey",*id}});
                });
                row("lock","Client ID Imgur",saved ? uiText("Сохранён") : uiText("Без ключа сервис пропускается"),edit);
                if (saved) {
                    auto *forget=button(uiText("Удалить"));
                    connect(forget,&QToolButton::clicked,this,[this,automatic] {
                        if (!w.confirmRemoval(uiText("Удалить Client ID Imgur?"),automatic ? uiText("Imgur будет пропускаться.") :
                                uiText("Публикация обложек отключится."),uiText("Удалить"))) return;
                        QJsonObject changes{{"imgurKey",QString{}}};
                        if (!automatic) changes["covers"]=false;
                        w.setDiscord(changes);
                    });
                    row("trash",uiText("Сохранённый ключ Imgur"),{},forget);
                }
            }
        }
        auto *image=button(uiText("Изменить"));
        const auto url=data["customImage"].toString();
        connect(image,&QToolButton::clicked,this,[this,url] {
            auto value=w.textPrompt(uiText("Изображение для треков без обложки"),uiText("Адрес HTTPS или пусто для значка плеера"),url,uiText("Сохранить"),true);
            if (!value) return;
            if (!value->isEmpty() && !Discord::validImage(*value)) return notify(uiText("Укажи адрес HTTPS без логина и пароля"));
            w.setDiscord({{"customImage",*value}});
        });
        row("image",uiText("Изображение для треков без обложки"),url.isEmpty() ? uiText("Значок плеера") : uiText("По ссылке"),image);
    }
    std::optional<QString> clientId() {
        auto id=w.textPrompt("Imgur","Client ID",{},uiText("Сохранить"),false,true);
        if (id && !validClientId(id->toUtf8())) { notify(uiText("Проверь Client ID Imgur")); return {}; }
        return id;
    }

    void collection() {
        const auto entries=w.theme["seasons"].toArray();
        const int got=w.theme["own"].toInt()-w.theme["builtins"].toInt();
        if (sectionMatch || matches(uiText("Собрано тем сезон"))) {
            row("sparkles",QString(uiText("Собрано тем: %1/%2")).arg(got).arg(entries.size()),
                uiText("Тема открывается в свой сезон и остаётся доступной"));
            auto *line=new QProgressBar;
            line->setFixedHeight(4);
            line->setTextVisible(false);
            line->setRange(0,entries.size());
            line->setValue(got);
            line->setStyleSheet("QProgressBar {margin:0 10px;background:rgba(128,128,128,40);border:none;border-radius:2px}"
                                "QProgressBar::chunk {background:"+w.accentStyle()+";border-radius:2px}");
            box->addSpacing(8);
            box->addWidget(line);
            box->addSpacing(12);
        }
        auto heading=[this](QString text) {
            auto *title=new QLabel(text);
            title->setObjectName("heading2");
            title->setContentsMargins(10,0,10,0);
            box->addSpacing(16);
            box->addWidget(title);
            box->addSpacing(4);
        };
        const QList<QByteArray> icons{"snowflake","heart-full","sun","flower","smile","egg","terminal","moon","tie"};
        for (bool owned : {true,false}) {
            bool first=true;
            for (int i=0;i<entries.size();++i) {
                const auto entry=entries[i].toObject();
                if (entry["available"].toBool()!=owned) continue;
                const auto name=entry["name"].toString();
                const auto display=language::themeName(name);
                if (!sectionMatch && !matches(display+" "+entry["dates"].toString())) continue;
                if (first && !owned) heading(uiText("ПРЕДСТОЯЩИЕ ТЕМЫ"));
                first=false;
                const bool on=w.theme["active"].toObject()["name"]==name;
                auto *b=button(owned && !on ? uiText("Применить  ") : "","season");
                b->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
                b->setLayoutDirection(Qt::RightToLeft);
                b->setIconSize({28,28});
                QPixmap pix(28,28);
                pix.fill(Qt::transparent);
                QPainter painter(&pix);
                painter.setRenderHint(QPainter::Antialiasing);
                painter.setPen(QPen(on ? w.fg : w.muted,on ? 3 : 1));
                if (owned) {
                    for (auto choice : w.theme["choices"].toArray()) {
                        auto data=choice.toObject();
                        if (data["name"]==name) painter.setBrush(look::gradient(data["colors"].toArray(),5));
                    }
                } else painter.drawPixmap(7,7,glyph("lock",w.muted,14,1));
                painter.drawEllipse(2,2,24,24);
                painter.end();
                b->setIcon(pix);
                b->setEnabled(owned && !on);
                connect(b,&QToolButton::clicked,this,[this,name]{ w.requestLook({{"choose",name}}); });
                QString prefix=on ? uiText("Активна · сезон ") : owned ? uiText("Сезон ") : uiText("Откроется ");
                row(icons.value(i,"sparkles"),display,prefix+entry["dates"].toString(),b);
                if (!owned && box->count()) {
                    if (auto *item=box->itemAt(box->count()-1)->widget()) item->setObjectName("future");
                }
            }
        }
        if (sectionMatch || matches(uiText("Перенос экспортировать коллекцию темы избранное и плейлисты в одном файле")) ||
            matches(uiText("Перенос импортировать коллекцию дополняет текущую коллекцию данными из файла"))) {
            heading(uiText("ПЕРЕНОС"));
            sectionMatch=sectionMatch || matches(uiText("Перенос"));
            action("luggage",uiText("Экспортировать коллекцию"),w.saveCopy,uiText("Темы, избранное и плейлисты в одном файле"));
            action("download",uiText("Импортировать коллекцию"),w.readCopy,uiText("Дополняет текущую коллекцию данными из файла"));
        }
    }

    static QString bytes(qint64 count) {
        return QLocale(QString::fromLatin1(language::active->code)).formattedDataSize(
            count,count<1048576 ? 0 : 1,QLocale::DataSizeTraditionalFormat);
    }
    void countFiles() {
        if (counting || !profileSize.isEmpty() || w.profileFolder.isEmpty()) return;
        counting=true;
        const QStringList dirs{w.profileFolder,QFile::decodeName(w.cache)};
        w.transfers.start([dirs,owner=&w,guard=QPointer<Preferences>(this)]{
            qint64 total=0;
            for (const auto &dir:dirs) {
                if (QFileInfo(dir).isSymLink()) continue;
                QDirIterator entries(dir,QDir::Files|QDir::NoSymLinks|QDir::Hidden,QDirIterator::Subdirectories);
                while (entries.hasNext()) total+=entries.nextFileInfo().size();
            }
            QMetaObject::invokeMethod(owner,[guard,total]{
                if (!guard) return;
                guard->counting=false;
                guard->profileSize=bytes(total);
                if (guard->folderDetails)
                    guard->folderDetails->setText(guard->w.profileFolder+" · "+guard->profileSize);
            });
        });
    }
    void journalSettings(int flags=-1) {
        if (flags<0 && (readingLog || !logInfo.isEmpty())) return;
        readingLog=true;
        if (flags>=0) logInfo["flags"]=flags;
        QMetaObject::invokeMethod(&w.worker,[owner=&w,guard=QPointer<Preferences>(this),flags]{
            const auto json=takeString(blik_journal(owner->session,flags));
            const auto error=json.isEmpty() ? QString::fromUtf8(pereliv_error()) : QString{};
            QMetaObject::invokeMethod(owner,[guard,owner,error,flags,info=QJsonDocument::fromJson(json).object()]{
                if (!error.isEmpty()) owner->showMessage(error);
                if (!guard) return;
                guard->readingLog=false;
                if (flags>=0 && !info.isEmpty()) return;
                guard->logInfo=info;
                if (info.isEmpty()) guard->logInfo["flags"]=-1;
                if (guard->page==6 || !guard->words.isEmpty()) guard->render();
            });
        });
    }
    void storage() {
        if (w.online) action("update",uiText("Обновления плеера"),w.releases,uiText("Проверка обновлений и загрузка"));
        auto *open=button(uiText("Открыть"));
        open->setEnabled(!w.profileFolder.isEmpty());
        connect(open,&QToolButton::clicked,this,[this]{
            if (!QDesktopServices::openUrl(QUrl::fromLocalFile(w.profileFolder)))
                notify(uiText("Не удалось открыть папку с данными"));
        });
        folderDetails=row("folder",uiText("Папка с данными плеера"),w.profileFolder+
            (profileSize.isEmpty() ? QString{} : " · "+profileSize),open);
        if (folderDetails) countFiles();
        const bool beside=w.profileFolder==QFile::decodeName(w.beside)+"/данные";
        option("luggage",w.portable.text(),w.portable,
               beside!=w.portable.isChecked() ? uiText("Папка сменится после перезапуска") : uiText("Папка «данные» рядом с плеером"));
        if (w.journal.isEnabled() && (page==6 || sectionMatch || matches(uiText("журнал подробность журнала названия файлов и запросы")))) journalSettings();
        const int flags=logInfo["flags"].toInt(-1);
        action("receipt",uiText("Журнал плеера"),w.journal,flags<0 ? QString{} : uiText("Размер · ")+bytes(logInfo["size"].toInteger()),uiText("Открыть"));
        if (flags>=0) {
            row("tune",uiText("Подробность журнала"),{},select({uiText("кратко"),uiText("подробно")},flags&1,
                [this](int n){ journalSettings((logInfo["flags"].toInt()&2)|n); }));
            row("badge",uiText("Названия файлов и запросы"),uiText("Записывать имена файлов и адреса запросов"),
                toggle(flags&2,[this](bool on){ journalSettings((logInfo["flags"].toInt()&1)|(on ? 2 : 0)); }));
        }
        action("broom",uiText("Очистить данные…"),w.clearData,uiText("Кэш обложек, замеры громкости, свой порядок, избранное и плейлисты"));
        action("reset",uiText("Сбросить все настройки…"),w.reset);
        if (!sectionMatch && !matches(uiText("О программе Перелив версия лицензии и исходники"))) return;
        auto *version=new QLabel(uiText("Перелив · Луч 0.3.0<br><i>Собрано задолго до рассвета</i><br><br>© 2026 Tomon · GPL 3.0 или новее"));
        version->setObjectName("sub");
        version->setAlignment(Qt::AlignCenter);
        box->addSpacing(12);
        box->addWidget(version);
        auto *licenses=button(uiText("Лицензии и исходники"));
        connect(licenses,&QToolButton::clicked,w.about,&QAction::trigger);
        box->addWidget(licenses,0,Qt::AlignHCenter);
        box->addSpacing(8);
    }

    void populate(int i) {
        switch(i) {
        case 0: appearance(); break;
        case 1: collection(); break;
        case 2: sound(); break;
        case 3: library(); break;
        case 4: interface(); break;
        case 5: network(); break;
        case 6: storage(); break;
        case 7: discordCard(); break;
        }
    }

    void addCard(int i,QString name,bool tall) {
        sectionMatch=matches(i==7 ? uiText("Сеть Discord дискорд") : name);
        auto *card=new QWidget;
        card->setObjectName("card");
        card->setAttribute(Qt::WA_StyledBackground);
        box=new QVBoxLayout(card);
        box->setContentsMargins(4,0,4,0);
        box->setSpacing(0);
        populate(i);
        if (!box->count()) { delete card; return; }
        if (list->count()) list->addSpacing(20);
        auto *caption=new QLabel(" "+name.toUpper());
        caption->setFixedHeight(20);
        caption->setObjectName("heading2");
        list->addWidget(caption);
        if (i==0 && !tall && words.isEmpty()) {
            list->addWidget(&sample);
            sample.show();
            list->addSpacing(8);
        }
        card->setEnabled(loaded || (i!=2 && i!=5));
        list->addWidget(card);
    }

    void render(bool animate=false) {
        scroll.stopGlide();
        scroll.smooth=w.motion;
        if (!contentWidth || w.theme.isEmpty()) return;
        const int offset=scroll.verticalScrollBar()->value();
        if (animate && w.motion && scroll.widget() && isVisible()) dissolve.begin(scroll,true,ViewChange::Mode::Blend);
        if (preview.style()!=Qt::NoBrush) { preview={}; skin(); update(); }
        editor=nullptr;
        folding=refreshPending=false;
        paletteBox=nullptr;
        sample.hide();
        sample.setParent(this);
        if (auto *old=scroll.takeWidget()) {
            if (focusWidget() && old->isAncestorOf(focusWidget())) setFocus(Qt::OtherFocusReason);
            old->hide();
            old->deleteLater();
        }
        auto *pageBody=new QWidget;
        list=new QVBoxLayout(pageBody);
        list->setContentsMargins(0,20,0,0);
        list->setSpacing(0);
        words=search.text().toLower().replace(u'ё',u'е').split(' ',Qt::SkipEmptyParts);
        quit.setVisible(words.isEmpty());
        const bool tall=width()>=1040;
        const int sw=tall ? 256 : contentWidth-6;
        sample.setFixedHeight(tall ? 366 : 140);
        if (tall) { sample.setGeometry(width()-280,36,sw,366); sample.show(); }
        picture.setGeometry(13,13,tall ? 230 : 56,tall ? 232 : 56);
        track.setGeometry(tall ? 13 : 81,tall ? 257 : 23,tall ? 230 : sw-94,36);
        progress.setGeometry(13,tall ? 295 : 69,sw-26,16);
        for (int i=0;i<5;++i) transport[i]->setGeometry(10+i*(sw-60)/4,tall ? 313 : 90,40,40);
        sync();
        for (int i=0;i<names.size();++i) {
            auto *tab=buttons[i];
            tab->setChecked(page==i && words.isEmpty());
            w.icon(*tab,tab->property("glyph").toByteArray(),compact ? (tab->isChecked() ? w.panelColor : w.fg) : (tab->isChecked() ? w.fg : w.muted),18);
            if (words.isEmpty() && page!=i) continue;
            addCard(i,names[i],tall);
            if (i==5 && w.online && loaded) addCard(7,"Discord",tall);
        }
        if (!list->count()) list->addWidget(new QLabel(uiText("Ничего не найдено")));
        list->addStretch();
        transparent(scroll,pageBody);
        scroll.verticalScrollBar()->setValue(offset);
    }
public:
    void openNetwork() { section(5); }
    void updateDiscord(QJsonObject data) {
        const auto old=discordOptions;
        discordOptions=data;
        if (page!=5 && words.isEmpty()) return;
        // Простому переключению даём доиграть без перестройки всей страницы.
        for (auto key : {"customImage","covers","host","autoHost","hasId"}) {
            if (old.value(key)!=data.value(key)) { render(); return; }
        }
        if (!scroll.widget()) return;
        for (auto *button : scroll.widget()->findChildren<QAbstractButton *>()) {
            const auto key=button->property("discordFlag").toString();
            if (!key.isEmpty()) button->setChecked(data.value(key).toBool());
        }
    }
    void refreshStorage() {
        logInfo={};
        profileSize.clear();
        if (page==6 || !words.isEmpty()) { journalSettings(); countFiles(); }
    }
    bool needsArt() const { return width()>=1040; }
    void notify(QString text) {
        message.setText(text);
        message.show();
        QTimer::singleShot(4000,&message,[this,text]{ if (message.text()==text) message.hide(); });
    }
    void sync() {
        if (picture.name!=w.title.first) {
            picture.name=w.title.first;
            picture.setImage({});
        }
        if (w.art.image.isNull() && width()<1040 && !w.small.icon().isNull()) {
            picture.setImage(w.small.icon().pixmap(56,56).toImage());
        } else if (picture.image.cacheKey()!=w.art.image.cacheKey()) {
            picture.prepare(w.motion);
            picture.setImage(w.art.image);
        }
        if (track.first!=w.title.first || track.second!=w.title.second.section(" · ",0,0))
            track.change(w.title.first,w.title.second.section(" · ",0,0),w.motion);
        progress.setRange(0,w.seek.maximum());
        if (!progress.isSliderDown()) progress.setValue(w.seek.value());
        progress.setEnabled(w.seek.isEnabled());
        for (auto *b : transport) b->setEnabled(w.toggle.isEnabled());
        w.icon(*transport[0],"shuffle",w.muted,18);
        w.icon(*transport[1],"skip-previous",w.muted,18);
        w.icon(*transport[2],w.playing ? "pause" : "play",w.panelColor);
        w.icon(*transport[3],"skip-next",w.muted,18);
        w.icon(*transport[4],w.repeat==2 ? "repeat-one" : "repeat",w.muted,18);
        transport[0]->light(w.mix.isChecked());
        transport[4]->light(w.repeat!=0);
        transport[2]->setToolTip(w.playing ? uiText("Пауза") : uiText("Играть"));
        transport[4]->setToolTip(w.loop.toolTip());
        transport[4]->setAccessibleName(w.loop.accessibleName());
    }

    void refresh(bool palette=false) {
        // Ответ о сохранении темы может прийти до конца сворачивания.
        if (folding) { refreshPending=true; return; }
        if (palette) skin();
        render(true);
    }
    void read(bool afterReset=false) {
        if (afterReset) {
            loaded=false;
            // До ответа сессии блокируем звук и сеть. Страницу данных обновит ответ журнала.
            if (page==2 || page==5 || !words.isEmpty()) render();
        }
        QMetaObject::invokeMethod(&w.worker,[owner=&w,guard=QPointer<Preferences>(this)]{
            if (!owner->session) return;
            BlikNetwork net{};
            if (!blik_network(owner->session,&net)) {
                QMetaObject::invokeMethod(owner,[owner,error=QString::fromUtf8(pereliv_error())]{owner->showMessage(error);});
                return;
            }
            QMetaObject::invokeMethod(owner,[guard,value=blik_sound(owner->session),address=textOf(net.proxy),
                                           ask=net.apple,buy=net.shops,options=owner->discord->options()]{
                if (!guard) return;
                guard->loaded=true;
                guard->audio=value;
                guard->proxy=address;
                guard->apple=ask;
                guard->shops=buy;
                guard->discordOptions=options;
                if (guard->page==2 || guard->page==5 || !guard->words.isEmpty()) guard->render();
            });
        });
    }

    explicit Preferences(Window &owner) : QWidget(&owner),w(owner),side(this),sample(this) {
        setObjectName("preferences");
        frame.setParent(&owner);
        frame.setAttribute(Qt::WA_OpaquePaintEvent);
        frame.hide();
        setAttribute(Qt::WA_OpaquePaintEvent);
        setFocusPolicy(Qt::StrongFocus);
        leave.setParent(&side);
        leave.setText(uiText("  Настройки"));
        leave.setObjectName("back");
        leave.setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
        connect(&leave,&QToolButton::clicked,this,[this]{back();});
        search.setParent(&side);
        search.setPlaceholderText(uiText("  Поиск"));
        search.setClearButtonEnabled(true);
        search.addAction(QIcon(glyph("search",w.muted,18,devicePixelRatioF())),QLineEdit::LeadingPosition);
        connect(&search,&QLineEdit::textChanged,this,[this]{ scroll.verticalScrollBar()->setValue(0); render(); });
        find.setParent(&side);
        find.setAccessibleName(uiText("Поиск по настройкам"));
        find.setCheckable(true);
        connect(&find,&QToolButton::toggled,this,[this](bool on) {
            if (!compact) return;
            search.setVisible(on);
            navigation.setVisible(!on);
            if (on) search.setFocus();
            else { search.clear(); setFocus(); }
        });
        navigation.setParent(&side);
        navigation.setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        navigation.viewport()->installEventFilter(this);
        auto *rail=new QWidget;
        tabs=new QBoxLayout(QBoxLayout::TopToBottom,rail);
        tabs->setSpacing(3);
        tabs->setContentsMargins(0,0,0,0);
        const QList<QByteArray> icons{"brush","sparkles","play","library","hand","globe","box"};
        for (int i=0;i<names.size();++i) {
            auto *b=button("   "+names[i],"tab");
            b->setProperty("glyph",icons[i]);
            b->setCheckable(true);
            b->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
            b->setFixedHeight(36);
            connect(b,&QToolButton::clicked,this,[this,i]{ section(i); });
            tabs->addWidget(b);
            buttons.append(b);
        }
        tabs->addStretch();
        transparent(navigation,rail);
        scroll.setParent(this);
        scroll.setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        dissolve.duration(150);
        quit.setParent(this);
        quit.setObjectName("exit");
        quit.setText(uiText("Закрыть плеер"));
        connect(&quit,&QToolButton::clicked,&w,[]{ QCoreApplication::exit(0); });
        message.setParent(this);
        message.setTextFormat(Qt::PlainText);
        message.setObjectName("error");
        message.hide();
        buildSample();
        skin();
        slide.setDuration(300);
        slide.setStartValue(0.);
        slide.setEndValue(1.);
        connect(&slide,&QVariantAnimation::valueChanged,this,[this]{ position(); });
        connect(&slide,&QVariantAnimation::finished,this,[this]{
            frame.hide();
            frame.clear();
            if (slide.direction()==QAbstractAnimation::Backward) finish();
            else move(0,0);
        });
        connect(&w.library,&QAction::enabledChanged,this,[this](bool on){
            if (!on) return;
            summary.clear();
            if (page==3 || !words.isEmpty()) readLibrary();
            read();
        });
    }

    void prepare() {
        resize(w.size());
        frame.setPixmap(grab());
    }

    void open(int initialPage) {
        page=initialPage;
        read();
        resize(w.size());
        // Иначе show и последующий сдвиг заставляют перерисовать всю сетку.
        if (!frame.pixmap().isNull()) move(width(),0);
        show();
        if (!frame.pixmap().isNull()) { sync(); if (needsArt()) w.loadArt(); }
        setFocus();
        transition(QAbstractAnimation::Forward);
    }
};
