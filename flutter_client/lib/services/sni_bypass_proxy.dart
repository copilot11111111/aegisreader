import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Byte range `[start, end)` of the SNI hostname inside a TLS ClientHello record payload
/// (offsets relative to the start of the TLS record payload, after the 5-byte record header).
class SniHostnameRange {
  final int start;
  final int end;

  const SniHostnameRange(this.start, this.end);
}

/// Parses a TLS ClientHello record and splits it into multiple valid TLS records
/// right through the middle of the SNI (`server_name`) hostname to defeat SNI-based DPI.
class TlsClientHelloFragmenter {
  TlsClientHelloFragmenter._();

  /// Locates the SNI hostname byte range inside a TLS Handshake ClientHello payload.
  /// Returns `null` if the payload is malformed or contains no `server_name` extension.
  static SniHostnameRange? findSniHostnameRange(Uint8List recordPayload) {
    // Handshake type (1) + length (3) + client_version (2) + random (32) + session_id_len (1) >= 39
    if (recordPayload.length < 42 || recordPayload[0] != 0x01) {
      return null;
    }

    int pos = 38; // 1 (type) + 3 (handshake length) + 2 (version) + 32 (random)

    if (pos >= recordPayload.length) return null;
    final sessionIdLen = recordPayload[pos];
    pos += 1 + sessionIdLen;

    if (pos + 2 > recordPayload.length) return null;
    final cipherSuitesLen = (recordPayload[pos] << 8) | recordPayload[pos + 1];
    pos += 2 + cipherSuitesLen;

    if (pos >= recordPayload.length) return null;
    final compMethodsLen = recordPayload[pos];
    pos += 1 + compMethodsLen;

    if (pos + 2 > recordPayload.length) return null;
    final extTotalLen = (recordPayload[pos] << 8) | recordPayload[pos + 1];
    pos += 2;

    final extEnd = min(pos + extTotalLen, recordPayload.length);
    while (pos + 4 <= extEnd) {
      final extType = (recordPayload[pos] << 8) | recordPayload[pos + 1];
      final extLen = (recordPayload[pos + 2] << 8) | recordPayload[pos + 3];
      pos += 4;

      if (pos + extLen > extEnd) break;

      if (extType == 0x0000) {
        // server_name extension: 2B server_name_list_length followed by entries
        if (extLen >= 2) {
          final listLen = (recordPayload[pos] << 8) | recordPayload[pos + 1];
          int entryPos = pos + 2;
          final listEnd = min(entryPos + listLen, pos + extLen);

          while (entryPos + 3 <= listEnd) {
            final nameType = recordPayload[entryPos];
            final nameLen =
                (recordPayload[entryPos + 1] << 8) | recordPayload[entryPos + 2];
            if (nameType == 0x00 &&
                nameLen > 0 &&
                entryPos + 3 + nameLen <= listEnd) {
              return SniHostnameRange(entryPos + 3, entryPos + 3 + nameLen);
            }
            entryPos += 3 + nameLen;
          }
        }
      }

      pos += extLen;
    }

    return null;
  }

  /// Splits a TLS ClientHello record into two valid TLS Handshake records so that
  /// the SNI hostname is divided across both TLS records (and TCP writes).
  /// Non-ClientHello or invalid data is returned unchanged in a single-element list.
  static List<Uint8List> fragment(Uint8List data) {
    if (data.length < 9 ||
        data[0] != 0x16 ||
        data[1] != 0x03 ||
        data[2] > 0x04) {
      return [data];
    }

    final recLen = (data[3] << 8) | data[4];
    if (recLen < 2 || 5 + recLen > data.length || data[5] != 0x01) {
      return [data];
    }

    final verMajor = data[1];
    final verMinor = data[2];
    final payload = Uint8List.sublistView(data, 5, 5 + recLen);

    final range = findSniHostnameRange(payload);
    final int splitAt;
    if (range != null && (range.end - range.start) >= 2) {
      splitAt = range.start + ((range.end - range.start) ~/ 2);
    } else {
      splitAt = min(5, payload.length ~/ 2).clamp(1, payload.length - 1);
    }

    final firstPart = Uint8List.sublistView(payload, 0, splitAt);
    final secondPart = Uint8List.sublistView(payload, splitAt);

    final chunks = <Uint8List>[
      _wrapTlsRecord(verMajor, verMinor, firstPart),
      _wrapTlsRecord(verMajor, verMinor, secondPart),
    ];

    if (5 + recLen < data.length) {
      chunks.add(Uint8List.fromList(Uint8List.sublistView(data, 5 + recLen)));
    }

    return chunks;
  }

