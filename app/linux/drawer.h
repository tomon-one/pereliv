// Вложенная панель Window. У каждого списка своя позиция, миниатюры общие с библиотекой.
class Drawer final : public QWidget {
    Window &w;
    QWidget sheet, content;
    QToolButton tabs[3], previous, more, play, add, remove, sort, collage;
    QPixmap blur;
    QLabel empty, summary, duration;
    TrackList tracks;
    Order model;
    SmoothView<QListWidget> playlists;
    ViewChange change{&sheet,true};
    QVariantAnimation slide, marker;
    int tab=0, list=-1, cursor=-1, request=0, lastList=allLists;
    int offsets[3]{};
    bool overview=false, queueReady=false;
    QString origin, further;
    QHash<int,int> waiting;

    QIcon plus;
    void loadCollage(int row) {
        auto *item=playlists.item(row);
        if (!item || item->data(Qt::UserRole).toBool()) return;
        item->setData(Qt::UserRole,true);
        QMetaObject::invokeMethod(&w.worker,[owner=&w,guard=QPointer<Drawer>(this),row,ticket=request] {
            if (!owner->session) return;
            size_t count=0;
            const auto *ids=blik_order(owner->session,row,&count);
            const auto image=owner->listImage(row,ids,count);
            QMetaObject::invokeMethod(owner,[guard,row,ticket,image] {
                if (!guard || ticket!=guard->request) return;
                if (auto *item=guard->playlists.item(row))
                    item->setIcon(QPixmap::fromImage(image));
            });
        });
    }

    QLineEdit *renaming=nullptr;
    void stopRename() {
        if (!renaming) return;
        renaming->hide();
        summary.show();
        more.show();
        position();
        renaming->deleteLater();
        renaming=nullptr;
        setFocus();
    }
    QLineEdit *nameField(int index) {
        const auto original=index>0 ? w.source.itemText(index+1) : QString{};
        auto *name=new QLineEdit(original,&content);
        name->setAccessibleName(uiText("Имя плейлиста"));
        name->setPlaceholderText(uiText("Имя плейлиста"));
        name->setFixedHeight(36);
        name->setStyleSheet("padding-left:14px;border:1px solid "+w.themePalette.link().color().name());
        auto *ok=name->addAction(QIcon(glyph("check",w.fg,17,devicePixelRatioF())),QLineEdit::TrailingPosition);
        ok->setText(index>0 ? uiText("Сохранить имя") : uiText("Создать плейлист"));
        ok->setEnabled(false);
        connect(name,&QLineEdit::textChanged,name,[ok,original](const QString &text){
            ok->setEnabled(!text.trimmed().isEmpty() && text.trimmed()!=original);
        });
        connect(name,&QLineEdit::returnPressed,ok,&QAction::trigger);
        connect(ok,&QAction::triggered,name,[this,name,index,original]{
            const auto text=name->text().trimmed();
            if (text.isEmpty() || text==original) return;
            if (index>0 && (name!=renaming || list!=index || w.source.itemText(index+1)!=original)) return;
            w.changeList(index>0 ? "rename" : "new",index,-1,text);
        });
        return name;
    }
    void createPlaylist(QListWidgetItem *item) {
        if (playlists.itemWidget(item)) return;
        auto *row=new QWidget;
        auto *box=new QHBoxLayout(row);
        box->setContentsMargins(8,8,8,8);
        box->setSpacing(12);
        auto *mark=new QLabel("♪");
        mark->setFixedSize(48,48);
        mark->setAlignment(Qt::AlignCenter);
        mark->setStyleSheet("font-size:21px;border-radius:8px;border:1px solid "+w.themePalette.link().color().name());
        box->addWidget(mark);
        auto *name=nameField(-1);
        box->addWidget(name,1);
        playlists.setItemWidget(item,row);
        name->setFocus();
    }

