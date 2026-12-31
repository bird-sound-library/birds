import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/sound.dart';
import '../models/bird.dart';
import '../config/api_config.dart';
import 'audio_preprocessor.dart';
import 'recording_file_bytes_stub.dart'
    if (dart.library.io) 'recording_file_bytes_io.dart';

class BirdApi {
  static const String baseUrl = ApiConfig.baseUrl;

  Future<List<Bird>> getBirds() async {
    final response = await http
        .get(Uri.parse('$baseUrl/birds'))
        .timeout(const Duration(seconds: 60));

    if (response.statusCode != 200) {
      throw Exception('Failed to load birds: HTTP ${response.statusCode}');
    }

    final List<dynamic> jsonList =
        jsonDecode(response.body) as List<dynamic>;

    return jsonList
        .map((json) => Bird.fromJson(json as Map<String, dynamic>))
        .toList();
  }

  Future<Bird> getBird(int birdId) async {
    final response = await http
        .get(Uri.parse('$baseUrl/birds/$birdId'))
        .timeout(const Duration(seconds: 60));

    if (response.statusCode == 404) {
      throw Exception('Bird not found');
    }

    if (response.statusCode != 200) {
      throw Exception('Failed to load bird: HTTP ${response.statusCode}');
    }

    return Bird.fromJson(
      jsonDecode(response.body) as Map<String, dynamic>,
    );
  }

  Future<List<Sound>> getBirdSounds(int birdId) async {
    final response = await http
        .get(Uri.parse('$baseUrl/birds/$birdId/sounds'))
        .timeout(const Duration(seconds: 60));

    if (response.statusCode != 200) {
      throw Exception(
        'Failed to load sounds: HTTP ${response.statusCode}',
      );
    }

    final List<dynamic> jsonList = jsonDecode(response.body);

    return jsonList
        .map((json) => Sound.fromJson(json as Map<String, dynamic>))
        .toList();
  }

  String _extractFilename(String path) {
    final normalized = path.replaceAll('\\', '/');
    final lastSlash = normalized.lastIndexOf('/');
    final name = lastSlash >= 0 ? normalized.substring(lastSlash + 1) : normalized;
    return name.isNotEmpty ? name : 'bird_recording.wav';
  }

  Future<Map<String, dynamic>> uploadRecording(
    String filePath, {
    String? location,
  }) async {
    final uri = Uri.parse('$baseUrl/recordings');
    final request = http.MultipartRequest('POST', uri);

    if (kIsWeb) {
      // In Chrome, the recorder returns a Blob URL.
      final audioResponse = await http
          .get(Uri.parse(filePath))
          .timeout(const Duration(seconds: 60));

      if (audioResponse.statusCode != 200) {
        throw Exception('Could not read recorded audio');
      }

      final processedBytes = await AudioPreprocessor.processAsync(
        audioResponse.bodyBytes,
      );

      request.files.add(
        http.MultipartFile.fromBytes(
          'file',
          processedBytes,
          filename: 'bird_recording.wav',
        ),
      );
    } else if (filePath.toLowerCase().endsWith('.wav')) {
      final rawBytes = await readLocalFileBytes(filePath);
      final processedBytes = await AudioPreprocessor.processAsync(rawBytes);

      request.files.add(
        http.MultipartFile.fromBytes(
          'file',
          processedBytes,
          filename: _extractFilename(filePath),
        ),
      );
    } else {
      request.files.add(
        await http.MultipartFile.fromPath('file', filePath),
      );
    }

    if (location != null && location.isNotEmpty) {
      request.fields['location'] = location;
    }

    final streamedResponse = await request
        .send()
        .timeout(const Duration(seconds: 60));

    final response = await http.Response.fromStream(streamedResponse);

    if (response.statusCode == 413) {
      throw Exception('Recording is too long. Maximum duration is 15 seconds.');
    }

    if (response.statusCode != 201) {
      String details = response.body;
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map && decoded['detail'] != null) {
          details = decoded['detail'].toString();
        }
      } catch (_) {
        // Keep the original response body.
      }
      throw Exception('Upload failed (${response.statusCode}): $details');
    }

    return jsonDecode(response.body) as Map<String, dynamic>;
  }
}
