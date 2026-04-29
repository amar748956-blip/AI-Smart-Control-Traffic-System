import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show kIsWeb;
// ── Constants ─────────────────────────────────────────────────────────────────
const _kTomTomKey = 'RVVZGkr5whdtrMBxkJPZvmLS3nV20Pc0';

// Premium color palette
const kBg = Color(0xFF0A0E1A);
const kCard = Color(0xFF111827);
const kCardBorder = Color(0xFF1E293B);
const kAccent = Color(0xFF2563EB);   // Blue
const kGreen = Color(0xFF10B981);    // Emerald
const kWarn = Color(0xFFF59E0B);     // Amber
const kDanger = Color(0xFFEF4444);   // Red
const kBlue = Color(0xFF3B82F6);     // Light Blue
const kText = Color(0xFFF8FAFC);
const kTextSub = Color(0xFF94A3B8);

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
  ));
  if (!kIsWeb) {
    try {
      await Firebase.initializeApp();
    } catch (e) {
      print("Firebase init failed: $e");
    }
  } else {
    print("Skipping Firebase init on Web since options are missing");
  }
  runApp(const VeloSyncApp());
}

class VeloSyncApp extends StatelessWidget {
  const VeloSyncApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'VeloSync AI',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: kBg,
        colorScheme: const ColorScheme.dark(primary: kAccent),
      ),
      home: const VeloSyncUI(),
    );
  }
}

// ── Models ────────────────────────────────────────────────────────────────────

class SignalInfo {
  final String id;
  final String name;       // "Signal A"
  final String chaurah;    // OSM name or "Intersection X"
  final LatLng pos;
  final int routeIndex;
  String phase;            // 'red' | 'green' | 'yellow'
  int waitSec;
  double? speedRatio;      // TomTom data

  SignalInfo({
    required this.id,
    required this.name,
    required this.chaurah,
    required this.pos,
    required this.routeIndex,
    this.phase = 'red',
    this.waitSec = 45,
    this.speedRatio,
  });

  String get densityLabel {
    if (speedRatio == null) return phase == 'red' ? 'Heavy' : phase == 'yellow' ? 'Moderate' : 'Light';
    if (speedRatio! > 0.75) return 'Light Traffic';
    if (speedRatio! > 0.45) return 'Moderate Traffic';
    return 'Heavy Traffic';
  }

  Color get color => phase == 'green' ? kGreen : phase == 'yellow' ? kWarn : kDanger;
  String get emoji => phase == 'green' ? '🟢' : phase == 'yellow' ? '🟡' : '🔴';
}

class RouteInfo {
  final int idx;
  final List<LatLng> polyline;
  final double distKm;
  final int durationMin;
  List<SignalInfo> signals;

  RouteInfo({
    required this.idx,
    required this.polyline,
    required this.distKm,
    required this.durationMin,
    this.signals = const [],
  });

  int get redCount => signals.where((s) => s.phase == 'red').length;
  int get greenCount => signals.where((s) => s.phase == 'green').length;
  int get yellowCount => signals.where((s) => s.phase == 'yellow').length;
  double get avgSpeedKmh => distKm / (durationMin / 60.0);
  int get score => durationMin * 60 + redCount * 40 + yellowCount * 10;

  Color get lineColor => [
    kAccent,
    kWarn,
    const Color(0xFF8B5CF6),
  ][idx.clamp(0, 2)];

  String get routeLabel => ['Route A', 'Route B', 'Route C'][idx.clamp(0, 2)];

  String get trafficLabel {
    if (signals.isEmpty) return 'Calculating...';
    if (redCount > signals.length ~/ 2) return 'Heavy Traffic';
    if (yellowCount > signals.length ~/ 2) return 'Moderate Traffic';
    return 'Clear Route';
  }
}

// ── Helpers ───────────────────────────────────────────────────────────────────

double _haversineKm(LatLng a, LatLng b) {
  const r = 6371.0;
  final dLat = (b.latitude - a.latitude) * math.pi / 180;
  final dLon = (b.longitude - a.longitude) * math.pi / 180;
  final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(a.latitude * math.pi / 180) *
          math.cos(b.latitude * math.pi / 180) *
          math.sin(dLon / 2) *
          math.sin(dLon / 2);
  return 2 * r * math.asin(math.sqrt(h));
}

double _ptToSegKm(LatLng p, LatLng a, LatLng b) {
  final dx = b.longitude - a.longitude;
  final dy = b.latitude - a.latitude;
  if (dx == 0 && dy == 0) return _haversineKm(p, a);
  final t = ((p.longitude - a.longitude) * dx + (p.latitude - a.latitude) * dy) /
      (dx * dx + dy * dy);
  final tc = t.clamp(0.0, 1.0);
  return _haversineKm(p, LatLng(a.latitude + tc * dy, a.longitude + tc * dx));
}

String _formatDist(double km) =>
    km < 1 ? '${(km * 1000).round()} m' : '${km.toStringAsFixed(1)} km';

String _formatDur(int min) {
  if (min < 60) return '${min} min';
  return '${min ~/ 60}h ${min % 60}m';
}

