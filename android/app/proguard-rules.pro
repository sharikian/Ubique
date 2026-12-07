
-keep class dev.sharik.ubique.models.** { *; }

-keep class dev.sharik.ubique.service.models.** { *; }

# The standard Adivery SDK references these optional Mintegral mediation classes.
-dontwarn com.mbridge.msdk.nativex.view.MBMediaView
-dontwarn com.mbridge.msdk.video.bt.module.orglistener.g
