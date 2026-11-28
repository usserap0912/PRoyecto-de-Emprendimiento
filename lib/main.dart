import 'package:flutter/material.dart';
import 'package:timeago/timeago.dart' as timeago;
import 'package:safezone/app.dart';
import 'package:safezone/services/notification_service.dart';
import 'package:safezone/services/power_saver_service.dart';
import 'package:safezone/services/push_service.dart';
import 'package:safezone/services/sos_service.dart';
import 'package:safezone/services/sound_service.dart';
import 'package:safezone/services/supabase_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Inicializar locale de timeago para español
  timeago.setLocaleMessages('es', timeago.EsMessages());

  // Inicializar Modo Ahorro (configura sonidos según preferencias guardadas)
  PowerSaverService().initialize();

  // Permiso de notificaciones y canales (necesario para que los avisos
  // aparezcan aunque la app esté cerrada). No depende de Firebase.
  await NotificationService().initialize();

  // La alarma del S.O.S. se controla desde el estado global, no desde una
  // pantalla concreta, para que siga sonando al navegar o salir de la app.
  SoundService().bindToSosSession(SosService().state);

  // Handler de FCM para avisos recibidos sin la app en primer plano.
  PushService.registerBackgroundHandler();

  // Intentar inicializar Supabase (opcional, la app funciona offline)
  try {
    await SupabaseService.initialize();
  } catch (e) {
    debugPrint('Supabase no disponible - modo offline');
  }

  // Firebase Cloud Messaging: avisos con la app cerrada. Si no está
  // configurado, la app sigue funcionando con el realtime normal.
  await PushService().initialize();

  runApp(const SafeZoneApp());
}
