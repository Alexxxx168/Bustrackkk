import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// ============================================================================
/// PROYECTO: SISTEMA DE RASTREO DE FLOTAS (CARAZO, NICARAGUA)
/// ----------------------------------------------------------------------------
/// @version   : 3.3 (Lógica Blindada: UI escribe inicio + Servicio lee memoria)
/// ============================================================================

const Color kColorRojo = Color.fromARGB(255, 198, 12, 37);
const Color kColorNegro = Color(0xFF1A1A1A);
const Color kColorGrisFondo = Color(0xFFF4F6F8);
const Color kColorBlanco = Colors.white;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp();
  await initializeService();
  runApp(const MiAppBus());
}

// ==========================================
// 1. SERVICIO DE FONDO (GPS)
// ==========================================
Future<void> initializeService() async {
  final service = FlutterBackgroundService();

  const AndroidNotificationChannel channel = AndroidNotificationChannel(
    'my_foreground',
    'Seguimiento en Ruta',
    description: 'Canal activo mientras el conductor viaja',
    importance: Importance.high,
  );

  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >()
      ?.createNotificationChannel(channel);

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      autoStart: false,
      isForegroundMode: true,
      notificationChannelId: 'my_foreground',
      initialNotificationTitle: 'BUSTRACK',
      initialNotificationContent: 'Conectando GPS...',
      foregroundServiceNotificationId: 888,
    ),
    iosConfiguration: IosConfiguration(autoStart: false, onForeground: onStart),
  );
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();
  await Firebase.initializeApp();

  final DatabaseReference ref = FirebaseDatabase.instance.ref();
  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  // --- RECUPERACIÓN DE DATOS (LA CLAVE DEL ÉXITO) ---
  // Leemos la memoria local inmediatamente al despertar
  final prefs = await SharedPreferences.getInstance();
  String? busId = prefs.getString(
    'service_bus_id',
  ); // Leemos lo que guardó la UI

  debugPrint(">>> SERVICIO INICIADO. Bus ID recuperado: $busId");

  // --- LÓGICA AL DETENER EL SERVICIO (CONTAR VUELTA BLINDADO) ---
  service.on('stopService').listen((event) async {
    // Recuperamos ID de memoria si el evento viene vacío
    String? idParaDetener = event?['busId'] ?? busId;

    if (idParaDetener != null) {
      try {
        debugPrint(">>> FINALIZANDO RUTA PARA: $idParaDetener");

        // 1. Recuperamos datos para el historial
        final snapshot = await ref.child('buses/$idParaDetener').get();

        if (snapshot.exists) {
          final data = snapshot.value as Map;
          final inicio = data['inicio_viaje'];
          final choferActual = data['chofer'] ?? 'Desconocido';

          // 2. Guardar Historial (Lógica de Tiempos)
          if (inicio != null) {
            final int startTime = int.tryParse(inicio.toString()) ?? 0;
            final int endTime = DateTime.now().millisecondsSinceEpoch;

            if (startTime > 0) {
              final durationMillis = endTime - startTime;
              final newKey = ref
                  .child('historial_rutas/$idParaDetener')
                  .push()
                  .key;

              await ref.child('historial_rutas/$idParaDetener/$newKey').set({
                'inicio': startTime,
                'fin': endTime,
                'duracion_ms': durationMillis,
                'chofer': choferActual,
                'fecha_registro': DateTime.now().toIso8601String(),
              });
            }
          }

          // 3. INCREMENTO DE VUELTAS (CORREGIDO Y BLINDADO)
          // Ahora acepta String o Int y lo convierte a fuerza bruta para sumar sí o sí.
          await ref.child('buses/$idParaDetener/vueltas').runTransaction((
            mutableData,
          ) {
            int vueltasActuales = 0;

            if (mutableData != null) {
              // Truco: Convertimos a String y luego a Int para evitar errores de tipo
              vueltasActuales = int.tryParse(mutableData.toString()) ?? 0;
            }

            // ¡Sumamos 1 sin miedo!
            return Transaction.success(vueltasActuales + 1);
          });

          debugPrint(">>> VUELTA SUMADA CON ÉXITO");

          // 4. Limpiamos estado del bus
          await ref.child('buses/$idParaDetener').update({
            'estado': 'DETENIDO',
            'velocidad': 0,
            'inicio_viaje': null,
            'timestamp': DateTime.now().toIso8601String(),
          });
        }
      } catch (e) {
        debugPrint(">>> ERROR CRÍTICO AL CERRAR VUELTA: $e");
      }
    }
    // Detenemos el servicio definitivamente
    service.stopSelf();
  });
  service.on('startRuta').listen((event) {
    // Este listener queda como respaldo, pero la UI ya hizo el trabajo pesado
    if (event != null) {
      busId = event['busId'];
      // Actualizamos memoria por si acaso cambió
      prefs.setString('service_bus_id', busId!);
    }
  });

  // --- RASTREO GPS ---
  Geolocator.getPositionStream(
    locationSettings: const LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 0, // Sensibilidad máxima
    ),
  ).listen((Position position) {
    // Si tenemos ID (de memoria o evento), enviamos datos
    if (busId != null) {
      double velocidadKmh = position.speed * 3.6;
      if (velocidadKmh < 1.0) velocidadKmh = 0.0;

      ref.child('buses/$busId').update({
        'latitud': position.latitude,
        'longitud': position.longitude,
        'velocidad': velocidadKmh.round(),
        'timestamp': DateTime.now().toIso8601String(),
      });

      flutterLocalNotificationsPlugin.show(
        888,
        'Ruta Activa ($busId)',
        'Velocidad: ${velocidadKmh.toStringAsFixed(0)} km/h',
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'my_foreground',
            'Seguimiento en Ruta',
            icon: 'ic_bg_service_small',
            ongoing: true,
            onlyAlertOnce: true,
            color: kColorRojo,
          ),
        ),
      );
      service.invoke('updateSpeed', {'speed': velocidadKmh});
    }
  });
}

