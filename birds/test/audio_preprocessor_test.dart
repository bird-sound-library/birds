import 'dart:math' as math;
import 'dart:typed_data';

import 'package:birds/services/audio_preprocessor.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _buildWav({
  required List<int> samples,
  int sampleRate = 48000,
  int channels = 1,
  bool includeJunkChunk = false,
  int fmtChunkSize = 16,
}) {
  final dataLength = samples.length * 2;
  final junkTotal = includeJunkChunk ? 8 + 28 : 0;
  final fmtTotal = 8 + fmtChunkSize;
  final dataTotal = 8 + dataLength;
  final totalSize = 12 + junkTotal + fmtTotal + dataTotal;

  final bytes = Uint8List(totalSize);
  final view = ByteData.sublistView(bytes);

  void writeTag(int offset, String tag) {
    for (var i = 0; i < tag.length; i++) {
      bytes[offset + i] = tag.codeUnitAt(i);
    }
  }

  writeTag(0, 'RIFF');
  view.setUint32(4, totalSize - 8, Endian.little);
  writeTag(8, 'WAVE');

  var pos = 12;
  if (includeJunkChunk) {
    writeTag(pos, 'JUNK');
    view.setUint32(pos + 4, 28, Endian.little);
    pos += 8 + 28;
  }

  writeTag(pos, 'fmt ');
  view.setUint32(pos + 4, fmtChunkSize, Endian.little);
  final blockAlign = channels * 2;
  view.setUint16(pos + 8, 1, Endian.little); // PCM
  view.setUint16(pos + 10, channels, Endian.little);
  view.setUint32(pos + 12, sampleRate, Endian.little);
  view.setUint32(pos + 16, sampleRate * blockAlign, Endian.little);
  view.setUint16(pos + 20, blockAlign, Endian.little);
  view.setUint16(pos + 22, 16, Endian.little);
  pos += 8 + fmtChunkSize;

  writeTag(pos, 'data');
  view.setUint32(pos + 4, dataLength, Endian.little);
  pos += 8;

  for (var i = 0; i < samples.length; i++) {
    view.setInt16(pos + i * 2, samples[i].clamp(-32768, 32767), Endian.little);
  }

  return bytes;
}

List<double> _decodeNormalizedSamples(Uint8List wav) {
  final view = ByteData.sublistView(wav);
  final dataLength = view.getUint32(40, Endian.little);
  final count = dataLength ~/ 2;
  return List<double>.generate(
    count,
    (i) => view.getInt16(44 + i * 2, Endian.little) / 32768.0,
  );
}

List<int> _sineSamples({
  required double freqHz,
  required double amplitude,
  int sampleRate = 48000,
  double durationSec = 0.5,
}) {
  final count = (sampleRate * durationSec).round();
  return List<int>.generate(count, (i) {
    final v = amplitude * math.sin(2.0 * math.pi * freqHz * i / sampleRate);
    return (v * 32767.0).round();
  });
}

double _rms(List<double> samples) {
  final sumSq = samples.fold<double>(0.0, (acc, v) => acc + v * v);
  return math.sqrt(sumSq / samples.length);
}

double _rmsDb(List<double> samples) => 20.0 * math.log(_rms(samples)) / math.ln10;

double _peak(List<double> samples) =>
    samples.fold<double>(0.0, (acc, v) => math.max(acc, v.abs()));

