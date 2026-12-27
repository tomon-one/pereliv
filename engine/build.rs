//! Собирает вместе с движком FAAD2 (vendor/faad2) — декодер HE-AAC — и
//! libopus (vendor/opus), libwavpack (vendor/wavpack) и ZVELL (vendor/zvell).

fn main() {
    let dir = std::path::Path::new("vendor/faad2/libfaad");
    let mut sources: Vec<_> = std::fs::read_dir(dir)
        .expect("vendor/faad2/libfaad на месте")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "c"))
        .collect();
    sources.sort();
    println!("cargo:rerun-if-changed=vendor/faad2");
    // Определения — как в CMakeLists.txt выпуска 2.11.4 (с DRC, без DRM)
    cc::Build::new()
        .files(&sources)
        .include("vendor/faad2/include")
        .include(dir)
        .define("HAVE_INTTYPES_H", "1")
        .define("HAVE_MEMCPY", "1")
        .define("HAVE_STRING_H", "1")
        .define("HAVE_STRINGS_H", "1")
        .define("HAVE_SYS_STAT_H", "1")
        .define("HAVE_SYS_TYPES_H", "1")
        .define("HAVE_LRINTF", "1")
        .define("PACKAGE_VERSION", "\"2.11.4\"")
        .define("APPLY_DRC", None)
        .warnings(false)
        .opt_level(2)
        .compile("faad");
    opus();
    ffmpeg();
    taglib();
    // WavPack 5.9.0, только декодирование и теги. Без дополнительных потоков.
    let wv = std::path::Path::new("vendor/wavpack");
    println!("cargo:rerun-if-changed=vendor/wavpack");
    println!("cargo:rerun-if-changed=src/wavpack.c");
    cc::Build::new()
        .include(wv.join("include"))
        .files(["common_utils", "decorr_utils", "entropy_utils", "open_utils",
                "read_words", "tag_utils", "tags", "unpack", "unpack_dsd", "unpack_floats",
                "unpack_seek", "unpack_utils"].map(|name| wv.join(format!("src/{name}.c"))))
        .file("src/wavpack.c")
        .define("ENABLE_DSD", None)
        .define("_FILE_OFFSET_BITS", "64")
        .warnings(false)
        .opt_level(2)
        .compile("wavpack");
    if std::env::var_os("CARGO_FEATURE_ZVELL").is_some() { zvell(); }
    println!("cargo:rustc-link-lib=m");
}

/// libopus: файлы — из списков выпуска (*_sources.mk), как их берёт его
/// Makefile для сборки с плавающей точкой; без кода под процессор и без DNN.
fn opus() {
    let dir = std::path::Path::new("vendor/opus");
    println!("cargo:rerun-if-changed=vendor/opus");
    let mut sources = Vec::new();
    for (mk, lists) in [
        ("celt_sources.mk", &["CELT_SOURCES"][..]),
        ("silk_sources.mk", &["SILK_SOURCES", "SILK_SOURCES_FLOAT"][..]),
        ("opus_sources.mk", &["OPUS_SOURCES", "OPUS_SOURCES_FLOAT"][..]),
    ] {
        let text = std::fs::read_to_string(dir.join(mk)).expect("списки исходников opus на месте");
        for line in text.replace("\\\n", " ").lines() {
            let Some((name, files)) = line.split_once('=') else { continue };
            if lists.contains(&name.trim()) {
                sources.extend(files.split_whitespace().map(|f| dir.join(f)));
            }
        }
    }
    // Определения — как у его CMakeLists.txt по умолчанию (float, VLA)
    cc::Build::new()
        .files(&sources)
        .include(dir.join("include"))
        .include(dir.join("celt"))
        .include(dir.join("silk"))
        .include(dir.join("silk/float"))
        .include(dir.join("src"))
        .define("OPUS_BUILD", None)
        .define("VAR_ARRAYS", None)
        .define("HAVE_LRINT", "1")
        .define("HAVE_LRINTF", "1")
        .define("PACKAGE_VERSION", "\"1.6.1\"")
        .warnings(false)
        .opt_level(2)
        .compile("opus");
}


