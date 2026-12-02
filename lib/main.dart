import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

void main() {
  runApp(const Buds2ControllerApp());
}

class Buds2ControllerApp extends StatelessWidget {
  const Buds2ControllerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Buds2 Controller',
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.tealAccent,
          brightness: Brightness.dark,
        ),
      ),
      home: const ControllerScreen(),
    );
  }
}

class ControllerScreen extends StatefulWidget {
  const ControllerScreen({super.key});

  @override
  State<ControllerScreen> createState() => _ControllerScreenState();
}

class _ControllerScreenState extends State<ControllerScreen> {
  static const platform = MethodChannel('com.haruto.buds2/control');

  String _statusLog = '待機中（Buds2をiPhoneに接続してからスキャン）';
  int _selectedEq = 0;
  int _selectedAnc = 1;

  final List<String> _eqPresets = [
    '標準 (Normal)',
    '低音強調 (Bass Boost)',
    'ソフト (Soft)',
    'ダイナミック (Dynamic)',
    'クリア (Clear)',
    '高音強調 (Treble Boost)',
  ];

  Future<void> _scanAndConnect() async {
    try {
      final res = await platform.invokeMethod<String>('scanAndConnect');
      setState(() => _statusLog = res ?? '応答なし');
    } on PlatformException catch (e) {
      setState(() => _statusLog = 'エラー: ${e.message}');
    }
  }

  Future<void> _setEq(int index) async {
    setState(() => _selectedEq = index);
    try {
      final res = await platform.invokeMethod<String>('setEQ', {'preset': index});
      setState(() => _statusLog = res ?? 'EQ送信完了');
    } on PlatformException catch (e) {
      setState(() => _statusLog = 'EQ送信エラー: ${e.message}');
    }
  }

  Future<void> _setAnc(int mode) async {
    setState(() => _selectedAnc = mode);
    try {
      final res = await platform.invokeMethod<String>('setNoiseControl', {'mode': mode});
      setState(() => _statusLog = res ?? 'ANC送信完了');
    } on PlatformException catch (e) {
      setState(() => _statusLog = 'ANC送信エラー: ${e.message}');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Galaxy Buds2 Controller'),
        actions: [
          IconButton(
            icon: const Icon(Icons.bluetooth_searching),
            onPressed: _scanAndConnect,
            tooltip: 'スキャン・接続',
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 接続ボタン & ステータスログ
            ElevatedButton.icon(
              onPressed: _scanAndConnect,
              icon: const Icon(Icons.bluetooth),
              label: const Text('Buds2を検索・接続'),
              style: ElevatedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.black45,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                _statusLog,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
            const SizedBox(height: 24),

            // ノイズコントロール
            const Text('ノイズコントロール', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 1, label: Text('ANCオン'), icon: Icon(Icons.noise_control_off)),
                ButtonSegment(value: 0, label: Text('オフ'), icon: Icon(Icons.block)),
                ButtonSegment(value: 2, label: Text('外音取り込み'), icon: Icon(Icons.hearing)),
              ],
              selected: {_selectedAnc},
              onSelectionChanged: (set) => _setAnc(set.first),
            ),
            const SizedBox(height: 24),

            // イコライザー
            const Text('イコライザー (EQ)', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Expanded(
              child: GridView.builder(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2,
                  childAspectRatio: 2.6,
                  crossAxisSpacing: 10,
                  mainAxisSpacing: 10,
                ),
                itemCount: _eqPresets.length,
                itemBuilder: (context, index) {
                  final isSelected = _selectedEq == index;
                  return FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      backgroundColor: isSelected ? Colors.tealAccent.withOpacity(0.3) : null,
                      side: isSelected ? const BorderSide(color: Colors.tealAccent, width: 2) : null,
                    ),
                    onPressed: () => _setEq(index),
                    child: Text(_eqPresets[index], textAlign: TextAlign.center),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}