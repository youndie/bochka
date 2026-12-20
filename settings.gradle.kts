// Lets Gradle fetch the JDK 25 toolchain itself. Without it the project only builds where somebody
// has already installed 25 by hand, and the failure on a fresh machine is a toolchain error that
// says nothing about what to install.
pluginManagement {
    repositories {
        // First, and filtered: an error from any repository in front of it (Central answers GitHub
        // runners 429) fails the plugin lookup as "was not found", with no status code, though the
        // plugin is right here. See sborka's docs/migration.md.
        // Written out by hand, and it has to be: `pluginManagement` is evaluated before any settings
        // plugin is applied — including the sborka one, which is fetched through it.
        maven("https://reposilite.kotlin.website/snapshots") {
            name = "wip-snapshots"
            content {
                // One group, and it is the only one there can be. The portfolio's move to
                // `io.github.youndie` is finished: nothing this build resolves is under
                // `ru.workinprogress` any more, and a filter naming a group the server is never asked
                // about reads as a dependency that is still there.
                includeGroupByRegex("io\\.github\\.youndie.*")
                // kaputt's plugin marker (M-323): a marker's group is the plugin id, and the fork kept
                // the original's, `dev.pott.kaputt`.
                includeGroup("dev.pott.kaputt")
            }
        }
        gradlePluginPortal()
        mavenCentral()
    }
}

plugins {
    id("org.gradle.toolchains.foojay-resolver-convention") version "1.0.0"
    // The repositories with their content filters, the shared `wip` catalog, and the check that this
    // repository's `.editorconfig` is the one the rest of them use.
    id("io.github.youndie.sborka.settings") version "0.5.0.142"
}

rootProject.name = "bochka"

// The order here is the dependency order, and it is the whole of decision Р8: every module depends
// only on modules above it. Gradle rejects a cycle by itself, so "dependencies go inward" is
// checked by the build rather than by review — which is the only reason it will still be true in
// six months.
include(":bochka-core")
include(":bochka-s3")
include(":bochka-http")
include(":bochka-app")
include(":bochka-embedded")
// A module of its own, so that `bochka-embedded` does not drag JUnit along for those who do not
// use it.
include(":bochka-junit")
include(":bochka-testcontainers")
include(":bochka-benchmark")
// Fuzz targets for the parsers that read unauthenticated bytes (M38). Separate because the fuzzer
// needs a heap the footprint gate does not allow anywhere else.
include(":bochka-fuzz")