// ── Overpass API – Real traffic signals ───────────────────────────────────────
Future<List<SignalInfo>> _fetchRealSignals(List<LatLng> pts, int routeIdx) async {
  if (pts.length < 2) return [];

  double s = pts.first.latitude, n = s, w = pts.first.longitude, e = w;
  for (final p in pts) {
    if (p.latitude < s) s = p.latitude;
    if (p.latitude > n) n = p.latitude;
    if (p.longitude < w) w = p.longitude;
    if (p.longitude > e) e = p.longitude;
  }
  const buf = 0.004;
  s -= buf; n += buf; w -= buf; e += buf;

  final query = '[out:json][timeout:30];node["highway"="traffic_signals"]($s,$w,$n,$e);out body;';
  final uri = Uri.parse(
      'https://overpass-api.de/api/interpreter?data=${Uri.encodeComponent(query)}');

  try {
    final res = await http
        .get(uri, headers: {'User-Agent': 'VeloSyncTrafficApp/2.0'})
        .timeout(const Duration(seconds: 20));

    if (res.statusCode != 200) return _fallback(pts, routeIdx);

    final elements = (jsonDecode(res.body)['elements'] as List?) ?? [];
    if (elements.isEmpty) return _fallback(pts, routeIdx);

    final rng = math.Random();
    const states = ['red', 'green', 'yellow'];
    final found = <SignalInfo>[];
    int n2 = 1;

    for (final el in elements) {
      final lat = (el['lat'] as num).toDouble();
      final lon = (el['lon'] as num).toDouble();
      final nodePos = LatLng(lat, lon);

      // Only keep nodes within 60m of route
      bool near = false;
      for (int i = 0; i < pts.length - 1; i++) {
        if (_ptToSegKm(nodePos, pts[i], pts[i + 1]) < 0.06) {
          near = true;
          break;
        }
      }
      if (!near) continue;

      final tags = (el['tags'] as Map?) ?? {};
      final rawName = tags['name'] ??
          tags['name:en'] ??
          tags['name:hi'] ??
          tags['ref'] ??
          '';
      final chaurah =
          rawName.toString().isNotEmpty ? rawName.toString() : 'Intersection ${String.fromCharCode(64 + n2)}';

      found.add(SignalInfo(
        id: '${routeIdx}_$n2',
        name: 'Signal ${String.fromCharCode(64 + n2)}',
        chaurah: chaurah,
        pos: nodePos,
        routeIndex: routeIdx,
        phase: states[rng.nextInt(3)],
        waitSec: 20 + rng.nextInt(50),
      ));
      n2++;
      if (n2 > 12) break;
    }

    return found.isEmpty ? _fallback(pts, routeIdx) : found;
  } catch (_) {
    return _fallback(pts, routeIdx);
  }
}

List<SignalInfo> _fallback(List<LatLng> pts, int routeIdx) {
  final rng = math.Random();
  const states = ['red', 'green', 'yellow'];
  final signals = <SignalInfo>[];
  final count = math.min(6, (pts.length / 15).floor());
  final step = pts.length ~/ (count + 1);
  for (int i = 1; i <= count; i++) {
    final idx = i * step;
    if (idx >= pts.length) break;
    signals.add(SignalInfo(
      id: '${routeIdx}_$i',
      name: 'Signal ${String.fromCharCode(64 + i)}',
      chaurah: 'Chaurah ${String.fromCharCode(64 + i)}',
      pos: pts[idx],
      routeIndex: routeIdx,
      phase: states[rng.nextInt(3)],
      waitSec: 20 + rng.nextInt(50),
    ));
  }
  return signals;
}

// ── Search helpers ────────────────────────────────────────────────────────────
enum _SearchField { none, from, to, general }

String _nominatimUrl(String q, LatLng? c, [int limit = 6]) {
  final enc = Uri.encodeComponent(q);
  var url =
      'https://nominatim.openstreetmap.org/search?q=$enc&format=json&limit=$limit&addressdetails=1&countrycodes=in';
  if (c != null) {
    url += '&viewbox=${c.longitude - 0.4},${c.latitude - 0.4},${c.longitude + 0.4},${c.latitude + 0.4}&bounded=0';
  }
  return url;
}

// ── Main Screen ───────────────────────────────────────────────────────────────
class VeloSyncUI extends StatefulWidget {
  const VeloSyncUI({super.key});
  @override
  State<VeloSyncUI> createState() => _State();
}

class _State extends State<VeloSyncUI> with TickerProviderStateMixin {
  final _mapCtrl = MapController();

  // Search
  final _fromCtrl = TextEditingController();
  final _toCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();
  final _fromFocus = FocusNode();
  final _toFocus = FocusNode();
  final _searchFocus = FocusNode();
  LatLng? _fromLoc;
  String _fromName = '';
  LatLng? _toLoc;
  String _toName = '';
  _SearchField _field = _SearchField.none;
  List<dynamic> _suggestions = [];
  List<dynamic> _nearbyPlaces = [];
  bool _isRoutingMode = false;
  bool _searching = false;
  Timer? _debounce;

  // GPS
  LatLng? _myLoc;
  late AnimationController _pulseCtrl;
  late Animation<double> _pulseAnim;

  // Routes
  List<RouteInfo> _routes = [];
  int _selRoute = 0;
  bool _loadingRoute = false;

  // Map mode
  bool _is3D = false;

  // Firebase
  int _liveCount = 0;
  String _liveStatus = '';

  // Signal cycle
  Timer? _sigTimer;

  // Tapped signal for detail
  SignalInfo? _tappedSignal;

  LatLng get _origin => _fromLoc ?? _myLoc ?? const LatLng(22.7196, 75.8577);
  RouteInfo? get _selRouteObj =>
      _routes.isEmpty ? null : _routes.firstWhere((r) => r.idx == _selRoute, orElse: () => _routes.first);

