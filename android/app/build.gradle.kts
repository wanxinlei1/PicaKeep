import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
}
val hasReleaseKeystore =
    keystoreProperties.getProperty("storeFile")?.isNotBlank() == true &&
        keystoreProperties.getProperty("keyAlias")?.isNotBlank() == true

android {
    namespace = "shiki.picakeep"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    kotlin {
        compilerOptions {
            jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        }
    }

    defaultConfig {
        applicationId = "shiki.picakeep"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        multiDexEnabled = true
        ndk {
            // 只打包 arm64-v8a（v8）原生库。
            // 必须配合 android/gradle.properties 里的 disable-abi-filtering=true，
            // 否则 Flutter Gradle 插件会清空并重设这里的 abiFilters。
            abiFilters += "arm64-v8a"
        }
    }

    buildFeatures {
        aidl = true
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig =
                if (hasReleaseKeystore) {
                    signingConfigs.getByName("release")
                } else {
                    signingConfigs.getByName("debug")
                }
        }
        // profile 也绑定同一把 release keystore。
        //
        // 目的：设备上装的是 release 包（CN=cliallo-shiki），而 debug/profile 默认用
        // Android Debug 证书，覆盖安装会 INSTALL_FAILED_UPDATE_INCOMPATIBLE；卸载又会
        // 丢用户数据（项目规范禁止）。让 profile 与 release 同签名即可直接 `install -r`
        // 覆盖安装并保留数据。**只改签名，不改 profile 的调试/性能特性。**
        //
        // 时机：Flutter Gradle 插件在 apply 阶段就 `create("profile") { initWith(debug) }`，
        // 所以这里 `getByName("profile")` 一定拿得到；不用延后到 projectsEvaluated
        // （实测那里拿不到、会静默保留 debug 签名）。
        getByName("profile") {
            signingConfig =
                if (hasReleaseKeystore) {
                    signingConfigs.getByName("release")
                } else {
                    signingConfigs.getByName("debug")
                }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation("dev.rikka.shizuku:api:13.1.5")
    implementation("dev.rikka.shizuku:provider:13.1.5")
    implementation("androidx.core:core-splashscreen:1.0.1")
    // 81：应用内 BT 引擎（见 docs/计划/round-01/81-计划-Android磁力下载引擎.md）。
    // 工程只出 arm64-v8a，必须选 android-arm64 制品，否则 .so 不进包、首调抛 UnsatisfiedLinkError。
    implementation("org.libtorrent4j:libtorrent4j:2.1.0-35")
    implementation("org.libtorrent4j:libtorrent4j-android-arm64:2.1.0-35")
}
