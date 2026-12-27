plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "koro"
    compileSdk {
        version = release(37) { minorApiLevel = 1 }
    }
    defaultConfig {
        applicationId = "io.github.ghotriw.koro"
        minSdk = 33
        targetSdk = 36
        versionCode = 1
        versionName = "0"
        ndk { abiFilters += "arm64-v8a" }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildTypes { release { signingConfig = signingConfigs.getByName("debug") } }
    lint { checkReleaseBuilds = false }
    // scripts/build-android.sh writes both.
    sourceSets.getByName("main") {
        kotlin.srcDir("../generated/kotlin")
        jniLibs.srcDir("../generated/jniLibs")
    }
}

dependencies {
    implementation("net.java.dev.jna:jna:5.17.0@aar")
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.13.1")
}
