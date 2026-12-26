import java.util.Base64

plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.canvelis.canvelis"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    val releaseKeystore = System.getenv("ANDROID_KEYSTORE_PATH")
    signingConfigs {
        if (releaseKeystore != null) {
            create("release") {
                storeFile = file(releaseKeystore)
                storeType = "pkcs12"
                storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("ANDROID_KEY_ALIAS")
                keyPassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
            }
        }
    }

    defaultConfig {
        applicationId = "com.canvelis.canvelis"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (releaseKeystore != null) "release" else "debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("androidx.graphics:graphics-core:1.0.3")
    implementation("androidx.input:input-motionprediction:1.0.0")
}

val playEdition = providers.gradleProperty("dart-defines").orNull
    ?.split(",")?.any { String(Base64.getDecoder().decode(it)) == "GOOGLE_PLAY=true" } == true

if (playEdition) {
    val source = rootProject.projectDir.parentFile
    val play = layout.buildDirectory.dir("play")
    val preparePlayCore = tasks.register<Sync>("preparePlayCore") {
        from(source) {
            include("rust/Cargo.*", "rust/src/**", "rust/crates/**", "vendor/wgpu-hal/**")
            exclude("rust/src/blocking.rs")
        }
        from("src/play") { into("rust") }
        into(play)
    }
    project(":canvelis_core") {
        afterEvaluate {
            val manifest = play.get().dir("rust").asFile.relativeTo(projectDir)
            extensions.getByName("cargokit").withGroovyBuilder {
                setProperty("manifestDir", manifest.path)
            }
            tasks.matching { it.name.startsWith("cargokitCargoBuild") }.configureEach {
                dependsOn(preparePlayCore)
            }
        }
    }
}
