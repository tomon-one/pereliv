//! Собирает вместе с движком FAAD2 (vendor/faad2) — декодер HE-AAC — и
//! libopus (vendor/opus) — декодер Opus.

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