// ==========================================
// 2. UI - CONTROL DE SESIÓN
// ==========================================
class MiAppBus extends StatelessWidget {
  const MiAppBus({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'BusTrack Pro',
      theme: ThemeData(
        primaryColor: kColorRojo,
        scaffoldBackgroundColor: kColorGrisFondo,
        colorScheme: ColorScheme.fromSwatch().copyWith(
          primary: kColorRojo,
          secondary: kColorNegro,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: kColorRojo,
          centerTitle: true,
          elevation: 0,
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: kColorRojo,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        ),
      ),
      home: const WidgetControlDeSesion(),
    );
  }
}

class WidgetControlDeSesion extends StatefulWidget {
  const WidgetControlDeSesion({super.key});
  @override
  State<WidgetControlDeSesion> createState() => _WidgetControlDeSesionState();
}

class _WidgetControlDeSesionState extends State<WidgetControlDeSesion> {
  bool _verificando = true;
  Widget? _pantallaDestino;

  @override
  void initState() {
    super.initState();
    _determinarPantallaInicial();
  }

  Future<void> _determinarPantallaInicial() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      setState(() {
        _pantallaDestino = const PantallaLogin();
        _verificando = false;
      });
    } else {
      final prefs = await SharedPreferences.getInstance();
      final String? busGuardado = prefs.getString('bus_seleccionado_id');
      String nombreChofer = user.email ?? "Conductor";
      String? nombreGuardado = prefs.getString('nombre_chofer');
      if (nombreGuardado != null) nombreChofer = nombreGuardado;

      if (busGuardado != null) {
        setState(() {
          _pantallaDestino = PantallaPrincipal(
            busId: busGuardado,
            nombreChofer: nombreChofer,
          );
          _verificando = false;
        });
      } else {
        setState(() {
          _pantallaDestino = const PantallaConfiguracion();
          _verificando = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_verificando) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator(color: kColorRojo)),
      );
    }
    return _pantallaDestino!;
  }
}

// ==========================================
// 3. UI - LOGIN
// ==========================================
class PantallaLogin extends StatefulWidget {
  const PantallaLogin({super.key});
  @override
  State<PantallaLogin> createState() => _PantallaLoginState();
}

class _PantallaLoginState extends State<PantallaLogin> {
  final _emailCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  bool _isLoading = false;

