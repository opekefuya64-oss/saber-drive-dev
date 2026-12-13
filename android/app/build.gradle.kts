import com.android.build.gradle.internal.api.ApkVariantOutputImpl
import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The offline worker harness must never share an Android sandbox with Saber.
val workerProbe = providers.gradleProperty("target").orNull
    ?.replace('\\', '/')?.endsWith("scripts/phase6_android_worker_probe.dart") == true
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}
val driveDevStoreFile = providers.environmentVariable("SABER_DRIVE_KEYSTORE").orNull
    ?: keystoreProperties.getProperty("storeFile")
val driveDevStorePassword = providers.environmentVariable("SABER_DRIVE_STORE_PASSWORD").orNull
    ?: keystoreProperties.getProperty("storePassword")

android {
    namespace = "com.adilhanney.saber"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // https://flutter.dev/to/review-gradle-config
        applicationId = "com.adilhanney.saber.drivedev"
        if (workerProbe) applicationIdSuffix = ".workerprobe"
        manifestPlaceholders["saberDriveLabel"] = if (workerProbe) "Saber Worker Probe" else "Saber Drive Dev"
        // If you change this minSdk, also update patches/pre/remove_proprietary_dependencies.sh.
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            keyAlias = keystoreProperties.getProperty("keyAlias", "saber-drive-dev")
            keyPassword = keystoreProperties.getProperty("keyPassword") ?: driveDevStorePassword
            storeFile = driveDevStoreFile?.let { file(it) }
            storePassword = driveDevStorePassword
        }
    }
    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
        }
        debug {
            signingConfig = signingConfigs.getByName("release")
        }
    }

    packaging {
        jniLibs.pickFirsts.add("lib/*/libc++_shared.so")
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

dependencies {
    implementation("org.jetbrains.kotlin:kotlin-stdlib-jdk7:2.2.10")
    implementation("com.google.android.material:material:1.14.0")
}

val abiCodes = mapOf("armeabi-v7a" to 1, "arm64-v8a" to 2, "x86_64" to 3)
android.applicationVariants.configureEach {
    val variant = this
    variant.outputs.forEach { output ->
        val abiVersionCode = abiCodes[output.filters.find { it.filterType == "ABI" }?.identifier]
        if (abiVersionCode != null) {
            (output as ApkVariantOutputImpl).versionCodeOverride = variant.versionCode * 10 + abiVersionCode
        }
    }
}
