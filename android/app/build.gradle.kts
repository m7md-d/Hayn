plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val playDelivery = providers.gradleProperty("haynPlayDelivery").orNull == "true"
// Set by release.yml, whose runner has no lasting key of its own. Local release
// builds leave it unset and sign with this machine's debug key.
val releaseKeystore = providers.environmentVariable("HAYN_KEYSTORE").orNull
val upscaleQa = providers.gradleProperty("haynUpscaleQa").orNull == "true"

android {
    namespace = "app.naqaa.hayn"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    // Qualcomm's dispatcher and FastRPC need real files in nativeLibraryDir.
    packaging { jniLibs { useLegacyPackaging = true } }

    if (playDelivery) {
        dynamicFeatures += setOf(":fallin_npu")
        bundle {
            deviceTargetingConfig = rootProject.file("upscale-device-targeting.xml")
            deviceGroup {
                enableSplit = true
                defaultGroup = "other"
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "app.naqaa.hayn"
        if (upscaleQa) applicationIdSuffix = ".upscaleqa"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        ndk {
            // Phones only: arm64-v8a. 32-bit ARM would need nightly Rust for
            // DarkLib's AV1 decoder (rav1d) and 32-bit-only devices are
            // effectively extinct (Play has required 64-bit since 2019); x86_64
            // served only PC emulators and a few Chromebooks, so it was dropped
            // (user decision 2026-09-30). See native/darklib/docs/SUPPORT.md.
            // The Flutter Gradle plugin has already filled this set with every
            // ABI it supports; adding to it packaged all of them (BUILD-03).
            abiFilters.clear()
            abiFilters.add("arm64-v8a")
        }
    }

    if (releaseKeystore != null) {
        signingConfigs.create("release") {
            val password = providers.environmentVariable("HAYN_KEYSTORE_PASSWORD").get()
            storeFile = file(releaseKeystore)
            storePassword = password
            keyAlias = "hayn"
            keyPassword = password
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (releaseKeystore != null) "release" else "debug")
        }
    }
}

// A direct APK, including flutter run --release, has the working NPU target.
if (!playDelivery) apply(from = rootProject.file("fallin-npu-runtime.gradle"))

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Read EXIF orientation so the hardware AVIF encoder bakes upright pixels
    // (BitmapFactory ignores orientation). androidx works on all minSdk levels.
    implementation("androidx.exifinterface:exifinterface:1.3.7")
    // Video compression with the hardware encoders (VideoCompressor, docs/27
    // §5). This also lifts the ExoPlayer that video_player_android ships
    // (1.9.2) to the same version, so nothing is there twice. 1.11.0 fixed
    // saturated PQ colours turning black in SDR (VID-58).
    implementation("androidx.media3:media3-transformer:1.11.2")
    implementation("androidx.media3:media3-effect:1.11.2")
    // On-device music removal (TIGER-DnR, docs/29): LiteRT CompiledModel API
    // with automatic NPU -> GPU -> XNNPACK CPU fallback.
    implementation("com.google.ai.edge.litert:litert:2.3.2")
    implementation("com.google.ai.edge.litert:litert-gpu:2.3.2")
}
