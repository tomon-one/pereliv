// Изменяем только временную копию. nullptr оставляет поле как есть, "" очищает.
#include <apefile.h>
#include <apetag.h>
#include <id3v1tag.h>
#include <asffile.h>
#include <asftag.h>
#include <cstdlib>

using namespace TagLib;
static String utf(const char *text) { return String(text, String::UTF8); }

extern "C" int pereliv_taglib_write(const char *path, int ape, const char *const *values,
                                  const unsigned char *jpeg, unsigned size) noexcept {
    try {
        const auto bytes = reinterpret_cast<const char *>(jpeg);
        if (ape) {
            APE::File file(path, false);
            if (!file.isValid() || file.readOnly()) return 0;
            auto tag = file.APETag(true);
            const char *keys[] = {"Title", "Artist", "Album", "Year", "Genre", "REPLAYGAIN_TRACK_GAIN"};
            for (int i = 0; i < 6; ++i) if (values[i]) {
                tag->removeItem(keys[i]);
                if (*values[i]) tag->addValue(keys[i], utf(values[i]));
            }
            if (auto old = file.ID3v1Tag()) {
                if (values[0]) old->setTitle(utf(values[0]));
                if (values[1]) old->setArtist(utf(values[1]));
                if (values[2]) old->setAlbum(utf(values[2]));
                if (values[3]) old->setYear(std::strtoul(values[3], nullptr, 10));
                if (values[4]) old->setGenre(utf(values[4]));
            }
            if (jpeg) {
                const String key("Cover Art (Front)");
                tag->removeItem(key);
                if (size) {
                    ByteVector image("cover.jpg", 10);
                    image.append(ByteVector(bytes, size));
                    tag->setItem(key, APE::Item(key, image, true));
                } else {
                    const auto items = tag->itemListMap();
                    for (const auto &item : items)
                        if (item.second.type() == APE::Item::Binary && item.first.upper().startsWith("COVER ART ("))
                            tag->removeItem(item.first);
                }
            }
            return file.save();
        }
        ASF::File file(path, false);
        if (!file.isValid() || file.readOnly()) return 0;
        auto tag = file.tag();
        // ASF может дублировать заголовок и автора в Extended Content Description.
        auto attrs = tag->attributeListMap();
        for (const auto &attr : attrs) {
            const auto key = attr.first.upper();
            if ((values[0] && key == "TITLE") ||
                (values[1] && (key == "AUTHOR" || key == "ARTIST")) ||
                (values[2] && (key == "ALBUM" || key == "WM/ALBUMTITLE")) ||
                (values[3] && (key == "YEAR" || key == "DATE" || key == "WM/YEAR")) ||
                (values[4] && (key == "GENRE" || key == "WM/GENRE")) ||
                (values[5] && key == "REPLAYGAIN_TRACK_GAIN"))
                tag->removeItem(attr.first);
        }
        if (values[0]) tag->setTitle(utf(values[0]));
        if (values[1]) tag->setArtist(utf(values[1]));
        const char *keys[] = {"WM/AlbumTitle", "WM/Year", "WM/Genre", "REPLAYGAIN_TRACK_GAIN"};
        for (int i = 0; i < 4; ++i) if (const char *v = values[i + 2]) {
            tag->removeItem(keys[i]);
            if (*v) tag->setAttribute(keys[i], ASF::Attribute(utf(v)));
        }
        if (jpeg) {
            auto old = tag->attribute("WM/Picture");
            tag->removeItem("WM/Picture");
            if (size) {
                ASF::Picture picture;
                picture.setType(ASF::Picture::FrontCover);
                picture.setMimeType("image/jpeg");
                picture.setPicture(ByteVector(bytes, size));
                tag->setAttribute("WM/Picture", ASF::Attribute(picture));
                for (const auto &item : old)
                    if (item.toPicture().type() != ASF::Picture::FrontCover)
                        tag->addAttribute("WM/Picture", item);
            }
        }
        return file.save();
    } catch (...) { return 0; }
}
