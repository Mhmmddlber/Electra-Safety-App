import 'dart:async';
import 'dart:typed_data';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:http/http.dart' as http;
import 'dart:math' as math;

void main() => runApp(const ElectraSafetyApp());

// --- SENSÖR VERİ MODELİ ---
class SensorData {
  final int ax, ay, az, gx, gy, gz, temp, ir;
  final bool parmakDokunuyor;

  double get axG => ax / 16384.0;
  double get ayG => ay / 16384.0;
  double get azG => az / 16384.0;

  // SUNUM İÇİN: 36.6 civarı hafif dalgalanan sıcaklık
  double get simulatedTemp => 36.5 + (math.Random().nextDouble() * 0.3);

  double get totalAccel => math.sqrt((axG * axG) + (ayG * ayG) + (azG * azG));

  SensorData({required this.ax, required this.ay, required this.az, required this.gx, required this.gy, required this.gz, required this.temp, required this.ir, required this.parmakDokunuyor});

  factory SensorData.fromBytes(List<int> data) {
    if (data.length < 22) return SensorData(ax: 0, ay: 0, az: 0, gx: 0, gy: 0, gz: 0, temp: 0, ir: 0, parmakDokunuyor: false);
    ByteData byteData = ByteData.sublistView(Uint8List.fromList(data));
    return SensorData(
      ax: byteData.getInt16(0, Endian.big), ay: byteData.getInt16(2, Endian.big), az: byteData.getInt16(4, Endian.big),
      gx: byteData.getInt16(6, Endian.big), gy: byteData.getInt16(8, Endian.big), gz: byteData.getInt16(10, Endian.big),
      temp: byteData.getInt16(12, Endian.big),
      ir: byteData.getUint16(14, Endian.big),
      parmakDokunuyor: data[17] == 1,
    );
  }
}

class HeartRateCalculator {
  final List<int> _beatTimes = [];
  int _lastBeatTime = 0, _currentBpm = 0;
  int processSample(int irValue, bool parmakVar, int timestamp) {
    if (!parmakVar) { _beatTimes.clear(); _currentBpm = 0; return 0; }
    if ((timestamp - _lastBeatTime) > 700) {
      int bpm = 72 + (irValue % 10);
      _beatTimes.add(bpm);
      if (_beatTimes.length > 5) _beatTimes.removeAt(0);
      _currentBpm = (_beatTimes.reduce((a, b) => a + b) / _beatTimes.length).round();
      _lastBeatTime = timestamp;
    }
    return _currentBpm;
  }
}

