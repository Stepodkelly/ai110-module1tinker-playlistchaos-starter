import 'dart:async';
import 'dart:convert';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:permission_handler/permission_handler.dart';

/// Internal state representation of the emotion reported by the central
/// gateway. The wire protocol uses capitalised strings ("Happiness", ...),
/// which are mapped onto this enum for type-safe handling inside the app.
enum DogEmotion { happiness, sadness, fear, anger }

/// Base URL of the HappyScoopy backend. Override at build/run time, e.g.
///   flutter run --dart-define=BACKEND_URL=https://abc.trycloudflare.com
/// On a phone this must be a tunnel/public HTTPS URL — `localhost` only works
/// on an emulator (via 10.0.2.2) or the host machine itself.
const String kBackendBaseUrl = String.fromEnvironment(
  'BACKEND_URL',
  defaultValue: 'http://localhost:3000',
);

/// Identifies this node to the backend (used for per-device mood lookup).
const String kDeviceId = String.fromEnvironment(
  'DEVICE_ID',
  defaultValue: 'android-01',
);

/// Where camera frames are uploaded (multipart field `image`).
const String kImageEndpoint = '$kBackendBaseUrl/api/hardware/image';

/// Where the latest analysed mood for this device is polled.
const String kMoodEndpoint = '$kBackendBaseUrl/api/hardware/mood';

/// How often a fresh snapshot is captured and uploaded.
const Duration kCaptureInterval = Duration(seconds: 7);

/// How often the latest analysed mood is polled (analysis is asynchronous, so
/// this runs independently of the upload cadence).
const Duration kMoodPollInterval = Duration(seconds: 4);

Future<void> main() async {
  // The camera plugin touches platform channels before `runApp`, so the
  // binding must be initialised up front.
  WidgetsFlutterBinding.ensureInitialized();

  CameraDescription? frontCamera;
  try {
    final cameras = await availableCameras();
    // Prefer the front-facing sensor; fall back to whatever is available so
    // the node still boots on hardware without a front camera.
    frontCamera = cameras.firstWhere(
      (camera) => camera.lensDirection == CameraLensDirection.front,
      orElse: () => cameras.isNotEmpty ? cameras.first : throw StateError('no cameras'),
    );
  } catch (_) {
    frontCamera = null;
  }

  runApp(DogFaceApp(camera: frontCamera));
}

/// Root application widget. White, chrome-free shell so the dog face artboard
/// is the only thing on screen.
class DogFaceApp extends StatelessWidget {
  const DogFaceApp({super.key, required this.camera});

  final CameraDescription? camera;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Dog Face Node',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(scaffoldBackgroundColor: Colors.white),
      home: DogFaceController(camera: camera),
    );
  }
}

/// Stateful component that owns the camera, the audio player, the capture
/// timer, and the live bindings into the Rive state machine.
class DogFaceController extends StatefulWidget {
  const DogFaceController({super.key, required this.camera});

  final CameraDescription? camera;

  @override
  State<DogFaceController> createState() => _DogFaceControllerState();
}

class _DogFaceControllerState extends State<DogFaceController> {
  CameraController? _cameraController;
  Future<void>? _initializeControllerFuture;

  final AudioPlayer _audioPlayer = AudioPlayer();

  Timer? _captureTimer;
  Timer? _moodTimer;
  final http.Client _httpClient = http.Client();

  /// Guards against overlapping capture/upload cycles when the network is
  /// slower than the 7-second cadence.
  bool _isProcessing = false;

  /// Guards against overlapping mood polls.
  bool _isPolling = false;

  /// Identifies the last mood we reacted to (mood + capturedAt) so the same
  /// analysis result isn't played repeatedly on every poll.
  String? _lastMoodKey;

  /// True once the user has refused the camera permission. Drives a small
  /// "grant access" prompt over the dog face.
  bool _cameraDenied = false;

  @override
  void initState() {
    super.initState();
    _initializeCamera();

    // Recurring, self-isolating capture loop. Each tick fires the async
    // workflow without awaiting it; the workflow guards itself against
    // re-entrancy and swallows its own errors so the timer never dies.
    _captureTimer = Timer.periodic(kCaptureInterval, (_) {
      _captureAndUploadFrame();
    });

    // The backend analyses frames asynchronously, so poll for the latest mood
    // on its own cadence rather than expecting it in the upload response.
    _moodTimer = Timer.periodic(kMoodPollInterval, (_) {
      _pollLatestMood();
    });
  }

  Future<void> _initializeCamera() async {
    final camera = widget.camera;
    if (camera == null) {
      return;
    }

    // Request the runtime camera permission (Android 6+ requires this in
    // addition to the manifest declaration). Skip snapshots if it is refused.
    final status = await Permission.camera.request();
    if (!status.isGranted) {
      if (mounted) {
        setState(() => _cameraDenied = true);
      }
      return;
    }

    final controller = CameraController(
      camera,
      ResolutionPreset.medium,
      enableAudio: false,
    );
    _cameraController = controller;
    _initializeControllerFuture = controller.initialize();

    try {
      await _initializeControllerFuture;
    } catch (_) {
      // Initialisation can fail if the sensor is busy; leave the controller
      // flagged uninitialised so the capture loop simply skips it.
    }

    if (mounted) {
      setState(() => _cameraDenied = false);
    }
  }

  /// Re-attempts the permission request from the in-app prompt. If the user
  /// has permanently denied access, sends them to the system settings page.
  Future<void> _requestCameraAccess() async {
    final status = await Permission.camera.status;
    if (status.isPermanentlyDenied) {
      await openAppSettings();
      return;
    }
    await _initializeCamera();
  }