  @override
  void initState() {
    super.initState();
    _pulseCtrl = AnimationController(vsync: this, duration: const Duration(seconds: 2))..repeat();
    _pulseAnim = Tween(begin: 1.0, end: 2.0).animate(CurvedAnimation(parent: _pulseCtrl, curve: Curves.easeInOut));
    _getLocation();
    _listenFirebase();
    _startSignalCycle();
    _fromFocus.addListener(() { if (_fromFocus.hasFocus) setState(() => _field = _SearchField.from); });
    _toFocus.addListener(() { if (_toFocus.hasFocus) setState(() => _field = _SearchField.to); });
    _searchFocus.addListener(() { if (_searchFocus.hasFocus) setState(() => _field = _SearchField.general); });
  }

  Future<void> _getLocation() async {
    try {
      var p = await Geolocator.checkPermission();
      if (p == LocationPermission.denied) p = await Geolocator.requestPermission();
      if (p == LocationPermission.deniedForever) return;
      final pos = await Geolocator.getCurrentPosition(desiredAccuracy: LocationAccuracy.high);
      setState(() => _myLoc = LatLng(pos.latitude, pos.longitude));
      _mapCtrl.move(_myLoc!, 15);
    } catch (_) {}
  }

  void _listenFirebase() {
    if (kIsWeb) return;
    try {
      FirebaseDatabase.instance.ref('traffic_status').onValue.listen((e) {
        final v = e.snapshot.value;
        if (v is Map) {
          final d = Map<dynamic, dynamic>.from(v);
          setState(() {
            _liveCount = (d['count'] ?? 0) as int;
            _liveStatus = (d['status'] ?? '') as String;
          });
        }
      }, onError: (_) {});
    } catch (_) {}
  }

