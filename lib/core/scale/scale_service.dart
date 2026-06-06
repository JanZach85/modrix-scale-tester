import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:libserialport/libserialport.dart';

class ScaleProtocolException implements Exception {
  ScaleProtocolException(
    this.message, {
    this.rawBytes = const <int>[],
    this.code,
  });

  final String message;
  final List<int> rawBytes;
  final String? code;

  @override
  String toString() => message;
}

class ScaleProtocolDefinition {
  const ScaleProtocolDefinition({
    required this.protocol,
    required this.label,
    required this.baudRate,
    required this.dataBits,
    required this.parity,
    required this.stopBits,
    required this.mode,
  });

  final String protocol;
  final String label;
  final int baudRate;
  final int dataBits;
  final String parity;
  final int stopBits;
  final String mode;

  String get serialLabel =>
      '$baudRate $dataBits${parity == 'none' ? 'N' : parity == 'even' ? 'E' : 'O'}$stopBits';

  Map<String, dynamic> toConfig() => {
        'protocol': protocol,
        'baud_rate': baudRate,
        'data_bits': dataBits,
        'parity': parity,
        'stop_bits': stopBits,
      };
}

class ScaleReading {
  const ScaleReading({
    required this.weightKg,
    required this.stable,
    required this.protocol,
    required this.rawPayload,
    required this.rawBytes,
    required this.readAt,
    this.responseTimeMs,
    this.diagnostics,
  });

  final double weightKg;
  final bool stable;
  final String protocol;
  final String rawPayload;
  final List<int> rawBytes;
  final DateTime readAt;
  final int? responseTimeMs;
  final Map<String, dynamic>? diagnostics;

  ScaleReading copyWith({
    int? responseTimeMs,
    Map<String, dynamic>? diagnostics,
  }) {
    return ScaleReading(
      weightKg: weightKg,
      stable: stable,
      protocol: protocol,
      rawPayload: rawPayload,
      rawBytes: rawBytes,
      readAt: readAt,
      responseTimeMs: responseTimeMs ?? this.responseTimeMs,
      diagnostics: diagnostics ?? this.diagnostics,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'weight_kg': weightKg,
      'stable': stable,
      'protocol': protocol,
      'raw_payload': rawPayload,
      'raw_hex': ScaleService.bytesToHex(rawBytes),
      'read_at': readAt.toIso8601String(),
      if (responseTimeMs != null) 'response_time_ms': responseTimeMs,
      if (diagnostics != null) 'diagnostics': diagnostics,
    };
  }
}

class _WindowsScaleHelperResult {
  const _WindowsScaleHelperResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
}

class _WindowsScaleHelperPayload {
  const _WindowsScaleHelperPayload({
    required this.payload,
    required this.totalMs,
    required this.requestId,
    required this.restartCount,
    required this.mode,
  });

  final Map<String, dynamic> payload;
  final int totalMs;
  final int requestId;
  final int restartCount;
  final String mode;
}

class _WindowsScaleHelperTransportException implements Exception {
  const _WindowsScaleHelperTransportException(this.message);

  final String message;

  @override
  String toString() => message;
}

class _WindowsScaleHelperClient {
  Process? _process;
  Directory? _helperDir;
  StreamSubscription<String>? _stdoutSubscription;
  StreamSubscription<String>? _stderrSubscription;
  final Map<int, Completer<Map<String, dynamic>>> _pending =
      <int, Completer<Map<String, dynamic>>>{};
  final StringBuffer _stderrBuffer = StringBuffer();
  Future<void>? _startFuture;
  int _requestSeq = 0;
  int _restartCount = 0;

  int get restartCount => _restartCount;

  Future<_WindowsScaleHelperPayload> read({
    required String portName,
    required ScaleProtocolDefinition definition,
    required Duration timeout,
    required int baudRate,
    required int dataBits,
    required String parity,
    required int stopBits,
  }) async {
    await _ensureStarted();
    final process = _process;
    if (process == null) {
      throw const _WindowsScaleHelperTransportException(
        'Windows scale helper is not running',
      );
    }

    final requestId = ++_requestSeq;
    final completer = Completer<Map<String, dynamic>>();
    _pending[requestId] = completer;
    final request = <String, dynamic>{
      'request_id': requestId,
      'port_name': portName,
      'baud_rate': baudRate,
      'data_bits': dataBits,
      'parity': ScaleService._windowsParity(parity),
      'stop_bits': ScaleService._windowsStopBits(stopBits),
      'protocol': definition.protocol,
      'timeout_ms': timeout.inMilliseconds,
    };

    final totalWatch = Stopwatch()..start();
    try {
      process.stdin.writeln(jsonEncode(request));
      await process.stdin.flush();
    } catch (e) {
      _pending.remove(requestId);
      await _restart();
      throw _WindowsScaleHelperTransportException(
        'Windows scale helper write failed: $e',
      );
    }

    final deadline = timeout + const Duration(seconds: 2);
    Map<String, dynamic> payload;
    try {
      payload = await completer.future.timeout(deadline);
    } on TimeoutException {
      _pending.remove(requestId);
      await _restart();
      throw _WindowsScaleHelperTransportException(
        'Timed out waiting for persistent Windows scale helper after '
        '${deadline.inMilliseconds} ms',
      );
    }
    totalWatch.stop();

    return _WindowsScaleHelperPayload(
      payload: payload,
      totalMs: totalWatch.elapsedMilliseconds,
      requestId: requestId,
      restartCount: _restartCount,
      mode: 'persistent',
    );
  }

  Future<void> dispose() async {
    try {
      _process?.stdin.writeln(jsonEncode({'command': 'shutdown'}));
      await _process?.stdin.flush();
    } catch (_) {}
    _process?.kill();
    _process = null;
    await _stdoutSubscription?.cancel();
    await _stderrSubscription?.cancel();
    _stdoutSubscription = null;
    _stderrSubscription = null;
    _completePendingWithError(
      const _WindowsScaleHelperTransportException(
        'Windows scale helper stopped',
      ),
    );
    try {
      await _helperDir?.delete(recursive: true);
    } catch (_) {}
    _helperDir = null;
  }

  Future<void> _ensureStarted() {
    final running = _process;
    if (running != null) return Future<void>.value();
    return _startFuture ??= _start();
  }

  Future<void> _start() async {
    try {
      _helperDir ??=
          await Directory.systemTemp.createTemp('modrix_scale_helper_live_');
      final helperFile = File(
        '${_helperDir!.path}${Platform.pathSeparator}scale_helper_server.ps1',
      );
      await helperFile.writeAsString(
        ScaleService._windowsScaleHelperServerScript,
        encoding: utf8,
      );
      final process = await Process.start(
        'powershell.exe',
        <String>[
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          helperFile.path,
        ],
        runInShell: false,
      );
      _process = process;
      _stderrBuffer.clear();
      _stdoutSubscription = process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_handleLine, onError: _handleStreamError);
      _stderrSubscription = process.stderr
          .transform(utf8.decoder)
          .listen((chunk) => _stderrBuffer.write(chunk));
      unawaited(process.exitCode.then((exitCode) {
        if (identical(_process, process)) {
          _process = null;
          _completePendingWithError(
            _WindowsScaleHelperTransportException(
              'Windows scale helper exited with code $exitCode: '
              '${_stderrBuffer.toString().trim()}',
            ),
          );
        }
      }));
    } on ProcessException catch (e) {
      throw _WindowsScaleHelperTransportException(
        'Windows scale helper could not start powershell.exe: ${e.message}',
      );
    } finally {
      _startFuture = null;
    }
  }

  void _handleLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return;
    Map<String, dynamic> payload;
    try {
      payload = Map<String, dynamic>.from(jsonDecode(trimmed) as Map);
    } catch (_) {
      _completePendingWithError(
        _WindowsScaleHelperTransportException(
          'Windows scale helper returned invalid data: $trimmed',
        ),
      );
      return;
    }
    final requestId = payload['request_id'];
    if (requestId is! num) return;
    final completer = _pending.remove(requestId.toInt());
    if (completer != null && !completer.isCompleted) {
      completer.complete(payload);
    }
  }

  void _handleStreamError(Object error) {
    _completePendingWithError(
      _WindowsScaleHelperTransportException(
        'Windows scale helper stream failed: $error',
      ),
    );
  }

  Future<void> _restart() async {
    _restartCount += 1;
    await dispose();
  }

  void _completePendingWithError(Object error) {
    final pending = List<Completer<Map<String, dynamic>>>.from(
      _pending.values,
    );
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.completeError(error);
    }
  }
}

