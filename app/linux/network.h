#pragma once
#include "language.h"
#include <QCheckBox>
#include <QDialog>
#include <QDialogButtonBox>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QVBoxLayout>

class NetworkDialog final : public QDialog {
    QCheckBox search{uiText("Поиск в Apple Music")}, buy{uiText("Показывать, где купить трек")};
    QLabel message;

    void updateAccess(bool on) {
        proxy.setEnabled(on);
        search.setEnabled(on);
        buy.setEnabled(on);
        search.setChecked(on && apple);
        buy.setChecked(on && shops);
        message.hide();
    }

public:
    bool apple, shops;
    QCheckBox online{uiText("Доступ к интернету")};
    QLineEdit proxy;
    QDialogButtonBox buttons;

    NetworkDialog(QWidget *parent, bool enabled, bool ask, bool links, const QString &address)
        : QDialog(parent), apple(ask), shops(links), proxy(address) {
        setWindowTitle(uiText("Сеть"));
        setAttribute(Qt::WA_DeleteOnClose);
        auto *box = new QVBoxLayout(this);
        online.setChecked(enabled);
        box->addWidget(&online);
        proxy.setPlaceholderText(uiText("Системный прокси"));
        box->addWidget(new QLabel(uiText("HTTP-прокси · адрес:порт")));
        box->addWidget(&proxy);
        box->addWidget(&search);
        box->addWidget(new QLabel(uiText("Для поиска передаются исполнитель и название")));
        box->addWidget(&buy);
        message.setTextFormat(Qt::PlainText);
        message.setWordWrap(true);
        box->addWidget(&message);
        buttons.addButton(uiText("Сохранить"), QDialogButtonBox::AcceptRole);
        buttons.addButton(uiText("Отмена"), QDialogButtonBox::RejectRole);
        box->addWidget(&buttons);
        connect(&buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
        // clicked приходит только от пользователя, setChecked не меняет его выбор.
        connect(&search, &QCheckBox::clicked, this, [this](bool on) { apple = on; });
        connect(&buy, &QCheckBox::clicked, this, [this](bool on) { shops = on; });
        connect(&online, &QCheckBox::toggled, this, &NetworkDialog::updateAccess);
        updateAccess(enabled);
    }

    void failed(const QString &error) {
        setEnabled(true);
        message.setText(error);
        message.show();
    }
};
