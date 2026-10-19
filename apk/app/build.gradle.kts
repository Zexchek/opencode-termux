import java.io.File

plugins {
    id("com.android.application")
}

// Стабильная подпись для обновлений APK. В GitHub Actions ключ приходит из
// secrets; локально/без секретов остаётся обычный debug-ключ Gradle.
val ciStore = System.getenv("OPENCODE_KEYSTORE")?.takeIf { it.isNotBlank() }
val ciStoreFile = ciStore?.let { File(it) }
val ciStorePassword = System.getenv("OPENCODE_KEYSTORE_PASSWORD")
val ciKeyAlias = System.getenv("OPENCODE_KEY_ALIAS")
val ciKeyPassword = System.getenv("OPENCODE_KEY_PASSWORD")
val ciSigningReady = ciStoreFile?.isFile == true &&
        !ciStorePassword.isNullOrBlank() &&
        !ciKeyAlias.isNullOrBlank() &&
        !ciKeyPassword.isNullOrBlank()

android {
    namespace = "dev.opencode.pocket"
    compileSdk = 34

    defaultConfig {
        applicationId = "dev.opencode.pocket"
        minSdk = 26
        // Sideload-only. QEMU лежит в nativeLibraryDir, поэтому строгий
        // targetSdk 34 здесь не нужен, а 28 даёт предсказуемый exec.
        targetSdk = 28
        versionCode = 2
        versionName = "0.2.0-vm"

        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    signingConfigs {
        if (ciSigningReady) {
            create("ci") {
                storeFile = ciStoreFile
                storePassword = ciStorePassword
                keyAlias = ciKeyAlias
                keyPassword = ciKeyPassword
            }
        }
    }

    buildTypes {
        debug {
            if (ciSigningReady) signingConfig = signingConfigs.getByName("ci")
        }
        release {
            isMinifyEnabled = false
            if (ciSigningReady) signingConfig = signingConfigs.getByName("ci")
        }
    }

    packaging {
        // Android распакует libvmm.so и все .so в nativeLibraryDir.
        jniLibs {
            useLegacyPackaging = true
            // libvmm.so — исполняемый файл QEMU, а не обычная библиотека;
            // strip ему не нужен и может испортить ELF.
            keepDebugSymbols.add("**/*.so")
        }
    }

    androidResources {
        // initramfs и data.img уже сжаты; не сжимаем их в APK повторно.
        // .gzip используется потому, что AGP распаковывает .gz и убирает суффикс.
        noCompress.add("gz")
        noCompress.add("gzip")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    lint {
        abortOnError = false
    }
}
