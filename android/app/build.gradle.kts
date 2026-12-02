plugins { id("com.android.application") }
android {
    namespace = "org.photoport.sender"
    compileSdk = 37
    defaultConfig {
        applicationId = "org.photoport.sender"
        minSdk = 30
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
dependencies { implementation("com.google.zxing:core:3.5.3") }
