import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;

/// Configuration for automatic field-recording enhancement before upload.
///
/// The defaults are tuned for BirdNET-style acoustic recognition:
/// - Remove DC offset and low-frequency wind/traffic rumble (< 200 Hz) while
///   preserving lower-pitched species such as owls, doves, cuckoos, and crows.
/// - Attenuate ultrasonic hiss above 14 kHz on high-sample-rate recordings.
/// - Apply a gentle, broad peaking boost centered on the main bird song band
///   (~1.5–6 kHz) without aggressively altering spectrogram timbre.
/// - Normalize overall loudness toward a target RMS with a maximum gain cap so
///   pure background noise is not over-amplified, and use a soft limiter to
///   prevent harsh clipping from sudden transients.
class AudioProcessingConfig {
  final double highPassCutoffHz;
  final double lowPassCutoffHz;
  final double birdBoostCenterHz;
  final double birdBoostQ;
  final double birdBoostGainDb;
  final double targetRmsDbfs;
  final double maxGainDb;
  final double silenceThresholdDbfs;
  final double limiterThreshold;
  final double limiterCeiling;

  const AudioProcessingConfig({
    this.highPassCutoffHz = 200.0,
    this.lowPassCutoffHz = 14000.0,
    this.birdBoostCenterHz = 3000.0,
    this.birdBoostQ = 0.6,
    this.birdBoostGainDb = 4.5,
    this.targetRmsDbfs = -16.0,
    this.maxGainDb = 20.0,
    this.silenceThresholdDbfs = -65.0,
    this.limiterThreshold = 0.75,
    this.limiterCeiling = 0.98,
  });
}

/// Pure-Dart offline preprocessor for 16-bit PCM WAV recordings.
///
/// Works identically across Android, iOS, Windows, macOS, Linux, and Web
/// with no native dependencies. Unsupported or malformed inputs are returned
/// unchanged so uploads never fail due to preprocessing.
class AudioPreprocessor {
  AudioPreprocessor._();

  static const int _pcmFormatTag = 1;
  static const int _extensibleFormatTag = 0xFFFE;
  static const double _butterworthQ = math.sqrt1_2;

  /// First 16 bytes of the KSDATAFORMAT_SUBTYPE_PCM GUID (little-endian).
  static const List<int> _pcmSubFormatGuid = [
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
  ];

  /// Enhances [wavBytes] off the UI thread on native platforms.
  static Future<Uint8List> processAsync(
    Uint8List wavBytes, {
    AudioProcessingConfig config = const AudioProcessingConfig(),
  }) {
    return compute(
      _processInIsolate,
      _ProcessRequest(wavBytes, config),
    );
  }

  static Uint8List _processInIsolate(_ProcessRequest request) {
    return processWavBytes(request.bytes, config: request.config);
  }