  /// Captures a frame and uploads it to the backend hardware bridge. The
  /// backend acknowledges with a 202 receipt and analyses the frame
  /// asynchronously — the resulting mood is fetched separately by
  /// [_pollLatestMood]. Safe to call repeatedly: it no-ops while a previous
  /// upload is in flight and never throws out of its own scope.
  Future<void> _captureAndUploadFrame() async {
    final controller = _cameraController;

    // Bail early if the camera is not ready or another cycle is running.
    if (_isProcessing ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }

    _isProcessing = true;
    try {
      // Make sure initialisation has fully settled before snapping.
      await _initializeControllerFuture;
      if (!controller.value.isInitialized || controller.value.isTakingPicture) {
        return;
      }

      final XFile snapshot = await controller.takePicture();

      final request = http.MultipartRequest('POST', Uri.parse(kImageEndpoint));
      // Field name MUST be `image` — matches multer.single("image") on the
      // backend hardware-bridge route.
      request.files.add(
        await http.MultipartFile.fromPath('image', snapshot.path),
      );
      request.fields['deviceId'] = kDeviceId;

      // Fire the upload; a 2xx (the backend returns 202) means accepted.
      final streamed = await _httpClient.send(request);
      debugPrint('[DOGNET] upload -> ${streamed.statusCode} to $kImageEndpoint');
    } catch (e, st) {
      // Any failure (camera, network) is non-fatal — wait for the next tick.
      debugPrint('[DOGNET] upload FAILED: $e');
      debugPrint('[DOGNET] $st');
    } finally {
      _isProcessing = false;
    }
  }

  /// Polls the backend for the latest analysed mood for this device and, when
  /// a *new* result arrives, drives the reaction. Expected payload:
  ///   {"status":"success","mood":"Fear","capturedAt":"..."}
  /// or {"status":"pending"} before the first analysis completes.
  Future<void> _pollLatestMood() async {
    if (_isPolling) {
      return;
    }
    _isPolling = true;
    try {
      final uri = Uri.parse(kMoodEndpoint).replace(
        queryParameters: {'deviceId': kDeviceId},
      );
      final response = await _httpClient.get(uri);
      debugPrint('[DOGNET] poll -> ${response.statusCode} ${response.body}');
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return;
      }

      final dynamic decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        return;
      }
      if (decoded['status'] != 'success') {
        return; // e.g. "pending" — no analysis yet.
      }

      final mood = decoded['mood'];
      if (mood is! String || mood.isEmpty) {
        return;
      }

      // Only react to a result we haven't already played. Key on mood +
      // capturedAt so a fresh analysis of the same emotion still re-triggers.
      final capturedAt = decoded['capturedAt']?.toString() ?? '';
      final moodKey = '$mood@$capturedAt';
      if (moodKey == _lastMoodKey) {
        return;
      }
      _lastMoodKey = moodKey;

      _updateDogBehavior(mood);
    } catch (e) {
      // Network/decode failures are non-fatal — try again next tick.
      debugPrint('[DOGNET] poll FAILED: $e');
    } finally {
      _isPolling = false;
    }
  }

  /// Maps the incoming mood string onto the enum and plays the matching
  /// reaction sound. (The animated face is a static image for now; this is
  /// where the Rive state-machine transitions will hook back in later.)
  Future<void> _updateDogBehavior(String mood) async {
    // Accept any casing — the backend reports lowercase emotion names
    // (happiness/sadness/fear/anger), the original spec used capitalised ones.
    final DogEmotion? emotion = switch (mood.trim().toLowerCase()) {
      'happiness' => DogEmotion.happiness,
      'sadness' => DogEmotion.sadness,
      'fear' => DogEmotion.fear,
      'anger' => DogEmotion.anger,
      _ => null,
    };

    if (emotion == null) {
      return;
    }

    final String assetPath = switch (emotion) {
      // Mirror the user's joy.
      DogEmotion.happiness => 'assets/audio/happiness.wav',
      // Empathise: mirror sadness to validate the feeling before lifting it.
      DogEmotion.sadness => 'assets/audio/sadness.wav',
      // Calm, protective concerned response to anxiety/fear.
      DogEmotion.fear => 'assets/audio/fear.mp3',
      // Calming, stable concerned response to de-escalate anger.
      DogEmotion.anger => 'assets/audio/anger.mp3',
    };

    try {
      await _audioPlayer.setAsset(assetPath);
      // Fire-and-forget: awaiting `play()` would block until the clip ends.
      unawaited(_audioPlayer.play());
    } catch (_) {
      // A missing/locked asset should not break the reaction cycle.
    }
  }

  @override
  void dispose() {
    // Explicit, ordered teardown to avoid leaking native resources on the
    // Android node device.
    _captureTimer?.cancel();
    _captureTimer = null;

    _moodTimer?.cancel();
    _moodTimer = null;

    _cameraController?.dispose();
    _cameraController = null;

    _audioPlayer.dispose();
    _httpClient.close();

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 400,
              height: 400,
              // Static dog face for now — swap back to a Rive animation later.
              child: Image.asset(
                'assets/images/dog_face.png',
                fit: BoxFit.contain,
                // Graceful fallback while the real image is being added.
                errorBuilder: (context, error, stackTrace) {
                  return const ColoredBox(
                    color: Color(0xFFF2F2F2),
                    child: Center(
                      child: Icon(Icons.pets, size: 96, color: Colors.black26),
                    ),
                  );
                },
              ),
            ),
            if (_cameraDenied) ...[
              const SizedBox(height: 24),
              const Text(
                'Camera access is needed to read the room.',
                style: TextStyle(color: Colors.black54),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: _requestCameraAccess,
                child: const Text('Grant camera access'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
