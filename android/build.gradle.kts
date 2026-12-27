plugins {
    // It compiles Kotlin too.
    id("com.android.application") version "9.5.3" apply false
    // The version of Kotlin in the plugin above.
    id("org.jetbrains.kotlin.plugin.compose") version "2.2.10" apply false
}