    class Lines final : public QStyledItemDelegate {
        Drawer &d;
    public:
        explicit Lines(Drawer &owner) : QStyledItemDelegate(&owner),d(owner) {}
        QSize sizeHint(const QStyleOptionViewItem &,const QModelIndex &idx) const override {
            if (idx.model()==d.playlists.model()) return {100,64};
            if (d.list<0 && d.cursor>0 && idx.row()==0) return {100,88};
            return {100,d.list<0 && idx.row()==d.cursor ? 156 : 52};
        }
        void paint(QPainter *painter,const QStyleOptionViewItem &opt,const QModelIndex &idx) const override {
            auto &w=d.w;
            auto &p=*painter;
            auto r=opt.rect;
            const int pos=idx.row();
            const bool history=d.list==-1 && d.cursor>0 && pos==0;
            if (history) r.adjust(0,36,0,0);
            const bool now=d.list<0 && pos==d.cursor;
            const int y=r.top()+(now ? 76 : 26), side=now ? 52 : 36;
            const QRect art(r.left()+16,y-side/2,side,side);
            auto faint=w.fg;
            faint.setAlpha(ui::hover);
            p.save();
            p.setRenderHint(QPainter::Antialiasing);
            p.setRenderHint(QPainter::SmoothPixmapTransform);
            p.setPen(Qt::NoPen);
            p.setBrush(faint);
            if (idx.model()==d.playlists.model()) {
                const bool editing=pos==0 && d.playlists.itemWidget(d.playlists.item(0));
                if (editing || opt.state & (QStyle::State_MouseOver|QStyle::State_HasFocus))
                    p.drawRoundedRect(r.adjusted(0,1,0,-1),8,8);
                if (editing) { p.restore(); return; }
                const auto text=idx.data().toString();
                if (pos) d.loadCollage(pos);
                w.playlistRow(p,r,text,pos ? idx.data(Qt::DecorationRole).value<QIcon>() : d.plus,pos);
                p.restore();
                return;
            }
            if (history) caption(p,QRect(r.x()+16,r.y()-29,r.width()-32,20),uiText("ОТЫГРАНО"),w.muted,12,true);
            if (now) {
                p.drawRoundedRect(r.adjusted(8,40,-8,-44),12,12);
                caption(p,r.adjusted(16,16,-16,-124),d.origin,w.muted,12,true);
                caption(p,r.adjusted(16,118,-16,-4),uiText("ДАЛЬШЕ"),w.muted,12,true);
                caption(p,r.adjusted(100,118,-48,-4),d.further,w.muted,12,false,Qt::AlignRight);
                if (d.model.ids.size()-pos>2)
                    p.drawPixmap(r.right()-34,r.top()+126,glyph("shuffle",w.muted,18,w.devicePixelRatioF()));
                const int width=r.width()-98;
                const double t=w.seek.maximum() ? double(w.seek.value())/w.seek.maximum() : 0.;
                QLinearGradient colors(80,0,80+width*t,0);
                colors.setStops(w.seek.stops);
                p.setPen(Qt::NoPen);
                p.setBrush(colors);
                p.drawRoundedRect(QRectF(r.left()+80,y+19,width*t,3),1.5,1.5);
            } else {
                const bool current=d.list>=0 && d.model.ids.at(pos)==w.current;
                if (current || opt.state & (QStyle::State_MouseOver|QStyle::State_HasFocus))
                    p.drawRoundedRect(r.adjusted(8,1,-8,-1),8,8);
                if (current) p.fillRect(r.left()+8,y-11,2,22,w.themePalette.link());
                if (d.list<0 && pos<d.cursor) p.setOpacity(.6);
                else p.drawPixmap(r.right()-36,y-9,glyph(d.list==0 ? "heart-full" : "close",d.list==0 ? w.fg : w.muted,18,w.devicePixelRatioF()));
            }
            const auto text=idx.data().toString();
            const auto icon=idx.data(Qt::DecorationRole).value<QIcon>();
            p.save();
            coverClip(p,art,now ? 8 : 6);
            if (!icon.isNull()) p.drawPixmap(art,icon.pixmap(art.size(),w.devicePixelRatioF()));
            else if (!text.isEmpty()) noCover(p,art,text.section('\n',0,0),w.darkMode);
            else p.fillRect(art,faint);
            p.restore();
            const int x=art.right()+13;
            QRect line(x,y-(now ? 23 : 17),r.right()-x-(now ? 18 : 46),18);
            caption(p,line,text.section('\n',0,0),w.fg,13,now || (d.list>=0 && d.model.ids.at(pos)==w.current));
            caption(p,line.translated(0,16),text.section('\n',1),w.muted,12);
            p.restore();
        }
    };
    static constexpr int tabGap=4;
    double tabStep() const { return (sheet.width()-26+tabGap)/3.; }
    void position() {
        const int span=qMin(388,width()-68);
        sheet.setGeometry(width()-qRound((span+12)*slide.currentValue().toDouble()),44,span,height()-56);
        for (int i=0;i<3;++i) {
            const int left=qRound(tabStep()*i);
            tabs[i].setGeometry(13+left,13,qRound(tabStep()*(i+1))-left-tabGap,30);
        }
        content.setGeometry(0,48,span,sheet.height()-48);
        playlists.setGeometry(content.rect().adjusted(8,9,-8,-8));
        previous.setGeometry(10,6,32,32);
        more.setGeometry(span-44,6,32,32);
        summary.setGeometry(list>0 ? 60 : 16,list>0 ? 8 : 0,span-(list>0 ? 110 : 134),list>0 ? 18 : 48);
        duration.setGeometry(60,renaming ? 42 : 26,span-110,16);
        if (renaming) renaming->setGeometry(60,5,span-74,36);
        const int shift=renaming ? 14 : 0;
        collage.setGeometry(16,49+shift,56,56);
        play.setGeometry(list>0 ? 84 : span-114,list>0 ? 65+shift : 12,96,24);
        remove.setGeometry(192,61+shift,80,32);
        sort.setGeometry(9,list>0 ? 110+shift : 42,sort.sizeHint().width(),34);
        add.setGeometry(16,150+shift,span-32,64);
        const int top=list>0 ? 216+shift : list==0 ? 84 : 0;
        empty.setGeometry(content.rect().adjusted(12,top,-12,-12));
        tracks.setGeometry(content.rect().adjusted(0,top,0,0));
    }
    void resizeEvent(QResizeEvent *) override { position(); }
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        p.setRenderHint(QPainter::Antialiasing);
        p.translate(sheet.pos());
        auto line=w.fg;
        line.setAlpha(22);
        auto background=w.panelColor;
        if (!blur.isNull()) background.setAlphaF(w.theme["veil"].toDouble(1));
        glassPanel(p,sheet.rect().adjusted(0,0,-1,-1),18,background,line,blur);
        p.setPen(Qt::NoPen);
        p.setBrush(line);
        p.drawRoundedRect(10,10,sheet.width()-20,36,10,10);
        line.setAlpha(30);
        p.setBrush(line);
        p.drawRoundedRect(QRectF(13+marker.currentValue().toDouble()*tabStep(),13,
                                  tabStep()-tabGap,30),8,8);
    }
    void mousePressEvent(QMouseEvent *e) override {
        if (!sheet.geometry().contains(e->pos())) w.sidebar.click();
    }
    void keyPressEvent(QKeyEvent *e) override {
        if (e->key()==Qt::Key_Escape && renaming) { stopRename(); return; }
        if (e->key()==Qt::Key_Escape && overview && playlists.count() && playlists.itemWidget(playlists.item(0))) {
            playlists.removeItemWidget(playlists.item(0));
            playlists.setFocus();
        } else if (e->key()==Qt::Key_Escape || e->key()==Qt::Key_Q) w.sidebar.click();
        else QWidget::keyPressEvent(e);
    }
    static QString details(int n,qint64 seconds) {
        const QString duration=seconds>=3600 ? QString(uiText("%1 ч %2 мин")).arg(seconds/3600).arg(seconds/60%60)
            : QString(uiText("%1 мин")).arg(seconds/60);
        return trackCount(n)+(n ? " · "+duration : "");
    }
    void select(int next,bool reset=false) {
        stopRename();
        const int target=next==allLists || next>0 ? 2 : next==0 ? 1 : 0;
        if (target==2) lastList=next;
        if (isVisible() && w.motion && (target!=tab || next!=list)) change.begin(content,target>tab || (target==tab && next!=allLists));
        if (!overview) offsets[tab]=tracks.verticalScrollBar()->value();
        marker.stop();
        marker.setStartValue(marker.currentValue().toDouble());
        marker.setEndValue(double(target));
        marker.start();
        if (!w.motion) marker.setCurrentTime(marker.duration());
        tab=target;
        list=next;
        overview=list==allLists;
        for (int i=0;i<3;++i) tabs[i].setChecked(i==tab);
        if (playlists.isVisible() && playlists.isAncestorOf(focusWidget())) setFocus();
        playlists.setVisible(overview);
        previous.setVisible(!overview && list>0);
        more.setVisible(list>0);
        sort.setVisible(list>=0);
        add.setVisible(list>0);
        remove.setVisible(list>0);
        collage.setVisible(list>0);
        if (list>0) {
            collage.setIcon(playlists.item(list) ? playlists.item(list)->icon() : QIcon());
            if (collage.icon().isNull()) collage.setIcon(plus);
            collage.setIconSize(QSize(56,56));
        }
        summary.setVisible(!overview && list>=0);
        duration.setVisible(list>0);
        play.setVisible(!overview && list>=0);
        play.setEnabled(false);
        tracks.hide();
        empty.hide();
        position();
        refresh(reset);
    }
