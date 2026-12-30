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
        versionCode = System.getenv("KORO_BUILD")?.toInt() ?: 1
        versionName = System.getenv("KORO_VERSION") ?: "0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk { abiFilters += "arm64-v8a" }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildTypes {
        release {
            // Distribution APKs are signed separately, on a machine without build plugins.
            if (System.getenv("KORO_UNSIGNED_APK") != "1") signingConfig = signingConfigs.getByName("debug")
        }
        // For the tests on a device. They uninstall their app at the end, which must not be the one with the books.
        debug { applicationIdSuffix = ".test" }
    }
    testOptions { unitTests.isReturnDefaultValues = true }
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
    implementation("androidx.media3:media3-exoplayer:1.11.2")
    implementation("androidx.media3:media3-session:1.11.2")
    implementation("androidx.media3:media3-muxer:1.11.2")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.9.0")
    androidTestImplementation(platform("androidx.compose:compose-bom:2026.12.00"))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
    androidTestImplementation("androidx.test:runner:1.7.0")
    debugImplementation("androidx.compose.ui:ui-test-manifest")
}
