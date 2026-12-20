plugins {
    id("org.jetbrains.kotlin.jvm")
    id("io.github.youndie.sborka.jvm")
    id("io.github.youndie.sborka.lint")
    id("io.github.youndie.sborka.publish")
    // kaputt in place of pitest (M-323). Both name their task `mutationTest`, so a module takes one.
    alias(libs.plugins.kaputt)
}

// Published because `:bochka-embedded` names it: a POM whose dependencies were never
// pushed resolves to nothing, and from the publishing side that looks exactly like a
// good publication. Only `:bochka-embedded` is a supported surface with a checked ABI.

dependencies {
    // The protocol layer names object keys, and a key is a storage type (Р3). It knows nothing
    // about sockets: everything here has to be testable on a recorded byte stream, because the
    // chunked upload path (§1.1) is otherwise only reachable through the network.
    api(project(":bochka-core"))

    testImplementation(kotlin("test"))
}

// What `mutationTest` checks by default: the lines this branch changed against main, uncommitted work
// included — the question a task asks of its own tests (docs/mutation.md). `-Pmutation.changedLines=false`
// takes every mutant of the files touched; `-Pmutation.since=<ref>` moves the base.
mutation {
    since.set("origin/main")
    changedLinesOnly.set(true)
}
