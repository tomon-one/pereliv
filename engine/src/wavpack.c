// Адаптер FILE* из самой библиотеки. Дескрипторы уже открыты плеером,
// у проверяемой копии путь к .wvc остаётся от оригинала.
#include "../vendor/wavpack/src/open_filename.c"

WavpackContext *pereliv_wv_open(int fd, int fix, int edit) {
    FILE *audio = fdopen(fd, edit ? "r+b" : "rb");
    FILE *correction = fix < 0 ? NULL : fdopen(fix, "rb");
    if (!audio || (fix >= 0 && !correction)) {
        if (audio) fclose(audio); else close(fd);
        if (correction) fclose(correction); else if (fix >= 0) close(fix);
        return NULL;
    }
    int flags = OPEN_NORMALIZE | OPEN_DSD_AS_PCM;
    if (edit) flags |= OPEN_EDIT_TAGS;
    if (correction) flags |= OPEN_WVC;
    return WavpackOpenFileInputEx64(&freader, audio, correction, NULL, flags, 0);
}