  void _login() async {
    setState(() => _isLoading = true);
    try {
      final credential = await FirebaseAuth.instance.signInWithEmailAndPassword(
        email: _emailCtrl.text.trim(),
        password: _passCtrl.text.trim(),
      );
      final uid = credential.user!.uid;
      final ref = FirebaseDatabase.instance.ref('usuarios/$uid');
      final snapshot = await ref.get();

      if (snapshot.exists) {
        final data = snapshot.value as Map;
        final rol = data['rol'] ?? data['Rol'] ?? "DESCONOCIDO";
        final nombre = data['nombre'] ?? "Conductor";
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('nombre_chofer', nombre);

        if (rol.toString().toUpperCase() == "CHOFER") {
          if (!context.mounted) return;
          Navigator.pushReplacement(
            context,
            MaterialPageRoute(builder: (_) => const WidgetControlDeSesion()),
          );
        } else {
          await FirebaseAuth.instance.signOut();
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("Acceso denegado: Solo conductores.")),
          );
        }
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("Error: $e")));
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kColorBlanco,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(
                Icons.directions_bus_filled,
                size: 100,
                color: kColorRojo,
              ),
              const SizedBox(height: 10),
              const Text(
                "BUSTRACK",
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  color: kColorNegro,
                  letterSpacing: 2.0,
                ),
              ),
              const Text(
                "Acceso Conductores",
                style: TextStyle(color: Colors.grey),
              ),
              const SizedBox(height: 40),
              TextField(
                controller: _emailCtrl,
                decoration: InputDecoration(
                  labelText: "Correo Electrónico",
                  prefixIcon: const Icon(Icons.email, color: kColorRojo),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderSide: const BorderSide(color: kColorRojo, width: 2),
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              TextField(
                controller: _passCtrl,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: "Contraseña",
                  prefixIcon: const Icon(Icons.lock, color: kColorRojo),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderSide: const BorderSide(color: kColorRojo, width: 2),
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
              const SizedBox(height: 30),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: ElevatedButton(
                  onPressed: _isLoading ? null : _login,
                  child: _isLoading
                      ? const CircularProgressIndicator(color: Colors.white)
                      : const Text(
                          "INGRESAR",
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ==========================================
// 4. UI - CONFIGURACIÓN
// ==========================================
class PantallaConfiguracion extends StatefulWidget {
  const PantallaConfiguracion({super.key});
  @override
  State<PantallaConfiguracion> createState() => _PantallaConfiguracionState();
}

class _PantallaConfiguracionState extends State<PantallaConfiguracion> {
  List<Map<String, dynamic>> _unidadesDisponibles = [];
  String? _idUnidadSeleccionada;
  String? nombreConductorLogueado;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _cargarDatosIniciales();
  }

  void _cargarDatosIniciales() async {
    final prefs = await SharedPreferences.getInstance();
    String? nombreCache = prefs.getString('nombre_chofer');

    if (nombreCache != null) {
      setState(() => nombreConductorLogueado = nombreCache);
    } else {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid != null) {
        final snap = await FirebaseDatabase.instance
            .ref('usuarios/$uid/nombre')
            .get();
        nombreConductorLogueado = snap.value?.toString() ?? "Conductor";
        prefs.setString('nombre_chofer', nombreConductorLogueado!);
      }
    }
    _cargarCatalogoFlota();
  }

  void _cargarCatalogoFlota() {
    DatabaseReference ref = FirebaseDatabase.instance.ref('flota_registrada');
    ref.onValue.listen((event) {
      if (!mounted) return;
      final rawData = event.snapshot.value;
      List<Map<String, dynamic>> temp = [];
      final miUid = FirebaseAuth.instance.currentUser?.uid;

      void procesarDatos(String key, dynamic value) {
        final datos = (value is Map) ? value : {};
        String unidad = datos['unidad']?.toString() ?? key;
        String placa = datos['placa']?.toString() ?? '---';
        String estado = datos['estado_uso']?.toString() ?? 'LIBRE';
        String? conductorUid = datos['conductor_actual_uid']?.toString();
        bool ocupada = (estado == 'OCUPADO');
        if (ocupada && conductorUid == miUid) ocupada = false;

        temp.add({
          "id": key,
          "texto": "Unidad $unidad ($placa)",
          "ocupada": ocupada,
        });
      }

      if (rawData is Map) {
        rawData.forEach((key, value) {
          procesarDatos(key.toString(), value);
        });
      } else if (rawData is List) {
        for (int i = 0; i < rawData.length; i++) {
          if (rawData[i] != null) {
            procesarDatos(i.toString(), rawData[i]);
          }
        }
      }

      temp.sort(
        (a, b) => a['texto'].toString().compareTo(b['texto'].toString()),
      );
      setState(() {
        _unidadesDisponibles = temp;
        _isLoading = false;
      });
    });
  }

  void _guardarYEntrar() async {
    if (_idUnidadSeleccionada != null) {
      setState(() => _isLoading = true);
      final uid = FirebaseAuth.instance.currentUser!.uid;
      final refUnidad = FirebaseDatabase.instance.ref(
        'flota_registrada/$_idUnidadSeleccionada',
      );

      final result = await refUnidad.runTransaction((Object? post) {
        if (post == null) return Transaction.abort();
        Map<String, dynamic> data = Map<String, dynamic>.from(post as Map);
        if (data['estado_uso'] == 'OCUPADO' &&
            data['conductor_actual_uid'] != uid) {
          return Transaction.abort();
        }
        data['estado_uso'] = 'OCUPADO';
        data['conductor_actual'] = nombreConductorLogueado;
        data['conductor_actual_uid'] = uid;
        return Transaction.success(data);
      });

      if (result.committed) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('bus_seleccionado_id', _idUnidadSeleccionada!);
        if (!context.mounted) return;
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(
            builder: (_) => PantallaPrincipal(
              busId: _idUnidadSeleccionada!,
              nombreChofer: nombreConductorLogueado ?? "Conductor",
            ),
          ),
        );
      } else {
        setState(() => _isLoading = false);
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Unidad ocupada por otro.")),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text("Selección de Unidad"),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            onPressed: () async {
              await FirebaseAuth.instance.signOut();
              final prefs = await SharedPreferences.getInstance();
              await prefs.clear();
              if (!context.mounted) return;
              Navigator.pushReplacement(
                context,
                MaterialPageRoute(builder: (_) => const PantallaLogin()),
              );
            },
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator(color: kColorRojo))
          : Center(
              child: Padding(
                padding: const EdgeInsets.all(24.0),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      "Hola, ${nombreConductorLogueado ?? '...'}",
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                        color: kColorNegro,
                      ),
                    ),
                    const SizedBox(height: 30),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 15),
                      decoration: BoxDecoration(
                        color: kColorBlanco,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.grey.shade300),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          hint: const Text("Selecciona tu unidad"),
                          value: _idUnidadSeleccionada,
                          items: _unidadesDisponibles.map((item) {
                            return DropdownMenuItem<String>(
                              value: item['id'],
                              enabled: !item['ocupada'],
                              child: Text(
                                item['texto'],
                                style: TextStyle(
                                  color: item['ocupada']
                                      ? Colors.grey
                                      : kColorNegro,
                                  decoration: item['ocupada']
                                      ? TextDecoration.lineThrough
                                      : null,
                                ),
                              ),
                            );
                          }).toList(),
                          onChanged: (val) =>
                              setState(() => _idUnidadSeleccionada = val),
                        ),
                      ),
                    ),
                    const SizedBox(height: 30),
                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: ElevatedButton(
                        onPressed: _guardarYEntrar,
                        child: const Text("COMENZAR TURNO"),
                      ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}

