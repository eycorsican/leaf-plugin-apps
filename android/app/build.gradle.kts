plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// The ABIs build-native.sh built libleaf.so and libleafgo.so for.
val abis = (project.findProperty("abis") as String? ?: "arm64-v8a").split(",")

android {
    namespace = "dev.leaf.pluginlab"
    compileSdk = 36
    ndkVersion = "27.1.12297006"

    defaultConfig {
        applicationId = "dev.leaf.pluginlab"
        minSdk = 24
        targetSdk = 36
        versionCode = 1
        versionName = "0.1"
        ndk { abiFilters += abis }
        externalNativeBuild { cmake { arguments += listOf("-DANDROID_STL=none", "-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON") } }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    buildTypes {
        debug { isJniDebuggable = false }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    packaging {
        // libleaf.so is already stripped by build-native.sh; the Go bundle
        // must keep what it has.
        jniLibs.keepDebugSymbols += "**/libleafgo.so"
    }
}

kotlin {
    jvmToolchain(17)
}
