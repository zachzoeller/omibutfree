/// Cleans up text from on-device speech models before it is stored.
///
/// The default streaming model (sherpa-onnx zipformer-en-20M) only emits
/// uppercase letters with no punctuation. Text that is all caps becomes
/// sentence case with "I" kept capitalized; text that already has lowercase
/// letters (Whisper, Deepgram) only gets its whitespace normalized.
String tidyTranscriptText(String raw) {
  // Models with punctuation can start a segment with the previous
  // sentence's full stop (". And this is…").
  final text = raw.trim().replaceAll(RegExp(r'\s+'), ' ').replaceFirst(RegExp(r'^[.,;:!?]+\s*'), '');
  if (text.isEmpty || RegExp(r'[a-z]').hasMatch(text)) return text;

  final lower = text.toLowerCase().replaceAllMapped(RegExp(r"\bi\b"), (_) => 'I');
  return lower[0].toUpperCase() + lower.substring(1);
}

/// Seconds of 16 kHz mono audio represented by [samples].
double samplesToSeconds(int samples, int sampleRate) => samples / sampleRate;
