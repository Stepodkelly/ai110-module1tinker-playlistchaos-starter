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

/// The POST endpoint on the central server gateway that performs the
/// emotion inference and returns a mood payload.
const String kMoodEndpoint =
    'https://your-central-backend.butterbase.ai/api/v1/process-mood';

/// How often a fresh snapshot is captured and uploaded.
const Duration kCaptureInterval = Duration(seconds: 7);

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
  final http.Client _httpClient = http.Client();

  /// Guards against overlapping capture/upload cycles when the network is
  /// slower than the 7-second cadence.
  bool _isProcessing = false;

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
      _captureAndSendMood();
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

  /// Full capture → upload → parse → actuate cycle. Designed to be safe to
  /// call repeatedly on a timer: it no-ops while a previous cycle is in flight
  /// and never throws out of its own scope.
  Future<void> _captureAndSendMood() async {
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

      final request = http.MultipartRequest('POST', Uri.parse(kMoodEndpoint));
      request.files.add(
        await http.MultipartFile.fromPath('file', snapshot.path),
      );

      final streamedResponse = await _httpClient.send(request);
      final response = await http.Response.fromStream(streamedResponse);

      if (response.statusCode != 200) {
        return;
      }

      final dynamic decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        return;
      }
      if (decoded['status'] != 'success') {
        return;
      }

      final mood = decoded['mood'];
      if (mood is String && mood.isNotEmpty) {
        _updateDogBehavior(mood);
      }
    } catch (_) {
      // Any failure (camera, network, decode) is non-fatal — we simply wait
      // for the next tick and try again.
    } finally {
      _isProcessing = false;
    }
  }

  /// Maps the incoming mood string onto the enum and plays the matching
  /// reaction sound. (The animated face is a static image for now; this is
  /// where the Rive state-machine transitions will hook back in later.)
  Future<void> _updateDogBehavior(String mood) async {
    final DogEmotion? emotion = switch (mood) {
      'Happiness' => DogEmotion.happiness,
      'Sadness' => DogEmotion.sadness,
      'Fear' => DogEmotion.fear,
      'Anger' => DogEmotion.anger,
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
