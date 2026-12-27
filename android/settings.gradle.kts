pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositories { google(); mavenCentral() }
}
rootProject.name = "Koro"
// The probe is the test app of phase 0: speech and alignment.
include(":app", ":probe")
