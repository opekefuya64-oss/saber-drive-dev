group = "com.adilhanney.saber.digest"
version = "0.1.0"

plugins {
    id("com.android.library")
}

android {
    namespace = "com.adilhanney.saber.digest"
    compileSdk = 37
    defaultConfig {
        minSdk = 26
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