class ScaleService {
  static const String casErEcr1Protocol = 'cas_er_ecr1';
  static const String casErEcr2Protocol = 'cas_er_ecr2';
  static const String casErEcr3Protocol = 'cas_er_ecr3';
  static const String casErEcr4Protocol = 'cas_er_ecr4';
  static const String casErEcr5Protocol = 'cas_er_ecr5';
  static const String casErEcr6Protocol = 'cas_er_ecr6';
  static const String casErEcr8Protocol = 'cas_er_ecr8';
  static const String casErEcr10Protocol = 'cas_er_ecr10';
  static const String casErEcr13Protocol = 'cas_er_ecr13';
  static const String casErEcr14Protocol = 'cas_er_ecr14';
  static const String casErEcr15Protocol = 'cas_er_ecr15';

  static const int _soh = 0x01;
  static const int _stx = 0x02;
  static const int _etx = 0x03;
  static const int _enq = 0x05;
  static const int _ack = 0x06;
  static const int _lf = 0x0A;
  static const int _cr = 0x0D;
  static const int _dc1 = 0x11;
  static const int _dc2 = 0x12;
  static const int _nak = 0x15;
  static const int _rs = 0x1E;
  static const int _requestWeight = 0x57; // 'W'
  static const Duration _windowsHelperStartupBudget = Duration(seconds: 10);
  static const Duration _unstableRetryDelay = Duration(milliseconds: 150);
  static const int _readMaxAttempts = 5;
  static const int _healthMaxAttempts = 2;
  static final _WindowsScaleHelperClient _windowsHelperClient =
      _WindowsScaleHelperClient();

  static const List<ScaleProtocolDefinition> supportedProtocols = [
    ScaleProtocolDefinition(
      protocol: casErEcr1Protocol,
      label: 'CAS ER+ ECr1',
      baudRate: 9600,
      dataBits: 7,
      parity: 'even',
      stopBits: 1,
      mode: 'enq_dc2',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr2Protocol,
      label: 'CAS ER+ ECr2',
      baudRate: 9600,
      dataBits: 7,
      parity: 'even',
      stopBits: 1,
      mode: 'request',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr3Protocol,
      label: 'CAS ER+ ECr3',
      baudRate: 9600,
      dataBits: 7,
      parity: 'even',
      stopBits: 1,
      mode: 'stream_or_w_start',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr4Protocol,
      label: 'CAS ER+ ECr4',
      baudRate: 9600,
      dataBits: 7,
      parity: 'even',
      stopBits: 1,
      mode: 'request',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr5Protocol,
      label: 'CAS ER+ ECr5',
      baudRate: 9600,
      dataBits: 7,
      parity: 'even',
      stopBits: 1,
      mode: 'request',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr6Protocol,
      label: 'CAS ER+ ECr6',
      baudRate: 9600,
      dataBits: 8,
      parity: 'none',
      stopBits: 1,
      mode: 'enq_dc1',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr8Protocol,
      label: 'CAS ER+ ECr8',
      baudRate: 9600,
      dataBits: 7,
      parity: 'even',
      stopBits: 1,
      mode: 'request',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr10Protocol,
      label: 'CAS ER+ ECr10',
      baudRate: 9600,
      dataBits: 8,
      parity: 'none',
      stopBits: 1,
      mode: 'request',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr13Protocol,
      label: 'CAS ER+ ECr13',
      baudRate: 9600,
      dataBits: 8,
      parity: 'none',
      stopBits: 1,
      mode: 'enq',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr14Protocol,
      label: 'CAS ER+ ECr14',
      baudRate: 9600,
      dataBits: 8,
      parity: 'none',
      stopBits: 1,
      mode: 'stream',
    ),
    ScaleProtocolDefinition(
      protocol: casErEcr15Protocol,
      label: 'CAS ER+ ECr15',
      baudRate: 9600,
      dataBits: 8,
      parity: 'none',
      stopBits: 1,
      mode: 'stream',
    ),
  ];

  @visibleForTesting
  static String get windowsScaleReadScriptForTesting => _windowsScaleReadScript;

  @visibleForTesting
  static String get windowsScaleHelperServerScriptForTesting =>
      _windowsScaleHelperServerScript;

  static ScaleProtocolDefinition defaultProtocolDefinition =
      protocolDefinition(casErEcr10Protocol);

  static ScaleProtocolDefinition protocolDefinition(String? rawProtocol) {
    final protocol = normalizeProtocol(rawProtocol);
    return supportedProtocols.firstWhere(
      (definition) => definition.protocol == protocol,
      orElse: () => throw ScaleProtocolException(
        'Unsupported scale protocol: ${rawProtocol ?? protocol}',
      ),
    );
  }

  static bool isSupportedProtocol(String? rawProtocol) {
    try {
      protocolDefinition(rawProtocol);
      return true;
    } catch (_) {
      return false;
    }
  }

  static String normalizeProtocol(String? rawProtocol) {
    final value = rawProtocol?.trim().toLowerCase();
    if (value == null || value.isEmpty || value == 'cas_er') {
      return casErEcr10Protocol;
    }
    if (value.startsWith('ecr')) {
      return 'cas_er_$value';
    }
    return value;
  }

  static String? _normalizePortName(Object? rawPortName) {
    var value = rawPortName?.toString().trim();
    if (value == null || value.isEmpty) return null;

    for (var i = 0; i < 2; i++) {
      if (value!.length >= 2) {
        final first = value.codeUnitAt(0);
        final last = value.codeUnitAt(value.length - 1);
        if ((first == 0x22 && last == 0x22) ||
            (first == 0x27 && last == 0x27)) {
          value = value.substring(1, value.length - 1).trim();
          continue;
        }
      }
      break;
    }

    if (value!.isEmpty || value.toLowerCase() == 'null' || value == '-') {
      return null;
    }
    return value;
  }

  Future<ScaleReading> readFromConfig(
    Map<String, dynamic> config, {
    Duration timeout = const Duration(milliseconds: 1500),
  }) {
    return _readFromConfigWithRetries(
      config,
      timeout: timeout,
      maxAttempts: _readMaxAttempts,
    );
  }

  Future<ScaleReading> healthCheckFromConfig(
    Map<String, dynamic> config, {
    Duration timeout = const Duration(milliseconds: 800),
  }) {
    return _readFromConfigWithRetries(
      config,
      timeout: timeout,
      maxAttempts: _healthMaxAttempts,
    );
  }

  Future<void> dispose() async {
    if (Platform.isWindows) {
      await _windowsHelperClient.dispose();
    }
  }