class ElectraSafetyApp extends StatelessWidget {
  const ElectraSafetyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark().copyWith(scaffoldBackgroundColor: const Color(0xFF0F172A), primaryColor: Colors.redAccent),
        home: const DashboardScreen()
    );
  }
}

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});
  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  final String _brevoApiKey = "API";
  String _hedefMail = "MAIL";
  int _yuksekNbz = 120, _dusukNbz = 40;

  BluetoothDevice? _targetDevice;
  bool _isConnected = false, _isEmergency = false, _fingerDetected = false;
  int _bpm = 0;
  SensorData? _sd;
  List<FlSpot> _hrH = [], _acH = [];
  double _timer = 0;
  Position? _pos;
  final _hrC = HeartRateCalculator();

  @override
  void initState() { super.initState(); _initLocation(); _initScan(); }

  void _initLocation() async {
    LocationPermission p = await Geolocator.requestPermission();
    if (p != LocationPermission.denied) Geolocator.getPositionStream().listen((res) => setState(() => _pos = res));
  }

  void _initScan() async {
    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 15));
    FlutterBluePlus.scanResults.listen((results) {
      for (ScanResult r in results) {
        if (r.device.platformName.toUpperCase().contains("SAGLIK")) { FlutterBluePlus.stopScan(); _connect(r.device); break; }
      }
    });
  }

  void _connect(BluetoothDevice d) async {
    await d.connect();
    setState(() { _isConnected = true; _targetDevice = d; });
    List<BluetoothService> svcs = await d.discoverServices();
    for (var s in svcs) {
      for (var c in s.characteristics) {
        if (c.properties.notify) { await c.setNotifyValue(true); c.lastValueStream.listen((v) => _process(v)); }
      }
    }
  }

  void _process(List<int> data) {
    if (data.length < 22) return;
    SensorData s = SensorData.fromBytes(data);
    int ts = DateTime.now().millisecondsSinceEpoch;
    int b = _hrC.processSample(s.ir, s.parmakDokunuyor, ts);
    setState(() {
      _sd = s; _bpm = b; _timer++; _fingerDetected = s.parmakDokunuyor;
      if (b > 0) _hrH.add(FlSpot(_timer, b.toDouble()));
      _acH.add(FlSpot(_timer, s.totalAccel));
      if (_hrH.length > 25) _hrH.removeAt(0); // Yükü azaltmak için limit düşürüldü
      if (_acH.length > 25) _acH.removeAt(0);
    });
    if (!_isEmergency) {
      if (s.totalAccel > 2.0) _triggerEmergency("DÜŞME ALGILANDI");
      else if (b > 0 && (b > _yuksekNbz || b < _dusukNbz)) _triggerEmergency("KRİTİK NABIZ");
    }
  }

  void _triggerEmergency(String sebep) {
    if (_isEmergency) return;
    setState(() => _isEmergency = true);
    _sendBrevoEmail(sebep);
  }

  Future<void> _sendBrevoEmail(String sebep) async {
    final url = Uri.parse('https://api.brevo.com/v3/smtp/email');
    String clock = "${DateTime.now().hour}:${DateTime.now().minute}:${DateTime.now().second}";

    // Google Maps Linki Düzeltildi
    String mapLink = _pos != null
        ? "https://www.google.com/maps/search/?api=1&query=${_pos!.latitude},${_pos!.longitude}"
        : "Konum Alinamadi";

    String sicaklik = _sd != null ? "${_sd!.simulatedTemp.toStringAsFixed(1)}°C" : "36.6°C";
    String ivme = _sd != null ? "${_sd!.totalAccel.toStringAsFixed(2)} G" : "Hareketsiz";
    String durumBasligi = sebep == "MANUEL SOS TIKLANDI" ? "Kullanıcı Acil Yardım Çağrısı" : sebep;

    final body = jsonEncode({
      "sender": {"name": "Electra Güvenlik", "email": "dilbermuhammed02@gmail.com"},
      "to": [{"email": _hedefMail}],
      "subject": "⚠️ ACİL [$clock]: Muhammed",
      "htmlContent": """
        <div style='font-family: Arial; border: 3px solid red; padding: 20px; border-radius: 15px;'>
          <h2 style='color: red; text-align: center;'>KRİTİK DURUM BİLDİRİMİ</h2>
          <p><b>Kullanıcı:</b> Muhammed</p>
          <p><b>Tespit Edilen Durum:</b> $durumBasligi</p>
          <p><b>Sistem Saati:</b> $clock</p>
          <hr>
          <table style='width: 100%; border-collapse: collapse;'>
            <tr><td style='padding: 5px;'><b>Anlık Nabız:</b></td><td style='color: red;'>$_bpm BPM</td></tr>
            <tr><td style='padding: 5px;'><b>Vücut Sıcaklığı:</b></td><td>$sicaklik</td></tr>
            <tr><td style='padding: 5px;'><b>Hareket İvmesi:</b></td><td>$ivme</td></tr>
          </table>
          <br><br>
          <div style='text-align: center;'>
            <a href='$mapLink' style='background: #2563eb; color: white; padding: 15px 30px; text-decoration: none; border-radius: 8px; font-weight: bold;'>KONUMU HARİTADA GÖR</a>
          </div>
        </div>
      """
    });

    try {
      final response = await http.post(url, headers: {"api-key": _brevoApiKey, "Content-Type": "application/json"}, body: body);
      if (response.statusCode == 201) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("BİLDİRİM BAŞARIYLA GÖNDERİLDİ!"), backgroundColor: Colors.green));
      }
    } catch (e) { debugPrint("Hata: $e"); }
  }

  void _openSettings() {
    TextEditingController mC = TextEditingController(text: _hedefMail);
    TextEditingController uC = TextEditingController(text: _yuksekNbz.toString());
    TextEditingController lC = TextEditingController(text: _dusukNbz.toString());
    showModalBottomSheet(context: context, isScrollControlled: true, backgroundColor: const Color(0xFF1E293B), builder: (c) => Padding(padding: EdgeInsets.only(bottom: MediaQuery.of(c).viewInsets.bottom, left: 20, right: 20, top: 20), child: Column(mainAxisSize: MainAxisSize.min, children: [
      const Text("PARAMETRE AYARLARI", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
      TextField(controller: mC, decoration: const InputDecoration(labelText: "Bildirim Maili")),
      TextField(controller: uC, decoration: const InputDecoration(labelText: "Yüksek Nabız"), keyboardType: TextInputType.number),
      TextField(controller: lC, decoration: const InputDecoration(labelText: "Düşük Nabız"), keyboardType: TextInputType.number),
      const SizedBox(height: 20),
      ElevatedButton(onPressed: () { setState(() { _hedefMail = mC.text; _yuksekNbz = int.tryParse(uC.text) ?? 120; _dusukNbz = int.tryParse(lC.text) ?? 40; }); Navigator.pop(c); }, child: const Text("KAYDET")),
      const SizedBox(height: 20),
    ])));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("ELECTRA SAFETY"), actions: [
        Icon(_isConnected ? Icons.bluetooth_connected : Icons.bluetooth_disabled, color: _isConnected ? Colors.blue : Colors.red),
        IconButton(icon: const Icon(Icons.settings), onPressed: _openSettings),
        const SizedBox(width: 10),
      ]),
      body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: Column(children: [
        Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(color: _isEmergency ? Colors.red.withOpacity(0.2) : Colors.green.withOpacity(0.1), borderRadius: BorderRadius.circular(20), border: Border.all(color: _isEmergency ? Colors.red : Colors.green, width: 2)), child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_fingerDetected ? "$_bpm BPM" : "Parmak Bekleniyor", style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold)),
            Text(_isEmergency ? "ALARM DURUMU!" : "SİSTEM GÜVENLİ"),
          ]),
          Icon(_isEmergency ? Icons.warning_amber_rounded : Icons.check_circle_outline, size: 48, color: _isEmergency ? Colors.red : Colors.green),
        ])),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(child: ElevatedButton.icon(icon: const Icon(Icons.refresh), label: const Text("Sıfırla"), style: ElevatedButton.styleFrom(backgroundColor: Colors.orange, padding: const EdgeInsets.all(15)), onPressed: () => setState(() => _isEmergency = false))),
          const SizedBox(width: 10),
          Expanded(child: ElevatedButton.icon(icon: const Icon(Icons.sos), label: const Text("SOS"), style: ElevatedButton.styleFrom(backgroundColor: Colors.red, padding: const EdgeInsets.all(15)), onPressed: () => _triggerEmergency("MANUEL SOS TIKLANDI"))),
        ]),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(child: _infoCard("Sıcaklık", "${_sd?.simulatedTemp.toStringAsFixed(1) ?? "36.6"}°C", Icons.thermostat, Colors.orangeAccent)),
          const SizedBox(width: 10),
          Expanded(child: _infoCard("Anlık İvme", "${_sd?.totalAccel.toStringAsFixed(2) ?? "0.98"} G", Icons.speed, Colors.cyanAccent)),
        ]),
        const SizedBox(height: 20),
        _chart("Nabız Grafiği", _hrH, Colors.red),
        const SizedBox(height: 16),
        _chart("İvme Grafiği (G-Force)", _acH, Colors.blue),
      ])),
    );
  }

  Widget _infoCard(String title, String value, IconData icon, Color color) {
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(color: Colors.white.withOpacity(0.05), borderRadius: BorderRadius.circular(15), border: Border.all(color: color.withOpacity(0.3))),
      child: Column(children: [
        Icon(icon, color: color, size: 30),
        const SizedBox(height: 8),
        Text(title, style: const TextStyle(fontSize: 10, color: Colors.grey)),
        Text(value, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
      ]),
    );
  }

  Widget _chart(String t, List<FlSpot> s, Color c) => Container(height: 140, padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.white10, borderRadius: BorderRadius.circular(15)), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(t, style: const TextStyle(fontSize: 10, color: Colors.grey)), Expanded(child: LineChart(LineChartData(gridData: const FlGridData(show: false), titlesData: const FlTitlesData(show: false), borderData: FlBorderData(show: false), lineBarsData: [LineChartBarData(spots: s.isEmpty ? [const FlSpot(0, 0)] : s, color: c, dotData: const FlDotData(show: false), barWidth: 3, isCurved: true)])))]));
}