import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:safezone/config/map_config.dart';
import 'package:safezone/config/risk_map_camera_config.dart';
import 'package:safezone/models/report.dart';
import 'package:safezone/models/territorial_zone.dart';
import 'package:safezone/models/sos_alert.dart';
import 'package:safezone/theme/app_theme.dart';
import 'package:safezone/services/supabase_service.dart';
import 'package:safezone/services/location_service.dart';
import 'package:safezone/services/permission_service.dart';
import 'package:safezone/services/report_service.dart';
import 'package:safezone/services/sound_service.dart';
import 'package:safezone/services/sos_service.dart';
import 'package:safezone/services/sos_realtime_service.dart';
import 'package:safezone/services/territory_service.dart';
import 'package:timeago/timeago.dart' as timeago;

class RiskMapScreen extends StatefulWidget {
  final String userCode;

  const RiskMapScreen({super.key, required this.userCode});

  @override
  State<RiskMapScreen> createState() => _RiskMapScreenState();
}

class _RiskMapScreenState extends State<RiskMapScreen>
    with TickerProviderStateMixin {
  final SupabaseService _supabase = SupabaseService();
  final LocationService _locationService = LocationService();
  final PermissionService _permissionService = PermissionService();
  final TerritoryService _territoryService = TerritoryService();
  final SosService _sosService = SosService();
  final SosRealtimeService _sosRealtimeService = SosRealtimeService();
  final MapController _mapController = MapController();
  List<TerritorialZone> _verifiedTerritorialZones = const [];
  MapBounds? _territoryBounds;
  bool _isTerritoryLoading = true;
  Object? _territoryLoadError;
  bool _isMapReady = false;
  bool _didFitTerritory = false;

  // Leyenda de categorías: se puede arrastrar y cambiar de tamaño.
  Offset _legendOffset = const Offset(12, 96);
  bool _legendExpanded = true;
  double _legendScale = 1.0;
  // Reportes en tiempo real vía stream de Supabase
  List<Map<String, dynamic>> _reports = [];
  StreamSubscription<List<Map<String, dynamic>>>? _reportsSubscription;
  StreamSubscription<Report>? _createdReportSubscription;
  bool _isLoading = true;
  bool _streamError = false;
  bool _hasLoadedReports = false;
  Set<String> _blinkingReportIds = {};
  Timer? _reportBlinkTimer;
  Timer? _reportPollTimer;

  // Ubicación del usuario
  double? _userLat;
  double? _userLng;
  bool _isLocatingUser = false;
  int? _currentZone; // Zona actual detectada
  StreamSubscription<Position>? _positionSubscription;

  // Check-in de zona segura
  bool _isCheckingIn = false;

  // Parpadeo del punto de ubicación durante S.O.S.
  late final AnimationController _sosBlinkController;
  late final Animation<double> _sosBlinkOpacity;

  // Pulso permanente del punto de ubicación (anillo expandiéndose,
  // estilo Google Maps)
  late final AnimationController _userPulseController;
  late final Animation<double> _userPulseScale;
  late final Animation<double> _userPulseOpacity;

  // Parpadeo de reportes nuevos (propios o de otros vecinos).
  late final AnimationController _reportBlinkController;
  late final Animation<double> _reportBlinkValue;

  // Colores discretos para las seis referencias territoriales con geometría.
  static final List<Color> _zoneColors = [
    const Color(0xFF1565C0), // Z1 - Azul intenso
    const Color(0xFF1E88E5), // Z2 - Azul
    const Color(0xFF42A5F5), // Z3 - Azul claro
    const Color(0xFF26A69A), // Z4 - Teal
    const Color(0xFF66BB6A), // Z5 - Verde
    const Color(0xFF9CCC65), // Z6 - Verde lima
  ];

  // ================================================================
  // INICIALIZACIÓN
  // ================================================================
  @override
  void initState() {
    super.initState();
    timeago.setLocaleMessages('es', timeago.EsMessages());

    // Animación de parpadeo cuando hay una alerta S.O.S. activa.
    // Solo corre mientras el S.O.S. esté activo (ver _onSosStateChanged).
    _sosBlinkController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    _sosBlinkOpacity = Tween<double>(begin: 0.25, end: 1.0).animate(
      CurvedAnimation(parent: _sosBlinkController, curve: Curves.easeInOut),
    );

    // Pulso permanente: el anillo se expande y se desvanece en loop.
    _userPulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2000),
    )..repeat();
    _userPulseScale = Tween<double>(begin: 1.0, end: 2.2).animate(
      CurvedAnimation(parent: _userPulseController, curve: Curves.easeOut),
    );
    _userPulseOpacity = Tween<double>(begin: 0.45, end: 0.0).animate(
      CurvedAnimation(parent: _userPulseController, curve: Curves.easeOut),
    );

    _reportBlinkController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 520),
    );
    _reportBlinkValue = CurvedAnimation(
      parent: _reportBlinkController,
      curve: Curves.easeInOut,
    );

    // Arrancar/detener el parpadeo según el estado del S.O.S.
    _sosService.state.addListener(_onSosStateChanged);
    _sosService.localCoordinates.addListener(_onLocalSosLocationChanged);
    _sosRealtimeService.activeAlerts.addListener(_onRemoteSosChanged);
    _onSosStateChanged();

    _loadTerritorialZones();
    _initReportsStream();
    _createdReportSubscription = ReportService().createdReports.listen(
      _onCreatedReport,
    );
  }

  Future<void> _loadTerritorialZones() async {
    try {
      final zones = await _territoryService.loadVerifiedZones();
      final bounds = RiskMapCameraConfig.initialBounds(
        zones: zones,
        verifiedHealthCenters: LocationService.healthCenters,
      );
      if (!mounted) return;
      setState(() {
        _verifiedTerritorialZones = zones;
        _territoryBounds = bounds;
        _isTerritoryLoading = false;
      });
      // Encuadrar apenas existan datos (o el mapa) disponibles.
      _fitTerritoryCamera();
    } catch (error, stackTrace) {
      debugPrint('Error cargando GeoJSON territorial: $error\n$stackTrace');
      if (!mounted) return;
      setState(() {
        _territoryLoadError = error;
        _isTerritoryLoading = false;
      });
    }
  }

  TerritorialZone? _territorialZoneForNumber(int zoneNumber) {
    for (final zone in _verifiedTerritorialZones) {
      if (zone.zoneNumber == zoneNumber) return zone;
    }
    return null;
  }

  /// Encuadra la cámara hacia los bounds territoriales cuando ya existan
  /// datos y el mapa esté listo. Mientras no, no hace nada.
  void _fitTerritoryCamera() {
    final bounds = _territoryBounds;
    if (!_isMapReady || bounds == null) return;
    // El encuadre inicial se aplica una sola vez: si el territorio se recarga
    // no debe mover la cámara mientras el vecino navega con el dedo.
    if (_didFitTerritory) return;
    _didFitTerritory = true;
    _mapController.fitCamera(
      CameraFit.bounds(
        bounds: LatLngBounds.fromPoints([
          LatLng(bounds.south, bounds.west),
          LatLng(bounds.north, bounds.east),
        ]),
        padding: RiskMapCameraConfig.initialPadding,
      ),
    );
  }

  void _onMapReady() {
    _isMapReady = true;
    // El encuadre se aplica después del primer layout del mapa.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _fitTerritoryCamera();
    });
  }

  /// Centro inicial de la pantalla: el centro de los bounds territoriales
  /// si ya cargaron; si no, el centro heredado de Collique.
  LatLng _initialCenter() {
    final bounds = _territoryBounds;
    if (bounds != null) {
      return LatLng(
        (bounds.south + bounds.north) / 2,
        (bounds.west + bounds.east) / 2,
      );
    }
    return MapConfig.colliqueCenter;
  }

  /// Inicia o detiene la animación de parpadeo según el estado del S.O.S.
  void _onSosStateChanged() {
    final active =
        _sosService.isActive ||
        _sosRealtimeService.activeAlerts.value.isNotEmpty;
    if (active) {
      _sosBlinkController.repeat(reverse: true);
    } else {
      _sosBlinkController.stop();
      _sosBlinkController.value = 0;
    }
    if (mounted) setState(() {});
  }

  void _onRemoteSosChanged() => _onSosStateChanged();

  void _onLocalSosLocationChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _sosService.state.removeListener(_onSosStateChanged);
    _sosService.localCoordinates.removeListener(_onLocalSosLocationChanged);
    _sosRealtimeService.activeAlerts.removeListener(_onRemoteSosChanged);
    _reportsSubscription?.cancel();
    _createdReportSubscription?.cancel();
    _positionSubscription?.cancel();
    _reportBlinkTimer?.cancel();
    _reportPollTimer?.cancel();
    _sosBlinkController.dispose();
    _userPulseController.dispose();
    _reportBlinkController.dispose();
    _mapController.dispose();
    super.dispose();
  }

  /// Obtiene la ubicación actual del usuario y inicia tracking continuo.
  Future<void> _loadUserLocation() async {
    setState(() => _isLocatingUser = true);
    try {
      if (!await _ensureMapLocationPermission()) return;
      final position = await _locationService.getCurrentLocation();
      if (mounted && position != null) {
        _updatePosition(position.latitude, position.longitude);

        // Iniciar tracking continuo
        _startContinuousTracking();
      }
    } catch (e) {
      debugPrint('Error obteniendo ubicacion del usuario: $e');
    } finally {
      if (mounted) setState(() => _isLocatingUser = false);
    }
  }

  Future<bool> _ensureMapLocationPermission() async {
    if (await _permissionService.hasLocationPermission()) return true;
    if (!mounted) return false;
    final shouldRequest =
        await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Usar tu ubicación en el mapa'),
            content: const Text(
              'SafeZone usa el GPS para mostrar tu posición, calcular referencias '
              'cercanas y destacar tu marcador si activas un S.O.S. No publica '
              'tu ubicación desde el mapa.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Ahora no'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Permitir'),
              ),
            ],
          ),
        ) ??
        false;
    if (!shouldRequest) return false;
    final result = await _permissionService.requestLocationPermission();
    if (result == AppPermissionResult.granted) return true;
    if (!mounted) return false;
    final text = result == AppPermissionResult.permanentlyDenied
        ? 'Ubicación bloqueada. Habilítala en Configuración si deseas usarla.'
        : 'No se habilitó la ubicación. El mapa sigue disponible.';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
    );
    return false;
  }

  /// Inicia el stream de posición continua (se actualiza cada 5 metros).
  void _startContinuousTracking() {
    _positionSubscription?.cancel();
    final stream = _locationService.getPositionStream();
    if (stream == null) return;

    _positionSubscription = stream.listen(
      (Position pos) {
        if (mounted) {
          _updatePosition(pos.latitude, pos.longitude);
        }
      },
      onError: (Object error) {
        debugPrint('Error en tracking continuo: $error');
      },
    );
  }

  /// Actualiza la posición del usuario y detecta la zona actual.
  void _updatePosition(double lat, double lng) {
    final zone = LocationService.detectZone(lat, lng);
    setState(() {
      _userLat = lat;
      _userLng = lng;
      _currentZone = zone;
    });
  }

  /// Determina el color del punto de ubicación según el riesgo de la zona
  /// actual del usuario, basado en los reportes recientes de esa zona.
  ///
  /// Reglas:
  ///   - Verde: zona sin reportes graves recientes (segura)
  ///   - Amarillo: hay reportes de riesgo medio o sospechosos
  ///   - Naranja: hay reportes de riesgo alto
  ///   - Rojo: hay reportes de riesgo crítico o una alerta S.O.S. en la zona
  ///
  /// Durante una alerta S.O.S. propia el punto siempre se muestra en rojo
  /// (el parpadeo lo aplica la animación en el marcador).
  Color _userDotColor() {
    // S.O.S. propio activo → rojo siempre
    if (_sosService.isActive) return AppTheme.sosRed;

    // Sin ubicación fija → verde (estado por defecto)
    if (_currentZone == null) return Colors.green;

    final zoneReports = _reports.where((r) {
      final zoneNum = r['zone_number'] ?? r['zone'];
      return zoneNum == _currentZone;
    });

    // Sin reportes en la zona → segura (verde)
    if (zoneReports.isEmpty) return Colors.green;

    var hasDanger = false;
    var hasWarning = false;

    for (final r in zoneReports) {
      final severity = (r['tag'] as String?) ?? 'verde';
      if (severity == 'rojo') hasDanger = true;
      if (severity == 'amarillo') hasWarning = true;
    }

    if (hasDanger) return AppTheme.sosRed;
    if (hasWarning) return const Color(0xFFFFC107);

    // Solo reportes informativos o positivos.
    return Colors.greenAccent;
  }

  double? get _displayUserLat =>
      _sosService.isActive && _sosService.localCoordinates.value != null
      ? _sosService.localCoordinates.value!.latitude
      : _userLat;

  double? get _displayUserLng =>
      _sosService.isActive && _sosService.localCoordinates.value != null
      ? _sosService.localCoordinates.value!.longitude
      : _userLng;

  /// Centra el mapa en la ubicación del usuario o recupera el encuadre
  /// territorial calculado desde las referencias verificadas.
  Future<void> _recenterMap() async {
    if (_userLat != null && _userLng != null) {
      if (_isMapReady) {
        _mapController.move(LatLng(_userLat!, _userLng!), 15.5);
      }
    } else {
      // Si no tenemos ubicación, intentamos obtenerla
      await _loadUserLocation();
      if (_userLat != null && _userLng != null && mounted) {
        if (_isMapReady) {
          _mapController.move(LatLng(_userLat!, _userLng!), 15.5);
        }
      } else {
        _fitTerritoryCamera();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Mostrando las referencias territoriales de Collique. '
                'Activa el GPS para ver tu ubicación.',
              ),
              behavior: SnackBarBehavior.floating,
              duration: Duration(seconds: 2),
            ),
          );
        }
      }
    }
  }

  // ================================================================
  // SUPABASE: STREAM EN VIVO DE REPORTES
  // ================================================================
  void _initReportsStream() {
    final sevenDaysAgo = DateTime.now()
        .subtract(const Duration(days: 7))
        .toIso8601String();

    // Primero una lectura REST: así el mapa muestra los reportes aunque
    // Realtime no esté habilitado en la tabla. Después el stream solo
    // aporta las novedades para el parpadeo.
    _loadReportsSnapshot(sevenDaysAgo);
    // Respaldo por si Realtime está deshabilitado: cada 30 s se buscan
    // reportes nuevos y se les aplica el parpadeo.
    _reportPollTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _loadReportsSnapshot(sevenDaysAgo, allowBlink: true);
    });

    try {
      _reportsSubscription = _supabase.client
          .from('reports')
          .stream(primaryKey: ['id'])
          .gte('created_at', sevenDaysAgo)
          .order('created_at', ascending: false)
          .listen(
            (List<Map<String, dynamic>> data) => _applyReports(data),
            onError: (Object error) {
              debugPrint('Error en stream de reportes: $error');
              if (mounted && !_hasLoadedReports) {
                setState(() {
                  _isLoading = false;
                  _streamError = true;
                });
              }
            },
          );

      Future.delayed(const Duration(seconds: 10), () {
        if (mounted && _isLoading) {
          setState(() {
            _isLoading = false;
            _streamError = true;
          });
        }
      });
    } catch (e) {
      debugPrint('Error iniciando stream de reportes: $e');
      if (mounted && !_hasLoadedReports) {
        setState(() {
          _isLoading = false;
          _streamError = true;
        });
      }
    }
  }

  Future<void> _loadReportsSnapshot(
    String since, {
    bool allowBlink = false,
  }) async {
    try {
      final response = await _supabase.client
          .from('reports')
          .select()
          .gte('created_at', since)
          .order('created_at', ascending: false)
          .limit(200);
      if (!mounted) return;
      final data = (response as List)
          .whereType<Map<String, dynamic>>()
          .toList(growable: false);
      _applyReports(data, allowBlink: allowBlink);
    } catch (error) {
      debugPrint('Error cargando informe inicial de reportes: $error');
      if (mounted && !_hasLoadedReports) {
        setState(() {
          _isLoading = false;
          _streamError = true;
        });
      }
    }
  }

  /// Reporte propio recién enviado: se inserta de inmediato en el mapa y
  /// parpadea aunque el stream de Supabase tarde o Realtime no esté activo.
  void _onCreatedReport(Report report) {
    if (report.latitude == null || report.longitude == null) return;
    if (_reports.any((r) => r['id'] == report.id)) return;
    _applyReports([report.toMap(), ..._reports]);
  }

  void _applyReports(
    List<Map<String, dynamic>> data, {
    bool allowBlink = true,
  }) {
    if (!mounted) return;
    final previousIds = _reports
        .map((r) => r['id'])
        .whereType<String>()
        .toSet();
    final incomingIds = data
        .map((r) => r['id'])
        .whereType<String>()
        .toSet();
    final newIds = allowBlink && _hasLoadedReports
        ? incomingIds.difference(previousIds)
        : <String>{};

    setState(() {
      _reports = data;
      _isLoading = false;
      _streamError = false;
      _hasLoadedReports = true;
    });
    if (newIds.isNotEmpty) _startReportBlink(newIds);
  }

  /// Hace parpadear los pines de los reportes recién llegados. Se detiene
  /// solo después de unos segundos para no distraer permanentemente.
  void _startReportBlink(Set<String> reportIds) {
    _reportBlinkTimer?.cancel();
    setState(() => _blinkingReportIds = {..._blinkingReportIds, ...reportIds});
    _reportBlinkController.repeat(reverse: true);
    _reportBlinkTimer = Timer(const Duration(seconds: 8), () {
      if (!mounted) return;
      _reportBlinkController.stop();
      _reportBlinkController.value = 0;
      setState(() => _blinkingReportIds.clear());
    });
  }

  /// SnackBar informativo del toque en la propia ubicación.
  void _mostrarDatosUsuario() {
    final zoneText = _currentZone != null
        ? 'Estas en Zona $_currentZone (${LocationService.zoneName(_currentZone!)})'
        : 'Estas aqui';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(Icons.person_pin, color: Colors.white, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text(zoneText)),
          ],
        ),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 3),
      ),
    );
  }

  /// Construye los marcadores del mapa a partir del estado actual.
  /// flutter_map dibuja widgets, así que ya no se rasterizan iconos.
  List<Marker> _buildMapMarkers() {
    final markers = <Marker>[];

    // --- Reportes (sin S.O.S., sin coordenadas inválidas) ---
    for (final report in _reports.where((r) => r['category'] != 'sos')) {
      final lat = (report['lat'] ?? report['latitude']) as num?;
      final lng = (report['lng'] ?? report['longitude']) as num?;
      if (lat == null || lng == null) continue;
      final category = report['category'] as String?;
      final id = report['id'] as String? ?? '';
      final color = _colorPorCategoria(category);
      markers.add(
        Marker(
          point: LatLng(lat.toDouble(), lng.toDouble()),
          width: 46,
          height: 56,
          alignment: Alignment.topCenter,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => _mostrarBottomSheet(report),
            child: _ReportPinMarker(
              color: color,
              icon: _categoryIconFor(category ?? 'otros'),
              iconColor: color.computeLuminance() > 0.6
                  ? Colors.black87
                  : Colors.white,
              blink: _blinkingReportIds.contains(id)
                  ? _reportBlinkValue
                  : null,
            ),
          ),
        ),
      );
    }

    // --- Zonas I–VI: etiquetas referenciales tocables ---
    for (final zone in _verifiedTerritorialZones) {
      final point = zone.referencePoint;
      if (point == null) continue;
      final color =
          _zoneColors[(zone.zoneNumber - 1).clamp(0, _zoneColors.length - 1)];
      markers.add(
        Marker(
          point: point,
          width: 84,
          height: 26,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => _mostrarInfoZona(zone),
            child: _ZoneLabelMarker(text: zone.displayLabel, color: color),
          ),
        ),
      );
    }

    // --- POIs del catálogo verificado (solo producción) ---
    for (final poi
        in LocationService.allPois.where(LocationService.isProductionPoi)) {
      final lat = poi['lat'] as double;
      final lng = poi['lng'] as double;
      final type = poi['type'] as String;
      markers.add(
        Marker(
          point: LatLng(lat, lng),
          width: 34,
          height: 34,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => _mostrarInfoPoi(poi),
            child: _DotMarker(
              color: _colorForType(type),
              icon: _iconForType(type),
              radius: 13,
            ),
          ),
        ),
      );
    }

    // --- S.O.S. remota: punto rojo (el parpadeo lo pone el círculo) ---
    for (final alert in _sosRealtimeService.activeAlerts.value) {
      markers.add(
        Marker(
          point: LatLng(alert.latitude, alert.longitude),
          width: 44,
          height: 44,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => _showRemoteSosDetails(alert),
            child: _DotMarker(
              color: AppTheme.sosRed,
              icon: Icons.sos,
              radius: 20,
            ),
          ),
        ),
      );
    }

    // --- Marcador del usuario ---
    final userLat = _displayUserLat;
    final userLng = _displayUserLng;
    if (userLat != null && userLng != null) {
      final sosActive = _sosService.isActive;
      markers.add(
        Marker(
          point: LatLng(userLat, userLng),
          width: 34,
          height: 34,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: _mostrarDatosUsuario,
            child: _DotMarker(
              color: sosActive ? AppTheme.sosRed : _userDotColor(),
              icon: sosActive ? Icons.sos : Icons.person_pin_circle,
              radius: 14,
            ),
          ),
        ),
      );
    }

    return markers;
  }

  // ================================================================
  // COLORES POR CATEGORÍA Y ANTIGÜEDAD
  // ================================================================
  Color _colorPorCategoria(String? category) {
    switch (category) {
      case 'robo':
        return const Color(0xFFFF0000);
      case 'sos':
        return AppTheme.sosRed;
      case 'sospechoso':
        return const Color(0xFFFB8C00);
      case 'extorsion':
        return const Color(0xFF8E24AA);
      case 'alumbrado':
        return const Color(0xFFF9A825);
      default:
        return const Color(0xFF546E7A);
    }
  }

  void _showRemoteSosDetails(SosAlert alert) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(Icons.sos, color: AppTheme.sosRed, size: 30),
                  SizedBox(width: 10),
                  Text(
                    'Alerta S.O.S. activa',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const Text(
                'El marcador muestra una ubicación aproximada compartida solo durante la emergencia.',
              ),
              const SizedBox(height: 8),
              Text(
                'Activada ${timeago.format(alert.createdAt, locale: 'es')}.',
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: () => _callPhone('105'),
                icon: const Icon(Icons.call),
                label: const Text('Llamar a la Policía · 105'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _callPhone(String phone) async {
    final uri = Uri(scheme: 'tel', path: phone);
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri);
        return;
      }
    } catch (error) {
      debugPrint('RiskMapScreen phone launch error: $error');
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Este dispositivo no puede llamar. Marca $phone.'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // ================================================================
  // BOTTOM SHEET DE DETALLE DEL REPORTE (con "Cómo llegar")
  // ================================================================
  void _mostrarBottomSheet(Map<String, dynamic> report) {
    final reportLat = (report['lat'] ?? report['latitude']) as num?;
    final reportLng = (report['lng'] ?? report['longitude']) as num?;
    final zoneNumber = report['zone_number'] ?? report['zone'];
    final severity = report['tag'] as String? ?? 'verde';
    final category = report['category'] as String? ?? 'otros';
    final description = report['description'] as String? ?? '';
    final imageUrl = (report['image_url'] ?? report['media_url']) as String?;
    final createdAtStr = report['created_at'] as String?;
    final createdAt = createdAtStr != null
        ? DateTime.tryParse(createdAtStr)
        : null;
    final timeAgoText = createdAt != null
        ? timeago.format(createdAt, locale: 'es')
        : 'Desconocido';

    // Distancia desde el usuario al reporte
    String distanciaTexto = '';
    if (_userLat != null &&
        _userLng != null &&
        reportLat != null &&
        reportLng != null) {
      final dist = LocationService.calculateDistance(
        _userLat!,
        _userLng!,
        reportLat.toDouble(),
        reportLng.toDouble(),
      );
      distanciaTexto = LocationService.formatDistance(dist);
    }

    final color = _colorPorCategoria(category);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final bgColor = isDark ? const Color(0xFF1E1E3E) : Colors.white;

        return Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.75,
          ),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          ),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // Handle bar
                Center(
                  child: Container(
                    margin: const EdgeInsets.only(top: 12, bottom: 8),
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),

                // Título
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(
                    children: [
                      Icon(Icons.location_on, color: color, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Reporte en Zona $zoneNumber',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                            color: isDark ? Colors.white : Colors.black87,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 12),

                // Distancia desde el usuario
                if (distanciaTexto.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Row(
                      children: [
                        Icon(
                          Icons.near_me,
                          size: 14,
                          color: isDark ? Colors.white54 : Colors.black54,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'A $distanciaTexto de ti',
                          style: TextStyle(
                            fontSize: 13,
                            color: isDark ? Colors.white54 : Colors.black54,
                            fontStyle: FontStyle.italic,
                          ),
                        ),
                      ],
                    ),
                  ),

                // Dirección (si existe)
                if (report['address'] != null &&
                    (report['address'] as String).isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                    child: Row(
                      children: [
                        Icon(
                          Icons.streetview,
                          size: 14,
                          color: isDark ? Colors.white54 : Colors.black54,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            report['address'] as String,
                            style: TextStyle(
                              fontSize: 13,
                              color: isDark ? Colors.white70 : Colors.black87,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                // Código del vecino que reportó
                if (report['user_code'] != null &&
                    (report['user_code'] as String).isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                    child: Row(
                      children: [
                        Icon(
                          Icons.person_outline,
                          size: 14,
                          color: isDark ? Colors.white38 : Colors.black38,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Reportado por ${report['user_code']}',
                          style: TextStyle(
                            fontSize: 12,
                            color: isDark ? Colors.white38 : Colors.black38,
                          ),
                        ),
                      ],
                    ),
                  ),

                const SizedBox(height: 12),

                // Imagen (si existe)
                if (imageUrl != null && imageUrl.isNotEmpty) ...[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Container(
                      margin: const EdgeInsets.symmetric(horizontal: 20),
                      height: 200,
                      width: double.infinity,
                      decoration: BoxDecoration(
                        color: Colors.grey.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.network(
                          imageUrl,
                          fit: BoxFit.cover,
                          errorBuilder: (context, error, stackTrace) {
                            return Container(
                              color: Colors.grey.withValues(alpha: 0.1),
                              child: const Center(
                                child: Icon(
                                  Icons.broken_image,
                                  color: Colors.grey,
                                  size: 40,
                                ),
                              ),
                            );
                          },
                          loadingBuilder: (context, child, loadingProgress) {
                            if (loadingProgress == null) return child;
                            return Container(
                              color: Colors.grey.withValues(alpha: 0.05),
                              child: const Center(
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                ],

                // Badges: Categoría + Riesgo + Tiempo
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1565C0).withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: const Color(
                              0xFF1565C0,
                            ).withValues(alpha: 0.2),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _categoryIconFor(category),
                              size: 14,
                              color: const Color(0xFF1565C0),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              _categoryLabelFor(category),
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF1565C0),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: color.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: color.withValues(alpha: 0.3),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.warning_amber_rounded,
                              size: 14,
                              color: color,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              Report.tagLabelFor(severity),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: color,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.grey.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.access_time,
                              size: 14,
                              color: isDark ? Colors.white54 : Colors.black54,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              timeAgoText,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: isDark ? Colors.white54 : Colors.black54,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 16),

                // Descripción
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Text(
                    description,
                    style: TextStyle(
                      fontSize: 14,
                      color: isDark ? Colors.white70 : Colors.black87,
                      height: 1.5,
                    ),
                  ),
                ),

                const SizedBox(height: 20),

                // Botones de acción
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
                  child: Column(
                    children: [
                      // Botón "Cómo llegar" - abre Google Maps
                      if (reportLat != null && reportLng != null)
                        SizedBox(
                          width: double.infinity,
                          height: 48,
                          child: ElevatedButton.icon(
                            onPressed: () => _abrirGoogleMaps(
                              reportLat.toDouble(),
                              reportLng.toDouble(),
                            ),
                            icon: const Icon(Icons.directions, size: 18),
                            label: const Text(
                              'Cómo llegar',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                              ),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF2196F3),
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  String _categoryLabelFor(String category) {
    switch (category) {
      case 'robo':
        return 'Robo';
      case 'sos':
        return 'S.O.S.';
      case 'sospechoso':
        return 'Sospechoso';
      case 'extorsion':
        return 'Extorsion';
      case 'alumbrado':
        return 'Alumbrado';
      default:
        return 'Otros';
    }
  }

  IconData _categoryIconFor(String category) {
    switch (category) {
      case 'robo':
        return Icons.visibility_off;
      case 'sos':
        return Icons.sos;
      case 'sospechoso':
        return Icons.person_search;
      case 'extorsion':
        return Icons.block;
      case 'alumbrado':
        return Icons.lightbulb_outline;
      default:
        return Icons.info_outline;
    }
  }

  /// Abre Google Maps con la ruta hacia las coordenadas indicadas.
  ///
  /// Se intenta primero la app nativa con `geo:` y luego el enlace web.
  /// No se usa `canLaunchUrl` para https porque en Android 11+ devuelve
  /// false si falta la consulta de visibilidad, aunque el navegador exista.
  Future<void> _abrirGoogleMaps(double lat, double lng) async {
    final geoUri = Uri.parse('geo:$lat,$lng?q=$lat,$lng');
    final webUri = Uri.parse(
      'https://www.google.com/maps/dir/?api=1&destination=$lat,$lng&travelmode=walking',
    );

    // El enlace web de indicaciones abre directamente la app de Google
    // Maps (App Links) o el navegador. Es la ruta más fiable.
    try {
      final opened = await launchUrl(
        webUri,
        mode: LaunchMode.externalApplication,
      );
      if (opened) return;
    } catch (_) {
      // Continuar con el esquema nativo.
    }

    try {
      final opened = await launchUrl(
        geoUri,
        mode: LaunchMode.externalApplication,
      );
      if (opened) return;
      throw StateError('No se pudo abrir el enlace de mapas');
    } catch (error) {
      debugPrint('RiskMapScreen directions error: $error');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No se pudo abrir Google Maps.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// Realiza un check-in de zona segura (+3 puntos vecinales).
  Future<void> _doSafeCheckin() async {
    if (_isCheckingIn) return;
    setState(() => _isCheckingIn = true);

    try {
      final result = await _supabase.doSafeCheckin(
        userCode: widget.userCode,
        zone: _currentZone ?? 0,
        lat: _userLat,
        lng: _userLng,
      );

      final success = result['success'] as bool? ?? false;
      final message = result['message'] as String? ?? 'Zona segura registrada';

      if (mounted) {
        setState(() {
          _isCheckingIn = false;
        });

        SoundService().play('report_sent');
        HapticFeedback.lightImpact();

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Icon(
                  success ? Icons.check_circle : Icons.info_outline,
                  color: success ? Colors.greenAccent : Colors.amber,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        success
                            ? 'Zona segura registrada'
                            : 'Check-in en pausa',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                        ),
                      ),
                      Text(message, style: const TextStyle(fontSize: 12)),
                    ],
                  ),
                ),
              ],
            ),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            duration: const Duration(seconds: 3),
          ),
        );

        if (success && mounted) {
          final totalPoints = result['total_points'] as int? ?? 0;
          Future.delayed(const Duration(milliseconds: 500), () {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Row(
                    children: [
                      const Icon(
                        Icons.emoji_events,
                        color: Colors.amber,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Text('+3 puntos vecinales! Total: $totalPoints pts'),
                    ],
                  ),
                  backgroundColor: AppTheme.primaryGreen,
                  behavior: SnackBarBehavior.floating,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  duration: const Duration(seconds: 2),
                ),
              );
            }
          });
        }
      }
    } catch (e) {
      debugPrint('RiskMapScreen: Error en safe checkin: $e');
      if (mounted) {
        setState(() => _isCheckingIn = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Error al registrar zona segura'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }
  /// Muestra la naturaleza referencial del punto sin atribuirle límites.
  void _mostrarInfoZona(TerritorialZone zone) {
    final point = zone.referencePoint;
    if (point == null) return;
    final zoneColor = _zoneColors[zone.zoneNumber - 1];

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final bgColor = isDark ? const Color(0xFF1E1E3E) : Colors.white;

        return Container(
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Center(
                  child: Container(
                    margin: const EdgeInsets.only(top: 12, bottom: 8),
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),

                Container(
                  width: 56,
                  height: 56,
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(
                    color: zoneColor.withValues(alpha: 0.15),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.location_on_outlined,
                    size: 28,
                    color: zoneColor,
                  ),
                ),

                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Text(
                    zone.name,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                  ),
                ),

                const SizedBox(height: 16),

                Container(
                  margin: const EdgeInsets.symmetric(horizontal: 24),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: zoneColor.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: zoneColor.withValues(alpha: 0.25),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.place_outlined,
                            color: zoneColor,
                            size: 20,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Ubicación referencial',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: zoneColor,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Este punto no representa el centro oficial de la zona.',
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.35,
                          color: isDark ? Colors.white70 : Colors.black87,
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 12),

                Container(
                  margin: const EdgeInsets.symmetric(horizontal: 24),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.05)
                        : Colors.grey.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.layers_clear_outlined,
                        size: 20,
                        color: isDark ? Colors.white70 : Colors.black54,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Límites territoriales aún no disponibles',
                          style: TextStyle(
                            fontSize: 14,
                            color: isDark ? Colors.white70 : Colors.black87,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 20),

                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton.icon(
                      onPressed: () =>
                          _abrirGoogleMaps(point.latitude, point.longitude),
                      icon: const Icon(Icons.directions, size: 18),
                      label: const Text(
                        'Ver punto referencial',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF2196F3),
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                    ),
                  ),
                ),

                const SizedBox(height: 24),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Muestra un Bottom Sheet con informacion completa del POI tocado.
  void _mostrarInfoPoi(Map<String, dynamic> poiData) {
    final name = poiData['name'] as String;
    final type = poiData['type'] as String;
    final phone = poiData['phone'] as String?;
    final emergencyPhone = poiData['emergency_phone'] as String?;
    final poiLat = poiData['lat'] as double;
    final poiLng = poiData['lng'] as double;

    // Distancia desde el usuario
    String distText = '';
    if (_userLat != null && _userLng != null) {
      final dist = LocationService.calculateDistance(
        _userLat!,
        _userLng!,
        poiLat,
        poiLng,
      );
      distText = LocationService.formatDistance(dist);
    }

    final typeLabel = switch (type) {
      'comisaria' => 'Comisaria',
      'puesto' => 'Puesto Policial',
      'serenazgo' => 'Serenazgo',
      'colegio' => 'Colegio',
      'parque' => 'Parque',
      'mercado' => 'Mercado',
      'hospital' => 'Hospital',
      'postas' => 'Centro de Salud',
      'centro_salud' => 'Centro de Salud',
      'museo' => 'Museo',
      'grifo' => 'Grifo / EESS',
      'equipamiento_social' => 'Equipamiento social',
      'cementerio' => 'Cementerio',
      _ => 'Punto de interes',
    };

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final bgColor = isDark ? const Color(0xFF1E1E3E) : Colors.white;

        return Container(
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Handle
                Center(
                  child: Container(
                    margin: const EdgeInsets.only(top: 12, bottom: 8),
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),

                // Icono grande del tipo
                Container(
                  width: 56,
                  height: 56,
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(
                    color: bgColor,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.1),
                        blurRadius: 8,
                      ),
                    ],
                  ),
                  child: Icon(
                    _iconForType(type),
                    size: 28,
                    color: _colorForType(type),
                  ),
                ),

                // Nombre
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Text(
                    name,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                  ),
                ),

                const SizedBox(height: 4),

                // Tipo + distancia
                Text(
                  '$typeLabel${distText.isNotEmpty ? ' - $distText' : ''}',
                  style: TextStyle(
                    fontSize: 14,
                    color: isDark ? Colors.white54 : Colors.black54,
                  ),
                ),

                const SizedBox(height: 20),

                // Teléfonos
                if (phone != null || emergencyPhone != null) ...[
                  if (phone != null)
                    _buildInfoRow(
                      icon: Icons.phone,
                      label: phone,
                      onTap: () => _llamar(phone),
                      isDark: isDark,
                    ),
                  if (emergencyPhone != null)
                    _buildInfoRow(
                      icon: Icons.emergency,
                      label: 'Emergencia: $emergencyPhone',
                      isDark: isDark,
                      isEmergency: true,
                    ),
                  const SizedBox(height: 16),
                ],

                // Botón cómo llegar
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton.icon(
                      onPressed: () => _abrirGoogleMaps(poiLat, poiLng),
                      icon: const Icon(Icons.directions, size: 18),
                      label: const Text(
                        'Cómo llegar',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF2196F3),
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                    ),
                  ),
                ),

                const SizedBox(height: 24),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Intenta llamar a un numero telefonico.
  Future<void> _llamar(String phone) async {
    final cleanPhone = phone.replaceAll(RegExp(r'[^\d+]'), '');
    final uri = Uri.parse('tel:$cleanPhone');
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('No se pudo llamar a $phone'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Widget _buildInfoRow({
    required IconData icon,
    required String label,
    VoidCallback? onTap,
    required bool isDark,
    bool isEmergency = false,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: isEmergency
                ? Colors.red.withValues(alpha: 0.08)
                : (isDark
                      ? Colors.white.withValues(alpha: 0.05)
                      : Colors.grey.withValues(alpha: 0.05)),
            borderRadius: BorderRadius.circular(12),
            border: isEmergency
                ? Border.all(color: Colors.red.withValues(alpha: 0.2))
                : null,
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: 18,
                color: isEmergency
                    ? Colors.red
                    : (isDark ? Colors.white70 : Colors.black54),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 14,
                    color: isEmergency
                        ? Colors.red.shade700
                        : (isDark ? Colors.white70 : Colors.black87),
                    fontWeight: isEmergency
                        ? FontWeight.bold
                        : FontWeight.normal,
                  ),
                ),
              ),
              if (onTap != null)
                Icon(
                  Icons.open_in_new,
                  size: 14,
                  color: isDark ? Colors.white38 : Colors.black38,
                ),
            ],
          ),
        ),
      ),
    );
  }

  IconData _iconForType(String type) {
    switch (type) {
      case 'comisaria':
        return Icons.local_police;
      case 'puesto':
        return Icons.security;
      case 'serenazgo':
        return Icons.directions_walk;
      case 'colegio':
        return Icons.school;
      case 'parque':
        return Icons.park;
      case 'mercado':
        return Icons.store;
      case 'hospital':
        return Icons.local_hospital;
      case 'postas':
      case 'centro_salud':
        return Icons.medical_services;
      case 'museo':
        return Icons.museum;
      case 'grifo':
        return Icons.local_gas_station;
      case 'equipamiento_social':
        return Icons.groups;
      case 'cementerio':
        return Icons.account_balance;
      default:
        return Icons.location_on;
    }
  }

  Color _colorForType(String type) {
    switch (type) {
      case 'comisaria':
        return const Color(0xFF1565C0);
      case 'puesto':
        return const Color(0xFF2E7D32);
      case 'serenazgo':
        return const Color(0xFFE65100);
      case 'colegio':
        return const Color(0xFF9C27B0);
      case 'parque':
        return const Color(0xFF4CAF50);
      case 'mercado':
        return const Color(0xFF795548);
      case 'hospital':
        return const Color(0xFFE53935);
      case 'postas':
      case 'centro_salud':
        return const Color(0xFFF44336);
      case 'museo':
        return const Color(0xFF8D6E63);
      case 'grifo':
        return const Color(0xFF546E7A);
      case 'equipamiento_social':
        return const Color(0xFF00897B);
      case 'cementerio':
        return const Color(0xFF616161);
      default:
        return Colors.blue;
    }
  }

  /// Panel superior con datos de la zona actual del usuario.
  Widget _buildZoneInfoPanel(bool isDark) {
    final zone = _currentZone ?? 0;
    final territorialZone = _territorialZoneForNumber(zone);
    final zoneName = territorialZone?.name ?? 'Zona sin límites verificables';

    final zoneReports = _reports.where((r) {
      final z = r['zone_number'] ?? r['zone'];
      return z == zone;
    }).toList();

    final severityTags = zoneReports
        .map((r) => (r['tag'] as String?) ?? 'verde')
        .toSet();
    final hasDanger = severityTags.contains('rojo');
    final hasWarning = severityTags.contains('amarillo');

    final Color severityColor;
    final String severityLabel;
    if (_sosService.isActive) {
      severityColor = AppTheme.sosRed;
      severityLabel = 'S.O.S. ACTIVO';
    } else if (hasDanger) {
      severityColor = AppTheme.sosRed;
      severityLabel = 'Peligro grave';
    } else if (hasWarning) {
      severityColor = const Color(0xFFFFC107);
      severityLabel = 'Alerta preventiva';
    } else if (zoneReports.isNotEmpty) {
      severityColor = Colors.greenAccent;
      severityLabel = 'Informativa';
    } else {
      severityColor = Colors.green;
      severityLabel = 'Sin alertas';
    }

    return Material(
      elevation: 6,
      borderRadius: BorderRadius.circular(16),
      color: (isDark ? const Color(0xFF1E1E3E) : Colors.white).withValues(
        alpha: 0.95,
      ),
      child: InkWell(
        onTap: territorialZone != null
            ? () => _mostrarInfoZona(territorialZone)
            : null,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              // Indicador de gravedad (punto de color)
              Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: severityColor,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: severityColor.withValues(alpha: 0.5),
                      blurRadius: 6,
                      spreadRadius: 1,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      zoneName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                        color: isDark ? Colors.white : Colors.black87,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${_reports.length} reportes activos · $severityLabel'
                      '${_sosService.isActive ? ' 🚨' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: isDark ? Colors.white70 : Colors.black54,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right, size: 18, color: Colors.grey),
            ],
          ),
        ),
      ),
    );
  }

  // ================================================================
  // LEYENDA DE CATEGORÍAS (MOVIBLE Y REDIMENSIONABLE)
  // ================================================================

  int _legendCountFor(String category) {
    final reports = _reports
        .where((report) => (report['category'] as String?) == category)
        .length;
    if (category == 'sos') {
      return reports + _sosRealtimeService.activeAlerts.value.length;
    }
    return reports;
  }

  void _moveLegend(Offset delta) {
    final screen = MediaQuery.sizeOf(context);
    final cardWidth = (_legendExpanded ? 196.0 : 126.0) * _legendScale;
    final cardHeight = (_legendExpanded ? 248.0 : 46.0) * _legendScale;
    setState(() {
      _legendOffset = Offset(
        (_legendOffset.dx + delta.dx).clamp(
          4.0,
          (screen.width - cardWidth - 4).clamp(4.0, screen.width),
        ),
        (_legendOffset.dy + delta.dy).clamp(
          4.0,
          (screen.height - cardHeight - 96).clamp(4.0, screen.height),
        ),
      );
    });
  }

  void _cycleLegendScale() {
    const scales = <double>[0.85, 1.0, 1.15, 1.3];
    final index = scales.indexOf(_legendScale);
    setState(() {
      _legendScale = scales[(index + 1) % scales.length];
    });
  }

  Widget _buildCategoryLegend(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final categories = <({String key, Color color, IconData icon, String label})>[
      (
        key: 'robo',
        color: _colorPorCategoria('robo'),
        icon: _categoryIconFor('robo'),
        label: 'Robo',
      ),
      (
        key: 'sos',
        color: _colorPorCategoria('sos'),
        icon: _categoryIconFor('sos'),
        label: 'S.O.S.',
      ),
      (
        key: 'sospechoso',
        color: _colorPorCategoria('sospechoso'),
        icon: _categoryIconFor('sospechoso'),
        label: 'Sospechoso',
      ),
      (
        key: 'extorsion',
        color: _colorPorCategoria('extorsion'),
        icon: _categoryIconFor('extorsion'),
        label: 'Extorsión',
      ),
      (
        key: 'alumbrado',
        color: _colorPorCategoria('alumbrado'),
        icon: _categoryIconFor('alumbrado'),
        label: 'Alumbrado',
      ),
      (
        key: 'otros',
        color: _colorPorCategoria('otros'),
        icon: _categoryIconFor('otros'),
        label: 'Otros',
      ),
    ];

    final scale = _legendScale;
    final titleSize = 11.0 * scale;

    return GestureDetector(
      onPanUpdate: (details) => _moveLegend(details.delta),
      child: Card(
        elevation: 6,
        color: isDark ? const Color(0xF21E1E1E) : Colors.white.withValues(alpha: 0.96),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: EdgeInsets.all(8 * scale),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.drag_indicator,
                    size: 16 * scale,
                    color: Colors.grey,
                  ),
                  SizedBox(width: 4 * scale),
                  Text(
                    'Categorías',
                    style: TextStyle(
                      fontSize: titleSize,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  SizedBox(width: 6 * scale),
                  _LegendIconButton(
                    icon: _legendExpanded ? Icons.remove : Icons.add,
                    tooltip: _legendExpanded ? 'Ocultar leyenda' : 'Mostrar leyenda',
                    scale: scale,
                    onTap: () => setState(() => _legendExpanded = !_legendExpanded),
                  ),
                  _LegendIconButton(
                    icon: Icons.format_size,
                    tooltip: 'Cambiar tamaño de la leyenda',
                    scale: scale,
                    onTap: _cycleLegendScale,
                  ),
                ],
              ),
              if (_legendExpanded) ...[
                SizedBox(height: 4 * scale),
                for (final category in categories)
                  _LegendItem(
                    color: category.color,
                    icon: category.icon,
                    label: category.label,
                    count: _legendCountFor(category.key),
                    scale: scale,
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final markers = _buildMapMarkers();

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            const Text('Mapa de Riesgo'),
            if (_currentZone != null) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  'Z${_currentZone!}',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ],
        ),
        centerTitle: true,
        flexibleSpace: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [AppTheme.sectionMapa, Color(0xFF1B5E20)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
        ),
        actions: [
          if (_isLoading)
            const Padding(
              padding: EdgeInsets.only(right: 12),
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.white70),
                ),
              ),
            ),
          if (!_isLoading)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${_reports.length} reportes',
                    style: const TextStyle(
                      fontSize: 11,
                      color: Colors.white,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      body: _isTerritoryLoading
          ? const Center(child: CircularProgressIndicator())
          : _territoryLoadError != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.map_outlined, size: 42),
                    const SizedBox(height: 12),
                    const Text(
                      'No se pudo cargar la información territorial.',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () {
                        setState(() {
                          _territoryLoadError = null;
                          _isTerritoryLoading = true;
                        });
                        _loadTerritorialZones();
                      },
                      icon: const Icon(Icons.refresh),
                      label: const Text('Reintentar'),
                    ),
                  ],
                ),
              ),
            )
          : Stack(
              children: [
                // === MAPA PRINCIPAL (OpenStreetMap) ===
                FlutterMap(
                  mapController: _mapController,
                  options: MapOptions(
                    initialCenter: _initialCenter(),
                    initialZoom: RiskMapCameraConfig.initialZoom,
                    minZoom: 11.0,
                    maxZoom: 19.0,
                    onMapReady: _onMapReady,
                    backgroundColor: isDark
                        ? const Color(0xFF1B1B1B)
                        : const Color(0xFFE8E8E8),
                    interactionOptions: const InteractionOptions(
                      // Sin inercia (fling) ni rotación: el mapa se detiene
                      // exactamente donde el vecino suelta el dedo.
                      flags:
                          InteractiveFlag.drag |
                          InteractiveFlag.pinchMove |
                          InteractiveFlag.pinchZoom |
                          InteractiveFlag.doubleTapZoom |
                          InteractiveFlag.scrollWheelZoom,
                    ),
                  ),
                  children: [
                    TileLayer(
                      urlTemplate:
                          'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                      userAgentPackageName: 'com.safezone.safezone',
                      maxZoom: 19,
                      maxNativeZoom: 19,
                    ),
                    AnimatedBuilder(
                      // Solo se redibujan los círculos animados; el mapa y
                      // los marcadores no se reconstruyen por frame.
                      animation: Listenable.merge([
                        _userPulseController,
                        _sosBlinkController,
                      ]),
                      builder: (context, child) {
                        final pulse = _userPulseScale.value;
                        final sosOpacity = _sosBlinkOpacity.value;
                        final sosActive = _sosService.isActive;
                        final userLat = _displayUserLat;
                        final userLng = _displayUserLng;
                        final dotColor = _userDotColor();
                        final circles = <CircleMarker>[];

                        // Pulso permanente alrededor del punto del usuario.
                        if (userLat != null && userLng != null && !sosActive) {
                          circles.add(
                            CircleMarker(
                              point: LatLng(userLat, userLng),
                              radius: 8 + pulse * 14,
                              useRadiusInMeter: true,
                              color: dotColor.withValues(
                                alpha: 0.30 * _userPulseOpacity.value,
                              ),
                              borderColor: Colors.transparent,
                              borderStrokeWidth: 0,
                            ),
                          );
                        }

                        // Parpadeo S.O.S. propio: halo rojo animado.
                        if (sosActive && userLat != null && userLng != null) {
                          circles.add(
                            CircleMarker(
                              point: LatLng(userLat, userLng),
                              radius: 18 + sosOpacity * 22,
                              useRadiusInMeter: true,
                              color: AppTheme.sosRed.withValues(
                                alpha: 0.35 * sosOpacity,
                              ),
                              borderColor: AppTheme.sosRed.withValues(
                                alpha: 0.8 * sosOpacity,
                              ),
                              borderStrokeWidth: 2,
                            ),
                          );
                        }

                        // S.O.S. de otros vecinos: círculo rojo por alerta.
                        for (final alert
                            in _sosRealtimeService.activeAlerts.value) {
                          circles.add(
                            CircleMarker(
                              point: LatLng(alert.latitude, alert.longitude),
                              radius: 34 + sosOpacity * 24,
                              useRadiusInMeter: true,
                              color: AppTheme.sosRed.withValues(
                                alpha: 0.30 * (0.55 + sosOpacity * 0.45),
                              ),
                              borderColor: AppTheme.sosRed,
                              borderStrokeWidth: 2,
                            ),
                          );
                        }

                        return CircleLayer(circles: circles);
                      },
                    ),
                    MarkerLayer(markers: markers),
                    RichAttributionWidget(
                      alignment: AttributionAlignment.bottomRight,
                      showFlutterMapAttribution: false,
                      attributions: [
                        TextSourceAttribution(
                          '© OpenStreetMap contributors',
                          onTap: () => launchUrl(
                            Uri.parse(
                              'https://www.openstreetmap.org/copyright',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                // === LEYENDA DE CATEGORÍAS (SOLO REPORTES, MOVIBLE) ===
                // Solo categorías para que no se mezcle con colores de
                // antigüedad. El vecino puede arrastrarla y cambiar su tamaño.
                Positioned(
                  left: _legendOffset.dx,
                  top: _legendOffset.dy,
                  child: _buildCategoryLegend(context),
                ),

                // === BOTON ZONA SEGURA ===
                Positioned(
                  left: 16,
                  bottom: 72,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FloatingActionButton.small(
                        heroTag: 'safe_checkin',
                        onPressed: _isCheckingIn ? null : _doSafeCheckin,
                        backgroundColor: const Color(
                          0xFF4CAF50,
                        ).withValues(alpha: 0.85),
                        child: _isCheckingIn
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(
                                Icons.check_circle_outline,
                                color: Colors.white,
                                size: 22,
                              ),
                      ),
                      const SizedBox(height: 4),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF4CAF50).withValues(alpha: 0.8),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Text(
                          'Zona segura',
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // === BOTON MI UBICACION ===
                Positioned(
                  right: 16,
                  bottom: 120,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FloatingActionButton.small(
                        heroTag: 'recenter',
                        onPressed: _isLocatingUser ? null : _recenterMap,
                        backgroundColor:
                            (_userLat != null
                                    ? const Color(0xFF2196F3)
                                    : (isDark ? Colors.white : Colors.black))
                                .withValues(alpha: 0.75),
                        child: _isLocatingUser
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : Icon(
                                _userLat != null
                                    ? Icons.my_location
                                    : Icons.location_searching,
                                color: isDark ? Colors.black87 : Colors.white,
                                size: 20,
                              ),
                      ),
                      const SizedBox(height: 4),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: (isDark ? Colors.white : Colors.black)
                              .withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          _userLat != null ? 'Mi ubicacion' : 'Centrar',
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w600,
                            color: isDark ? Colors.black87 : Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // === PANEL DE DATOS DE LA ZONA ACTUAL ===
                // Muestra la zona donde está el usuario, su nombre, la cantidad
                // de reportes activos y su gravedad (toque para ver detalle).
                if (_currentZone != null)
                  Positioned(
                    top: 8,
                    left: 12,
                    right: 12,
                    child: _buildZoneInfoPanel(isDark),
                  ),

                // === CARGA INICIAL ===
                if (_isLoading)
                  Container(
                    color: Colors.black.withValues(alpha: 0.2),
                    child: const Center(child: CircularProgressIndicator()),
                  ),

                // === BANNER DE ERROR ===
                if (_streamError && _reports.isEmpty)
                  Positioned(
                    top: 8,
                    left: 12,
                    right: 12,
                    child: Material(
                      elevation: 4,
                      borderRadius: BorderRadius.circular(12),
                      color: Colors.orange.shade50,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.orange.shade200),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.cloud_off,
                              size: 18,
                              color: Colors.orange.shade700,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Sin conexión. Los reportes aparecerán cuando haya conexión.',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.orange.shade800,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}

/// Pin de reporte dibujado como widget (antes era un bitmap de Google Maps).
class _BalloonPinMarker extends StatelessWidget {
  final Color color;
  final IconData icon;
  final Color iconColor;

  const _BalloonPinMarker({
    required this.color,
    required this.icon,
    this.iconColor = Colors.white,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 46,
      height: 56,
      child: Stack(
        alignment: Alignment.topCenter,
        children: [
          CustomPaint(
            size: const Size(46, 56),
            painter: _BalloonPinPainter(color: color),
          ),
          // Disco interior que separa el icono del color del pin.
          Positioned(
            top: 7,
            child: Container(
              width: 27,
              height: 27,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.22),
                shape: BoxShape.circle,
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.45),
                  width: 1.2,
                ),
              ),
            ),
          ),
          Positioned(top: 9, child: Icon(icon, color: iconColor, size: 21)),
        ],
      ),
    );
  }
}

/// Pin de reporte con parpadeo opcional cuando el reporte acaba de entrar.
class _ReportPinMarker extends StatelessWidget {
  final Color color;
  final IconData icon;
  final Color iconColor;
  final Animation<double>? blink;

  const _ReportPinMarker({
    required this.color,
    required this.icon,
    required this.iconColor,
    this.blink,
  });

  @override
  Widget build(BuildContext context) {
    final pin = _BalloonPinMarker(
      color: color,
      icon: icon,
      iconColor: iconColor,
    );
    final animation = blink;
    if (animation == null) return pin;

    return AnimatedBuilder(
      animation: animation,
      child: pin,
      builder: (context, child) {
        final value = animation.value;
        return Opacity(
          opacity: 0.55 + value * 0.45,
          child: Transform.scale(scale: 0.92 + value * 0.18, child: child),
        );
      },
    );
  }
}

/// Punto sólido con borde blanco e icono opcional (POI, usuario, S.O.S.).
class _DotMarker extends StatelessWidget {
  final Color color;
  final IconData? icon;
  final double radius;

  const _DotMarker({required this.color, this.icon, this.radius = 10});

  @override
  Widget build(BuildContext context) {
    final size = radius * 2 + 4;
    return Center(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 2),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.28),
              blurRadius: 5,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: icon == null
            ? null
            : Icon(
                icon,
                color: color.computeLuminance() > 0.6
                    ? Colors.black87
                    : Colors.white,
                size: radius * 0.95,
              ),
      ),
    );
  }
}

/// Etiqueta de zona (rect redondeado con borde del color de la zona).
class _ZoneLabelMarker extends StatelessWidget {
  final String text;
  final Color color;

  const _ZoneLabelMarker({required this.text, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 84,
      height: 26,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color, width: 2),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }
}

/// Dibuja el pin tipo globo con sombra y borde blanco.
class _BalloonPinPainter extends CustomPainter {
  final Color color;

  _BalloonPinPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final headRadius = w * 0.34;
    final headCenter = Offset(w / 2, headRadius + 4);
    final tailTip = Offset(w / 2, h);

    // Cabeza circular
    final head = ui.Path()
      ..addOval(Rect.fromCircle(center: headCenter, radius: headRadius));

    // Punta (triángulo suavizado que baja hasta el suelo)
    final tail = ui.Path()
      ..moveTo(
        headCenter.dx - headRadius * 0.7,
        headCenter.dy + headRadius * 0.7,
      )
      ..quadraticBezierTo(
        headCenter.dx - headRadius * 0.35,
        h - 12,
        tailTip.dx,
        tailTip.dy,
      )
      ..quadraticBezierTo(
        headCenter.dx + headRadius * 0.35,
        h - 12,
        headCenter.dx + headRadius * 0.7,
        headCenter.dy + headRadius * 0.7,
      )
      ..close();

    // Unir cabeza + punta en un solo path
    final balloon = ui.Path.combine(ui.PathOperation.union, head, tail);

    // Sombra proyectada (estilo Google Maps)
    canvas.save();
    canvas.translate(0, 2);
    canvas.drawShadow(balloon, Colors.black54, 4, true);
    canvas.restore();

    // Halo exterior suave del color de la categoría.
    canvas.drawCircle(
      headCenter,
      headRadius + 3,
      Paint()..color = color.withValues(alpha: 0.22),
    );

    // Relleno con degradado (más vivo que un color plano).
    final lighter = Color.lerp(color, Colors.white, 0.38) ?? color;
    final darker = Color.lerp(color, Colors.black, 0.28) ?? color;
    canvas.drawPath(
      balloon,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(w * 0.18, 0),
          Offset(w * 0.82, h * 0.9),
          [lighter, darker],
          [0.0, 1.0],
        ),
    );

    // Brillo superior para dar volumen.
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(headCenter.dx, headCenter.dy - headRadius * 0.35),
        width: headRadius * 1.15,
        height: headRadius * 0.7,
      ),
      Paint()..color = Colors.white.withValues(alpha: 0.16),
    );

    // Borde blanco
    canvas.drawPath(
      balloon,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5,
    );
  }

  @override
  bool shouldRepaint(_BalloonPinPainter oldDelegate) =>
      oldDelegate.color != color;
}

// ================================================================
// WIDGET: ITEM DE LEYENDA
// ================================================================
class _LegendItem extends StatelessWidget {
  final Color color;
  final IconData icon;
  final String label;
  final int count;
  final double scale;

  const _LegendItem({
    required this.color,
    required this.icon,
    required this.label,
    required this.count,
    required this.scale,
  });

  @override
  Widget build(BuildContext context) {
    final size = 20.0 * scale;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 2.5 * scale),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.16),
              shape: BoxShape.circle,
              border: Border.all(color: color, width: 1.4),
            ),
            child: Icon(icon, size: size * 0.62, color: color),
          ),
          SizedBox(width: 7 * scale),
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5 * scale,
              fontWeight: FontWeight.w600,
            ),
          ),
          SizedBox(width: 5 * scale),
          Container(
            padding: EdgeInsets.symmetric(
              horizontal: 5 * scale,
              vertical: 1 * scale,
            ),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(7 * scale),
            ),
            child: Text(
              '$count',
              style: TextStyle(
                fontSize: 9 * scale,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LegendIconButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final double scale;
  final VoidCallback onTap;

  const _LegendIconButton({
    required this.icon,
    required this.tooltip,
    required this.scale,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final size = 22.0 * scale;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(size / 2),
        child: SizedBox(
          width: size,
          height: size,
          child: Icon(icon, size: size * 0.72, color: Colors.grey),
        ),
      ),
    );
  }
}