fn zvell() {
    use std::{env, fs, path::PathBuf};
    println!("cargo:rerun-if-env-changed=ZVELL_SOURCE_DIR");
    let source = env::var_os("ZVELL_SOURCE_DIR").map_or_else(
        || PathBuf::from("vendor/zvell"),
        |path| PathBuf::from(path),
    );
    let codec = source.join("codec.c");
    let header = source.join("zvell.h");
    assert!(codec.is_file() && header.is_file(), "Нужны codec.c и zvell.h в ZVELL_SOURCE_DIR");
    println!("cargo:rerun-if-changed={}", codec.display());
    println!("cargo:rerun-if-changed={}", header.display());
    let check = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("zvell_abi.c");
    fs::write(&check, "#include <zvell.h>\n_Static_assert(ZVELL_FORMAT_VERSION == 6 && ZVELL_BLOCK == 3968, \"Unsupported ZVELL ABI\");\n")
        .expect("проверочный файл ABI ZVELL");
    cc::Build::new().file(codec).file(check).include(source)
        .flag_if_supported("-std=c11").define("ZVELL_LAGS", "3").compile("zvell");
}

fn ffmpeg() {
    use std::{env, path::PathBuf, process::Command};
    println!("cargo:rerun-if-changed=vendor/ffmpeg");
    println!("cargo:rerun-if-changed=src/legacy.c");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("ffmpeg");
    let cc = cc::Build::new().opt_level(2).debug(false).get_compiler();
    assert!(Command::new("sh").arg("vendor/ffmpeg/build.sh")
        .env("FF_CC", cc.path()).env("FF_FLAGS", cc.cflags_env()).status().unwrap().success(),
        "Не удалось собрать FFmpeg");
    cc::Build::new().include(&out).file("src/legacy.c").opt_level(2).compile("legacy");
    for lib in ["avformat", "avcodec", "avutil"] {
        println!("cargo:rustc-link-search=native={}", out.join(format!("lib{lib}")).display());
        println!("cargo:rustc-link-lib=static={lib}");
    }
}

fn taglib() {
    use std::{env, fs, path::PathBuf, process::Command};
    println!("cargo:rerun-if-changed=vendor/taglib");
    println!("cargo:rerun-if-changed=src/taglib.cpp");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("taglib");
    fs::create_dir_all(&out).unwrap();
    let archive = "vendor/taglib/taglib-2.3.2.tar.gz";
    let digest = Command::new("sha256sum").arg(archive).output().unwrap();
    assert!(digest.status.success() && digest.stdout.starts_with(b"3ca2d8afaa7f1cf7f6ed10e511ebc368bfacd6dcaa3dbfa690b89e502e8963dc "));
    assert!(Command::new("tar").args(["-xf", archive, "--strip-components=1", "-C"])
        .arg(&out).args(["taglib-2.3.2/taglib", "taglib-2.3.2/3rdparty/utfcpp/source"]).status().unwrap().success());
    fs::write(out.join("config.h"), "#define HAVE_GCC_BYTESWAP 1\n#define HAVE_ISO_STRDUP 1\n").unwrap();
    fs::write(out.join("taglib_config.h"), "#define TAGLIB_WITH_APE 1\n#define TAGLIB_WITH_ASF 1\n").unwrap();
    let mut lib = cc::Build::new();
    lib.cpp(true).std("c++17").include(&out).include(out.join("3rdparty/utfcpp/source"))
        .define("TAGLIB_STATIC", None).define("NDEBUG", None).warnings(false).opt_level(2);
    if env::var("CARGO_CFG_TARGET_OS").unwrap() == "android" {
        lib.cpp_link_stdlib(None);
    } else {
        lib.cpp_link_stdlib("stdc++");
    }
    let base = out.join("taglib");
    for dir in ["", "toolkit", "ape", "asf", "mpeg/id3v1", "mpeg/id3v2"] {
        let path = base.join(dir);
        lib.include(&path);
        let mut files: Vec<_> = fs::read_dir(path).unwrap().map(|f| f.unwrap().path())
            .filter(|f| f.extension().is_some_and(|x| x == "cpp"))
            .filter(|f| match dir {
                "" => f.file_name().unwrap() != "fileref.cpp",
                "mpeg/id3v2" => matches!(f.file_stem().unwrap().to_str(), Some("id3v2header" | "id3v2synchdata" | "id3v2footer")),
                _ => true,
            }).collect();
        files.sort();
        lib.files(files);
    }
    lib.file("src/taglib.cpp").compile("track_tags");
    if env::var("CARGO_CFG_TARGET_OS").unwrap() == "android" {
        println!("cargo:rustc-link-lib=c++_static");
        println!("cargo:rustc-link-lib=c++abi");
    }
}
