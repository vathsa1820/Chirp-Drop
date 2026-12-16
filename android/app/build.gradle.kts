import java.util.Properties
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
}

fun resolveSigningParam(envName: String, propName: String): String? {
    val envVal = System.getenv(envName)?.trim()
    if (!envVal.isNullOrEmpty()) return envVal
    val propVal = keystoreProperties.getProperty(propName)?.trim()
    return if (propVal.isNullOrEmpty()) null else propVal
}

val releaseStoreFilePath = resolveSigningParam("CHIRPDROP_KEYSTORE_PATH", "storeFile")
val releaseStorePassword = resolveSigningParam("CHIRPDROP_KEYSTORE_PASSWORD", "storePassword")
val releaseKeyAlias = resolveSigningParam("CHIRPDROP_KEY_ALIAS", "keyAlias")
val releaseKeyPassword = resolveSigningParam("CHIRPDROP_KEY_PASSWORD", "keyPassword")
val resolvedReleaseStoreFile = releaseStoreFilePath?.let { path ->
    val direct = file(path)
    if (direct.isAbsolute) direct else rootProject.file(path)
}
val hasCompleteReleaseSigning =
    resolvedReleaseStoreFile != null &&
    resolvedReleaseStoreFile.exists() &&
    releaseStorePassword != null &&
    releaseKeyAlias != null &&
    releaseKeyPassword != null

android {
    namespace = "com.chirpdrop.app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.chirpdrop.app"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        externalNativeBuild {
            cmake {
                arguments += listOf("-DANDROID_STL=c++_static")
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("../../native/ggwave/CMakeLists.txt")
        }
    }

    signingConfigs {
        if (hasCompleteReleaseSigning) {
            create("release") {
                storeFile = resolvedReleaseStoreFile
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            isDebuggable = false
            isJniDebuggable = false
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            if (hasCompleteReleaseSigning) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
    }
}

val verifyReleaseSigning by tasks.registering {
    doLast {
        if (!hasCompleteReleaseSigning) {
            val missing = buildList {
                if (releaseStoreFilePath == null) {
                    add("CHIRPDROP_KEYSTORE_PATH / storeFile")
                } else if (resolvedReleaseStoreFile == null || !resolvedReleaseStoreFile.exists()) {
                    add("existing keystore file at '${releaseStoreFilePath}'")
                }
                if (releaseStorePassword == null) add("CHIRPDROP_KEYSTORE_PASSWORD / storePassword")
                if (releaseKeyAlias == null) add("CHIRPDROP_KEY_ALIAS / keyAlias")
                if (releaseKeyPassword == null) add("CHIRPDROP_KEY_PASSWORD / keyPassword")
            }
            throw GradleException(
                "Missing Android release signing configuration: ${missing.joinToString(", ")}. " +
                    "Set CHIRPDROP_KEYSTORE_PATH, CHIRPDROP_KEYSTORE_PASSWORD, CHIRPDROP_KEY_ALIAS, " +
                    "and CHIRPDROP_KEY_PASSWORD or create an untracked android/key.properties file " +
                    "(see android/key.properties.example)."
            )
        }
        val lowerPath = releaseStoreFilePath?.lowercase().orEmpty()
        val lowerAlias = releaseKeyAlias?.lowercase().orEmpty()
        if (lowerPath.contains("debug.keystore") || lowerAlias == "androiddebugkey") {
            throw GradleException(
                "Android release build rejected debug keystore ($releaseStoreFilePath / $releaseKeyAlias)."
            )
        }
        val disallowedMarker = listOf(
            "verification",
            "verify",
            "temp",
            "tmp",
            "placeholder",
            "change_me",
            "replace_with",
            "sample",
            "mock",
        ).firstOrNull { marker ->
            lowerPath.contains(marker) || lowerAlias.contains(marker)
        } ?: if (lowerAlias == "test") "test" else null
        if (disallowedMarker != null) {
            throw GradleException(
                "Android release build rejected temporary/placeholder keystore marker '$disallowedMarker' " +
                    "('$releaseStoreFilePath', alias '$releaseKeyAlias'). Supply a permanent production " +
                    "upload keystore."
            )
        }
    }
}

val verifyReleasePackaging by tasks.registering {
    doLast {
        val manifestFile = file("src/main/AndroidManifest.xml")
        if (!manifestFile.exists()) {
            throw GradleException("Missing AndroidManifest.xml at ${manifestFile.path}")
        }
        val manifestText = manifestFile.readText()
        if (!manifestText.contains("android.permission.RECORD_AUDIO")) {
            throw GradleException("AndroidManifest.xml must declare android.permission.RECORD_AUDIO.")
        }
        if (!manifestText.contains("""android:allowBackup="false"""")) {
            throw GradleException("AndroidManifest.xml release hardening requires android:allowBackup=\"false\".")
        }
        if (!manifestText.contains("""android:usesCleartextTraffic="false"""")) {
            throw GradleException("AndroidManifest.xml release hardening requires android:usesCleartextTraffic=\"false\".")
        }
        val proguardFile = file("proguard-rules.pro")
        if (!proguardFile.exists()) {
            throw GradleException("Missing ProGuard rules at ${proguardFile.path}")
        }
        val ggwaveCmake = file("../../native/ggwave/CMakeLists.txt")
        if (!ggwaveCmake.exists()) {
            throw GradleException("Missing native GGWave CMake configuration at ${ggwaveCmake.path}")
        }
        val releaseType = android.buildTypes.getByName("release")
        if (releaseType.isDebuggable || releaseType.isJniDebuggable) {
            throw GradleException("Release buildType must have isDebuggable=false and isJniDebuggable=false.")
        }
        if (!releaseType.isMinifyEnabled || !releaseType.isShrinkResources) {
            throw GradleException("Release buildType must enable R8 minification and resource shrinking.")
        }
    }
}

tasks.configureEach {
    if (name.contains("Release") &&
        (name.startsWith("package") ||
            name.startsWith("bundle") ||
            name.startsWith("assemble") ||
            name.startsWith("validateSigning"))) {
        dependsOn(verifyReleaseSigning)
        dependsOn(verifyReleasePackaging)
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
