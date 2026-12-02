import 'package:MBG_Inspektionen/fragments/camera/cameraModel.dart';
import 'package:MBG_Inspektionen/fragments/loadingscreen/loadingView.dart';
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'dart:math';
import 'dart:async';
import '../../../widgets/error.dart';

double cameraPreviewRotationAngle({
  required CameraDescription camera,
  required Orientation orientation,
  required int? androidSdkInt,
}) {
  if (kIsWeb ||
      defaultTargetPlatform != TargetPlatform.android ||
      androidSdkInt == null ||
      androidSdkInt < 29) return 0;
  // Before Android 10 Flutter's SurfaceTexture backend already applies rotation.
  // CameraX 0.6.13 supplies the texture in sensor coordinates. CameraPreview
  // handles device rotation, but still needs this sensor correction. Front
  // cameras rotate in the opposite direction when the device is landscape.
  final reverse = camera.lensDirection == CameraLensDirection.front &&
      orientation == Orientation.landscape;
  return camera.sensorOrientation * pi / 180 * (reverse ? -1 : 1);
}

double cameraPreviewScaleX(CameraDescription camera) {
  // AVFoundation already mirrors the live front preview natively.
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) return 1;
  return camera.lensDirection == CameraLensDirection.front ? -1 : 1;
}

/// Hauptkomponente für die Kameravorschau mit optionalen Steuerelementen
class CameraPreviewOnly extends StatefulWidget {
  final List<Widget> children;

  const CameraPreviewOnly({this.children = const [], Key? key})
      : super(key: key);

  @override
  State<CameraPreviewOnly> createState() => _CameraPreviewOnlyState();
}

