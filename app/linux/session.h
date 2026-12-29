#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Одна сессия на рабочем потоке Qt. Ошибку читать там же, до следующего вызова.
typedef struct Blik Blik;
typedef struct {
    size_t count, index;
    int64_t position, duration;
    int repeat;
    bool playing, lost, shuffled, stopped;
    uint64_t revision;
    float level;
    int source; // -2 — вручную, -1 — библиотека, 0 — избранное, далее плейлисты
} BlikState;
typedef struct {
    const char *data;
    size_t len;
} BlikText;
const char *blik_user_agent();
void blik_set_language(BlikText code);
typedef struct {
    BlikText title, artist, album, album_artist, genre, path;
    uint64_t cover_key;
    bool cover;
    BlikText cover_path;
    bool embedded;
    int seconds;
} BlikTrack;

enum BlikAction {
    BLIK_POLL, BLIK_TOGGLE, BLIK_PREVIOUS, BLIK_NEXT, BLIK_SELECT, BLIK_SEEK,
    BLIK_REPEAT, BLIK_SHUFFLE, BLIK_STOP, BLIK_PAUSE, BLIK_PLAY,
    BLIK_MEDIA_NEXT, BLIK_MEDIA_PREVIOUS,
    BLIK_PLAY_NEXT, BLIK_APPEND, BLIK_REMOVE, BLIK_MIX_REST, BLIK_NUDGE, BLIK_SOURCE,
};
typedef struct {
    int width, height, opening; // 0 — как при закрытии, 1 — развёрнутое, 2 — обычное
    bool maximized;
} BlikWindow;
typedef struct { int row, columns, clock, width; bool listening; } BlikLayout;
bool blik_set_layout(Blik *, BlikText key, int value);
// ready вызывается на рабочем потоке до обхода библиотеки.
Blik *blik_open(const char *music, const char *system, const char *beside, bool *resume,
                int year, int day, void (*ready)(void *, BlikWindow, bool first, BlikLayout, BlikText look), void *context);