  void _startSignalCycle() {
    const phases = ['red', 'green', 'yellow', 'green', 'red', 'yellow'];
    int i = 0;
    _sigTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      setState(() {
        for (final r in _routes) {
          for (int s = 0; s < r.signals.length; s++) {
            final sig = r.signals[s];
            if (sig.speedRatio == null) {
              sig.phase = phases[(i + s) % phases.length];
              sig.waitSec = sig.phase == 'red'
                  ? 20 + math.Random().nextInt(40)
                  : sig.phase == 'yellow'
                      ? 5 + math.Random().nextInt(10)
                      : 0;
            }
          }
        }
        i = (i + 1) % phases.length;
      });
    });
  }

  // ── Searching ──────────────────────────────────────────────────────────────
  void _search(String q, _SearchField f) {
    _debounce?.cancel();
    if (q.trim().length < 2) { setState(() => _suggestions = []); return; }
    _debounce = Timer(const Duration(milliseconds: 350), () => _doSearch(q, f));
  }

  Future<void> _doSearch(String q, _SearchField f) async {
    setState(() => _searching = true);
    try {
      String processedQuery = q.toLowerCase().replaceAll('near me', '').replaceAll('around me', '').trim();
      if (processedQuery.isEmpty) processedQuery = q;

      final res = await http.get(Uri.parse(_nominatimUrl(processedQuery, _myLoc ?? _fromLoc, f == _SearchField.general ? 15 : 6)),
          headers: {'User-Agent': 'VeloSyncApp/2.0'});
      if (res.statusCode == 200) {
        var list = jsonDecode(res.body) as List;
        final center = _myLoc ?? _fromLoc;
        if (center != null) {
          list.sort((a, b) => _haversineKm(center, LatLng(double.parse(a['lat']), double.parse(a['lon'])))
              .compareTo(_haversineKm(center, LatLng(double.parse(b['lat']), double.parse(b['lon'])))));
        }
        setState(() {
          if (f == _SearchField.general) {
            _nearbyPlaces = list;
            _suggestions = list;
          } else {
            _suggestions = list;
          }
        });
      }
    } catch (_) {} finally {
      setState(() => _searching = false);
    }
  }

  Future<void> _pick(dynamic r) async {
    final loc = LatLng(double.parse(r['lat']), double.parse(r['lon']));
    final parts = (r['display_name'] as String).split(',');
    final name = parts.take(2).join(', ').trim();
    if (_field == _SearchField.from) {
      setState(() { _fromLoc = loc; _fromName = name; _fromCtrl.text = name; _suggestions = []; _field = _SearchField.none; });
      _fromFocus.unfocus();
    } else {
      setState(() { _toLoc = loc; _toName = name; _toCtrl.text = name; _suggestions = []; _field = _SearchField.none; });
      _toFocus.unfocus();
    }
    if (_toLoc != null) await _fetchRoutes(_origin, _toLoc!);
  }

  Future<void> _pickGeneral(dynamic r) async {
    final loc = LatLng(double.parse(r['lat']), double.parse(r['lon']));
    final parts = (r['display_name'] as String).split(',');
    final name = parts.take(2).join(', ').trim();
    
    setState(() {
       _toLoc = loc; 
       _toName = name; 
       _toCtrl.text = name; 
       _isRoutingMode = true; 
       _nearbyPlaces = []; 
       _searchCtrl.clear();
       _field = _SearchField.none;
    });
    if (_origin != null && _toLoc != null) await _fetchRoutes(_origin, _toLoc!);
  }

  // ── OSRM Routes ────────────────────────────────────────────────────────────
  Future<void> _fetchRoutes(LatLng from, LatLng to) async {
    setState(() { _loadingRoute = true; _routes = []; });
    try {
      final url =
          'http://router.project-osrm.org/route/v1/driving/${from.longitude},${from.latitude};${to.longitude},${to.latitude}?alternatives=true&overview=full&geometries=geojson';
      final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 15));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final raw = data['routes'] as List;
        final options = <RouteInfo>[];

        for (int ri = 0; ri < raw.length && ri < 3; ri++) {
          final r = raw[ri];
          final pts = (r['geometry']['coordinates'] as List)
              .map((c) => LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble()))
              .toList();
          options.add(RouteInfo(
            idx: ri,
            polyline: pts,
            distKm: (r['distance'] as num) / 1000,
            durationMin: ((r['duration'] as num) / 60).round(),
          ));
        }
        options.sort((a, b) => a.durationMin.compareTo(b.durationMin));
        final routes = List.generate(options.length, (i) => RouteInfo(
              idx: i,
              polyline: options[i].polyline,
              distKm: options[i].distKm,
              durationMin: options[i].durationMin,
            ));

        setState(() { _routes = routes; _selRoute = 0; _loadingRoute = false; });

        if (routes.isNotEmpty && routes[0].polyline.isNotEmpty) {
          _mapCtrl.fitCamera(CameraFit.bounds(
              bounds: LatLngBounds.fromPoints(routes[0].polyline),
              padding: const EdgeInsets.fromLTRB(40, 140, 40, 230)));
        }

        // Fetch real signals for each route (async)
        for (final route in routes) {
          _fetchRealSignals(route.polyline, route.idx).then((sigs) {
            setState(() => route.signals = sigs);
          });
        }
        // Fetch TomTom for best route
        _fetchTomTom(routes[0]);
      }
    } catch (err) {
      final dist = _haversineKm(from, to);
      setState(() {
        _routes = [RouteInfo(idx: 0, polyline: [from, to], distKm: dist, durationMin: (dist / 30 * 60).round())];
        _loadingRoute = false;
      });
    }
  }

  Future<void> _fetchTomTom(RouteInfo route) async {
    for (final sig in route.signals) {
      try {
        final url =
            'https://api.tomtom.com/traffic/services/4/flowSegmentData/relative0/10/json?point=${sig.pos.latitude},${sig.pos.longitude}&key=$_kTomTomKey';
        final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 8));
        if (res.statusCode == 200) {
          final flow = jsonDecode(res.body)['flowSegmentData'];
          final cur = (flow['currentSpeed'] as num).toDouble();
          final free = (flow['freeFlowSpeed'] as num).toDouble();
          final ratio = free > 0 ? cur / free : 1.0;
          setState(() {
            sig.speedRatio = ratio;
            sig.phase = ratio > 0.75 ? 'green' : ratio > 0.45 ? 'yellow' : 'red';
            sig.waitSec = ratio > 0.75 ? 0 : (30 + (1 - ratio) * 60).round().clamp(0, 90);
          });
        }
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 200));
    }
  }

  @override
  void dispose() {
    _pulseCtrl.dispose(); _sigTimer?.cancel(); _debounce?.cancel();
    _fromCtrl.dispose(); _toCtrl.dispose(); _fromFocus.dispose(); _toFocus.dispose();
    _searchCtrl.dispose(); _searchFocus.dispose();
    super.dispose();
  }

  // ── BUILD ──────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final hasSuggestions = _suggestions.isNotEmpty;
    final hasRoute = _routes.isNotEmpty;
    final route = _selRouteObj;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: kBg,
        body: Stack(children: [

          // ── Map ─────────────────────────────────────────────────────────
          Positioned.fill(
            child: FlutterMap(
              mapController: _mapCtrl,
              options: MapOptions(
                initialCenter: const LatLng(22.7196, 75.8577),
                initialZoom: 14.5,
                minZoom: 4,
                maxZoom: 19,
                onTap: (_, __) => setState(() { _suggestions = []; _tappedSignal = null; _field = _SearchField.none; _fromFocus.unfocus(); _toFocus.unfocus(); }),
              ),
              children: [
                // Map tiles
                TileLayer(
                  urlTemplate: _is3D
                      ? 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}'
                      : 'https://{s}.basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}.png',
                  subdomains: _is3D ? const [] : const ['a', 'b', 'c', 'd'],
                  userAgentPackageName: 'com.example.traffic_app',
                ),
                // Unselected routes (ghost lines)
                PolylineLayer(polylines: [
                  ..._routes.where((r) => r.idx != _selRoute).map((r) => Polyline(
                        points: r.polyline,
                        color: r.lineColor.withOpacity(0.25),
                        strokeWidth: 4,
                        borderColor: Colors.black.withOpacity(0.1),
                        borderStrokeWidth: 1,
                      )),
                  // Selected route with glow effect
                  if (hasRoute && route != null) ...[
                    Polyline(points: route.polyline, color: route.lineColor.withOpacity(0.3), strokeWidth: 10),
                    Polyline(points: route.polyline, color: route.lineColor, strokeWidth: 5),
                  ],
                ]),
                // Markers
                MarkerLayer(markers: [
                  // My location pulse
                  if (_myLoc != null)
                    Marker(
                      point: _myLoc!,
                      width: 48, height: 48,
                      child: AnimatedBuilder(
                        animation: _pulseAnim,
                        builder: (_, __) => Stack(alignment: Alignment.center, children: [
                          Container(
                            width: 48 * _pulseAnim.value / 2,
                            height: 48 * _pulseAnim.value / 2,
                            decoration: BoxDecoration(
                              color: kBlue.withOpacity(0.15 / _pulseAnim.value),
                              shape: BoxShape.circle,
                            ),
                          ),
                          Container(
                            width: 16, height: 16,
                            decoration: BoxDecoration(
                              color: kBlue, shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2.5),
                              boxShadow: [BoxShadow(color: kBlue.withOpacity(0.6), blurRadius: 10)],
                            ),
                          ),
                        ]),
                      ),
                    ),
                  // From pin
                  if (_fromLoc != null)
                    _buildPin(_fromLoc!, kAccent, Icons.radio_button_checked, _fromName.split(',').first),
                  // Signal markers – only selected route
                  if (hasRoute && route != null)
                    ...route.signals.map((sig) {
                      final isSelected = _tappedSignal?.id == sig.id;
                      return Marker(
                          point: sig.pos, width: isSelected ? 36 : 28, height: isSelected ? 56 : 44,
                          child: GestureDetector(
                            onTap: () {
                              setState(() => _tappedSignal = sig);
                              _showSignalSheet(sig);
                            },
                            child: AnimatedScale(
                              scale: isSelected ? 1.2 : 1.0,
                              duration: const Duration(milliseconds: 300),
                              curve: Curves.easeOutBack,
                              child: _TrafficLightMarker(sig: sig),
                            ),
                          ),
                        );
                    }),
                  // Destination pin
                  if (_toLoc != null)
                    _buildPin(_toLoc!, kDanger, Icons.place, _toName.split(',').first),
                  // Nearby Places pins
                  if (!_isRoutingMode)
                    ..._nearbyPlaces.map((r) {
                      final pt = LatLng(double.parse(r['lat']), double.parse(r['lon']));
                      final parts = (r['display_name'] as String).split(',');
                      final name = parts.first.trim();
                      return Marker(
                        point: pt, width: 60, height: 56,
                        child: GestureDetector(
                          onTap: () => _pickGeneral(r),
                          child: Column(mainAxisSize: MainAxisSize.min, children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                              decoration: BoxDecoration(color: Colors.purple, borderRadius: BorderRadius.circular(4)),
                              child: Text(name.isEmpty ? '...' : name.length > 12 ? '${name.substring(0, 12)}…' : name,
                                  style: const TextStyle(fontSize: 8, color: Colors.white, fontWeight: FontWeight.bold)),
                            ),
                            const Icon(Icons.location_on, color: Colors.purple, size: 26, shadows: [Shadow(color: Colors.black45, blurRadius: 6)]),
                          ]),
                        ),
                      );
                    }),
                ]),
              ],
            ),
          ),

          // ── TOP SEARCH BAR ───────────────────────────────────────────────
          SafeArea(
            child: Column(children: [
              _buildSearchBar(),
              if (hasSuggestions) _buildSuggestionList(),
            ]),
          ),

          // ── FAB buttons (right, above bottom panel) ──────────────────────
          if (!hasSuggestions || !_isRoutingMode)
            Positioned(
              right: 14,
              bottom: hasRoute ? 210 : 90,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                _Fab(
                  icon: _isRoutingMode ? Icons.close : Icons.directions,
                  onTap: () {
                    setState(() {
                      _isRoutingMode = !_isRoutingMode;
                      if (!_isRoutingMode) {
                        _routes = [];
                        _toLoc = null;
                        _toCtrl.clear();
                      }
                    });
                  },
                ),
                const SizedBox(height: 10),
                _Fab(icon: Icons.my_location_rounded, onTap: _getLocation),
                const SizedBox(height: 10),
                _3DFab(is3D: _is3D, onTap: () {
                  setState(() => _is3D = !_is3D);
                  if (_is3D) _mapCtrl.move(_mapCtrl.camera.center, math.max(16.0, _mapCtrl.camera.zoom));
                }),
              ]),
            ),

          // ── BOTTOM PANEL ─────────────────────────────────────────────────
          if (hasRoute && !hasSuggestions)
            Positioned(
              bottom: 0, left: 0, right: 0,
              child: _buildBottomPanel(route!),
            ),

          // ── Loading overlay ──────────────────────────────────────────────
          if (_loadingRoute)
            Positioned.fill(
              child: Container(
                color: Colors.black38,
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  const CircularProgressIndicator(color: kAccent, strokeWidth: 3),
                  const SizedBox(height: 14),
                  Text('Finding best routes...', style: GoogleFonts.poppins(color: kText, fontSize: 14)),
                ]),
              ),
            ),
        ]),
      ),
    );
  }

  // ── Marker pin helper ──────────────────────────────────────────────────────
  Marker _buildPin(LatLng pt, Color col, IconData icon, String label) {
    return Marker(
      point: pt, width: 60, height: 56,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
          decoration: BoxDecoration(color: col, borderRadius: BorderRadius.circular(4)),
          child: Text(label.isEmpty ? '...' : label.length > 12 ? '${label.substring(0, 12)}…' : label,
              style: const TextStyle(fontSize: 8, color: Colors.white, fontWeight: FontWeight.bold)),
        ),
        Icon(icon, color: col, size: 26, shadows: [Shadow(color: Colors.black45, blurRadius: 6)]),
      ]),
    );
  }

  // ── Search bar ────────────────────────────────────────────────────────────
  Widget _buildSearchBar() {
    if (!_isRoutingMode) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: Container(
          decoration: BoxDecoration(
            color: kCard,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: kCardBorder),
            boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 20, offset: const Offset(0, 4))],
          ),
          child: _sRow(Icons.search, kTextSub, _searchCtrl, _searchFocus, 'Search places nearby...',
              _field == _SearchField.general, (q) => _search(q, _SearchField.general), () {
            setState(() { _searchCtrl.clear(); _nearbyPlaces = []; _suggestions = []; });
          }, onSearch: () {
            FocusScope.of(context).unfocus();
            _debounce?.cancel();
            if (_searchCtrl.text.trim().length >= 2) _doSearch(_searchCtrl.text, _SearchField.general);
          }, trailing: _searching && _field == _SearchField.general
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: kAccent))
              : null),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Container(
        decoration: BoxDecoration(
          color: kCard,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: kCardBorder),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 20, offset: const Offset(0, 4))],
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _sRow(Icons.radio_button_checked, kAccent, _fromCtrl, _fromFocus,
              _fromLoc == null ? 'Current Location (GPS)' : _fromName,
              _field == _SearchField.from, (q) => _search(q, _SearchField.from), () {
            setState(() { _fromCtrl.clear(); _fromLoc = null; _fromName = ''; _routes = []; });
          }, onSearch: () {
            FocusScope.of(context).unfocus();
            _debounce?.cancel();
            if (_fromCtrl.text.trim().length >= 2) _doSearch(_fromCtrl.text, _SearchField.from);
          }, trailing: _fromLoc == null
              ? GestureDetector(onTap: _getLocation, child: const Icon(Icons.gps_fixed, color: kAccent, size: 16))
              : null),
          Container(height: 1, margin: const EdgeInsets.symmetric(horizontal: 12), color: kCardBorder),
          _sRow(Icons.place, kDanger, _toCtrl, _toFocus, 'Where to?',
              _field == _SearchField.to, (q) => _search(q, _SearchField.to), () {
            setState(() { _toCtrl.clear(); _toLoc = null; _toName = ''; _routes = []; });
          }, onSearch: () {
            FocusScope.of(context).unfocus();
            _debounce?.cancel();
            if (_toCtrl.text.trim().length >= 2) _doSearch(_toCtrl.text, _SearchField.to);
          }, trailing: _searching && _field == _SearchField.to
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: kAccent))
              : null),
        ]),
      ),
    );
  }

  Widget _sRow(IconData icon, Color col, TextEditingController ctrl, FocusNode focus,
      String hint, bool active, ValueChanged<String> onChange, VoidCallback onClear,
      {Widget? trailing, VoidCallback? onSearch}) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 0),
      child: Row(children: [
        Icon(icon, color: col, size: 16),
        const SizedBox(width: 10),
        Expanded(
          child: Stack(children: [
            TextField(
              controller: ctrl, focusNode: focus,
              style: GoogleFonts.poppins(color: kText, fontSize: 15, fontWeight: FontWeight.w500),
              textInputAction: TextInputAction.search,
              onSubmitted: (_) { if (onSearch != null) onSearch(); },
              onChanged: onChange,
              decoration: InputDecoration(
                hintText: hint,
                hintStyle: GoogleFonts.poppins(color: kTextSub, fontSize: 15, fontWeight: FontWeight.w500),
                border: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 14),
              ),
            ),
            if (ctrl.text.isEmpty && !active)
              IgnorePointer(child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Text(hint, style: GoogleFonts.poppins(color: kTextSub, fontSize: 15, fontWeight: FontWeight.w500), maxLines: 1, overflow: TextOverflow.ellipsis),
              )),
          ]),
        ),
        if (ctrl.text.isNotEmpty)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (onSearch != null) ...[
                GestureDetector(onTap: onSearch, child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(color: kAccent.withOpacity(0.2), borderRadius: BorderRadius.circular(6)),
                  child: const Icon(Icons.search, color: kAccent, size: 18),
                )),
                const SizedBox(width: 8),
              ],
              GestureDetector(onTap: onClear, child: const Icon(Icons.close, color: kTextSub, size: 20)),
            ],
          )
        else if (trailing != null) trailing,
      ]),
    );
  }

  // ── Suggestion list ───────────────────────────────────────────────────────
  Widget _buildSuggestionList() {
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 3, 12, 0),
      decoration: BoxDecoration(
        color: kCard, borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kCardBorder),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.6), blurRadius: 16)],
      ),
      child: Column(
        children: _suggestions.asMap().entries.map((entry) {
          final r = entry.value;
          final parts = (r['display_name'] as String).split(',');
          final main = parts.first.trim();
          final sub = parts.skip(1).take(2).join(', ').trim();
          final center = _myLoc ?? _fromLoc;
          final loc = LatLng(double.parse(r['lat']), double.parse(r['lon']));
          final dist = center != null ? _haversineKm(center, loc) : null;
          return InkWell(
            onTap: () {
              if (_field == _SearchField.general) {
                _pickGeneral(r);
              } else {
                _pick(r);
              }
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              child: Row(children: [
                Icon(_field == _SearchField.from ? Icons.radio_button_checked : Icons.location_on,
                    color: _field == _SearchField.from ? kAccent : kDanger, size: 16),
                const SizedBox(width: 10),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(main, style: GoogleFonts.poppins(fontSize: 13, color: kText, fontWeight: FontWeight.w500)),
                  if (sub.isNotEmpty)
                    Text(sub, style: GoogleFonts.poppins(fontSize: 11, color: kTextSub), maxLines: 1, overflow: TextOverflow.ellipsis),
                ])),
                if (dist != null)
                  Text(_formatDist(dist), style: GoogleFonts.poppins(fontSize: 11, color: dist < 20 ? kAccent : kTextSub)),
              ]),
            ),
          );
        }).toList(),
      ),
    );
  }

  // ── Bottom panel (Google Maps style) ──────────────────────────────────────
  Widget _buildBottomPanel(RouteInfo route) {
    return Container(
      decoration: BoxDecoration(
        color: kCard,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        border: Border(top: BorderSide(color: kCardBorder)),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.7), blurRadius: 24, offset: const Offset(0, -4))],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        // Drag handle
        Container(margin: const EdgeInsets.only(top: 10), width: 36, height: 4,
            decoration: BoxDecoration(color: kCardBorder, borderRadius: BorderRadius.circular(2))),

        // Route selector
        if (_routes.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Row(children: _routes.map((r) {
              final sel = r.idx == _selRoute;
              return Expanded(
                child: GestureDetector(
                  onTap: () => setState(() => _selRoute = r.idx),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    margin: EdgeInsets.only(right: r.idx < _routes.length - 1 ? 8 : 0),
                    padding: const EdgeInsets.symmetric(vertical: 7),
                    decoration: BoxDecoration(
                      color: sel ? r.lineColor.withOpacity(0.15) : kBg,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: sel ? r.lineColor : kCardBorder, width: sel ? 1.5 : 1),
                    ),
                    child: Column(children: [
                      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                        Container(width: 8, height: 8, decoration: BoxDecoration(color: r.lineColor, shape: BoxShape.circle)),
                        const SizedBox(width: 5),
                        Text(r.routeLabel, style: GoogleFonts.poppins(fontSize: 12, fontWeight: FontWeight.w600, color: sel ? r.lineColor : kTextSub)),
                        if (r.idx == 0) ...[
                          const SizedBox(width: 4),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                            decoration: BoxDecoration(color: kAccent.withOpacity(0.2), borderRadius: BorderRadius.circular(4)),
                            child: Text('BEST', style: GoogleFonts.poppins(fontSize: 8, color: kAccent, fontWeight: FontWeight.bold)),
                          ),
                        ],
                      ]),
                      Text('${r.distKm.toStringAsFixed(1)} km · ${r.durationMin} min',
                          style: GoogleFonts.poppins(fontSize: 10, color: kTextSub)),
                    ]),
                  ),
                ),
              );
            }).toList()),
          ),

        // Main info row (Google Maps style)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
          child: Row(children: [
            // ETA / Time
            Expanded(child: _infoTile('⏱', _formatDur(route.durationMin), 'ETA')),
            _divider(),
            // Distance
            Expanded(child: _infoTile('📍', _formatDist(route.distKm), 'Distance')),
            _divider(),
            // Avg speed
            Expanded(child: _infoTile('⚡', '${route.avgSpeedKmh.toStringAsFixed(0)} km/h', 'Avg Speed')),
            _divider(),
            // Traffic
            Expanded(child: _infoTile(
              route.redCount > 2 ? '🔴' : route.yellowCount > 1 ? '🟡' : '🟢',
              route.trafficLabel.split(' ').first,
              '${route.redCount} red signals',
            )),
          ]),
        ),

        // AI insight row
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: _buildAiInsight(route),
        ),
      ]),
    );
  }

  Widget _infoTile(String emoji, String val, String sub) {
    return Column(children: [
      Text(emoji, style: const TextStyle(fontSize: 18)),
      const SizedBox(height: 2),
      Text(val, style: GoogleFonts.poppins(fontSize: 14, fontWeight: FontWeight.bold, color: kText)),
      Text(sub, style: GoogleFonts.poppins(fontSize: 10, color: kTextSub)),
    ]);
  }

  Widget _divider() => Container(width: 1, height: 40, color: kCardBorder, margin: const EdgeInsets.symmetric(horizontal: 4));

  Widget _buildAiInsight(RouteInfo route) {
    final timeSaved = ((_routes.isNotEmpty && _routes.length > 1)
        ? _routes.last.durationMin - route.durationMin
        : 0);
    final liveText = _liveCount > 0 ? ' · 📷 $_liveCount vehicles live' : '';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [kAccent.withOpacity(0.12), kBlue.withOpacity(0.08)],
          begin: Alignment.centerLeft, end: Alignment.centerRight,
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kAccent.withOpacity(0.25)),
      ),
      child: Row(children: [
        const Text('🤖', style: TextStyle(fontSize: 20)),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
            timeSaved > 0
                ? '${route.routeLabel} saves ~${timeSaved}min vs other routes'
                : '${route.routeLabel} is your fastest option$liveText',
            style: GoogleFonts.poppins(fontSize: 12, fontWeight: FontWeight.w600, color: kAccent),
          ),
          Text(
            '${route.redCount} red · ${route.yellowCount} yellow · ${route.greenCount} green signals$liveText',
            style: GoogleFonts.poppins(fontSize: 10, color: kTextSub),
          ),
        ])),
      ]),
    );
  }

  // ── Signal detail bottom sheet ─────────────────────────────────────────────
  void _showSignalSheet(SignalInfo sig) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _SignalDetailSheet(sig: sig),
    ).whenComplete(() {
      if (mounted) setState(() => _tappedSignal = null);
    });
  }
}

