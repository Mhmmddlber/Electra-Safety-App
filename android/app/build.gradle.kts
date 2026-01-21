plugins {
    id("com.android.application")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.example.safety_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        // Java 8 desteğini (desugaring) aktif ediyoruz
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_1_8
        targetCompatibility = JavaVersion.VERSION_1_8
    }

    kotlinOptions {
        jvmTarget = "1.8"
    }

    defaultConfig {
        applicationId = "com.example.safety_app"

        // Bildirim paketi için minSdk en az 21 olmalı
        minSdk = flutter.minSdkVersion

        // targetSdk için doğru Flutter referansı
        targetSdk = flutter.targetSdkVersion

        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // Çoklu kütüphane desteğini açıyoruz
        multiDexEnabled = true
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Java 8 özelliklerini eski Android sürümlerine çeviren kütüphane
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.0.3")
}
