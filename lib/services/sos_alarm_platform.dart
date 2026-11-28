import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Puente con el servicio nativo de Android que mantiene la alarma del S.O.S.
/// sonando en primer plano (audio + vibración) aunque la app deje de estar
/// visible. En plataformas sin soporte devuelve `false` y SoundService usa el
/// reproductor Dart como respaldo.
class SosAlarmPlatform {
  const SosAlarmPlatform._();

  static const MethodChannel _channel = MethodChannel('safezone/sos_alarm');

  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<bool> start() => _invoke('start');

  static Future<bool> stop() => _invoke('stop');

  /// Vibración fuerte y constante para el aviso recibido por otro vecino.
  static Future<bool> pulseVibration() => _invoke('pulseVibration');

  static Future<bool> _invoke(String method) async {
    if (!isSupported) return false;
    try {
      return await _channel.invokeMethod<bool>(method) ?? false;
    } catch (error) {
      debugPrint('SosAlarmPlatform.$method no disponible: $error');
      return false;
    }
  }
}