class _CameraPreviewOnlyState extends State<CameraPreviewOnly>
    with WidgetsBindingObserver {
  CameraModel? _model;
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
    if (state == AppLifecycleState.resumed) {
      if (mounted) setState(() {});
    } else {
      final model = _model;
      if (model == null) return;
      // Die Berechtigungsabfrage macht die App nur inaktiv. Ein Freigeben
      // würde den Start abbrechen, der gerade auf die Antwort wartet.
      if (state == AppLifecycleState.inactive && model.isStarting) return;
      unawaited(model.disposeCamera());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.bottomRight,
      widthFactor: 1,
      heightFactor: 1,
      child: Material(
        color: Colors.black,
        child: SafeArea(
          child: Consumer<CameraModel>(
            builder: (context, model, _) {
              _model = model;
              if (_lifecycleState != AppLifecycleState.resumed ||
                  model.isProcessing) {
                return const Center(child: LoadingView());
              }
              return FutureBuilder(
                future: model.start(),
                builder: (context, AsyncSnapshot<CameraController> snapshot) {
                  return switch ((snapshot.connectionState, snapshot.data)) {
                    (ConnectionState.done, CameraController cc) =>
                      _buildCameraPreview(cc, model, context),
                    (ConnectionState.done, null) => Center(
                        child: ErrorText("Keine Kamera verfügbar"),
                      ),
                    (ConnectionState.waiting, _) =>
                      const Center(child: LoadingView()),
                    (ConnectionState.active, _) =>
                      const Center(child: LoadingView()),
                    (ConnectionState.none, _) => Center(
                        child: ErrorText("Keine Kamera verfügbar"),
                      ),
                  };
                },
              );
            },
          ),
        ),
      ),
    );
  }

  /// Baut die Kameravorschau mit allen notwendigen Elementen
  Widget _buildCameraPreview(
      CameraController controller, CameraModel model, BuildContext context) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    return ValueListenableBuilder<CameraValue>(
      valueListenable: controller,
      builder: (context, value, _) => AspectRatio(
        aspectRatio: isLandscape ? value.aspectRatio : 1 / value.aspectRatio,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Kamera mit Interaktionshandler
            CameraInteractionHandler(
              model: model,
              controller: controller,
            ),

            // Zusätzliche Steuerelemente (falls vorhanden)
            if (widget.children.isNotEmpty)
              Positioned(
                top: 16,
                bottom: 56, // Platz für den Kamerawechsel-Hinweis lassen.
                right: 16,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.topRight,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: widget.children,
                  ),
                ),
              ),

            // Kamera-Wechsel-Hinweis
            Positioned(
              bottom: 16,
              right: 16,
              child: _buildCameraSwitchIndicator(),
            ),

            // Ladeindikator (wenn die Kamera verarbeitet)
            if (model.isProcessing)
              const Center(
                child: CircularProgressIndicator(
                  color: Colors.white,
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Hinweis zum Kamerawechsel
  Widget _buildCameraSwitchIndicator() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(16),
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.flip_camera_ios, color: Colors.white, size: 16),
          SizedBox(width: 4),
          Text(
            'Doppeltipp',
            style: TextStyle(
              color: Colors.white,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }
}

/// Komponente für Kamera-Interaktionen (Zoom, Fokus, Kamerawechsel)
class CameraInteractionHandler extends StatefulWidget {
  final CameraModel model;
  final CameraController controller;

  const CameraInteractionHandler({
    Key? key,
    required this.model,
    required this.controller,
  }) : super(key: key);

  @override
  State<CameraInteractionHandler> createState() =>
      _CameraInteractionHandlerState();
}

class _CameraInteractionHandlerState extends State<CameraInteractionHandler>
    with SingleTickerProviderStateMixin {
  double _startZoom = 1.0;
  Offset? _focusPoint;
  late AnimationController _focusAnimationController;
  StreamSubscription<dynamic>? _volumeButtonSubscription;
  static const EventChannel _volumeButtonChannel =
      EventChannel('volume_button_events');

  @override
  void initState() {
    super.initState();
    _initVolumeButtonHandler();

    // Animation für das Fokusquadrat
    _focusAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );
  }

  @override
  void dispose() {
    _volumeButtonSubscription?.cancel();
    _focusAnimationController.dispose();
    super.dispose();
  }

  /// Initialisiert den Event-Listener für die Lautstärketasten
  void _initVolumeButtonHandler() {
    _volumeButtonSubscription =
        _volumeButtonChannel.receiveBroadcastStream().listen((event) {
      if (event == "volume_up") {
        _adjustZoom(0.1); // Zoom erhöhen
      } else if (event == "volume_down") {
        _adjustZoom(-0.1); // Zoom verringern
      }
    }, onError: (error) {
      debugPrint("Fehler beim Empfang von Lautstärketasten-Events: $error");
    });
  }

  /// Passt den Zoom basierend auf dem angegebenen Schritt an
  void _adjustZoom(double zoomStep) async {
    double newZoom = (widget.model.zoom + zoomStep).clamp(
        widget.model.zoomM.zoomRange.$1, widget.model.zoomM.zoomRange.$2);
    await widget.model.setZoom(newZoom);
  }

  /// Zeigt kurz den Fokuspunkt an und blendet ihn dann aus
  void _showFocusPoint(Offset point) {
    setState(() {
      _focusPoint = point;
    });

    _focusAnimationController.forward(from: 0.0);
    Future.delayed(const Duration(milliseconds: 800)).then((_) {
      if (mounted) {
        _focusAnimationController.reverse().then((_) {
          if (mounted) {
            setState(() => _focusPoint = null);
          }
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      // Zoom-Gesten
      onScaleStart: (details) {
        _startZoom = widget.model.zoom;
      },
      onScaleUpdate: (details) {
        double newZoom = (_startZoom * details.scale).clamp(
            widget.model.zoomM.zoomRange.$1, widget.model.zoomM.zoomRange.$2);
        unawaited(widget.model.setZoom(newZoom));
      },

      // Fokus-Gesten
      onTapDown: (details) {
        _showFocusPoint(details.localPosition);

        final RenderBox? box = context.findRenderObject() as RenderBox?;
        if (box == null || box.size.isEmpty) return;

        final Offset normalizedFocusPoint = Offset(
          details.localPosition.dx / box.size.width,
          details.localPosition.dy / box.size.height,
        );
        unawaited(widget.model.focus(normalizedFocusPoint));
      },

      // Kamerawechsel per Doppeltipp
      onDoubleTap: () async {
        HapticFeedback.mediumImpact(); // Haptisches Feedback beim Kamerawechsel
        await widget.model.nextCamera();
      },

      // Kameravorschau und UI-Elemente
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Kameravorschau mit korrekter Ausrichtung
          _buildCameraPreview(),

          // Fokusquadrat (wenn ein Fokuspunkt gesetzt wurde)
          if (_focusPoint != null) _buildFocusPoint(),
        ],
      ),
    );
  }

  /// Baut die Kameravorschau mit korrekter Ausrichtung
  Widget _buildCameraPreview() {
    final orientation = MediaQuery.of(context).orientation;
    final rotationAngle = cameraPreviewRotationAngle(
      camera: widget.controller.description,
      orientation: orientation,
      androidSdkInt: widget.model.androidSdkInt,
    );
    final scaleX = cameraPreviewScaleX(widget.controller.description);

    return Container(
      color: Colors.black,
      child: ClipRect(
        child: Transform.scale(
          scaleX: scaleX,
          alignment: Alignment.center,
          // RotatedBox swaps layout dimensions as well as pixels. A paint
          // transform alone stretches/crops the landscape sensor texture.
          child: RotatedBox(
            quarterTurns: (rotationAngle / (pi / 2)).round(),
            child: CameraPreview(widget.controller),
          ),
        ),
      ),
    );
  }

  /// Baut das animierte Fokusquadrat
  Widget _buildFocusPoint() {
    return Positioned(
      left: _focusPoint!.dx - 25, // Zentrieren des Quadrats um den Fokuspunkt
      top: _focusPoint!.dy - 25,
      child: AnimatedBuilder(
        animation: _focusAnimationController,
        builder: (context, child) {
          final double size = 50 - (_focusAnimationController.value * 10);
          return Opacity(
            opacity: 1.0 - _focusAnimationController.value * 0.5,
            child: Container(
              width: size,
              height: size,
              decoration: BoxDecoration(
                border: Border.all(
                  color: Colors.white,
                  width: 2,
                ),
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          );
        },
      ),
    );
  }
}