  static Uint8List _wrapTlsRecord(
    int verMajor,
    int verMinor,
    Uint8List payload,
  ) {
    final out = Uint8List(5 + payload.length);
    out[0] = 0x16;
    out[1] = verMajor;
    out[2] = verMinor;
    out[3] = (payload.length >> 8) & 0xFF;
    out[4] = payload.length & 0xFF;
    out.setRange(5, out.length, payload);
    return out;
  }
}

class _DnsCacheEntry {
  final List<InternetAddress> addresses;
  final DateTime expiresAt;

  _DnsCacheEntry(this.addresses, this.expiresAt);

  bool get isExpired => DateTime.now().isAfter(expiresAt);
}

/// Resolves hostnames using Cloudflare DNS-over-HTTPS (`1.1.1.1` / `1.0.0.1`)
/// with a TTL cache, concurrent lookup deduplication, and system DNS fallback.
class CloudflareDohResolver {
  static const List<String> _dohIps = ['1.1.1.1', '1.0.0.1'];

  final HttpClient _httpClient;
  final Map<String, _DnsCacheEntry> _cache = {};
  final Map<String, Future<List<InternetAddress>>> _inFlight = {};
  bool _closed = false;

  CloudflareDohResolver({HttpClient? httpClient})
      : _httpClient = httpClient ?? _createDirectHttpClient();

  static HttpClient _createDirectHttpClient() {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = const Duration(seconds: 4);
    client.idleTimeout = const Duration(seconds: 15);
    return client;
  }

  /// Parses a Cloudflare DNS JSON response, skipping CNAME (`type == 5`) records
  /// and returning only records matching [expectedType] (1 = A, 28 = AAAA).
  static ({List<InternetAddress> addresses, int ttlSeconds}) parseDohJsonResponse(
    Map<String, dynamic> json, {
    required int expectedType,
  }) {
    final status = json['Status'];
    if (status is num && status.toInt() != 0) {
      return (addresses: const <InternetAddress>[], ttlSeconds: 30);
    }

    final answers = json['Answer'];
    if (answers is! List) {
      return (addresses: const <InternetAddress>[], ttlSeconds: 30);
    }

    final addresses = <InternetAddress>[];
    int? minTtl;

    for (final item in answers) {
      if (item is! Map) continue;
      final type = item['type'];
      if (type is! num || type.toInt() != expectedType) continue;

      final data = item['data']?.toString().trim();
      if (data == null || data.isEmpty) continue;

      final addr = InternetAddress.tryParse(data);
      if (addr == null) continue;
      addresses.add(addr);

      final ttl = item['TTL'];
      if (ttl is num) {
        final t = ttl.toInt();
        minTtl = minTtl == null ? t : min(minTtl, t);
      }
    }

    final clampedTtl = (minTtl ?? 60).clamp(30, 300);
    return (addresses: addresses, ttlSeconds: clampedTtl);
  }