// ── Traffic Light Marker ──────────────────────────────────────────────────────
class _TrafficLightMarker extends StatelessWidget {
  final SignalInfo sig;
  const _TrafficLightMarker({required this.sig});

  @override
  Widget build(BuildContext context) {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Container(
        width: 18, height: 36,
        decoration: BoxDecoration(
          color: const Color(0xFF1E2A3A),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: sig.color, width: 1.5),
          boxShadow: [BoxShadow(color: sig.color.withOpacity(0.5), blurRadius: 8)],
        ),
        child: Column(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          _dot(kDanger, sig.phase == 'red'),
          _dot(kWarn, sig.phase == 'yellow'),
          _dot(kGreen, sig.phase == 'green'),
        ]),
      ),
      Container(width: 2, height: 6, color: const Color(0xFF1E2A3A)),
    ]);
  }

  Widget _dot(Color c, bool on) => Container(
      width: 10, height: 10,
      decoration: BoxDecoration(
        color: on ? c : c.withOpacity(0.1), shape: BoxShape.circle,
        boxShadow: on ? [BoxShadow(color: c.withOpacity(0.8), blurRadius: 6)] : null,
      ));
}

// ── Signal Detail Bottom Sheet ────────────────────────────────────────────────
class _SignalDetailSheet extends StatelessWidget {
  final SignalInfo sig;
  const _SignalDetailSheet({required this.sig});

