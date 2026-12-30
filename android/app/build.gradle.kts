import java.util.Properties
import org.gradle.api.artifacts.component.ModuleComponentIdentifier
import org.gradle.api.artifacts.result.ResolvedComponentResult
import org.gradle.api.artifacts.result.ResolvedDependencyResult

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

val brand = Properties().apply {
    providers.fileContents(rootProject.layout.projectDirectory.file("brand.properties")).asText.get().reader().use(::load)
}

fun brand(key: String): String = brand.getProperty(key) ?: error("$key is missing in brand.properties")

android {
    namespace = "photos.app"
    compileSdk { version = release(37) }

    defaultConfig {
        applicationId = brand("APP_ID")
        minSdk = 29
        targetSdk = 37
        versionCode = 1
        versionName = "0.1.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        resValue("string", "app_name", brand("APP_DISPLAY_NAME"))
        buildConfigField("String", "SOURCE_URL", "\"${brand("APP_SOURCE_URL")}\"")
    }

    buildFeatures {
        compose = true
        buildConfig = true
        resValues = true
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
        }
    }

    androidResources { localeFilters += listOf("en", "de") }

    // The language can be changed in the settings at any time, so both always come along.
    bundle { language { enableSplit = false } }

    lint {
        warningsAsErrors = true
        checkDependencies = true
        // New library releases must not break an unchanged build.
        disable += listOf("GradleDependency", "NewerVersionAvailable", "AndroidGradlePluginVersion")
    }
}

kotlin {
    jvmToolchain(21)
    compilerOptions { allWarningsAsErrors = true }
}

dependencies {
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.foundation)
    implementation(libs.compose.material3)
    implementation(libs.activity.compose)
    implementation(libs.core.ktx)
    implementation(libs.lifecycle.compose)
    implementation(libs.lifecycle.viewmodel)
    implementation(libs.exifinterface)
    implementation(libs.media3.exoplayer)
    implementation(libs.media3.ui)

    testImplementation(libs.junit)

    androidTestImplementation(platform(libs.compose.bom))
    androidTestImplementation(libs.compose.test.junit4)
    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation(libs.androidx.runner)
    androidTestImplementation(libs.androidx.espresso)
    androidTestImplementation(libs.uiautomator)
    debugImplementation(libs.compose.test.manifest)
}

/** Fails when a library is shipped that the list in "About" does not name yet. */
val checkLicenses = tasks.register("checkLicenses") {
    val list = layout.projectDirectory.file("src/main/res/raw/licenses.txt")
    val groups = configurations.named("releaseRuntimeClasspath").flatMap { it.incoming.resolutionResult.rootComponent }.map { root ->
        val seen = mutableSetOf<ResolvedComponentResult>()
        fun visit(component: ResolvedComponentResult) {
            if (seen.add(component)) component.dependencies.filterIsInstance<ResolvedDependencyResult>().forEach { visit(it.selected) }
        }
        visit(root)
        seen.mapNotNull { (it.id as? ModuleComponentIdentifier)?.group }.toSortedSet().toList()
    }
    inputs.file(list)
    inputs.property("groups", groups)
    doLast {
        val named = list.asFile.readText()
        val missing = groups.get().filter { it !in named && !(it.startsWith("androidx.") && "androidx" in named) }
        check(missing.isEmpty()) { "Check the license and add to licenses.txt: $missing" }
    }
}
tasks.named("check") { dependsOn(checkLicenses) }