  /// Resolves [host] to one or more [InternetAddress] values.
  Future<List<InternetAddress>> resolve(String host) async {
    final cleanHost = host.trim();
    if (cleanHost.isEmpty) {
      throw ArgumentError.value(host, 'host', 'Host cannot be empty');
    }

    final literal = InternetAddress.tryParse(cleanHost);
    if (literal != null) {
      return [literal];
    }

    final lowerHost = cleanHost.toLowerCase();
    if (lowerHost == 'localhost' || lowerHost.endsWith('.local')) {
      return InternetAddress.lookup(cleanHost);
    }

    final cached = _cache[lowerHost];
    if (cached != null && !cached.isExpired && cached.addresses.isNotEmpty) {
      return cached.addresses;
    }

    final pending = _inFlight[lowerHost];
    if (pending != null) {
      return pending;
    }

    final future = _performResolve(cleanHost, lowerHost);
    _inFlight[lowerHost] = future;
    try {
      return await future;
    } finally {
      _inFlight.remove(lowerHost);
    }
  }

  Future<List<InternetAddress>> _performResolve(
    String host,
    String lowerHost,
  ) async {
    if (!_closed) {
      // Primary: 1.1.1.1 A, Secondary: 1.0.0.1 A
      for (final ip in _dohIps) {
        final res = await _queryDoh(ip, host, recordType: 'A', expectedType: 1);
        if (res != null && res.addresses.isNotEmpty) {
          _cache[lowerHost] = _DnsCacheEntry(
            res.addresses,
            DateTime.now().add(Duration(seconds: res.ttlSeconds)),
          );
          return res.addresses;
        }
      }

      // IPv6 fallback: 1.1.1.1 AAAA
      final aaaaRes = await _queryDoh(
        _dohIps.first,
        host,
        recordType: 'AAAA',
        expectedType: 28,
      );
      if (aaaaRes != null && aaaaRes.addresses.isNotEmpty) {
        _cache[lowerHost] = _DnsCacheEntry(
          aaaaRes.addresses,
          DateTime.now().add(Duration(seconds: aaaaRes.ttlSeconds)),
        );
        return aaaaRes.addresses;
      }
    }

    // Final fallback: OS system DNS
    return InternetAddress.lookup(host);
  }

  Future<({List<InternetAddress> addresses, int ttlSeconds})?> _queryDoh(
    String dohIp,
    String host, {
    required String recordType,
    required int expectedType,
  }) async {
    try {
      final uri = Uri(
        scheme: 'https',
        host: dohIp,
        path: '/dns-query',
        queryParameters: {
          'name': host,
          'type': recordType,
        },
      );
      final req = await _httpClient
          .getUrl(uri)
          .timeout(const Duration(seconds: 4));
      req.headers.set(HttpHeaders.acceptHeader, 'application/dns-json');
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        return null;
      }

      final body = await utf8.decodeStream(resp).timeout(
            const Duration(seconds: 4),
          );
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }

      final parsed = parseDohJsonResponse(decoded, expectedType: expectedType);
      return parsed.addresses.isEmpty ? null : parsed;
    } catch (_) {
      return null;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _cache.clear();
    _httpClient.close(force: true);
  }
}

enum _ProxyConnectionState {
  readingConnect,
  awaitingClientHello,
  tunneling,
  closed,
}

/// Local loopback HTTP CONNECT proxy that resolves targets via Cloudflare DoH
/// and fragments the initial TLS ClientHello across SNI boundaries.
class SniBypassProxy {
  static const int _maxConnectHeaderBytes = 8192;
  static const int _maxTlsRecordBytes = 16389; // 5 + 16384

  final Future<List<InternetAddress>> Function(String host) _resolver;
  final CloudflareDohResolver? _ownedDohResolver;
  final Duration fragmentDelay;
  final Duration connectTimeout;

  ServerSocket? _server;
  Future<int>? _startFuture;
  final Set<Socket> _activeSockets = {};
  bool _stopped = false;

  SniBypassProxy({
    Future<List<InternetAddress>> Function(String host)? resolver,
    this.fragmentDelay = const Duration(milliseconds: 5),
    this.connectTimeout = const Duration(seconds: 10),
  })  : _ownedDohResolver = resolver == null ? CloudflareDohResolver() : null,
        _resolver = resolver ?? _placeholderResolver {
    // _ownedDohResolver is always non-null when resolver == null; handled in _resolveHost.
  }

