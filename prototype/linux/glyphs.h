#pragma once
#include <QToolButton>
#include <QPushButton>

// Та же сетка 24×24 и части SVG, что в glyphs.dart у 0.1.1.
// У нажатия и смены состояния разная длительность. В покое нет таймера.
template<class Base>
class AnimatedButton final : public Base {
    using Base::update;
    Fade hover{this,120}, kick{this,420};
    QVariantAnimation state, mark;
    QByteArray sign;
    QColor ink;
    bool inside=false, active=false;
    double amount=0, underline=0;
    static constexpr double pi=3.141592653589793;
    static double pulse(double t) { return std::sin(pi*qBound(0.,t,1.)); }
    static double ease(double t) { return QEasingCurve(QEasingCurve::InOutCubic).valueForProgress(t); }
    void enterEvent(QEnterEvent *e) override { Base::enterEvent(e); inside=true; hover.restart(motion); }
    void leaveEvent(QEvent *e) override { Base::leaveEvent(e); inside=false; hover.restart(motion); }

    void animate(QVariantAnimation &a,double &current,double dest,int ms) {
        if (a.state()==QAbstractAnimation::Running && a.endValue().toDouble()==dest && motion) return;
        a.stop();
        if (!motion || !this->isVisible() || sign.isEmpty()) { current=dest; update(); return; }
        if (current==dest) return;
        a.setDuration(ms);
        a.setStartValue(current);
        a.setEndValue(dest);
        a.start();
    }

