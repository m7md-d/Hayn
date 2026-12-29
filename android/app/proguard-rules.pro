# Room creates this generated WorkManager database through reflection at startup.
-keep class androidx.work.impl.WorkDatabase_Impl {
    public <init>();
}

# LiteRT's native code finds its exception by name to report a failure, and
# aborts the app when R8 has removed it (Hayn VID-55).
-keep class com.google.ai.edge.litert.LiteRtException {
    public <init>(int, java.lang.String);
}
