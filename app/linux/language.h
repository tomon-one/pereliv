#pragma once
#include <QLocale>
#include <QSettings>
#include <QStringList>
#include <algorithm>
#include <iterator>
#include <string_view>

namespace language {
// Keys are the original Russian UI strings. Keep each catalog sorted by UTF-8 key.
struct Entry { std::string_view key; const char *value; };
inline constexpr Entry en[] = {
#include "strings_en.h"
};
struct Locale {
    const char *code, *nativeName;
    const Entry *first, *last;
};
inline constexpr Locale locales[] = {
    {"ru", "Русский", nullptr, nullptr},
    {"en", "English", std::begin(en), std::end(en)}
};
constexpr bool sorted() {
    for (auto &locale : locales)
        for (auto it=locale.first; it!=locale.last; ++it)
            if (it!=locale.first && !((it-1)->key < it->key)) return false;
    return true;
}
static_assert(sorted(), "Translation keys must be unique and sorted");

inline int preference = 0; // 0 follows the system, 1..n are explicit choices.
inline const Locale *active = &locales[0];
inline QSettings settings() {
    return QSettings(QSettings::IniFormat, QSettings::UserScope, "ru.pereliv.blik", "language");
}
inline int indexOf(const QString &code) {
    for (size_t i=0; i<std::size(locales); ++i)
        if (code==QLatin1String(locales[i].code)) return int(i)+1;
    return 0;
}
inline const Locale *resolve(int choice) {
    const int index=choice ? choice : indexOf(QLocale::system().uiLanguages().value(0).section('-',0,0));
    return &locales[index ? index-1 : 1];
}
inline QByteArray init() {
    preference=indexOf(settings().value("language").toString());
    active=resolve(preference);
    return active->code;
}
inline bool save(int index) {
    auto config=settings();
    if (index) config.setValue("language", QString::fromLatin1(locales[index-1].code));
    else config.remove("language");
    config.sync();
    if (config.status()!=QSettings::NoError) return false;
    preference=index;
    return true;
}
inline const char *lookup(std::string_view key) {
    if (!active->first) return nullptr;
    auto it=std::lower_bound(active->first,active->last,key,
        [](const Entry &entry,std::string_view text){ return entry.key<text; });
    return it!=active->last && it->key==key ? it->value : nullptr;
}
// Only for built-in names. Keep the original value for commands and saved data.
inline QString themeName(const QString &name) {
    if (active->first)
        if (auto result=lookup(name.toStdString())) return QString::fromUtf8(result);
    return name;
}
}

inline const char *uiText(const char *source) {
    if (auto result=language::lookup(source)) return result;
    return source;
}
