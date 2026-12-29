plugins {
    id("com.android.application")
}

android {
    namespace = "koro.probe"
    compileSdk = 37
    defaultConfig {
        applicationId = "io.github.ghotriw.koro.probe"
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
    implementation("androidx.media3:media3-exoplayer:1.11.2")
    implementation("androidx.media3:media3-muxer:1.11.2")
}
