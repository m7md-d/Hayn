# Room creates this generated WorkManager database through reflection at startup.
-keep class androidx.work.impl.WorkDatabase_Impl {
    public <init>();
}