  @override
  Widget build(BuildContext context) {
    final col = sig.color;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      decoration: BoxDecoration(
        color: kCard,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: kCardBorder),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 20, offset: Offset(0, 10))],
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          // Drag handle
          Center(
            child: Container(width: 40, height: 4, decoration: BoxDecoration(color: kCardBorder, borderRadius: BorderRadius.circular(2))),
          ),
          const SizedBox(height: 16),
          // Header
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              width: 48, height: 48,
              decoration: BoxDecoration(
                color: col.withOpacity(0.15), shape: BoxShape.circle,
              ),
              child: Center(child: Text(sig.emoji, style: const TextStyle(fontSize: 24))),
            ),
            const SizedBox(width: 16),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(sig.name, style: GoogleFonts.poppins(fontSize: 18, fontWeight: FontWeight.bold, color: kText)),
              const SizedBox(height: 4),
              Text(sig.chaurah, style: GoogleFonts.poppins(fontSize: 13, color: kTextSub), maxLines: 1, overflow: TextOverflow.ellipsis),
            ])),
            IconButton(
              icon: const Icon(Icons.close, color: kTextSub),
              onPressed: () => Navigator.pop(context),
            ),
          ]),

          const SizedBox(height: 20),

          // Status & Timer
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              gradient: LinearGradient(colors: [col.withOpacity(0.2), col.withOpacity(0.05)]),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: col.withOpacity(0.3)),
            ),
            child: Row(children: [
              Icon(Icons.timer, color: col, size: 28),
              const SizedBox(width: 16),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${sig.phase.toUpperCase()} LIGHT', style: GoogleFonts.poppins(fontSize: 14, fontWeight: FontWeight.bold, color: col)),
                Text(
                  sig.phase == 'red' ? 'Wait ~${sig.waitSec} seconds'
                      : sig.phase == 'yellow' ? 'Clearing in ~${sig.waitSec}s' : '✅ Clear to go!',
                  style: GoogleFonts.poppins(fontSize: 13, color: kText),
                ),
              ])),
            ]),
          ),

          const SizedBox(height: 16),

          // Quick stats
          Row(children: [
            Expanded(child: _statCard(Icons.directions_car, 'Traffic', sig.densityLabel)),
            const SizedBox(width: 12),
            Expanded(child: _statCard(Icons.source, 'Source', sig.speedRatio != null ? 'TomTom' : 'Simulated')),
          ]),
          
          const SizedBox(height: 16),
          // Action buttons
          Row(children: [
            Expanded(child: ElevatedButton.icon(
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.check, color: Colors.white, size: 20),
              label: Text('Got it', style: GoogleFonts.poppins(fontSize: 15, fontWeight: FontWeight.w600, color: Colors.white)),
              style: ElevatedButton.styleFrom(
                backgroundColor: kAccent,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            )),
          ]),
        ]),
      ),
    );
  }

  Widget _statCard(IconData icon, String label, String val) => Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: kBg, borderRadius: BorderRadius.circular(12), border: Border.all(color: kCardBorder)),
      child: Row(children: [
        Icon(icon, color: kTextSub, size: 20),
        const SizedBox(width: 8),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: GoogleFonts.poppins(fontSize: 11, color: kTextSub)),
          Text(val, style: GoogleFonts.poppins(fontSize: 13, fontWeight: FontWeight.w600, color: kText), maxLines: 1, overflow: TextOverflow.ellipsis),
        ])),
      ]));
}

