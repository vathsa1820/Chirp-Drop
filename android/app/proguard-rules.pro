# Keep ChirpDrop native bridge classes and Flutter Android entry points
-keep class com.chirpdrop.app.** { *; }
-keepclassmembers class com.chirpdrop.app.** { *; }

# Keep Flutter embedding & Kotlin metadata cleanly under R8 full mode
-keepattributes SourceFile,LineNumberTable
-dontwarn java.lang.invoke.StringConcatFactory