// ==========================================
// 5. UI - DASHBOARD PRINCIPAL
// ==========================================
class PantallaPrincipal extends StatefulWidget {
  final String busId;
  final String nombreChofer;

  const PantallaPrincipal({
    super.key,
    required this.busId,
    required this.nombreChofer,
  });

  @override
  State<PantallaPrincipal> createState() => _PantallaPrincipalState();
}

class _PantallaPrincipalState extends State<PantallaPrincipal> {
  bool isRunning = false;
  double currentSpeed = 0.0;

  @override
  void initState() {
    super.initState();
    _sincronizarEstado();
  }

  void _sincronizarEstado() async {
    bool activo = await FlutterBackgroundService().isRunning();
    setState(() => isRunning = activo);
    FlutterBackgroundService().on('updateSpeed').listen((event) {
      if (event != null && mounted) {
        setState(() => currentSpeed = (event['speed'] as num).toDouble());
      }
    });
  }

  void _cambiarDeUnidad() async {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("¿Cerrar Turno?"),
        content: const Text("Esto liberará la unidad para otro conductor."),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("Cancelar"),
          ),
          TextButton(
            onPressed: () async {
              if (isRunning) _toggleService();
              final ref = FirebaseDatabase.instance.ref(
                'flota_registrada/${widget.busId}',
              );
              await ref.update({
                'estado_uso': 'LIBRE',
                'conductor_actual': null,
              });
              final prefs = await SharedPreferences.getInstance();
              await prefs.remove('bus_seleccionado_id');
              if (!mounted) return;
              Navigator.pop(ctx);
              Navigator.pushReplacement(
                context,
                MaterialPageRoute(
                  builder: (_) => const PantallaConfiguracion(),
                ),
              );
            },
            child: const Text(
              "Cerrar Turno",
              style: TextStyle(color: kColorRojo),
            ),
          ),
        ],
      ),
    );
  }

  // --- LÓGICA DE INICIO CORREGIDA ---
  void _toggleService() async {
    final service = FlutterBackgroundService();

    if (isRunning) {
      // 1. DETENER
      service.invoke("stopService", {"busId": widget.busId});
      setState(() {
        isRunning = false;
        currentSpeed = 0.0;
      });
    } else {
      // 2. INICIAR (Blindado)
      LocationPermission p = await Geolocator.checkPermission();
      if (p == LocationPermission.denied) {
        p = await Geolocator.requestPermission();
        if (p == LocationPermission.denied) return;
      }

      setState(() => isRunning = true);

      // A) GUARDAR ID EN MEMORIA (Para que el Servicio lo lea seguro)
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('service_bus_id', widget.busId);

      // B) ESCRIBIR EN FIREBASE DESDE LA UI (Para asegurar que la hora de inicio quede grabada)
      final ref = FirebaseDatabase.instance.ref('buses/${widget.busId}');
      await ref.update({
        'estado': 'EN_VIAJE',
        'chofer': widget.nombreChofer,
        'inicio_viaje': DateTime.now().millisecondsSinceEpoch,
        'incidencia': 'Sin novedades',
        'timestamp': DateTime.now().toIso8601String(),
      });

      // C) ARRANCAR EL SERVICIO
      await service.startService();

      // D) ENVIAR EVENTO (Como respaldo)
      await Future.delayed(const Duration(seconds: 2));
      service.invoke("startRuta", {
        "busId": widget.busId,
        "chofer": widget.nombreChofer,
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Ruta Iniciada Correctamente")),
        );
      }
    }
  }

  void _subirIncidencia(String tipo, {String? descripcion}) {
    final DatabaseReference ref = FirebaseDatabase.instance.ref();
    ref.child('buses/${widget.busId}').update({
      'incidencia': tipo,
      'descripcion_falla': descripcion,
      'timestamp': DateTime.now().toIso8601String(),
    });
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text("Reporte enviado: $tipo"),
        backgroundColor: tipo == "Sin novedades" ? Colors.green : kColorNegro,
      ),
    );
  }

  void _pedirDetalleFalla() {
    final TextEditingController detalleController = TextEditingController();
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text("Describe la Falla"),
          content: SingleChildScrollView(
            child: TextField(
              controller: detalleController,
              maxLines: 3,
              decoration: const InputDecoration(
                hintText: "Ej: Se pinchó la llanta...",
                border: OutlineInputBorder(),
                focusedBorder: OutlineInputBorder(
                  borderSide: BorderSide(color: kColorRojo),
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text(
                "Cancelar",
                style: TextStyle(color: Colors.grey),
              ),
            ),
            ElevatedButton(
              onPressed: () {
                String detalle = detalleController.text.trim();
                if (detalle.isEmpty) detalle = "Falla general no especificada";
                _subirIncidencia("Falla Mecánica", descripcion: detalle);
                Navigator.pop(context);
              },
              child: const Text("ENVIAR"),
            ),
          ],
        );
      },
    );
  }

  void _mostrarIncidencias() {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Reportar Incidencia"),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.traffic, color: Colors.orange),
              title: const Text("Tráfico Pesado"),
              onTap: () {
                Navigator.pop(context);
                _subirIncidencia("Tráfico Pesado");
              },
            ),
            ListTile(
              leading: const Icon(Icons.build, color: kColorRojo),
              title: const Text("Falla Mecánica"),
              trailing: const Icon(Icons.arrow_forward_ios, size: 14),
              onTap: () {
                Navigator.pop(context);
                _pedirDetalleFalla();
              },
            ),
            ListTile(
              leading: Icon(Icons.car_crash, color: Colors.red[900]),
              title: const Text("Accidente"),
              onTap: () {
                Navigator.pop(context);
                _subirIncidencia("Accidente");
              },
            ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.check_circle, color: Colors.green),
              title: const Text("Sin novedades"),
              onTap: () {
                Navigator.pop(context);
                _subirIncidencia("Sin novedades", descripcion: null);
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text("Unidad ${widget.busId}"),
        actions: [
          IconButton(
            icon: const Icon(Icons.swap_horiz),
            tooltip: "Cambiar Unidad",
            onPressed: _cambiarDeUnidad,
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            margin: const EdgeInsets.all(16),
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: kColorBlanco,
              borderRadius: BorderRadius.circular(15),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.05),
                  blurRadius: 15,
                  offset: const Offset(0, 5),
                ),
              ],
            ),
            child: Row(
              children: [
                const CircleAvatar(
                  backgroundColor: kColorGrisFondo,
                  child: Icon(Icons.person, color: kColorNegro),
                ),
                const SizedBox(width: 15),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      "Conductor",
                      style: TextStyle(color: Colors.grey[600], fontSize: 12),
                    ),
                    Text(
                      widget.nombreChofer,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                        color: kColorNegro,
                      ),
                    ),
                  ],
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: kColorRojo.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    widget.busId,
                    style: const TextStyle(
                      color: kColorRojo,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Spacer(),
          Container(
            width: 180,
            height: 180,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: kColorBlanco,
              border: Border.all(
                color: isRunning ? Colors.green : Colors.grey.shade300,
                width: 6,
              ),
              boxShadow: [
                BoxShadow(
                  color: (isRunning ? Colors.green : Colors.grey).withOpacity(
                    0.2,
                  ),
                  blurRadius: 20,
                  spreadRadius: 5,
                ),
              ],
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  isRunning ? Icons.directions_bus : Icons.garage,
                  size: 60,
                  color: isRunning ? Colors.green : Colors.grey,
                ),
                const SizedBox(height: 10),
                Text(
                  isRunning
                      ? "${currentSpeed.toStringAsFixed(0)} km/h"
                      : "Detenido",
                  style: TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    color: isRunning ? kColorNegro : Colors.grey,
                  ),
                ),
              ],
            ),
          ),
          const Spacer(),
          Container(
            padding: const EdgeInsets.all(24),
            decoration: const BoxDecoration(
              color: kColorBlanco,
              borderRadius: BorderRadius.vertical(top: Radius.circular(30)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black12,
                  blurRadius: 20,
                  offset: Offset(0, -5),
                ),
              ],
            ),
            child: Column(
              children: [
                SizedBox(
                  width: double.infinity,
                  height: 60,
                  child: ElevatedButton.icon(
                    onPressed: _toggleService,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: isRunning ? kColorNegro : kColorRojo,
                      elevation: 5,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(15),
                      ),
                    ),
                    icon: Icon(
                      isRunning
                          ? Icons.stop_circle_outlined
                          : Icons.play_circle_fill,
                    ),
                    label: Text(
                      isRunning ? "FINALIZAR VUELTA" : "INICIAR VUELTA",
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
                if (isRunning) ...[
                  const SizedBox(height: 15),
                  SizedBox(
                    width: double.infinity,
                    height: 55,
                    child: OutlinedButton.icon(
                      onPressed: _mostrarIncidencias,
                      icon: const Icon(
                        Icons.warning_amber_rounded,
                        color: Colors.orange,
                      ),
                      label: const Text(
                        "Reportar Incidencia",
                        style: TextStyle(color: kColorNegro, fontSize: 16),
                      ),
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: Colors.orange, width: 2),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(15),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