bool blik_save_window(const Blik *, BlikWindow);
typedef struct { BlikText proxy; bool online, apple, shops; } BlikNetwork;
bool blik_network(const Blik *, BlikNetwork *out);
bool blik_set_network(Blik *, BlikNetwork);
char *blik_preview(BlikText colors, bool dark, size_t tint, bool runs);
char *blik_look(const Blik *, BlikText patch, int year, int day);
BlikText blik_scene(int index); // Статический PNG, освобождать не нужно.
BlikText blik_profile_dir(const Blik *);
bool blik_favorite(const Blik *, size_t row);
char *blik_https_proxy(const Blik *, BlikText host);
char *blik_updates(const Blik *, BlikText action, BlikText data);
bool blik_release_redirect(BlikText url);
char *blik_discord_search(const Blik *, BlikText artist, BlikText title);
char *blik_discord_cover(BlikText artist, BlikText title, BlikText album, BlikText data);
char *blik_catalog_search(const Blik *, BlikText artist, BlikText title, bool shop);
char *blik_catalog_results(const Blik *, BlikText artist, BlikText title, bool shop, BlikText apple, BlikText deezer);
char *blik_catalog_detail(const Blik *, uint64_t album, BlikText image);
char *blik_album_year(BlikText data);
char *blik_editor(const Blik *, size_t row);
char *blik_file_stamp(const Blik *, size_t row);
char *blik_library_summary(const Blik *);
bool blik_erase_now(const Blik *);
bool blik_show_folder(const Blik *);
bool blik_set_file_options(Blik *, bool folder, bool permanent);
char *blik_name_by_tags(BlikText artist, BlikText title);
uint8_t *blik_prepare_cover(BlikText data, size_t *len);
bool blik_open_files(Blik *, const char *const *paths, size_t count, BlikState *out);
typedef struct { uint32_t blendMs, backMs; bool leveling, writeGain, direct; } BlikSound;
BlikSound blik_sound(const Blik *);
bool blik_set_sound(Blik *, BlikSound);
int blik_seek_step(const Blik *);
bool blik_set_seek_step(Blik *, int seconds);
bool blik_move_dropped(const Blik *);
bool blik_set_move_dropped(Blik *, bool on);
typedef struct BlikImport BlikImport;
typedef struct { int before, after; } BlikCachedRow;
typedef struct BlikChanges BlikChanges;
// На рабочем потоке приостановить ReplayGain, вне сессии записать файл,
// затем обязательно завершить на рабочем потоке, даже при ошибке записи.
bool blik_pause_sweep(Blik *);
typedef struct BlikPlan BlikPlan;
typedef struct { BlikText path, stem, error; } BlikFileName;
BlikPlan *blik_rename_plan(const Blik *, size_t *len);
void blik_free_plan(BlikPlan *);
// Выбор 0 — пропустить, 1 — переименовать, 2 — недоступно. Строки живут до применения.
bool blik_check_plan(BlikPlan *, char *selected, size_t len);
BlikFileName blik_plan_row(const BlikPlan *, size_t index);
BlikChanges *blik_rename(BlikPlan *, BlikText selected);
BlikChanges *blik_remove_file(BlikText snapshot, bool permanently);
bool blik_reset_settings(Blik *);
char *blik_journal(Blik *, int flags);
BlikText blik_glyph(BlikText name);
BlikText blik_notices(void);
int blik_watch(const Blik *);
bool blik_watched_file(const char *name);
bool blik_refresh(Blik *, bool reread, BlikCachedRow *sorted, size_t count, BlikState *out, bool *refresh);
BlikChanges *blik_write_track(BlikText snapshot, BlikText fields, BlikText cover);
bool blik_finish_edit(Blik *, BlikChanges *, bool resume, BlikCachedRow *sorted, size_t count, BlikState *out, bool *refresh);
// Копирование вне сессии. Результат передать ровно один раз рабочему потоку.
BlikImport *blik_drop_files(const char *music, const char *const *paths, size_t count, bool moving);
char *blik_finish_drop(Blik *, BlikImport *, BlikCachedRow *sorted, size_t count, BlikState *out, bool *refresh);
char *blik_issues(const Blik *);
size_t blik_issue_count(const Blik *);
char *blik_issue_list(const Blik *);
bool blik_portable(const char *beside, bool on);
bool blik_apply(Blik *, int action, int64_t value, BlikState *out);
// -1 — очередь. Номера действуют до следующего изменения сессии.
bool blik_search(const Blik *, BlikText query, void *context, void (*ready)(void *, const int *, size_t));
bool blik_play_found(Blik *, size_t id, const int *ids, size_t count, BlikState *out);
BlikText blik_sorting(const Blik *, bool lists, bool *down);
char *blik_list_cover(const Blik *, size_t list);
uint8_t *blik_export_collection(const Blik *, size_t *len, BlikText playlist, BlikText destination);
char *blik_import_collection(Blik *, BlikText data, BlikText origin, BlikCachedRow *sorted, size_t count, bool *refresh);
bool blik_collection(Blik *, BlikText op, int list, int row, BlikText text, BlikText jpeg,
                     BlikCachedRow *sorted, size_t count, bool *refresh);
BlikText blik_list_name(const Blik *, size_t list);
size_t blik_cursor(const Blik *);
bool blik_has_current(const Blik *);
bool blik_can_advance(const Blik *);
int64_t blik_total_seconds(const Blik *, int list, size_t skip);
const size_t *blik_order(const Blik *, int list, size_t *len);
// to == -1 — воспроизвести. При переносе проверить обе строки.
bool blik_row_action(Blik *, int list, int from, int to, size_t first, size_t last, BlikState *out);
double blik_slider(const Blik *);
bool blik_set_slider(Blik *, double value);
// Текст UTF-8 заимствован до изменения сессии. Миниатюра принадлежит окну.
bool blik_track(const Blik *, size_t row, BlikTrack *out);
uint8_t *blik_share_image(const char *path, bool embedded, uint64_t key, const char *cache, size_t *len);
uint8_t *blik_thumbnail(const Blik *, size_t row, const char *cache, uint32_t side, size_t *len,
                        BlikText (*scale)(BlikText, uint32_t, void *), void *context);
bool blik_close(Blik *);

const char *pereliv_error(void);
void pereliv_free_string(char *);
void pereliv_free_bytes(uint8_t *, size_t);

#ifdef __cplusplus
}
#endif