  Future<ScaleReading> _readFromConfigWithRetries(
    Map<String, dynamic> config, {
    required Duration timeout,
    required int maxAttempts,
  }) async {
    final definition = protocolDefinition(config['protocol']?.toString());
    final address = _normalizePortName(config['address']);
    if (address == null) {
      throw ScaleProtocolException(
        'Scale serial address is not configured',
        code: 'not_configured',
      );
    }

    return _readProtocolWithRetries(
      portName: address,
      definition: definition,
      timeout: timeout,
      baudRate: _intConfig(config['baud_rate']) ?? definition.baudRate,
      dataBits: _intConfig(config['data_bits']) ?? definition.dataBits,
      parity: config['parity']?.toString() ?? definition.parity,
      stopBits: _intConfig(config['stop_bits']) ?? definition.stopBits,
      maxAttempts: maxAttempts,
    );
  }

  Future<ScaleReading> readCasErEcr10({
    required String portName,
    Duration timeout = const Duration(milliseconds: 1500),
    int baudRate = 9600,
  }) {
    return readProtocol(
      portName: portName,
      definition: protocolDefinition(casErEcr10Protocol),
      timeout: timeout,
      baudRate: baudRate,
      dataBits: 8,
      parity: 'none',
      stopBits: 1,
    );
  }