void main() {
  group('AudioPreprocessor', () {
    test('boosts quiet bird-band signal without clipping', () {
      // Quiet 3 kHz tone at ~-34 dBFS RMS (amplitude 0.028).
      final input = _buildWav(
        samples: _sineSamples(freqHz: 3000, amplitude: 0.028),
      );
      final output = AudioPreprocessor.processWavBytes(input);
      final samples = _decodeNormalizedSamples(output);

      final inputDb = _rmsDb(_sineSamples(freqHz: 3000, amplitude: 0.028)
          .map((s) => s / 32768.0)
          .toList());
      final outputDb = _rmsDb(samples);

      expect(outputDb, greaterThan(inputDb + 10.0));
      expect(outputDb, closeTo(-16.0, 1.0));
      expect(_peak(samples), lessThanOrEqualTo(0.981));
    });

    test('suppresses low-frequency wind rumble relative to bird tone', () {
      const sampleRate = 48000;
      const count = 24000;
      // Only high-pass filter, unity gain, no EQ, to measure attenuation.
      const config = AudioProcessingConfig(
        lowPassCutoffHz: 0,
        birdBoostGainDb: 0,
        maxGainDb: 0,
        targetRmsDbfs: 0,
      );

      final low = _buildWav(
        samples: _sineSamples(
          freqHz: 60,
          amplitude: 0.5,
          sampleRate: sampleRate,
          durationSec: count / sampleRate,
        ),
      );
      final bird = _buildWav(
        samples: _sineSamples(
          freqHz: 3000,
          amplitude: 0.5,
          sampleRate: sampleRate,
          durationSec: count / sampleRate,
        ),
      );

      final lowOut = _decodeNormalizedSamples(
        AudioPreprocessor.processWavBytes(low, config: config),
      );
      final birdOut = _decodeNormalizedSamples(
        AudioPreprocessor.processWavBytes(bird, config: config),
      );

      // Ignore brief edge transients from filtering.
      final lowRmsDb = _rmsDb(lowOut.sublist(4000, 20000));
      final birdRmsDb = _rmsDb(birdOut.sublist(4000, 20000));

      expect(lowRmsDb, lessThan(birdRmsDb - 25.0));
    });

    test('applies gentle peaking boost around 3 kHz compared to 500 Hz', () {
      const config = AudioProcessingConfig(
        highPassCutoffHz: 0,
        lowPassCutoffHz: 0,
        birdBoostCenterHz: 3000,
        birdBoostQ: 0.6,
        birdBoostGainDb: 4.5,
        maxGainDb: 0,
        targetRmsDbfs: 0,
      );

      final mid = _buildWav(samples: _sineSamples(freqHz: 500, amplitude: 0.2));
      final bird =
          _buildWav(samples: _sineSamples(freqHz: 3000, amplitude: 0.2));

      final midOut = _decodeNormalizedSamples(
        AudioPreprocessor.processWavBytes(mid, config: config),
      );
      final birdOut = _decodeNormalizedSamples(
        AudioPreprocessor.processWavBytes(bird, config: config),
      );

      final diffDb = _rmsDb(birdOut.sublist(4000, 20000)) -
          _rmsDb(midOut.sublist(4000, 20000));

      expect(diffDb, greaterThan(3.0));
      expect(diffDb, lessThan(5.0));
    });

    test('attenuates ultrasonic hiss above 14 kHz', () {
      const config = AudioProcessingConfig(
        highPassCutoffHz: 0,
        lowPassCutoffHz: 14000,
        birdBoostGainDb: 0,
        maxGainDb: 0,
        targetRmsDbfs: 0,
      );

      final hiss =
          _buildWav(samples: _sineSamples(freqHz: 20000, amplitude: 0.4));
      final bird =
          _buildWav(samples: _sineSamples(freqHz: 3000, amplitude: 0.4));

      final hissOut = _decodeNormalizedSamples(
        AudioPreprocessor.processWavBytes(hiss, config: config),
      );
      final birdOut = _decodeNormalizedSamples(
        AudioPreprocessor.processWavBytes(bird, config: config),
      );

      final hissDb = _rmsDb(hissOut.sublist(4000, 20000));
      final birdDb = _rmsDb(birdOut.sublist(4000, 20000));

      expect(hissDb, lessThan(birdDb - 15.0));
    });

    test('removes DC offset and keeps silence silent', () {
      final silence = _buildWav(samples: List<int>.filled(4800, 0));
      final silenceOut = _decodeNormalizedSamples(
        AudioPreprocessor.processWavBytes(silence),
      );
      expect(_peak(silenceOut), equals(0.0));

      final dcSignal = _sineSamples(freqHz: 2500, amplitude: 0.05)
          .map((s) => s + 3000)
          .toList();
      final dcOut = _decodeNormalizedSamples(
        AudioPreprocessor.processWavBytes(_buildWav(samples: dcSignal)),
      );
      final mean = dcOut.reduce((a, b) => a + b) / dcOut.length;
      expect(mean.abs(), lessThan(0.005));
    });

    test('parses WAV files with JUNK and extended fmt chunks', () {
      final samples = _sineSamples(freqHz: 2800, amplitude: 0.03);
      final wavWithJunk = _buildWav(
        samples: samples,
        includeJunkChunk: true,
        fmtChunkSize: 18,
      );

      final output = AudioPreprocessor.processWavBytes(wavWithJunk);
      // Clean output uses a standard 44-byte header + identical PCM byte size.
      expect(output.length, equals(44 + samples.length * 2));
      expect(String.fromCharCodes(output.sublist(0, 4)), equals('RIFF'));
      expect(String.fromCharCodes(output.sublist(8, 12)), equals('WAVE'));
      expect(String.fromCharCodes(output.sublist(36, 40)), equals('data'));

      final outSamples = _decodeNormalizedSamples(output);
      expect(_rmsDb(outSamples), closeTo(-16.0, 1.0));
    });

    test('soft-limits loud transient spikes below ceiling', () {
      final samples = _sineSamples(freqHz: 3000, amplitude: 0.03);
      samples[12000] = 32767;
      samples[12001] = -32768;

      final output = AudioPreprocessor.processWavBytes(
        _buildWav(samples: samples),
      );
      final outSamples = _decodeNormalizedSamples(output);

      expect(_peak(outSamples), lessThanOrEqualTo(0.981));
      expect(outSamples.every((s) => s.isFinite), isTrue);
    });

    test('preserves stereo channel count and sample count', () {
      final mono = _sineSamples(freqHz: 3000, amplitude: 0.03, durationSec: 0.2);
      final interleaved = <int>[];
      for (final s in mono) {
        interleaved.add(s);
        interleaved.add(s ~/ 2);
      }

      final output = AudioPreprocessor.processWavBytes(
        _buildWav(samples: interleaved, channels: 2),
      );
      final view = ByteData.sublistView(output);
      expect(view.getUint16(22, Endian.little), equals(2));
      expect(output.length, equals(44 + interleaved.length * 2));
    });

    test('returns non-WAV bytes unchanged', () {
      final bogus = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
      final output = AudioPreprocessor.processWavBytes(bogus);
      expect(output, same(bogus));
    });
  });
}
