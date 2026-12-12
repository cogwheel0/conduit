# Keep the Play speech API in the local APK while the host has no speech port.
-keep,allowoptimization public class com.google.mlkit.genai.speechrecognition.SpeechRecognition { public *; }
-keep,allowoptimization public interface com.google.mlkit.genai.speechrecognition.SpeechRecognizer { public *; }