public:
    static constexpr int allLists=-2;
    explicit Drawer(Window &owner) : QWidget(&owner),w(owner),sheet(this),content(&sheet) {
        setFocusPolicy(Qt::StrongFocus);
        setObjectName("listsDrawer");
        setStyleSheet(QString(R"(
            #listsDrawer QToolButton {font-size:13px;color:%1}
            #listsDrawer QToolButton:checked {color:%2;font-weight:600;background:transparent}
            #listsDrawer #removeList {color:%5;font-weight:600}
            #listsDrawer #playList {background:%2;color:%4;font-weight:600}
            #listsDrawer #playList:disabled {background:%3;color:%1}
            #listsDrawer #orderBy {text-align:left;color:%2;font-weight:600;padding-left:4px}
            #listsDrawer #insert {text-align:left;font-size:14px}
        )").arg(w.muted.name(),w.fg.name(),ui::rule(w.darkMode),w.panelColor.name(),ui::danger(w.darkMode).name()));
        const QStringList names{uiText("Очередь"),uiText("Избранное"),uiText("Плейлисты")};
        for (int i=0;i<3;++i) {
            auto &b=tabs[i];
            b.setParent(&sheet);
            b.setText(names[i]);
            b.setCheckable(true);
            connect(&b,&QToolButton::clicked,this,[this,i] {
                if (tab!=i) select(i==2 ? lastList : i-1);
                else tabs[i].setChecked(true);
            });
        }
        for (auto *b : {&previous,&play,&more,&sort,&add,&remove,&collage}) b->setParent(&content);
        plus=w.playlistPlus();
        add.setIcon(plus);
        add.setIconSize(QSize(48,48));
        add.setText(uiText("   Добавить треки"));
        add.setObjectName("insert");
        add.setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
        remove.setObjectName("removeList");
        remove.setText(uiText("Удалить"));
        sort.setObjectName("orderBy");
        collage.setToolTip(uiText("Обложка плейлиста"));
        connect(&collage,&QToolButton::clicked,this,[this]{w.listMenu(list,&collage);});
        connect(&remove,&QToolButton::clicked,this,[this]{w.deletePlaylist(list);});
        connect(&sort,&QToolButton::clicked,this,[this] {
            auto *menu=new Choices(this,w);
            menu->setAttribute(Qt::WA_DeleteOnClose);
            w.sortMenu(menu,list);
            menu->below(&sort);
        });
        connect(&add,&QToolButton::clicked,this,[this]{w.source.setCurrentIndex(list+1); w.setAdding(true);});
        w.icon(previous,"back",w.muted,18);
        previous.setToolTip(uiText("Ко всем плейлистам"));
        play.setText(uiText("Включить"));
        play.setObjectName("playList");
        w.icon(more,"edit",w.muted,18);
        more.setToolTip(uiText("Действия со списком"));
        summary.setParent(&content);
        summary.setTextFormat(Qt::PlainText);
        summary.setStyleSheet("font-size:14px;font-weight:500");
        duration.setParent(&content);
        duration.setTextFormat(Qt::PlainText);
        duration.setStyleSheet("font-size:12px;color:"+w.muted.name());
        empty.setParent(&content);
        empty.setWordWrap(true);
        empty.setAlignment(Qt::AlignCenter);
        empty.setStyleSheet("color:"+w.muted.name());
        connect(&previous,&QToolButton::clicked,this,[this]{select(allLists);});
        connect(&play,&QToolButton::clicked,this,[this]{ if (!model.ids.isEmpty()) tracks.action(0,-1); });
        more.setToolTip(uiText("Переименовать"));
        more.setAccessibleName(uiText("Переименовать"));
        connect(&more,&QToolButton::clicked,this,[this]{
            if (renaming || list<=0) return;
            summary.hide();
            more.hide();
            renaming=nameField(list);
            position();
            renaming->show();
            renaming->setFocus();
            renaming->selectAll();
        });
        playlists.setParent(&content);
        playlists.smooth=w.motion;
        playlists.setItemDelegate(new Lines(*this));
        playlists.setMouseTracking(true);
        playlists.setUniformItemSizes(true);
        playlists.setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        playlists.setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
        connect(&playlists,&QListWidget::itemClicked,this,[this](QListWidgetItem *item) {
            int row=playlists.row(item);
            if (row>0) select(row,true);
            else createPlaylist(item);
        });
        tracks.setParent(&content);
        tracks.dragColor=w.panelColor;
        tracks.setPalette(w.themePalette);
        tracks.smooth=w.motion;
        tracks.wheel=w.wheel.isChecked();
        tracks.setMouseTracking(true);
        tracks.setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
        tracks.setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        // Пустое место под концом очереди не должно менять ширину списка при прокрутке.
        tracks.setVerticalScrollBarPolicy(Qt::ScrollBarAlwaysOn);
        tracks.setModel(&model);
        tracks.setItemDelegate(new Lines(*this));
        model.cell=[this](int id,int pos,int role)->QVariant {
            if (auto *tile=w.tiles.cache.object(id)) {
                if (role==Qt::DisplayRole) return tile->text;
                if (role==Qt::DecorationRole) return tile->icon;
            } else {
                waiting.insert(id,pos);
                w.tiles.request(id);
            }
            return {};
        };
        tracks.hitAction=[this](int pos,QPoint at) {
            if (at.x()<tracks.viewport()->width()-48) return false;
            if (list>=0 || pos>cursor) return true;
            return pos==cursor && at.y()>=112 && model.ids.size()-pos>2;
        };
        tracks.favorite=[this](int pos) {
            if (list>=0) w.changeList("remove",list,model.ids.at(pos));
            else if (pos==cursor) w.send(BLIK_MIX_REST);
            else w.send(BLIK_REMOVE,model.ids.at(pos));
        };
        tracks.action=[this](int from,int to) {
            if (to>=0 && list<0 && (from<=cursor || to<=cursor)) return;
            w.changeOrder(model,list,from,to);
        };
        tracks.setContextMenuPolicy(Qt::CustomContextMenu);
        connect(&tracks,&QWidget::customContextMenuRequested,this,[this](QPoint at) {
            const int row=model.ids.value(tracks.indexAt(at).row(),-1);
            if (auto *tile=w.tiles.cache.object(row)) w.fileMenu(*tracks.viewport(),at,tile->path,row);
        });
        connect(&w.seek,&QSlider::valueChanged,this,[this] {
            if (list<0 && cursor>=0) tracks.viewport()->update(tracks.visualRect(model.index(cursor)));
        });
        marker.setDuration(300);
        marker.setEasingCurve(tabCurve());
        connect(&marker,&QVariantAnimation::valueChanged,this,[this]{
            update(QRect(sheet.x()+10,sheet.y()+10,sheet.width()-20,36));
        });
        // Drawer 0.1.1 — критическое затухание, жёсткость 500 и начальная скорость 1.
        QEasingCurve spring;
        spring.setCustomType([](qreal progress) -> qreal {
            const double t=progress*.3, w=std::sqrt(500.);
            return qMin(1.,1.01-(1.01+(w*1.01-1)*t)*std::exp(-w*t));
        });
        slide.setDuration(300);
        slide.setEasingCurve(spring);
        slide.setStartValue(0.);
        slide.setEndValue(1.);
        connect(&slide,&QVariantAnimation::valueChanged,this,[this]{
            const auto before=sheet.geometry();
            position();
            update(before.united(sheet.geometry()));
        });
        connect(&slide,&QVariantAnimation::finished,this,[this] {
            if (slide.endValue().toDouble()==0.) { hide(); deleteLater(); }
        });
        if (w.theme["blur"].toBool() && w.theme["veil"].toDouble(1)<1) {
            const QRect region(w.width()-400,44,388,w.height()-56);
            blur=w.grab(region).scaled(region.size()/16,Qt::IgnoreAspectRatio,Qt::SmoothTransformation);
        }
        resize(w.size());
        select(-1,true);
        show();
        raise();
        setFocus();
        slide.start();
        if (!w.motion) slide.setCurrentTime(slide.duration());
    }
    void showQueue() { select(-1,true); }
    void queueChanged(bool trackChanged,bool orderChanged) {
        if (list==-1) refresh(trackChanged,queueReady && !orderChanged);
        else if (trackChanged && !overview) tracks.viewport()->update();
    }
    void dismiss() {
        ++request;
        setAttribute(Qt::WA_TransparentForMouseEvents);
        const auto from=slide.currentValue();
        slide.stop();
        slide.setStartValue(from);
        slide.setEndValue(0.);
        slide.start();
        if (!w.motion) slide.setCurrentTime(slide.duration());
    }
    bool wants(int row) const {
        return waiting.contains(row) && tracks.visualRect(model.index(waiting.value(row))).intersects(tracks.viewport()->rect());
    }
    void loaded(int row) {
        if (waiting.contains(row)) tracks.viewport()->update(tracks.visualRect(model.index(waiting.take(row))));
    }
    void changed(QByteArray op,int index) {
        if (op=="rename" && index==list) stopRename();
        if (op=="delete" || op=="clear") select(allLists);
        else if (op=="new" || op=="save") select(w.source.count()-2,true);
        else if (overview || index==list) refresh(false);
    }
    void refresh(bool reset,bool reuseQueue=false) {
        // Пока загружается новый порядок, следующий трек тоже должен запросить его.
        if (!reuseQueue) queueReady=false;
        const int ticket=++request;
        const int offset=tracks.isHidden() ? offsets[tab] : tracks.verticalScrollBar()->value();
        const int selected=list;
        const auto by=w.listSort;
        const QString label=by=="title" ? uiText("Название") : by=="album" ? uiText("Альбом") : by=="artist" ? uiText("Исполнитель") :
            by=="added" ? uiText("Дата добавления") : list==0 ? uiText("Дата отметки") : uiText("Как в плейлисте");
        sort.setText(label);
        w.dropdown(sort);
        sort.setFixedWidth(sort.sizeHint().width());
        const bool reloadCover=selected>0 && (!reset || collage.icon().cacheKey()==plus.cacheKey());
        QMetaObject::invokeMethod(&w.worker,[owner=&w,guard=QPointer<Drawer>(this),selected,ticket,offset,reset,reloadCover,
                                            reuseQueue,rows=reuseQueue ? model.ids : QList<int>{}]() mutable {
            auto *session=owner->session;
            if (!session) return;
            if (selected==allLists) {
                QStringList names;
                for (int i=1;;++i) {
                    auto name=textOf(blik_list_name(session,i));
                    if (name.isEmpty()) break;
                    size_t count=0;
                    blik_order(session,i,&count);
                    names.append(name+"\n"+details(count,blik_total_seconds(session,i,0)));
                }
                QMetaObject::invokeMethod(owner,[guard,ticket,names] {
                    if (!guard || guard->request!=ticket) return;
                    auto &list=guard->playlists;
                    const int top=list.verticalScrollBar()->value();
                    list.clear();
                    list.addItem(uiText("Новый плейлист"));
                    list.addItems(names);
                    list.verticalScrollBar()->setValue(top);
                });
                return;
            }
            size_t count=rows.size();
            const auto *ids=reuseQueue ? nullptr : blik_order(session,selected,&count);
            if (!reuseQueue) {
                rows.reserve(count);
                for (size_t i=0;i<count;++i) rows.append(ids[i]);
            }
            const int at=selected<0 ? int(blik_cursor(session)) : -1;
            const auto meta=details(qMax(0,int(count)-at-1),blik_total_seconds(session,selected,at+1));
            const auto cover=reloadCover ? owner->listImage(selected,ids,count) : QImage{};
            QMetaObject::invokeMethod(owner,[guard,ticket,at,rows,meta,offset,reset,cover,reloadCover,reuseQueue] {
                if (!guard || guard->request!=ticket) return;
                auto &d=*guard;
                d.tracks.queueCursor=d.cursor=at;
                if (reloadCover)
                    d.collage.setIcon(cover.isNull() ? d.plus : QIcon(QPixmap::fromImage(cover)));
                d.further=meta;
                d.origin=d.w.queueTitle().toUpper();
                if (reuseQueue) d.tracks.doItemsLayout();
                else {
                    d.waiting.clear();
                    d.model.reset(rows);
                    d.queueReady=d.list==-1;
                }
                d.tracks.setVisible(!rows.isEmpty());
                d.sort.setVisible(d.list>0 || (d.list==0 && !rows.isEmpty()));
                d.summary.setVisible(!d.renaming && d.sort.isVisible());
                d.play.setVisible(d.sort.isVisible());
                d.empty.setVisible(rows.isEmpty());
                d.empty.setText(d.list<0 ? uiText("Очередь пуста") : d.list==0 ? uiText("Отметьте трек сердечком") : uiText("Пусто. Добавь треки из библиотеки"));
                d.play.setEnabled(!rows.isEmpty());
                if (d.list>=0) {
                    const auto details=QString(meta).replace(" · ",", ");
                    const auto label=d.list>0 ? d.w.source.itemText(d.list+1) : details;
                    d.summary.setText(d.summary.fontMetrics().elidedText(label,Qt::ElideRight,d.summary.width()));
                    d.duration.setText(details);
                }
                if (reset && at>=0) {
                    const auto now=d.model.index(at);
                    d.tracks.scrollTo(now,QAbstractItemView::PositionAtTop);
                    auto *bar=d.tracks.verticalScrollBar();
                    bar->setValue(bar->value()+d.tracks.visualRect(now).top());
                }
                else d.tracks.verticalScrollBar()->setValue(reset ? 0 : offset);
            });
        });
    }
};
