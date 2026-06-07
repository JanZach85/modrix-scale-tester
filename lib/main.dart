import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'core/scale/scale_service.dart';
import 'core/update/github_update_service.dart';
import 'core/widgets/modrix_brand_mark.dart';

const appVersion = '1.0.2';

void main() {
  runApp(const ScaleTesterApp());
}

class ScaleTesterApp extends StatelessWidget {
  const ScaleTesterApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'MODRIX Test vahy',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1976D2)),
        useMaterial3: true,
      ),
      home: const ScaleTesterScreen(),
    );
  }
}

class ScaleTesterScreen extends StatefulWidget {
  const ScaleTesterScreen({super.key});

  @override
  State<ScaleTesterScreen> createState() => _ScaleTesterScreenState();
}

class _ScaleTesterScreenState extends State<ScaleTesterScreen> {
  final _scaleService = ScaleService();
  final _updateService = const GitHubUpdateService(
    owner: 'JanZach85',
    repo: 'modrix-scale-tester',
  );
  final _portController = TextEditingController();
  final _timeoutController = TextEditingController(text: '1500');
  final _intervalController = TextEditingController(text: '1000');
  final _logs = <String>[];

  List<String> _ports = const <String>[];
  String _protocol = ScaleService.casErEcr10Protocol;
  ScaleReading? _lastReading;
  String? _lastError;
  bool _busy = false;
  bool _continuous = false;
  bool _checkingUpdate = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshPorts());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _portController.dispose();
    _timeoutController.dispose();
    _intervalController.dispose();
    super.dispose();
  }

  Future<void> _refreshPorts() async {
    try {
      final ports = await _discoverSerialPorts();
      if (!mounted) return;
      setState(() {
        _ports = ports;
        if (_portController.text.trim().isEmpty && ports.isNotEmpty) {
          _portController.text = ports.first;
        }
      });
      _log('Nalezené porty: ${ports.isEmpty ? 'žádné' : ports.join(', ')}');
    } catch (error) {
      if (!mounted) return;
      setState(() => _ports = const <String>[]);
      _log('CHYBA hledání COM portů: $error');
    }
  }

  Future<List<String>> _discoverSerialPorts() async {
    if (!Platform.isWindows) {
      return const <String>[];
    }

    final result = await Process.run(
      'powershell.exe',
      const <String>[
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        r'''
try {
  $ports = [System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object
  @{ ok = $true; ports = @($ports) } | ConvertTo-Json -Compress
} catch {
  @{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress
}
''',
      ],
    ).timeout(const Duration(seconds: 10));

    final output = result.stdout.toString().trim();
    if (output.isEmpty) {
      throw ScaleProtocolException(
        'Windows serial port discovery returned no data: '
        '${result.stderr.toString().trim()}',
      );
    }

    final payload = jsonDecode(output) as Map<String, dynamic>;
    if (payload['ok'] != true) {
      throw ScaleProtocolException(
        payload['error']?.toString() ?? 'Windows serial port discovery failed',
      );
    }

    final rawPorts = payload['ports'];
    if (rawPorts is List) {
      return rawPorts.map((port) => port.toString()).toList(growable: false);
    }
    if (rawPorts is String && rawPorts.trim().isNotEmpty) {
      return <String>[rawPorts.trim()];
    }
    return const <String>[];
  }

  Future<void> _readOnce() async {
    if (_busy) return;
    final portName = _portController.text.trim();
    final timeoutMs = int.tryParse(_timeoutController.text.trim()) ?? 1500;
    final definition = ScaleService.protocolDefinition(_protocol);

    setState(() {
      _busy = true;
      _lastError = null;
    });

    final startedAt = DateTime.now();
    try {
      final reading = await _scaleService.readFromConfig({
        'type': 'serial',
        'address': portName,
        'protocol': definition.protocol,
        'baud_rate': definition.baudRate,
        'data_bits': definition.dataBits,
        'parity': definition.parity,
        'stop_bits': definition.stopBits,
      }, timeout: Duration(milliseconds: timeoutMs));

      setState(() {
        _lastReading = reading;
        _lastError = null;
      });
      _log(
        'OK ${reading.weightKg.toStringAsFixed(3)} kg, '
        '${reading.responseTimeMs ?? DateTime.now().difference(startedAt).inMilliseconds} ms, '
        'raw ${ScaleService.bytesToHex(reading.rawBytes)}',
      );
    } on ScaleProtocolException catch (error) {
      setState(() => _lastError = error.message);
      _log('CHYBA ${error.message}');
    } catch (error) {
      setState(() => _lastError = error.toString());
      _log('CHYBA $error');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  void _toggleContinuous() {
    if (_continuous) {
      _timer?.cancel();
      setState(() => _continuous = false);
      _log('Průběžné čtení zastaveno');
      return;
    }

    final intervalMs = int.tryParse(_intervalController.text.trim()) ?? 1000;
    setState(() => _continuous = true);
    _log('Průběžné čtení spuštěno, interval $intervalMs ms');
    unawaited(_readOnce());
    _timer = Timer.periodic(
      Duration(milliseconds: intervalMs.clamp(250, 10000)),
      (_) => _readOnce(),
    );
  }

  void _log(String message) {
    final stamp = DateTime.now().toIso8601String().substring(11, 19);
    setState(() {
      _logs.insert(0, '$stamp  $message');
      if (_logs.length > 200) {
        _logs.removeRange(200, _logs.length);
      }
    });
  }

  Future<void> _checkForUpdate() async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    try {
      final info = await _updateService.check(appVersion);
      _log(
        'Aktualizace: aktuální ${info.currentVersion}, '
        'poslední ${info.latestVersion}',
      );
      if (!mounted) return;
      await _showUpdateDialog(info);
    } catch (error) {
      _log('CHYBA aktualizace: $error');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Kontrola aktualizace selhala: $error')),
      );
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  Future<void> _showUpdateDialog(GitHubUpdateInfo info) async {
    final title = info.updateAvailable
        ? 'Je dostupná nová verze'
        : 'Aplikace je aktuální';
    final message = info.updateAvailable
        ? 'Aktuální verze: ${info.currentVersion}\n'
            'Dostupná verze: ${info.latestVersion}'
        : 'Používáte verzi ${info.currentVersion}.';
    return showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Zavřít'),
          ),
          if (info.updateAvailable)
            FilledButton.icon(
              onPressed: () async {
                Navigator.of(context).pop();
                final messenger = ScaffoldMessenger.of(this.context);
                final opened = await _updateService.openUpdateUrl(info.url);
                if (!opened) {
                  messenger.showSnackBar(
                    const SnackBar(
                      content: Text(
                        'Nepodařilo se otevřít stránku aktualizace',
                      ),
                    ),
                  );
                }
              },
              icon: const Icon(Icons.open_in_new),
              label: const Text('Otevřít'),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final definition = ScaleService.protocolDefinition(_protocol);
    return Scaffold(
      appBar: AppBar(
        title: const Text('MODRIX Test vahy'),
        actions: [
          IconButton(
            tooltip: 'Zkontrolovat aktualizace',
            onPressed:
                _checkingUpdate ? null : () => unawaited(_checkForUpdate()),
            icon: _checkingUpdate
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.system_update),
          ),
          IconButton(
            tooltip: 'Obnovit COM porty',
            onPressed: () => unawaited(_refreshPorts()),
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: 'Zavřít',
            onPressed: () => exit(0),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 420,
                child: ListView(
                  children: [
                    const Center(child: ModrixBrandMark(size: 64)),
                    const SizedBox(height: 16),
                    Text(
                      'Samostatný test sériové váhy',
                      style: Theme.of(context).textTheme.headlineSmall,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Verze $appVersion',
                      style: Theme.of(context).textTheme.bodySmall,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 24),
                    _buildPortField(),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: _protocol,
                      decoration: const InputDecoration(
                        labelText: 'Protokol',
                        border: OutlineInputBorder(),
                      ),
                      items: ScaleService.supportedProtocols
                          .map(
                            (protocol) => DropdownMenuItem(
                              value: protocol.protocol,
                              child: Text(
                                '${protocol.label} (${protocol.serialLabel})',
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: _busy || _continuous
                          ? null
                          : (value) => setState(
                                () => _protocol =
                                    value ?? ScaleService.casErEcr10Protocol,
                              ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _timeoutController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Timeout čtení ms',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: TextField(
                            controller: _intervalController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Interval ms',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: [
                        FilledButton.icon(
                          onPressed: _busy ? null : _readOnce,
                          icon: _busy
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.scale),
                          label: const Text('Otestovat jednou'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _toggleContinuous,
                          icon: Icon(
                            _continuous ? Icons.stop : Icons.play_arrow,
                          ),
                          label: Text(_continuous ? 'Zastavit' : 'Měřit stále'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    _InfoCard(
                      title: 'Nastavení',
                      children: [
                        _InfoLine('Port', _portController.text.trim()),
                        _InfoLine('Protokol', definition.label),
                        _InfoLine('Sériově', definition.serialLabel),
                        _InfoLine('Platforma', Platform.operatingSystemVersion),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 20),
              Expanded(
                child: Column(
                  children: [
                    _buildResultPanel(),
                    const SizedBox(height: 16),
                    Expanded(child: _buildLogPanel()),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPortField() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _portController,
          decoration: const InputDecoration(
            labelText: 'COM port',
            hintText: 'např. COM3',
            border: OutlineInputBorder(),
          ),
          textCapitalization: TextCapitalization.characters,
        ),
        if (_ports.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final port in _ports)
                ChoiceChip(
                  label: Text(port),
                  selected: _portController.text.trim() == port,
                  onSelected: (_) => setState(() {
                    _portController.text = port;
                  }),
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildResultPanel() {
    final reading = _lastReading;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Výsledek', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 12),
            if (_lastError != null)
              SelectableText(
                _lastError!,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                  fontWeight: FontWeight.w600,
                ),
              )
            else if (reading == null)
              const Text('Zatím bez měření.')
            else ...[
              Text(
                '${reading.weightKg.toStringAsFixed(3)} kg',
                style: Theme.of(
                  context,
                ).textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              _InfoLine('Stabilní', reading.stable ? 'ano' : 'ne'),
              _InfoLine('Protokol', reading.protocol),
              _InfoLine(
                'Odezva',
                reading.responseTimeMs == null
                    ? '-'
                    : '${reading.responseTimeMs} ms',
              ),
              _InfoLine('Raw text', reading.rawPayload),
              _InfoLine('Raw HEX', ScaleService.bytesToHex(reading.rawBytes)),
              if (reading.diagnostics != null)
                _InfoLine('Diagnostika', reading.diagnostics.toString()),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLogPanel() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Log', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 12),
            Expanded(
              child: Scrollbar(
                thumbVisibility: true,
                child: ListView.builder(
                  itemCount: _logs.length,
                  itemBuilder: (context, index) => SelectableText(
                    _logs[index],
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoCard extends StatelessWidget {
  const _InfoCard({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(child: SelectableText(value.isEmpty ? '-' : value)),
        ],
      ),
    );
  }
}