  Future<ScaleReading> _readProtocolWithRetries({
    required String portName,
    required ScaleProtocolDefinition definition,
    required Duration timeout,
    required int baudRate,
    required int dataBits,
    required String parity,
    required int stopBits,
    required int maxAttempts,
  }) async {
    final attempts = maxAttempts.clamp(1, 20);
    var unstableAttempts = 0;
    ScaleProtocolException? lastUnstable;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      try {
        final reading = await readProtocol(
          portName: portName,
          definition: definition,
          timeout: timeout,
          baudRate: baudRate,
          dataBits: dataBits,
          parity: parity,
          stopBits: stopBits,
        );
        if (reading.stable) {
          return reading.copyWith(
            diagnostics: {
              ...?reading.diagnostics,
              'attempts': attempt,
              'unstable_attempts': unstableAttempts,
            },
          );
        }
        unstableAttempts += 1;
        lastUnstable = ScaleProtocolException(
          'Scale is not stable',
          rawBytes: reading.rawBytes,
          code: 'unstable',
        );
      } on ScaleProtocolException catch (e) {
        if (!_isUnstableScaleError(e)) rethrow;
        unstableAttempts += 1;
        lastUnstable = e;
      }
      if (attempt < attempts) {
        await Future<void>.delayed(_unstableRetryDelay);
      }
    }
    throw ScaleProtocolException(
      lastUnstable?.message ?? 'Scale is not stable',
      rawBytes: lastUnstable?.rawBytes ?? const <int>[],
      code: 'unstable',
    );
  }

  Future<ScaleReading> readProtocol({
    required String portName,
    required ScaleProtocolDefinition definition,
    required Duration timeout,
    required int baudRate,
    required int dataBits,
    required String parity,
    required int stopBits,
  }) async {
    final name = _normalizePortName(portName);
    if (name == null) {
      throw ScaleProtocolException('Scale serial address is not configured');
    }

    if (Platform.isWindows) {
      return _readProtocolViaWindowsProcess(
        portName: name,
        definition: definition,
        timeout: timeout,
        baudRate: baudRate,
        dataBits: dataBits,
        parity: parity,
        stopBits: stopBits,
      );
    }

    SerialPort? port;
    SerialPortConfig? serialConfig;
    try {
      port = SerialPort(name);
      if (!port.openReadWrite()) {
        throw ScaleProtocolException(
          'Serial port $name open failed: '
          '${SerialPort.lastError?.message ?? "unknown error"}',
        );
      }

      serialConfig = SerialPortConfig()
        ..baudRate = baudRate
        ..bits = dataBits
        ..parity = _serialParity(parity)
        ..stopBits = stopBits
        ..setFlowControl(SerialPortFlowControl.none)
        ..rts = SerialPortRts.on
        ..dtr = SerialPortDtr.on;
      port.config = serialConfig;
      port.flush();

      switch (definition.protocol) {
        case casErEcr1Protocol:
          return _readEcr1(port, timeout);
        case casErEcr2Protocol:
          _write(port, const <int>[_requestWeight]);
          return parseCasErEcr2Frame(_readUntil(port, _cr, timeout));
        case casErEcr3Protocol:
          return _readEcr3(port, timeout);
        case casErEcr4Protocol:
          _write(port, const <int>[_requestWeight, _cr]);
          return parseCasErEcr4Frame(_readUntil(port, _etx, timeout));
        case casErEcr5Protocol:
          _write(port, const <int>[_requestWeight, _cr]);
          return parseCasErEcr5Frame(_readUntil(port, _etx, timeout));
        case casErEcr6Protocol:
          return _readEcr6(port, timeout);
        case casErEcr8Protocol:
          _write(port, const <int>[_requestWeight, _cr]);
          return parseCasErEcr8Frame(_readUntil(port, _etx, timeout));
        case casErEcr10Protocol:
          _write(port, const <int>[_requestWeight]);
          return parseCasErEcr10Frame(_readUntil(port, _cr, timeout));
        case casErEcr13Protocol:
          _write(port, const <int>[_enq]);
          return parseCasErEcr13Frame(_readUntil(port, _rs, timeout));
        case casErEcr14Protocol:
          return parseCasErEcr14Frame(_readUntil(port, _rs, timeout));
        case casErEcr15Protocol:
          return parseCasErEcr15Frame(_readUntil(port, _rs, timeout));
        default:
          throw ScaleProtocolException(
            'Unsupported scale protocol: ${definition.protocol}',
          );
      }
    } on SerialPortError catch (e) {
      throw ScaleProtocolException('Serial port $name error: $e');
    } finally {
      if (port?.isOpen ?? false) {
        port?.close();
      }
      port?.dispose();
      serialConfig?.dispose();
    }
  }

  Future<ScaleReading> _readProtocolViaWindowsProcess({
    required String portName,
    required ScaleProtocolDefinition definition,
    required Duration timeout,
    required int baudRate,
    required int dataBits,
    required String parity,
    required int stopBits,
  }) async {
    try {
      final result = await _windowsHelperClient.read(
        portName: portName,
        definition: definition,
        timeout: timeout,
        baudRate: baudRate,
        dataBits: dataBits,
        parity: parity,
        stopBits: stopBits,
      );
      return _scaleReadingFromWindowsPayload(definition, result);
    } on _WindowsScaleHelperTransportException {
      return _readProtocolViaWindowsOneShotProcess(
        portName: portName,
        definition: definition,
        timeout: timeout,
        baudRate: baudRate,
        dataBits: dataBits,
        parity: parity,
        stopBits: stopBits,
      );
    }
  }

  Future<ScaleReading> _readProtocolViaWindowsOneShotProcess({
    required String portName,
    required ScaleProtocolDefinition definition,
    required Duration timeout,
    required int baudRate,
    required int dataBits,
    required String parity,
    required int stopBits,
  }) async {
    final totalWatch = Stopwatch()..start();
    Directory? helperDir;
    _WindowsScaleHelperResult result;
    try {
      helperDir = await Directory.systemTemp.createTemp('modrix_scale_helper_');
      final helperFile = File(
        '${helperDir.path}${Platform.pathSeparator}read_scale.ps1',
      );
      await helperFile.writeAsString(_windowsScaleReadScript, encoding: utf8);
      result = await _runWindowsScaleHelper(
        <String>[
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          helperFile.path,
          portName,
          baudRate.toString(),
          dataBits.toString(),
          _windowsParity(parity),
          _windowsStopBits(stopBits),
          definition.protocol,
          timeout.inMilliseconds.toString(),
        ],
        timeout + _windowsHelperStartupBudget,
      );
    } finally {
      try {
        await helperDir?.delete(recursive: true);
      } catch (_) {}
    }
    totalWatch.stop();

    final output = result.stdout.trim();
    if (result.exitCode != 0 && output.isEmpty) {
      throw ScaleProtocolException(
        'Windows scale helper failed: ${result.stderr.trim()}',
      );
    }
    if (output.isEmpty) {
      throw ScaleProtocolException('Windows scale helper returned no data');
    }

    Map<String, dynamic> payload;
    try {
      payload = Map<String, dynamic>.from(jsonDecode(output) as Map);
    } catch (_) {
      throw ScaleProtocolException(
        'Windows scale helper returned invalid data: $output',
      );
    }

    if (payload['ok'] != true) {
      throw ScaleProtocolException(
        payload['error']?.toString() ?? 'Windows scale helper failed',
      );
    }

    final rawBytes = _bytesFromHex(payload['raw_hex']?.toString() ?? '');
    final diagnostics = <String, dynamic>{
      'driver': 'windows_powershell_serialport',
      'helper_mode': 'oneshot',
      'total_ms': totalWatch.elapsedMilliseconds,
      if (payload['helper_ms'] is num)
        'helper_ms': (payload['helper_ms'] as num).toInt(),
      if (payload['port_open_ms'] is num)
        'port_open_ms': (payload['port_open_ms'] as num).toInt(),
      if (payload['read_ms'] is num)
        'read_ms': (payload['read_ms'] as num).toInt(),
      if (payload['raw_length'] is num)
        'raw_length': (payload['raw_length'] as num).toInt(),
    };
    return _parseProtocolFrame(definition.protocol, rawBytes).copyWith(
      responseTimeMs: totalWatch.elapsedMilliseconds,
      diagnostics: diagnostics,
    );
  }

  ScaleReading _scaleReadingFromWindowsPayload(
    ScaleProtocolDefinition definition,
    _WindowsScaleHelperPayload result,
  ) {
    final payload = result.payload;
    if (payload['ok'] != true) {
      throw ScaleProtocolException(
        payload['error']?.toString() ?? 'Windows scale helper failed',
      );
    }

    final rawBytes = _bytesFromHex(payload['raw_hex']?.toString() ?? '');
    final diagnostics = <String, dynamic>{
      'driver': 'windows_powershell_serialport',
      'helper_mode': result.mode,
      'total_ms': result.totalMs,
      'request_id': result.requestId,
      'helper_restart_count': result.restartCount,
      if (payload['helper_ms'] is num)
        'helper_ms': (payload['helper_ms'] as num).toInt(),
      if (payload['port_open_ms'] is num)
        'port_open_ms': (payload['port_open_ms'] as num).toInt(),
      if (payload['read_ms'] is num)
        'read_ms': (payload['read_ms'] as num).toInt(),
      if (payload['raw_length'] is num)
        'raw_length': (payload['raw_length'] as num).toInt(),
    };
    return _parseProtocolFrame(definition.protocol, rawBytes).copyWith(
      responseTimeMs: result.totalMs,
      diagnostics: diagnostics,
    );
  }

  Future<_WindowsScaleHelperResult> _runWindowsScaleHelper(
    List<String> arguments,
    Duration helperDeadline,
  ) async {
    final Process process;
    try {
      process = await Process.start(
        'powershell.exe',
        arguments,
        runInShell: false,
      );
    } on ProcessException catch (e) {
      throw ScaleProtocolException(
        'Windows scale helper could not start powershell.exe: ${e.message}',
      );
    }
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();

    var timedOut = false;
    final exitCode = await process.exitCode.timeout(
      helperDeadline,
      onTimeout: () {
        timedOut = true;
        process.kill();
        return 124;
      },
    );
    final stdout = await stdoutFuture;
    final stderr = await stderrFuture;

    if (timedOut) {
      throw ScaleProtocolException(
        'Timed out waiting for Windows scale helper after '
        '${helperDeadline.inMilliseconds} ms. PowerShell startup, serial port '
        'open, or scale response did not finish in time.',
      );
    }

    return _WindowsScaleHelperResult(
      exitCode: exitCode,
      stdout: stdout,
      stderr: stderr,
    );
  }

  static ScaleReading _readEcr1(SerialPort port, Duration timeout) {
    _write(port, const <int>[_enq]);
    final ack = _readUntil(port, _ack, timeout);
    if (ack.length != 1 || ack.first != _ack) {
      throw ScaleProtocolException(
        'CAS ER+ ECr1 did not acknowledge ENQ',
        rawBytes: ack,
      );
    }
    _write(port, const <int>[_dc2]);
    return parseCasErEcr1Frame(_readUntil(port, _etx, timeout));
  }

  static ScaleReading _readEcr3(SerialPort port, Duration timeout) {
    final passive = _tryReadUntil(
      port,
      _cr,
      const Duration(milliseconds: 450),
    );
    if (passive != null) return parseCasErEcr3Frame(passive);
    _write(port, const <int>[_requestWeight]);
    return parseCasErEcr3Frame(_readUntil(port, _cr, timeout));
  }

  static ScaleReading _readEcr6(SerialPort port, Duration timeout) {
    _write(port, const <int>[_enq]);
    final ack = _readUntil(port, _ack, timeout);
    if (ack.length != 1 || ack.first != _ack) {
      throw ScaleProtocolException(
        'CAS ER+ ECr6 did not acknowledge ENQ',
        rawBytes: ack,
      );
    }
    _write(port, const <int>[_dc1]);
    return parseCasErEcr6Frame(_readUntil(port, _lf, timeout));
  }

  static ScaleReading _parseProtocolFrame(String protocol, List<int> rawBytes) {
    switch (protocol) {
      case casErEcr1Protocol:
        return parseCasErEcr1Frame(rawBytes);
      case casErEcr2Protocol:
        return parseCasErEcr2Frame(rawBytes);
      case casErEcr3Protocol:
        return parseCasErEcr3Frame(rawBytes);
      case casErEcr4Protocol:
        return parseCasErEcr4Frame(rawBytes);
      case casErEcr5Protocol:
        return parseCasErEcr5Frame(rawBytes);
      case casErEcr6Protocol:
        return parseCasErEcr6Frame(rawBytes);
      case casErEcr8Protocol:
        return parseCasErEcr8Frame(rawBytes);
      case casErEcr10Protocol:
        return parseCasErEcr10Frame(rawBytes);
      case casErEcr13Protocol:
        return parseCasErEcr13Frame(rawBytes);
      case casErEcr14Protocol:
        return parseCasErEcr14Frame(rawBytes);
      case casErEcr15Protocol:
        return parseCasErEcr15Frame(rawBytes);
      default:
        throw ScaleProtocolException('Unsupported scale protocol: $protocol');
    }
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr1Frame(List<int> rawBytes) {
    final frame = _firstStxDelimitedFrame(rawBytes, _etx);
    if (frame == null || frame.length != 9) {
      throw ScaleProtocolException(
        'CAS ER+ ECr1 response has invalid framing',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    if (frame[7] != _xor(frame.sublist(1, 7))) {
      throw ScaleProtocolException('CAS ER+ ECr1 BCC mismatch',
          rawBytes: frame);
    }
    final payload = String.fromCharCodes(frame.sublist(1, 7));
    return _reading(
      protocol: casErEcr1Protocol,
      rawPayload: payload,
      rawBytes: frame,
      weightKg: _parseImpliedThousandths(payload.substring(1)),
      stable: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr2Frame(List<int> rawBytes) {
    final frame = _firstStxDelimitedFrame(rawBytes, _cr);
    if (frame == null || frame.length != 8) {
      throw ScaleProtocolException(
        'CAS ER+ ECr2 response has invalid framing',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    final payload = String.fromCharCodes(frame.sublist(1, 7));
    if (payload.startsWith('?')) {
      throw ScaleProtocolException(
        'Scale rejected ECr2 request: ${_describeErrorPayload(payload)}',
        rawBytes: frame,
      );
    }
    return _reading(
      protocol: casErEcr2Protocol,
      rawPayload: payload,
      rawBytes: frame,
      weightKg: _parseImpliedThousandths(payload),
      stable: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr3Frame(List<int> rawBytes) {
    final frame = _firstStxDelimitedFrame(rawBytes, _cr);
    if (frame == null || frame.length != 7) {
      throw ScaleProtocolException(
        'CAS ER+ ECr3 response has invalid framing',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    final payload = String.fromCharCodes(frame.sublist(1, 6));
    return _reading(
      protocol: casErEcr3Protocol,
      rawPayload: payload,
      rawBytes: frame,
      weightKg: _parseImpliedThousandths(payload),
      stable: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr4Frame(List<int> rawBytes) {
    return _parseLfWeightStatusFrame(
      rawBytes,
      protocol: casErEcr4Protocol,
      requireStatusPrefix: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr5Frame(List<int> rawBytes) {
    return _parseLfWeightStatusFrame(
      rawBytes,
      protocol: casErEcr5Protocol,
      requireStatusPrefix: false,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr6Frame(List<int> rawBytes) {
    final frame = _firstSohLfFrame(rawBytes);
    if (frame == null || frame.length < 15) {
      throw ScaleProtocolException(
        'CAS ER+ ECr6 response has invalid framing',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    final status = String.fromCharCode(frame[2]);
    final sign = String.fromCharCode(frame[3]);
    final weightText = String.fromCharCodes(frame.sublist(4, 10)).trim();
    final unit = String.fromCharCodes(frame.sublist(10, 12)).trim();
    if (status != 'S') {
      throw ScaleProtocolException(
        'CAS ER+ ECr6 scale is not stable: $status',
        rawBytes: frame,
      );
    }
    final weight = _parseDecimal(weightText);
    return _reading(
      protocol: casErEcr6Protocol,
      rawPayload: '$status$sign$weightText$unit',
      rawBytes: frame,
      weightKg: sign == '-' ? -weight : weight,
      stable: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr8Frame(List<int> rawBytes) {
    return _parseLfWeightStatusFrame(
      rawBytes,
      protocol: casErEcr8Protocol,
      requireStatusPrefix: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr10Frame(List<int> rawBytes) {
    final frame = _firstStxDelimitedFrame(rawBytes, _cr);
    if (frame == null) {
      throw ScaleProtocolException(
        'CAS ER+ ECr10 response is incomplete',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    if (frame.length < 4) {
      throw ScaleProtocolException(
        'CAS ER+ ECr10 response has invalid framing',
        rawBytes: frame,
      );
    }

    final payload = String.fromCharCodes(frame.sublist(1, frame.length - 1));
    if (payload.startsWith('?')) {
      throw ScaleProtocolException(
        'Scale rejected ECr10 request: ${_describeErrorPayload(payload)}',
        rawBytes: frame,
      );
    }
    if (payload.contains('-')) {
      throw ScaleProtocolException(
        'Scale returned invalid ECr10 weight payload: $payload',
        rawBytes: frame,
      );
    }

    return _reading(
      protocol: casErEcr10Protocol,
      rawPayload: payload,
      rawBytes: frame,
      weightKg: _parseDecimal(payload.trim()),
      stable: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr13Frame(List<int> rawBytes) {
    final frame = _firstDelimitedFrame(rawBytes, _rs);
    if (frame == null || frame.length != 6) {
      throw ScaleProtocolException(
        'CAS ER+ ECr13 response has invalid framing',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    final payload = String.fromCharCodes(frame.sublist(0, 5));
    return _reading(
      protocol: casErEcr13Protocol,
      rawPayload: payload,
      rawBytes: frame,
      weightKg: _parseImpliedThousandths(payload),
      stable: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr14Frame(List<int> rawBytes) {
    final frame = _firstDelimitedFrame(rawBytes, _rs);
    if (frame == null || frame.length != 7) {
      throw ScaleProtocolException(
        'CAS ER+ ECr14 response has invalid framing',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    final status = String.fromCharCode(frame[0]);
    final payload = String.fromCharCodes(frame.sublist(1, 6));
    if (status != 'S') {
      throw ScaleProtocolException(
        'CAS ER+ ECr14 scale is not stable: $status',
        rawBytes: frame,
      );
    }
    return _reading(
      protocol: casErEcr14Protocol,
      rawPayload: '$status$payload',
      rawBytes: frame,
      weightKg: _parseImpliedThousandths(payload),
      stable: true,
    );
  }

  @visibleForTesting
  static ScaleReading parseCasErEcr15Frame(List<int> rawBytes) {
    final frame = _firstDelimitedFrame(rawBytes, _rs);
    if (frame == null || frame.length != 9) {
      throw ScaleProtocolException(
        'CAS ER+ ECr15 response has invalid framing',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    final status1 = String.fromCharCode(frame[0]);
    final status2 = String.fromCharCode(frame[1]);
    final status3 = String.fromCharCode(frame[2]);
    final payload = String.fromCharCodes(frame.sublist(3, 8));
    if (status1 == 'O' || status2 != 'S') {
      throw ScaleProtocolException(
        'CAS ER+ ECr15 scale is not stable: $status1$status2$status3',
        rawBytes: frame,
      );
    }
    return _reading(
      protocol: casErEcr15Protocol,
      rawPayload: '$status1$status2$status3$payload',
      rawBytes: frame,
      weightKg: status3 == '-'
          ? -_parseImpliedThousandths(payload)
          : _parseImpliedThousandths(payload),
      stable: true,
    );
  }

  static ScaleReading _parseLfWeightStatusFrame(
    List<int> rawBytes, {
    required String protocol,
    required bool requireStatusPrefix,
  }) {
    final frame = _firstDelimitedFrame(rawBytes, _etx);
    if (frame == null) {
      throw ScaleProtocolException(
        'CAS ER+ response is incomplete',
        rawBytes: List<int>.from(rawBytes),
      );
    }
    final firstCr = frame.indexOf(_cr);
    if (frame.isEmpty || frame.first != _lf || firstCr < 0) {
      throw ScaleProtocolException(
        'CAS ER+ response has invalid LF weight framing',
        rawBytes: frame,
      );
    }
    final weightUnit = String.fromCharCodes(frame.sublist(1, firstCr));
    final statusStart = frame.indexOf(_lf, firstCr + 1);
    final statusCr = statusStart < 0 ? -1 : frame.indexOf(_cr, statusStart + 1);
    final status = statusStart >= 0 && statusCr > statusStart
        ? String.fromCharCodes(frame.sublist(statusStart + 1, statusCr))
        : '';
    if (requireStatusPrefix && status.isNotEmpty && !status.startsWith('S')) {
      throw ScaleProtocolException(
        'CAS ER+ scale status is not stable: $status',
        rawBytes: frame,
      );
    }
    final match = RegExp(r'-?\d+(?:\.\d+)?').firstMatch(weightUnit);
    if (match == null) {
      throw ScaleProtocolException(
        'CAS ER+ weight payload is not numeric: $weightUnit',
        rawBytes: frame,
      );
    }
    final payload = match.group(0)!;
    return _reading(
      protocol: protocol,
      rawPayload: '$weightUnit|$status',
      rawBytes: frame,
      weightKg: _parseDecimal(payload),
      stable: status.isEmpty || status.startsWith('S') || status == '00',
    );
  }

  static ScaleReading _reading({
    required String protocol,
    required String rawPayload,
    required List<int> rawBytes,
    required double weightKg,
    required bool stable,
  }) {
    if (weightKg < 0) {
      throw ScaleProtocolException(
        'Scale returned negative weight: $weightKg',
        rawBytes: rawBytes,
      );
    }
    return ScaleReading(
      weightKg: weightKg,
      stable: stable,
      protocol: protocol,
      rawPayload: rawPayload,
      rawBytes: List<int>.from(rawBytes),
      readAt: DateTime.now(),
    );
  }

  static void _write(SerialPort port, List<int> bytes) {
    final written = port.write(Uint8List.fromList(bytes), timeout: 500);
    if (written != bytes.length) {
      throw ScaleProtocolException('Scale request write failed');
    }
    port.drain();
  }

  static String bytesToHex(List<int> bytes) {
    return bytes
        .map((byte) => byte.toRadixString(16).toUpperCase().padLeft(2, '0'))
        .join(' ');
  }

  static List<int> _bytesFromHex(String hex) {
    final bytes = <int>[];
    for (final part in hex.split(RegExp(r'\s+'))) {
      if (part.isEmpty) continue;
      final value = int.tryParse(part, radix: 16);
      if (value == null || value < 0 || value > 255) {
        throw ScaleProtocolException('Scale returned invalid hex byte: $part');
      }
      bytes.add(value);
    }
    return bytes;
  }

  static List<int> _readUntil(
    SerialPort port,
    int delimiter,
    Duration timeout,
  ) {
    final result = _tryReadUntil(port, delimiter, timeout);
    if (result != null) return result;
    throw ScaleProtocolException('Timed out waiting for CAS ER+ response');
  }

  static List<int>? _tryReadUntil(
    SerialPort port,
    int delimiter,
    Duration timeout,
  ) {
    final deadline = DateTime.now().add(timeout);
    final buffer = <int>[];
    while (DateTime.now().isBefore(deadline)) {
      final remaining = deadline.difference(DateTime.now()).inMilliseconds;
      final chunk = port.read(64, timeout: remaining.clamp(1, 100));
      if (chunk.isNotEmpty) {
        buffer.addAll(chunk);
        if (buffer.contains(_nak)) {
          throw ScaleProtocolException('Scale returned NAK', rawBytes: buffer);
        }
        if (buffer.contains(delimiter)) {
          return List<int>.from(buffer);
        }
      }
    }
    return buffer.isEmpty ? null : List<int>.from(buffer);
  }

  static List<int>? _firstStxDelimitedFrame(List<int> rawBytes, int delimiter) {
    final start = rawBytes.indexOf(_stx);
    if (start < 0) return null;
    final end = rawBytes.indexOf(delimiter, start + 1);
    if (end < 0) return null;
    return List<int>.from(rawBytes.sublist(start, end + 1));
  }

  static List<int>? _firstSohLfFrame(List<int> rawBytes) {
    final start = rawBytes.indexOf(_soh);
    if (start < 0) return null;
    final end = rawBytes.indexOf(_lf, start + 1);
    if (end < 0) return null;
    return List<int>.from(rawBytes.sublist(start, end + 1));
  }

  static List<int>? _firstDelimitedFrame(List<int> rawBytes, int delimiter) {
    final end = rawBytes.indexOf(delimiter);
    if (end < 0) return null;
    return List<int>.from(rawBytes.sublist(0, end + 1));
  }

  static int _xor(List<int> bytes) =>
      bytes.fold<int>(0, (value, byte) => value ^ byte);

  static double _parseDecimal(String value) {
    final weightKg = double.tryParse(value.trim());
    if (weightKg == null) {
      throw ScaleProtocolException('Scale returned unparsable weight: $value');
    }
    return weightKg;
  }

  static double _parseImpliedThousandths(String value) {
    final intValue = int.tryParse(value.trim());
    if (intValue == null) {
      throw ScaleProtocolException('Scale returned unparsable weight: $value');
    }
    return intValue / 1000.0;
  }

  static int _serialParity(String parity) {
    switch (parity.trim().toLowerCase()) {
      case 'even':
        return SerialPortParity.even;
      case 'odd':
        return SerialPortParity.odd;
      case 'none':
      default:
        return SerialPortParity.none;
    }
  }

  static String _windowsParity(String parity) {
    switch (parity.trim().toLowerCase()) {
      case 'even':
        return 'Even';
      case 'odd':
        return 'Odd';
      case 'none':
      default:
        return 'None';
    }
  }

  static String _windowsStopBits(int stopBits) {
    switch (stopBits) {
      case 2:
        return 'Two';
      case 1:
      default:
        return 'One';
    }
  }

  static String _describeErrorPayload(String payload) {
    if (payload == '?X') return 'wrong request command';
    if (payload.length < 2) return payload;
    final status = payload.codeUnitAt(1);
    final states = <String>[];
    if ((status & 0x01) != 0) states.add('motion');
    if ((status & 0x02) != 0) states.add('overload');
    if ((status & 0x04) != 0) states.add('negative');
    if ((status & 0x10) != 0) states.add('zero');
    return states.isEmpty ? payload : states.join(', ');
  }

  static bool _isUnstableScaleError(ScaleProtocolException error) {
    if (error.code == 'unstable') return true;
    final message = error.message.toLowerCase();
    return message.contains('not stable') ||
        message.contains('motion') ||
        message.contains('unstable');
  }

  static int? _intConfig(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  static const String _windowsScaleHelperServerScript = r'''
$ErrorActionPreference = "Stop"
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

try {
    $serialPortType = [System.IO.Ports.SerialPort]
    $parityType = [System.IO.Ports.Parity]
    $stopBitsType = [System.IO.Ports.StopBits]
} catch {
    $serialPortType = $null
    $parityType = $null
    $stopBitsType = $null
}

function Write-JsonLine($payload) {
    [Console]::Out.WriteLine(($payload | ConvertTo-Json -Compress -Depth 8))
    [Console]::Out.Flush()
}

function Resolve-Parity($value) {
    $normalized = if ($null -eq $value) { "" } else { $value.ToString().Trim().ToLowerInvariant() }
    switch ($normalized) {
        "" { return [System.Enum]::Parse($parityType, "None") }
        "none" { return [System.Enum]::Parse($parityType, "None") }
        "n" { return [System.Enum]::Parse($parityType, "None") }
        "0" { return [System.Enum]::Parse($parityType, "None") }
        "even" { return [System.Enum]::Parse($parityType, "Even") }
        "e" { return [System.Enum]::Parse($parityType, "Even") }
        "2" { return [System.Enum]::Parse($parityType, "Even") }
        "odd" { return [System.Enum]::Parse($parityType, "Odd") }
        "o" { return [System.Enum]::Parse($parityType, "Odd") }
        "1" { return [System.Enum]::Parse($parityType, "Odd") }
        default { throw "Unsupported scale serial parity: '$value'" }
    }
}

function Resolve-StopBits($value) {
    $normalized = if ($null -eq $value) { "" } else { $value.ToString().Trim().ToLowerInvariant() }
    switch ($normalized) {
        "" { return [System.Enum]::Parse($stopBitsType, "One") }
        "1" { return [System.Enum]::Parse($stopBitsType, "One") }
        "one" { return [System.Enum]::Parse($stopBitsType, "One") }
        "2" { return [System.Enum]::Parse($stopBitsType, "Two") }
        "two" { return [System.Enum]::Parse($stopBitsType, "Two") }
        default { throw "Unsupported scale serial stop bits: '$value'" }
    }
}

function Convert-ToHex([byte[]]$bytes) {
    if ($null -eq $bytes -or $bytes.Length -eq 0) { return "" }
    return (($bytes | ForEach-Object { $_.ToString("X2") }) -join " ")
}

function Write-Bytes($port, [int[]]$values) {
    [byte[]]$bytes = $values
    $port.Write($bytes, 0, $bytes.Length)
}

function Read-Until($port, [int]$delimiter, [int]$timeout) {
    $deadline = [DateTime]::UtcNow.AddMilliseconds($timeout)
    $buffer = [System.Collections.Generic.List[byte]]::new()
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $value = $port.ReadByte()
            if ($value -ge 0) {
                $buffer.Add([byte]$value)
                if ($value -eq 0x15) {
                    throw "Scale returned NAK"
                }
                if ($value -eq $delimiter) {
                    return $buffer.ToArray()
                }
            }
        } catch [System.TimeoutException] {
        }
    }
    return $buffer.ToArray()
}

function Invoke-ScaleRead($request) {
    $helperWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $portOpenMs = $null
    $readMs = $null
    $requestId = $request.request_id

    if ($null -eq $serialPortType) {
        $helperWatch.Stop()
        return @{
            ok = $false
            request_id = $requestId
            error = "Windows serial port runtime is not available. Install or repair Windows PowerShell/.NET Framework with System.IO.Ports support."
            helper_ms = $helperWatch.ElapsedMilliseconds
            port_open_ms = $portOpenMs
            read_ms = $readMs
        }
    }

    $portName = if ($null -eq $request.port_name) { "" } else { $request.port_name.ToString().Trim().Trim('"').Trim("'").Trim() }
    if ([string]::IsNullOrWhiteSpace($portName) -or $portName.ToLowerInvariant() -eq "null" -or $portName -eq "-") {
        $helperWatch.Stop()
        return @{
            ok = $false
            request_id = $requestId
            error = "Scale serial address is not configured"
            helper_ms = $helperWatch.ElapsedMilliseconds
            port_open_ms = $portOpenMs
            read_ms = $readMs
        }
    }

    $port = $null
    try {
        $baudRate = [int]$request.baud_rate
        $dataBits = [int]$request.data_bits
        $parity = Resolve-Parity $request.parity
        $stopBits = Resolve-StopBits $request.stop_bits
        $protocol = if ($null -eq $request.protocol) { "" } else { $request.protocol.ToString().Trim().ToLowerInvariant() }
        $timeoutMs = [int]$request.timeout_ms
        if ($timeoutMs -le 0) { $timeoutMs = 1500 }

        $port = [Activator]::CreateInstance($serialPortType)
        $port.PortName = $portName
        $port.BaudRate = $baudRate
        $port.Parity = $parity
        $port.DataBits = $dataBits
        $port.StopBits = $stopBits
        $port.ReadTimeout = 80
        $port.WriteTimeout = 500
        $port.RtsEnable = $true
        $port.DtrEnable = $true
        $openWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $port.Open()
        $port.DiscardInBuffer()
        $port.DiscardOutBuffer()
        $openWatch.Stop()
        $portOpenMs = $openWatch.ElapsedMilliseconds

        [byte[]]$raw = @()
        $readWatch = [System.Diagnostics.Stopwatch]::StartNew()
        switch ($protocol) {
            "cas_er_ecr1" {
                Write-Bytes $port @(0x05)
                $ack = Read-Until $port 0x06 $timeoutMs
                if ($ack.Length -ne 1 -or $ack[0] -ne 0x06) {
                    throw "CAS ER+ ECr1 did not acknowledge ENQ: $(Convert-ToHex $ack)"
                }
                Write-Bytes $port @(0x12)
                $raw = Read-Until $port 0x03 $timeoutMs
            }
            "cas_er_ecr2" {
                Write-Bytes $port @(0x57)
                $raw = Read-Until $port 0x0D $timeoutMs
            }
            "cas_er_ecr3" {
                $raw = Read-Until $port 0x0D 450
                if ($raw.Length -eq 0) {
                    Write-Bytes $port @(0x57)
                    $raw = Read-Until $port 0x0D $timeoutMs
                }
            }
            "cas_er_ecr4" {
                Write-Bytes $port @(0x57, 0x0D)
                $raw = Read-Until $port 0x03 $timeoutMs
            }
            "cas_er_ecr5" {
                Write-Bytes $port @(0x57, 0x0D)
                $raw = Read-Until $port 0x03 $timeoutMs
            }
            "cas_er_ecr6" {
                Write-Bytes $port @(0x05)
                $ack = Read-Until $port 0x06 $timeoutMs
                if ($ack.Length -ne 1 -or $ack[0] -ne 0x06) {
                    throw "CAS ER+ ECr6 did not acknowledge ENQ: $(Convert-ToHex $ack)"
                }
                Write-Bytes $port @(0x11)
                $raw = Read-Until $port 0x0A $timeoutMs
            }
            "cas_er_ecr8" {
                Write-Bytes $port @(0x57, 0x0D)
                $raw = Read-Until $port 0x03 $timeoutMs
            }
            "cas_er_ecr10" {
                Write-Bytes $port @(0x57)
                $raw = Read-Until $port 0x0D $timeoutMs
            }
            "cas_er_ecr13" {
                Write-Bytes $port @(0x05)
                $raw = Read-Until $port 0x1E $timeoutMs
            }
            "cas_er_ecr14" {
                $raw = Read-Until $port 0x1E $timeoutMs
            }
            "cas_er_ecr15" {
                $raw = Read-Until $port 0x1E $timeoutMs
            }
            default {
                throw "Unsupported scale protocol: $protocol"
            }
        }
        $readWatch.Stop()
        $readMs = $readWatch.ElapsedMilliseconds
        $helperWatch.Stop()

        return @{
            ok = $true
            request_id = $requestId
            raw_hex = Convert-ToHex $raw
            raw_length = $raw.Length
            helper_ms = $helperWatch.ElapsedMilliseconds
            port_open_ms = $portOpenMs
            read_ms = $readMs
        }
    } catch {
        $helperWatch.Stop()
        return @{
            ok = $false
            request_id = $requestId
            error = $_.Exception.Message
            helper_ms = $helperWatch.ElapsedMilliseconds
            port_open_ms = $portOpenMs
            read_ms = $readMs
        }
    } finally {
        if ($null -ne $port) {
            if ($port.IsOpen) { $port.Close() }
            $port.Dispose()
        }
    }
}

while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try {
        $request = $line | ConvertFrom-Json
        if ($request.command -eq "shutdown") { break }
        Write-JsonLine (Invoke-ScaleRead $request)
    } catch {
        Write-JsonLine @{
            ok = $false
            request_id = $null
            error = $_.Exception.Message
        }
    }
}
''';

  static const String _windowsScaleReadScript = r'''
param(
    [string]$portName,
    [int]$baudRate,
    [int]$dataBits,
    [string]$parityName,
    [string]$stopBitsName,
    [string]$protocol,
    [int]$timeoutMs
)

$ErrorActionPreference = "Stop"
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$helperWatch = [System.Diagnostics.Stopwatch]::StartNew()
$portOpenMs = $null
$readMs = $null
$portName = if ($null -eq $portName) { "" } else { $portName.ToString().Trim().Trim('"').Trim("'").Trim() }
if ([string]::IsNullOrWhiteSpace($portName) -or $portName.ToLowerInvariant() -eq "null" -or $portName -eq "-") {
    $helperWatch.Stop()
    @{
        ok = $false
        error = "Scale serial address is not configured"
        helper_ms = $helperWatch.ElapsedMilliseconds
        port_open_ms = $portOpenMs
        read_ms = $readMs
    } | ConvertTo-Json -Compress
    exit 0
}

try {
    $serialPortType = [System.IO.Ports.SerialPort]
    $parityType = [System.IO.Ports.Parity]
    $stopBitsType = [System.IO.Ports.StopBits]
} catch {
    $helperWatch.Stop()
    @{
        ok = $false
        error = "Windows serial port runtime is not available. Install or repair Windows PowerShell/.NET Framework with System.IO.Ports support: $($_.Exception.Message)"
        helper_ms = $helperWatch.ElapsedMilliseconds
        port_open_ms = $portOpenMs
        read_ms = $readMs
    } | ConvertTo-Json -Compress
    exit 0
}

function Resolve-Parity($value) {
    $normalized = if ($null -eq $value) { "" } else { $value.ToString().Trim().ToLowerInvariant() }
    switch ($normalized) {
        "" { return [System.Enum]::Parse($parityType, "None") }
        "none" { return [System.Enum]::Parse($parityType, "None") }
        "n" { return [System.Enum]::Parse($parityType, "None") }
        "0" { return [System.Enum]::Parse($parityType, "None") }
        "even" { return [System.Enum]::Parse($parityType, "Even") }
        "e" { return [System.Enum]::Parse($parityType, "Even") }
        "2" { return [System.Enum]::Parse($parityType, "Even") }
        "odd" { return [System.Enum]::Parse($parityType, "Odd") }
        "o" { return [System.Enum]::Parse($parityType, "Odd") }
        "1" { return [System.Enum]::Parse($parityType, "Odd") }
        default { throw "Unsupported scale serial parity: '$value'" }
    }
}

function Resolve-StopBits($value) {
    $normalized = if ($null -eq $value) { "" } else { $value.ToString().Trim().ToLowerInvariant() }
    switch ($normalized) {
        "" { return [System.Enum]::Parse($stopBitsType, "One") }
        "1" { return [System.Enum]::Parse($stopBitsType, "One") }
        "one" { return [System.Enum]::Parse($stopBitsType, "One") }
        "2" { return [System.Enum]::Parse($stopBitsType, "Two") }
        "two" { return [System.Enum]::Parse($stopBitsType, "Two") }
        default { throw "Unsupported scale serial stop bits: '$value'" }
    }
}

try {
    $parity = Resolve-Parity $parityName
    $stopBits = Resolve-StopBits $stopBitsName
} catch {
    $helperWatch.Stop()
    @{
        ok = $false
        error = $_.Exception.Message
        helper_ms = $helperWatch.ElapsedMilliseconds
        port_open_ms = $portOpenMs
        read_ms = $readMs
    } | ConvertTo-Json -Compress
    exit 0
}

function Convert-ToHex([byte[]]$bytes) {
    if ($null -eq $bytes -or $bytes.Length -eq 0) { return "" }
    return (($bytes | ForEach-Object { $_.ToString("X2") }) -join " ")
}

function Write-Bytes($port, [int[]]$values) {
    [byte[]]$bytes = $values
    $port.Write($bytes, 0, $bytes.Length)
}

function Read-Until($port, [int]$delimiter, [int]$timeout) {
    $deadline = [DateTime]::UtcNow.AddMilliseconds($timeout)
    $buffer = [System.Collections.Generic.List[byte]]::new()
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $value = $port.ReadByte()
            if ($value -ge 0) {
                $buffer.Add([byte]$value)
                if ($value -eq 0x15) {
                    throw "Scale returned NAK"
                }
                if ($value -eq $delimiter) {
                    return $buffer.ToArray()
                }
            }
        } catch [System.TimeoutException] {
        }
    }
    return $buffer.ToArray()
}

$port = $null
try {
    $port = [Activator]::CreateInstance($serialPortType)
    $port.PortName = $portName
    $port.BaudRate = $baudRate
    $port.Parity = $parity
    $port.DataBits = $dataBits
    $port.StopBits = $stopBits
    $port.ReadTimeout = 100
    $port.WriteTimeout = 500
    $port.RtsEnable = $true
    $port.DtrEnable = $true
    $openWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $port.Open()
    $port.DiscardInBuffer()
    $port.DiscardOutBuffer()
    $openWatch.Stop()
    $portOpenMs = $openWatch.ElapsedMilliseconds

    [byte[]]$raw = @()
    $readWatch = [System.Diagnostics.Stopwatch]::StartNew()
    switch ($protocol) {
        "cas_er_ecr1" {
            Write-Bytes $port @(0x05)
            $ack = Read-Until $port 0x06 $timeoutMs
            if ($ack.Length -ne 1 -or $ack[0] -ne 0x06) {
                throw "CAS ER+ ECr1 did not acknowledge ENQ: $(Convert-ToHex $ack)"
            }
            Write-Bytes $port @(0x12)
            $raw = Read-Until $port 0x03 $timeoutMs
        }
        "cas_er_ecr2" {
            Write-Bytes $port @(0x57)
            $raw = Read-Until $port 0x0D $timeoutMs
        }
        "cas_er_ecr3" {
            $raw = Read-Until $port 0x0D 450
            if ($raw.Length -eq 0) {
                Write-Bytes $port @(0x57)
                $raw = Read-Until $port 0x0D $timeoutMs
            }
        }
        "cas_er_ecr4" {
            Write-Bytes $port @(0x57, 0x0D)
            $raw = Read-Until $port 0x03 $timeoutMs
        }
        "cas_er_ecr5" {
            Write-Bytes $port @(0x57, 0x0D)
            $raw = Read-Until $port 0x03 $timeoutMs
        }
        "cas_er_ecr6" {
            Write-Bytes $port @(0x05)
            $ack = Read-Until $port 0x06 $timeoutMs
            if ($ack.Length -ne 1 -or $ack[0] -ne 0x06) {
                throw "CAS ER+ ECr6 did not acknowledge ENQ: $(Convert-ToHex $ack)"
            }
            Write-Bytes $port @(0x11)
            $raw = Read-Until $port 0x0A $timeoutMs
        }
        "cas_er_ecr8" {
            Write-Bytes $port @(0x57, 0x0D)
            $raw = Read-Until $port 0x03 $timeoutMs
        }
        "cas_er_ecr10" {
            Write-Bytes $port @(0x57)
            $raw = Read-Until $port 0x0D $timeoutMs
        }
        "cas_er_ecr13" {
            Write-Bytes $port @(0x05)
            $raw = Read-Until $port 0x1E $timeoutMs
        }
        "cas_er_ecr14" {
            $raw = Read-Until $port 0x1E $timeoutMs
        }
        "cas_er_ecr15" {
            $raw = Read-Until $port 0x1E $timeoutMs
        }
        default {
            throw "Unsupported scale protocol: $protocol"
        }
    }
    $readWatch.Stop()
    $readMs = $readWatch.ElapsedMilliseconds
    $helperWatch.Stop()

    @{
        ok = $true
        raw_hex = Convert-ToHex $raw
        raw_length = $raw.Length
        helper_ms = $helperWatch.ElapsedMilliseconds
        port_open_ms = $portOpenMs
        read_ms = $readMs
    } | ConvertTo-Json -Compress
} catch {
    $helperWatch.Stop()
    @{
        ok = $false
        error = $_.Exception.Message
        helper_ms = $helperWatch.ElapsedMilliseconds
        port_open_ms = $portOpenMs
        read_ms = $readMs
    } | ConvertTo-Json -Compress
} finally {
    if ($null -ne $port) {
        if ($port.IsOpen) { $port.Close() }
        $port.Dispose()
    }
}
''';
}
