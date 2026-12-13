# The reader's JavaScript bridge is called by name from reader.js.
-keepclassmembers class app.bindery.ui.reader.ReaderBridge {
    @android.webkit.JavascriptInterface <methods>;
}
-dontwarn org.jspecify.annotations.**
