import java.util.Properties

plugins {
    id("com.android.application")
}

// Release signing, from (first found):
//  - env PLATNO_KEYSTORE, PLATNO_KEYSTORE_PASSWORD, PLATNO_KEY_ALIAS, PLATNO_KEY_PASSWORD
//    (publish-release.sh sets these from KeePassXC);
//  - Android/keystore.properties (not in git) with storeFile, storePassword, keyAlias, keyPassword.
// Without either, release builds are signed with the debug key.
// Obtainium can only update the app if every release is signed with the same key.
val keystoreProps = Properties().apply {
    val f = rootProject.file("keystore.properties")
    if (f.exists()) f.inputStream().use { load(it) }
    System.getenv("PLATNO_KEYSTORE")?.let {
        setProperty("storeFile", it)
        setProperty("storePassword", System.getenv("PLATNO_KEYSTORE_PASSWORD") ?: "")
        setProperty("keyAlias", System.getenv("PLATNO_KEY_ALIAS") ?: "")
        setProperty("keyPassword", System.getenv("PLATNO_KEY_PASSWORD") ?: getProperty("storePassword"))
    }
}

android {
    namespace = "si.hozana.platnocontrol"
    compileSdk = 35
    ndkVersion = "28.2.13676358"

    defaultConfig {
        applicationId = "si.hozana.platnocontrol"
        minSdk = 24
        targetSdk = 35
        versionCode = 3
        versionName = "1.2"
    }

    signingConfigs {
        if (keystoreProps.containsKey("storeFile")) {
            create("release") {
                storeFile = rootProject.file(keystoreProps.getProperty("storeFile"))
                storePassword = keystoreProps.getProperty("storePassword")
                keyAlias = keystoreProps.getProperty("keyAlias")
                keyPassword = keystoreProps.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