  static Future<List<InternetAddress>> _placeholderResolver(String host) {
    return InternetAddress.lookup(host);
  }

  int? get port => _server?.port;
  bool get isRunning => _server != null;

  Future<int> ensureStarted() {
    if (_server != null) {
      return Future.value(_server!.port);
    }
    _stopped = false;
    return _startFuture ??= _startInternal();
  }

  Future<int> _startInternal() async {
    try {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      if (_stopped) {
        await server.close();
        throw StateError('SniBypassProxy stopped during startup');
      }
      _server = server;
      server.listen(
        _handleClient,
        onError: (_) {},
        cancelOnError: false,
      );
      return server.port;
    } catch (e) {
      _startFuture = null;
      rethrow;
    }
  }

  Future<List<InternetAddress>> _resolveHost(String host) {
    if (_ownedDohResolver != null) {
      return _ownedDohResolver!.resolve(host);
    }
    return _resolver(host);
  }

  Future<void> stop() async {
    _stopped = true;
    _startFuture = null;

    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close();
      } catch (_) {}
    }

    final sockets = _activeSockets.toList();
    _activeSockets.clear();
    for (final s in sockets) {
      try {
        s.destroy();
      } catch (_) {}
    }

    _ownedDohResolver?.close();
  }

  void _handleClient(Socket client) {
    if (_stopped) {
      client.destroy();
      return;
    }
    _activeSockets.add(client);
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    _ProxyConnectionSession(
      client: client,
      resolveHost: _resolveHost,
      fragmentDelay: fragmentDelay,
      connectTimeout: connectTimeout,
      onTrackSocket: _activeSockets.add,
      onUntrackSocket: _activeSockets.remove,
    ).start();
  }
}

class _ProxyConnectionSession {
  final Socket client;
  final Future<List<InternetAddress>> Function(String host) resolveHost;
  final Duration fragmentDelay;
  final Duration connectTimeout;
  final void Function(Socket) onTrackSocket;
  final void Function(Socket) onUntrackSocket;

  _ProxyConnectionState _state = _ProxyConnectionState.readingConnect;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  late StreamSubscription<Uint8List> _clientSub;
  Socket? _remote;
  StreamController<List<int>>? _upstreamController;
  bool _clientEnded = false;

  _ProxyConnectionSession({
    required this.client,
    required this.resolveHost,
    required this.fragmentDelay,
    required this.connectTimeout,
    required this.onTrackSocket,
    required this.onUntrackSocket,
  });

  void start() {
    _clientSub = client.listen(
      _onClientData,
      onError: (_) => _close(),
      onDone: _onClientDone,
      cancelOnError: true,
    );
  }

  void _onClientData(Uint8List data) {
    if (_state == _ProxyConnectionState.closed) return;

    if (_state == _ProxyConnectionState.tunneling) {
      final ctrl = _upstreamController;
      if (ctrl != null && !ctrl.isClosed) {
        ctrl.add(data);
      }
      return;
    }

    _buffer.add(data);

    if (_state == _ProxyConnectionState.readingConnect) {
      final current = _buffer.toBytes();
      final headerEnd = _indexOfHeaderEnd(current);
      if (headerEnd < 0) {
        if (current.length > SniBypassProxy._maxConnectHeaderBytes) {
          _sendErrorAndClose('HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\n\r\n');
        }
        return;
      }

      _clientSub.pause();
      final headerBytes = Uint8List.sublistView(current, 0, headerEnd);
      final leftover = headerEnd + 4 < current.length
          ? Uint8List.fromList(Uint8List.sublistView(current, headerEnd + 4))
          : null;
      _buffer.clear();

      unawaited(_handleConnectHeader(headerBytes, leftover));
      return;
    }

    if (_state == _ProxyConnectionState.awaitingClientHello) {
      _processClientHelloBuffer();
    }
  }