// ── FABs ──────────────────────────────────────────────────────────────────────
class _Fab extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  const _Fab({required this.icon, required this.onTap});
  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        child: Container(
          width: 44, height: 44,
          decoration: BoxDecoration(
            color: kCard, shape: BoxShape.circle,
            border: Border.all(color: kCardBorder),
            boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 12)],
          ),
          child: Icon(icon, color: kAccent, size: 20),
        ),
      );
}

class _3DFab extends StatelessWidget {
  final bool is3D;
  final VoidCallback onTap;
  const _3DFab({required this.is3D, required this.onTap});
  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          width: 44, height: 44,
          decoration: BoxDecoration(
            color: is3D ? kAccent.withOpacity(0.2) : kCard,
            shape: BoxShape.circle,
            border: Border.all(color: is3D ? kAccent : kCardBorder, width: is3D ? 2 : 1),
            boxShadow: [
              if (is3D) BoxShadow(color: kAccent.withOpacity(0.4), blurRadius: 16)
              else BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 12),
            ],
          ),
          child: Center(
            child: Text(is3D ? '2D' : '3D',
                style: GoogleFonts.poppins(fontSize: 12, fontWeight: FontWeight.bold, color: is3D ? kAccent : kTextSub)),
          ),
        ),
      );
}