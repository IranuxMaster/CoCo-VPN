pluginManagement {
    repositories {
        // The plugin portal redirects Maven Central artifacts to Central, which rate-limits shared CI
        // addresses (HTTP 429). Google's mirror of Central comes first; see ../../settings.gradle.kts.
        maven("https://maven-central.storage-download.googleapis.com/maven2/")
        gradlePluginPortal()
    }
}

rootProject.name = "plugins"
