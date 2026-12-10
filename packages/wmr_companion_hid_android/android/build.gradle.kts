group = "com.onyxlens.wmr_companion_hid_android"
version = "1.0-SNAPSHOT"

buildscript {
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:9.1.0")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

android {
    namespace = "com.onyxlens.wmr_companion_hid_android"

    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            java.srcDirs("src/main/kotlin")
        }
        getByName("test") {
            java.srcDirs("src/test/kotlin")
        }
    }

    defaultConfig {
        minSdk = 24
    }

    testOptions {
        unitTests {
            isIncludeAndroidResources = true
            all {
                it.useJUnitPlatform()

                it.outputs.upToDateWhen { false }

                it.testLogging {
                    events("passed", "skipped", "failed", "standardOut", "standardError")
                    showStandardStreams = true
                }
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5:2.4.0")
    testImplementation("org.mockito:mockito-core:5.0.0")
    // The plugin talks to Android's Bluetooth stack directly, so the tests run
    // it under Robolectric. Robolectric's runner is JUnit 4; the vintage engine
    // runs it on the JUnit Platform configured above.
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.17")
    testRuntimeOnly("org.junit.vintage:junit-vintage-engine:5.10.1")
}

// Robolectric downloads its android-all jar from Maven Central the first time a
// test class runs, outside Gradle's dependency cache and with no retry, so one
// failed fetch fails the whole class as `initializationError` (seen in CI on
// 2026-12-07 and 2026-12-10). Gradle resolves the jar here instead (cached,
// with retries) and Robolectric is pointed at the copy, so the tests never
// fetch anything themselves.
//
// The version must match what this Robolectric release asks for at the SDK the
// tests pin with @Config(sdk = [33]): Android 13, build 9030017, and the
// pre-instrumented revision (i7 in Robolectric 4.17). When Robolectric or the
// pinned SDK changes, update it; a mismatch fails with "Path is not a file".
// Keep in step with the other Robolectric package's build.gradle.kts.
val robolectricAndroidAll: Configuration by configurations.creating {
    isCanBeResolved = true
    isCanBeConsumed = false
}

dependencies {
    robolectricAndroidAll("org.robolectric:android-all-instrumented:13-robolectric-9030017-i7")
}

val robolectricJarsDir = layout.buildDirectory.dir("robolectric-jars")

val syncRobolectricJars by tasks.registering(Sync::class) {
    from(robolectricAndroidAll)
    into(robolectricJarsDir)
}

tasks.withType<Test>().configureEach {
    dependsOn(syncRobolectricJars)
    systemProperty("robolectric.dependency.dir", robolectricJarsDir.get().asFile.absolutePath)
}
