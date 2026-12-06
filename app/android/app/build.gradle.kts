import java.util.Properties

plugins {
    id("com.android.application")
    // Плагин Flutter подключается после Android и Kotlin.
    id("dev.flutter.flutter-gradle-plugin")
}

// Версия плеера — docs/versions.md; стадия и имя живут в lib/version.dart
val dartVersion = file("../../lib/version.dart").readText()
fun dartConst(name: String): String =
    Regex("const $name = '([^']*)'").find(dartVersion)?.groupValues?.get(1)
        ?: error("в lib/version.dart нет $name")

android {
    namespace = "ru.pereliv.pereliv"
    // 37: так требует permission_handler 13
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    // Движок собран только под arm64: на других ABI установка отказывается, а не падает при запуске.
    // abiFilters не годится: плагин Flutter его перекрывает, лишние libdartjni.so остаются
    packaging {
        jniLibs {
            excludes += listOf("lib/armeabi-v7a/**", "lib/x86_64/**", "lib/x86/**")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "ru.pereliv.pereliv"
        // Выход звука движка (AAudio) есть с Android 8.0.
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        // Номер сборки — из pubspec.yaml (version: 0.1.0+4); при split APK Flutter прибавляет
        // к нему 1000 * ABI, и это можно отключить флагом -P force-version-code-ignoring-abi=true.
        versionCode = flutter.versionCode
        // Полное имя («pr-Искра.0.1.0») — стадия и имя из lib/version.dart, цифры из pubspec
        versionName = "${dartConst("appStage")}-${dartConst("appRelease")}.${flutter.versionName}"
    }

    // Ключ APK — вне проекта (его слово 18.10): ~/.config/pereliv-sign/apk.properties,
    // копия — ~/secrets/pereliv. Им подписаны все сборки (и отладочная, и профильная):
    // Android ставит обновление только с тем же ключом. Нет файла — отладочный ключ,
    // а выпускная сборка отказывается: такой APK не встанет поверх выпуска.
    val keyFile = file("${System.getProperty("user.home")}/.config/pereliv-sign/apk.properties")
    val ours = if (keyFile.exists()) {
        val key = Properties().apply { keyFile.inputStream().use { load(it) } }
        signingConfigs.create("ours") {
            storeFile = file(key.getProperty("storeFile"))
            storePassword = key.getProperty("storePassword")
            keyAlias = key.getProperty("keyAlias")
            keyPassword = key.getProperty("keyPassword")
        }
    } else {
        // По графу задач, а не по именам в команде: «assemble» и «build» без слова Release тоже собирают выпуск
        gradle.taskGraph.whenReady {
            if (allTasks.any { it.project == project && it.name.contains("Release") }) {
                throw GradleException(
                    "Нет ключа подписи: $keyFile — поля storeFile, storePassword, keyAlias, keyPassword; " +
                        "отладочный APK без ключа: flutter build apk --debug",
                )
            }
        }
        signingConfigs.getByName("debug")
    }
    buildTypes {
        release {
            signingConfig = ours
        }
        configureEach {
            signingConfig = ours
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