    void draw(QPainter &p,QColor c,double k) {
        auto pen=[&](double width){ p.setPen(QPen(c,width,Qt::SolidLine,Qt::RoundCap,Qt::RoundJoin)); };
        pen(2);
        if (sign=="play" || sign=="pause") {
            const double t=ease(amount);
            auto at=[t](double a,double b){return a+(b-a)*t;};
            p.setBrush(c);
            pen(1.6);
            p.drawPolygon(QPolygonF{{at(8,6.5),5},{at(13.5,10.5),at(8.2,5)},
                                    {at(13.5,10.5),at(15.8,19)},{at(8,6.5),19}});
            p.drawPolygon(QPolygonF{{13.5,at(8.2,5)},{at(19,17.5),at(12,5)},
                                    {at(19,17.5),at(12,19)},{13.5,at(15.8,19)}});
        } else if (sign.startsWith("skip-")) {
            if (sign=="skip-previous") { p.translate(24,0); p.scale(-1,1); }
            const double x=5+3*pulse(k), end=18.5+1.2*pulse((k-.15)/.85);
            p.setBrush(c);
            pen(1.6);
            p.drawPolygon(QPolygonF{{x,6.5},{x+10-.5*pulse(k),12},{x,17.5}});
            pen(2.2);
            p.drawLine(QPointF(end,6.5),QPointF(end,17.5));
        } else if (sign.startsWith("heart")) {
            const double t=ease(amount);
            auto heart=glyph("heart",c,24,this->devicePixelRatioF());
            auto full=glyph("heart-full",c,24,this->devicePixelRatioF());
            if (t>0 && t<1) {
                QPainterPath wave;
                wave.moveTo(0,24);
                for (int x=0;x<=24;++x) wave.lineTo(x,21-18*t+1.2*std::sin(x/3.+8*t)*(1-t));
                wave.lineTo(24,24);
                p.save(); p.setClipPath(wave,Qt::IntersectClip);
                p.drawPixmap(0,0,full); p.restore();
            }
            p.drawPixmap(0,0,t>=1 ? full : heart);
            if (amount>.5 && k<1) {
                const double r=1-std::pow(1-k,3);
                p.setOpacity(1-r);
                pen(1.6);
                p.translate(12,12);
                for (int i=0;i<6;++i) {
                    p.drawLine(QPointF(0,-9-4*r),QPointF(0,-9-4*r-2.5*(1-r)));
                    p.rotate(60);
                }
            }
        } else if (sign=="volume" || sign=="mute") {
            p.setBrush(c); pen(1.6);
            p.drawPolygon(QPolygonF{{3,9.5},{6.5,9.5},{10.5,5.5},{10.5,18.5},{6.5,14.5},{3,14.5}});
            p.setBrush(Qt::NoBrush);
            pen(1.8);
            for (int i=0;i<3;++i) {
                const double r=3.2+3.4*i+pulse(k)*(.8+i*.6);
                p.setOpacity(qBound(0.,amount*3-i,1.));
                p.drawArc(QRectF(10.5-r,12-r,r*2,r*2),-43*16,86*16);
            }
            if (amount<1./30) {
                p.setOpacity(1-amount*30);
                p.drawLine(15,9,21,15); p.drawLine(15,15,21,9);
            }
        } else if (sign=="grid") {
            for (int i=0;i<4;++i) {
                double d=.975*pulse((k-.15*i)/.55);
                p.drawRoundedRect(QRectF((i==1 || i==2 ? 13.5 : 4)+d,(i<2 ? 4 : 13.5)+d,
                                          6.5-2*d,6.5-2*d),1.6,1.6);
            }
        } else if (sign.startsWith("repeat")) {
            static const auto line=[]{
                QPainterPath path;
                path.moveTo(4,13); path.lineTo(4,11);
                path.arcTo(4,6.5,9,9,180,-90); path.lineTo(15.5,6.5);
                path.arcTo(11,6.5,9,9,90,-90); path.lineTo(20,13);
                path.arcTo(11,8.5,9,9,0,-90); path.lineTo(8.5,17.5);
                path.arcTo(4,8.5,9,9,270,-90);
                return path;
            }();
            const auto half=line.length()/2;
            auto at=[&](double d){return line.pointAtPercent(line.percentAtLength(d>=2*half ? d-2*half : d));};
            for (int i=0;i<2;++i) {
                const double start=half*(i+ease(k)),end=start+half-4.5;
                QPainterPath part(at(start));
                for (double d=start+1;d<end;d+=1) part.lineTo(at(d));
                const auto tip=at(end), dir=tip-at(end-.2);
                part.lineTo(tip);
                p.drawPath(part);
                for (double offset:{-.75,.75}) {
                    const auto a=std::atan2(dir.y(),dir.x())+offset;
                    p.drawLine(tip,tip-QPointF(std::cos(a),std::sin(a))*2.8);
                }
            }
            if (amount>0) {
                const auto s=QEasingCurve(QEasingCurve::OutBack).valueForProgress(amount);
                p.translate(12,12); p.scale(s,s); pen(1.8);
                p.drawPolyline(QPolygonF{{-1.4,-1.6},{.6,-3.2},{.6,3.2}});
            }
        } else if (sign=="play-last") {
            for (int i=0;i<3;++i) {
                double d=2.5*pulse((k-.12*i)/.6);
                p.drawLine(QPointF(4+d,6+i*6),QPointF((i==2 ? 10.5 : 20)+d,6+i*6));
            }
            p.translate(0,-2.5*pulse((k-.2)/.8)); p.setBrush(c); pen(1.6);
            p.drawPolygon(QPolygonF{{14,15},{19.5,18},{14,21}});
        } else {
            const double t=ease(k);
            p.translate(12,12);
            if (sign=="album") {
                p.drawEllipse(QPointF(),8.5,8.5);
                p.drawEllipse(QPointF(),2.2,2.2);
                pen(1.6);
                p.drawArc(QRectF(-5.8,-5.8,11.6,11.6),qRound((90-t*360)*16),90*16);
                return;
            }
            if (sign=="settings") p.rotate(QEasingCurve(QEasingCurve::InOutBack).valueForProgress(k)*60);
            if (sign=="search") p.translate(1.6*std::sin(2*pi*t),1.6*(std::cos(2*pi*t)-1));
            p.translate(-12,-12);
            p.drawPixmap(0,0,glyph(sign,c,24,this->devicePixelRatioF()));
            if (sign=="shuffle" && k<1) {
                pen(3.4);
                for (int y : {7,17}) {
                    QPainterPath path(QPointF(3,y));
                    path.lineTo(6.5,y); path.cubicTo(11.5,y,12.5,24-y,17.5,24-y); path.lineTo(20.5,24-y);
                    double d=(this->isChecked() ? t : 1-t)*path.length();
                    p.drawLine(path.pointAtPercent(path.percentAtLength(qMax(0.,d-2.5))),
                               path.pointAtPercent(path.percentAtLength(qMin(path.length(),d+2.5))));
                }
            }
        }
    }

    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        p.setRenderHint(QPainter::Antialiasing);
        p.setRenderHint(QPainter::SmoothPixmapTransform);
        const auto h=inside ? hover.t() : 1-hover.t();
        const auto r=this->rect();
        const bool disc=sign=="play" || sign=="pause";
        p.setPen(Qt::NoPen);
        if (disc) {
            p.setBrush(this->palette().windowText());
            p.drawEllipse(r);
        } else if (h>0 || this->hasFocus()) {
            auto c=this->palette().windowText().color();
            c.setAlphaF(this->isDown() ? .16 : this->hasFocus() ? .08 : .06*h);
            p.setBrush(c); p.drawRoundedRect(r,8,8);
        }
        if (underline>0) {
            p.setOpacity(underline);
            QLinearGradient accent(r.width()/3.,0,2*r.width()/3.,0);
            accent.setStops(stops);
            p.setPen(QPen(accent,2,Qt::SolidLine,Qt::RoundCap));
            const double dx=r.width()/6.*(1-.8*std::pow(1-underline,3));
            p.drawLine(QPointF(r.width()/2.-dx,r.height()-4),QPointF(r.width()/2.+dx,r.height()-4));
            p.setOpacity(1.);
        }
        if (sign.isEmpty()) return;
        p.translate(r.width()/2.,r.height()/2.);
        const auto s=(this->isDown() ? .9 : 1.)*(disc ? r.width()/2. : this->iconSize().width())/24.;
        p.scale(s,s); p.translate(-12,-12);
        draw(p,(!disc && (active || inside)) ? this->palette().windowText().color() : ink,kick.t());
    }
public:
    QGradientStops stops;
    bool motion=true;
    explicit AnimatedButton(QString title={}) {
        this->setText(title);
        kick.setEasingCurve(QEasingCurve::Linear);
        this->connect(this,&QAbstractButton::clicked,this,[this]{ kick.restart(motion); });
        this->connect(&state,&QVariantAnimation::valueChanged,this,[this](QVariant t){ amount=t.toDouble(); update(); });
        this->connect(&mark,&QVariantAnimation::valueChanged,this,[this](QVariant t){ underline=t.toDouble(); update(); });
    }
    void light(bool on) {
        if (on==active) return;
        active=on;
        animate(mark,underline,on,180);
    }
    void setSign(QByteArray name,QColor color,double value) {
        animate(state,amount,value,name=="pause" || name=="play" ? 220 : 320);
        ink=color; sign=name;
        update();
    }
};
using Transport=AnimatedButton<QPushButton>;
using Knob=AnimatedButton<QToolButton>;