  /// Synchronously enhances 16-bit PCM WAV bytes.
  ///
  /// Returns a clean 44-byte-header 16-bit PCM WAV with the same sample rate
  /// and channel count, or the original [wavBytes] if the input is not a
  /// supported WAV file.
  static Uint8List processWavBytes(
    Uint8List wavBytes, {
    AudioProcessingConfig config = const AudioProcessingConfig(),
  }) {
    final parsed = _parseWav(wavBytes);
    if (parsed == null || parsed.frameCount == 0) {
      return wavBytes;
    }

    final sampleRate = parsed.sampleRate;
    final channels = parsed.channels;
    final frameCount = parsed.frameCount;
    final pcmData = ByteData.sublistView(
      wavBytes,
      parsed.dataOffset,
      parsed.dataOffset + parsed.dataLength,
    );

    // Decode interleaved 16-bit PCM into per-channel float buffers [-1, 1].
    final channelBuffers = List<Float64List>.generate(
      channels,
      (_) => Float64List(frameCount),
    );

    for (var frame = 0; frame < frameCount; frame++) {
      final base = frame * channels * 2;
      for (var ch = 0; ch < channels; ch++) {
        channelBuffers[ch][frame] =
            pcmData.getInt16(base + ch * 2, Endian.little) / 32768.0;
      }
    }

    // Prepare filter coefficients once for all channels.
    final hpCoeffs = (config.highPassCutoffHz > 0 &&
            sampleRate > config.highPassCutoffHz * 2.2)
        ? _BiquadCoeffs.highPass(
            config.highPassCutoffHz,
            sampleRate.toDouble(),
            _butterworthQ,
          )
        : null;

    final lpCoeffs = (config.lowPassCutoffHz > 0 &&
            sampleRate > config.lowPassCutoffHz * 2.2)
        ? _BiquadCoeffs.lowPass(
            config.lowPassCutoffHz,
            sampleRate.toDouble(),
            _butterworthQ,
          )
        : null;

    // Because each filter runs forward + backward (zero-phase), the effective
    // EQ gain in dB doubles. Pass half of the desired total boost per pass.
    final eqCoeffs = (config.birdBoostGainDb != 0 &&
            config.birdBoostCenterHz > 0 &&
            config.birdBoostCenterHz < sampleRate * 0.45)
        ? _BiquadCoeffs.peaking(
            config.birdBoostCenterHz,
            sampleRate.toDouble(),
            config.birdBoostQ,
            config.birdBoostGainDb * 0.5,
          )
        : null;

    var sumSquares = 0.0;
    final totalSamples = frameCount * channels;

    for (var ch = 0; ch < channels; ch++) {
      final samples = channelBuffers[ch];

      // 1. Remove DC offset.
      var sum = 0.0;
      for (var i = 0; i < frameCount; i++) {
        sum += samples[i];
      }
      final mean = sum / frameCount;
      for (var i = 0; i < frameCount; i++) {
        samples[i] -= mean;
      }

      // 2. Zero-phase high-pass filter (removes wind rumble & low-end hum).
      if (hpCoeffs != null) {
        _applyZeroPhase(samples, hpCoeffs);
      }

      // 3. Zero-phase low-pass filter (removes ultrasonic mic hiss).
      if (lpCoeffs != null) {
        _applyZeroPhase(samples, lpCoeffs);
      }

      // 4. Gentle zero-phase peaking EQ boost on primary bird frequencies.
      if (eqCoeffs != null) {
        _applyZeroPhase(samples, eqCoeffs);
      }

      for (var i = 0; i < frameCount; i++) {
        final v = samples[i];
        sumSquares += v * v;
      }
    }

    // 5. Compute shared RMS-based loudness gain with silence protection.
    final rms = math.sqrt(sumSquares / totalSamples);
    final silenceThreshold = _dbToLinear(config.silenceThresholdDbfs);
    final double gain;

    if (!rms.isFinite || rms < silenceThreshold) {
      gain = 1.0;
    } else {
      final targetRms = _dbToLinear(config.targetRmsDbfs);
      final maxGain = _dbToLinear(config.maxGainDb);
      gain = math.min(targetRms / rms, maxGain);
    }

    // 6. Apply gain, soft-knee limiter, and encode clean 16-bit PCM WAV.
    final outputDataLength = frameCount * channels * 2;
    final output = Uint8List(44 + outputDataLength);
    final outView = ByteData.sublistView(output);
    _writeWavHeader(
      outView,
      sampleRate: sampleRate,
      channels: channels,
      dataLength: outputDataLength,
    );

    final threshold = config.limiterThreshold.clamp(0.1, 0.99);
    final ceiling = config.limiterCeiling.clamp(threshold + 0.01, 1.0);
    final span = ceiling - threshold;

    var byteOffset = 44;
    for (var frame = 0; frame < frameCount; frame++) {
      for (var ch = 0; ch < channels; ch++) {
        var sample = channelBuffers[ch][frame] * gain;
        if (!sample.isFinite) {
          sample = 0.0;
        } else {
          final absSample = sample.abs();
          if (absSample > threshold) {
            final limited =
                threshold + span * _tanh((absSample - threshold) / span);
            sample = sample.isNegative ? -limited : limited;
          }
        }

        final intSample = (sample * 32767.0).round().clamp(-32768, 32767);
        outView.setInt16(byteOffset, intSample, Endian.little);
        byteOffset += 2;
      }
    }

    return output;
  }

  static void _applyZeroPhase(Float64List samples, _BiquadCoeffs coeffs) {
    _applyBiquadInPlace(samples, coeffs);
    _reverseInPlace(samples);
    _applyBiquadInPlace(samples, coeffs);
    _reverseInPlace(samples);
  }

