plugins {
    id("com.android.dynamic-feature")
}

android {
    namespace = "app.naqaa.hayn.fallin_npu"
    compileSdk = project(":app").extensions.getByType<com.android.build.api.dsl.ApplicationExtension>().compileSdk

    defaultConfig {
        minSdk = 24
    }
}

apply(from = rootProject.file("fallin-npu-runtime.gradle"))

dependencies {
    implementation(project(":app"))
}