  void _onClientDone() {
    _clientEnded = true;
    if (_state == _ProxyConnectionState.tunneling) {
      _closeUpstreamController();
    } else if (_state == _ProxyConnectionState.awaitingClientHello &&
        _buffer.length > 0 &&
        _remote != null) {
      _clientSub.pause();
      unawaited(_flushRemainingAsRawAndClose());
    } else {
      _close();
    }
  }

  Future<void> _flushRemainingAsRawAndClose() async {
    try {
      final remote = _remote;
      if (remote != null && _buffer.length > 0) {
        remote.add(_buffer.takeBytes());
        await remote.flush();
      }
    } catch (_) {
    } finally {
      _close();
    }
  }

  Future<void> _handleConnectHeader(
    Uint8List headerBytes,
    Uint8List? leftover,
  ) async {
    try {
      final headerText = ascii.decode(headerBytes, allowInvalid: true);
      final firstLine = headerText.split('\r\n').first.trim();
      final parts = firstLine.split(RegExp(r'\s+'));
      if (parts.length < 2 || parts[0].toUpperCase() != 'CONNECT') {
        await _sendErrorAndClose(
          'HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\n\r\n',
        );
        return;
      }

      final target = _parseHostPort(parts[1]);
      if (target == null) {
        await _sendErrorAndClose(
          'HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n',
        );
        return;
      }

      final addresses = await resolveHost(target.host);
      if (addresses.isEmpty || _state == _ProxyConnectionState.closed) {
        await _sendErrorAndClose(
          'HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n',
        );
        return;
      }

      final remote = await _connectToAny(addresses, target.port);
      if (remote == null || _state == _ProxyConnectionState.closed) {
        remote?.destroy();
        await _sendErrorAndClose(
          'HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n',
        );
        return;
      }

      _remote = remote;
      onTrackSocket(remote);
      try {
        remote.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}

      client.add(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
      await client.flush();

      if (_state == _ProxyConnectionState.closed) return;

      // Start downstream pipe only after the 200 response flush has completed.
      unawaited(
        client
            .addStream(remote)
            .catchError((_) {})
            .whenComplete(_close),
      );

      _state = _ProxyConnectionState.awaitingClientHello;

      if (leftover != null && leftover.isNotEmpty) {
        _buffer.add(leftover);
        final handled = _processClientHelloBuffer();
        if (!handled && !_clientEnded && _state == _ProxyConnectionState.awaitingClientHello) {
          _clientSub.resume();
        }
      } else if (!_clientEnded) {
        _clientSub.resume();
      } else {
        _close();
      }
    } catch (_) {
      await _sendErrorAndClose(
        'HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n',
      );
    }
  }

  Future<Socket?> _connectToAny(
    List<InternetAddress> addresses,
    int port,
  ) async {
    for (final addr in addresses) {
      if (_state == _ProxyConnectionState.closed) return null;
      try {
        return await Socket.connect(addr, port, timeout: connectTimeout);
      } catch (_) {
        // Try next resolved address
      }
    }
    return null;
  }

  /// Returns `true` if the buffer triggered asynchronous ClientHello fragmentation/tunnel transition
  /// (meaning caller should NOT immediately resume `_clientSub`).
  bool _processClientHelloBuffer() {
    if (_buffer.length == 0 || _state != _ProxyConnectionState.awaitingClientHello) {
      return false;
    }

    final current = _buffer.toBytes();
    if (current[0] != 0x16) {
      _clientSub.pause();
      _buffer.clear();
      unawaited(_forwardInitialAndStartTunnel([current]));
      return true;
    }

    if (current.length < 5) {
      return false;
    }

    final expectedLen = 5 + ((current[3] << 8) | current[4]);
    if (expectedLen > SniBypassProxy._maxTlsRecordBytes) {
      _clientSub.pause();
      _buffer.clear();
      unawaited(_forwardInitialAndStartTunnel([current]));
      return true;
    }

    if (current.length < expectedLen) {
      return false;
    }

    _clientSub.pause();
    final fullBytes = Uint8List.fromList(current);
    _buffer.clear();
    final chunks = TlsClientHelloFragmenter.fragment(fullBytes);
    unawaited(_forwardInitialAndStartTunnel(chunks));
    return true;
  }

  Future<void> _forwardInitialAndStartTunnel(List<Uint8List> chunks) async {
    final remote = _remote;
    if (remote == null || _state == _ProxyConnectionState.closed) {
      _close();
      return;
    }

    try {
      for (int i = 0; i < chunks.length; i++) {
        if (_state == _ProxyConnectionState.closed) return;
        remote.add(chunks[i]);
        await remote.flush();
        if (i + 1 < chunks.length && fragmentDelay > Duration.zero) {
          await Future<void>.delayed(fragmentDelay);
        }
      }

      if (_state == _ProxyConnectionState.closed) return;

      final ctrl = StreamController<List<int>>(
        onPause: () {
          if (_state != _ProxyConnectionState.closed && !_clientEnded) {
            _clientSub.pause();
          }
        },
        onResume: () {
          if (_state != _ProxyConnectionState.closed && !_clientEnded) {
            _clientSub.resume();
          }
        },
      );
      _upstreamController = ctrl;
      _state = _ProxyConnectionState.tunneling;

      unawaited(
        remote
            .addStream(ctrl.stream)
            .catchError((_) {})
            .whenComplete(_close),
      );

      if (_clientEnded) {
        _closeUpstreamController();
      } else {
        _clientSub.resume();
      }
    } catch (_) {
      _close();
    }
  }

  void _closeUpstreamController() {
    final ctrl = _upstreamController;
    if (ctrl != null && !ctrl.isClosed) {
      unawaited(ctrl.close());
    }
  }

  Future<void> _sendErrorAndClose(String response) async {
    if (_state == _ProxyConnectionState.closed) return;
    try {
      client.add(ascii.encode(response));
      await client.flush();
    } catch (_) {
    } finally {
      _close();
    }
  }

  void _close() {
    if (_state == _ProxyConnectionState.closed) return;
    _state = _ProxyConnectionState.closed;

    _closeUpstreamController();

    try {
      unawaited(_clientSub.cancel());
    } catch (_) {}

    onUntrackSocket(client);
    try {
      client.destroy();
    } catch (_) {}

    final remote = _remote;
    _remote = null;
    if (remote != null) {
      onUntrackSocket(remote);
      try {
        remote.destroy();
      } catch (_) {}
    }
  }

  static int _indexOfHeaderEnd(Uint8List bytes) {
    for (int i = 0; i <= bytes.length - 4; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  static ({String host, int port})? _parseHostPort(String authority) {
    final trimmed = authority.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.startsWith('[')) {
      final closeBracket = trimmed.indexOf(']');
      if (closeBracket <= 1) return null;
      final host = trimmed.substring(1, closeBracket);
      int port = 443;
      if (closeBracket + 1 < trimmed.length) {
        if (trimmed[closeBracket + 1] != ':') return null;
        final parsedPort = int.tryParse(trimmed.substring(closeBracket + 2));
        if (parsedPort == null || parsedPort < 1 || parsedPort > 65535) {
          return null;
        }
        port = parsedPort;
      }
      return (host: host, port: port);
    }

    final colon = trimmed.lastIndexOf(':');
    if (colon == -1) {
      return (host: trimmed, port: 443);
    }
    final host = trimmed.substring(0, colon);
    final port = int.tryParse(trimmed.substring(colon + 1));
    if (host.isEmpty || port == null || port < 1 || port > 65535) {
      return null;
    }
    return (host: host, port: port);
  }
}