  static void _applyBiquadInPlace(Float64List samples, _BiquadCoeffs c) {
    var x1 = 0.0;
    var x2 = 0.0;
    var y1 = 0.0;
    var y2 = 0.0;

    for (var i = 0; i < samples.length; i++) {
      final x0 = samples[i];
      final y0 =
          c.b0 * x0 + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2;
      samples[i] = y0;
      x2 = x1;
      x1 = x0;
      y2 = y1;
      y1 = y0;
    }
  }

  static void _reverseInPlace(Float64List samples) {
    var left = 0;
    var right = samples.length - 1;
    while (left < right) {
      final tmp = samples[left];
      samples[left] = samples[right];
      samples[right] = tmp;
      left++;
      right--;
    }
  }

  static double _dbToLinear(double db) {
    return math.pow(10.0, db / 20.0).toDouble();
  }

  static double _tanh(double x) {
    if (x > 20.0) return 1.0;
    if (x < -20.0) return -1.0;
    final e2x = math.exp(2.0 * x);
    return (e2x - 1.0) / (e2x + 1.0);
  }

  static _ParsedWav? _parseWav(Uint8List bytes) {
    if (bytes.length < 12) return null;
    if (!_matchesAscii(bytes, 0, 'RIFF') || !_matchesAscii(bytes, 8, 'WAVE')) {
      return null;
    }

    final view = ByteData.sublistView(bytes);
    int? channels;
    int? sampleRate;
    int? bitsPerSample;
    int? dataOffset;
    int? dataLength;

    var pos = 12;
    while (pos + 8 <= bytes.length) {
      final chunkSize = view.getUint32(pos + 4, Endian.little);
      final bodyStart = pos + 8;
      final remaining = bytes.length - bodyStart;
      if (remaining < 0) break;

      final availableSize = chunkSize > remaining ? remaining : chunkSize;

      if (_matchesAscii(bytes, pos, 'fmt ') && availableSize >= 16) {
        final audioFormat = view.getUint16(bodyStart, Endian.little);
        final isPcm = audioFormat == _pcmFormatTag ||
            (audioFormat == _extensibleFormatTag &&
                availableSize >= 40 &&
                _matchesBytes(bytes, bodyStart + 24, _pcmSubFormatGuid));
        if (!isPcm) return null;

        channels = view.getUint16(bodyStart + 2, Endian.little);
        sampleRate = view.getUint32(bodyStart + 4, Endian.little);
        bitsPerSample = view.getUint16(bodyStart + 14, Endian.little);
      } else if (_matchesAscii(bytes, pos, 'data')) {
        dataOffset = bodyStart;
        dataLength = availableSize;
      }

      // RIFF chunks are padded to an even byte boundary.
      final nextPos = bodyStart + chunkSize + (chunkSize & 1);
      if (nextPos <= pos) break;
      pos = nextPos;
    }

    if (channels == null ||
        sampleRate == null ||
        bitsPerSample == null ||
        dataOffset == null ||
        dataLength == null) {
      return null;
    }

    if (channels < 1 || sampleRate < 1 || bitsPerSample != 16) {
      return null;
    }

    final frameSize = channels * 2;
    final alignedLength = (dataLength ~/ frameSize) * frameSize;
    if (alignedLength <= 0) return null;

    return _ParsedWav(
      sampleRate: sampleRate,
      channels: channels,
      dataOffset: dataOffset,
      dataLength: alignedLength,
      frameCount: alignedLength ~/ frameSize,
    );
  }

  static void _writeWavHeader(
    ByteData view, {
    required int sampleRate,
    required int channels,
    required int dataLength,
  }) {
    const bitsPerSample = 16;
    final blockAlign = channels * (bitsPerSample ~/ 8);
    final byteRate = sampleRate * blockAlign;

    // 'RIFF'
    view.setUint8(0, 0x52);
    view.setUint8(1, 0x49);
    view.setUint8(2, 0x46);
    view.setUint8(3, 0x46);
    view.setUint32(4, 36 + dataLength, Endian.little);
    // 'WAVE'
    view.setUint8(8, 0x57);
    view.setUint8(9, 0x41);
    view.setUint8(10, 0x56);
    view.setUint8(11, 0x45);
    // 'fmt '
    view.setUint8(12, 0x66);
    view.setUint8(13, 0x6D);
    view.setUint8(14, 0x74);
    view.setUint8(15, 0x20);
    view.setUint32(16, 16, Endian.little); // PCM fmt chunk size
    view.setUint16(20, _pcmFormatTag, Endian.little);
    view.setUint16(22, channels, Endian.little);
    view.setUint32(24, sampleRate, Endian.little);
    view.setUint32(28, byteRate, Endian.little);
    view.setUint16(32, blockAlign, Endian.little);
    view.setUint16(34, bitsPerSample, Endian.little);
    // 'data'
    view.setUint8(36, 0x64);
    view.setUint8(37, 0x61);
    view.setUint8(38, 0x74);
    view.setUint8(39, 0x61);
    view.setUint32(40, dataLength, Endian.little);
  }

  static bool _matchesAscii(Uint8List bytes, int offset, String tag) {
    if (offset + tag.length > bytes.length) return false;
    for (var i = 0; i < tag.length; i++) {
      if (bytes[offset + i] != tag.codeUnitAt(i)) return false;
    }
    return true;
  }

  static bool _matchesBytes(
    Uint8List bytes,
    int offset,
    List<int> pattern,
  ) {
    if (offset + pattern.length > bytes.length) return false;
    for (var i = 0; i < pattern.length; i++) {
      if (bytes[offset + i] != pattern[i]) return false;
    }
    return true;
  }
}

class _ProcessRequest {
  final Uint8List bytes;
  final AudioProcessingConfig config;

  const _ProcessRequest(this.bytes, this.config);
}

class _ParsedWav {
  final int sampleRate;
  final int channels;
  final int dataOffset;
  final int dataLength;
  final int frameCount;

  const _ParsedWav({
    required this.sampleRate,
    required this.channels,
    required this.dataOffset,
    required this.dataLength,
    required this.frameCount,
  });
}

class _BiquadCoeffs {
  final double b0;
  final double b1;
  final double b2;
  final double a1;
  final double a2;

  const _BiquadCoeffs({
    required this.b0,
    required this.b1,
    required this.b2,
    required this.a1,
    required this.a2,
  });

  factory _BiquadCoeffs.highPass(
    double cutoffHz,
    double sampleRate,
    double q,
  ) {
    final w0 = 2.0 * math.pi * cutoffHz / sampleRate;
    final cosW0 = math.cos(w0);
    final sinW0 = math.sin(w0);
    final alpha = sinW0 / (2.0 * q);
    final a0 = 1.0 + alpha;

    return _BiquadCoeffs(
      b0: ((1.0 + cosW0) * 0.5) / a0,
      b1: -(1.0 + cosW0) / a0,
      b2: ((1.0 + cosW0) * 0.5) / a0,
      a1: (-2.0 * cosW0) / a0,
      a2: (1.0 - alpha) / a0,
    );
  }

  factory _BiquadCoeffs.lowPass(
    double cutoffHz,
    double sampleRate,
    double q,
  ) {
    final w0 = 2.0 * math.pi * cutoffHz / sampleRate;
    final cosW0 = math.cos(w0);
    final sinW0 = math.sin(w0);
    final alpha = sinW0 / (2.0 * q);
    final a0 = 1.0 + alpha;

    return _BiquadCoeffs(
      b0: ((1.0 - cosW0) * 0.5) / a0,
      b1: (1.0 - cosW0) / a0,
      b2: ((1.0 - cosW0) * 0.5) / a0,
      a1: (-2.0 * cosW0) / a0,
      a2: (1.0 - alpha) / a0,
    );
  }

  factory _BiquadCoeffs.peaking(
    double centerHz,
    double sampleRate,
    double q,
    double gainDb,
  ) {
    final a = math.pow(10.0, gainDb / 40.0).toDouble();
    final w0 = 2.0 * math.pi * centerHz / sampleRate;
    final cosW0 = math.cos(w0);
    final sinW0 = math.sin(w0);
    final alpha = sinW0 / (2.0 * q);
    final a0 = 1.0 + alpha / a;

    return _BiquadCoeffs(
      b0: (1.0 + alpha * a) / a0,
      b1: (-2.0 * cosW0) / a0,
      b2: (1.0 - alpha * a) / a0,
      a1: (-2.0 * cosW0) / a0,
      a2: (1.0 - alpha / a) / a0,
    );
  }
}
