import 'dart:convert';

/// Extra import formats detected by content (paste, file, QR,
/// subscription body): Clash YAML `proxies:`, SIP008 JSON and
/// WireGuard `.conf`. Each entry becomes a share link the core
/// already parses, or a `json:` core config entry (WireGuard,
/// SOCKS, HTTP). Unsupported proxy types are skipped, never
/// faked into a link that cannot connect.
List<String> extractImportedLinks(String text) {
  final t = text.trim();
  if (t.isEmpty) return const [];
  final out = <String>[];
  final seen = <String>{};
  void add(String? link) {
    if (link != null && link.isNotEmpty && seen.add(link)) out.add(link);
  }

  if (t.contains('[Interface]') && t.contains('[Peer]')) {
    add(_wireGuardConf(t));
  }
  if (t.contains('"servers"')) {
    for (final l in _sip008(t)) {
      add(l);
    }
  }
  if (RegExp(r'(^|\n)\s*proxies\s*:').hasMatch(t)) {
    for (final l in _clash(t)) {
      add(l);
    }
  }
  return out;
}

String _jsonEntry(Map<String, dynamic> cfg) =>
    'json:${base64Url.encode(utf8.encode(jsonEncode(cfg)))}';

String _frag(String name) =>
    name.isEmpty ? '' : '#${Uri.encodeComponent(name)}';

String _host(String h) => h.contains(':') && !h.startsWith('[') ? '[$h]' : h;

// ---------------------------------------------------------- SIP008

List<String> _sip008(String text) {
  try {
    final j = jsonDecode(text);
    if (j is! Map || j['servers'] is! List) return const [];
    final out = <String>[];
    for (final e in (j['servers'] as List).whereType<Map>()) {
      final server = '${e['server'] ?? ''}';
      final port = (e['server_port'] as num?)?.toInt() ?? 0;
      final method = '${e['method'] ?? ''}';
      final password = '${e['password'] ?? ''}';
      if (server.isEmpty || port <= 0 || method.isEmpty) continue;
      final user = base64Url
          .encode(utf8.encode('$method:$password'))
          .replaceAll('=', '');
      final plugin = '${e['plugin'] ?? ''}';
      final q = plugin.isEmpty
          ? ''
          : '?plugin=${Uri.encodeQueryComponent(plugin)}';
      out.add(
        'ss://$user@${_host(server)}:$port$q${_frag('${e['remarks'] ?? ''}')}',
      );
    }
    return out;
  } catch (_) {
    return const [];
  }
}

// ------------------------------------------------------ WireGuard

String? _wireGuardConf(String text) {
  final sections = <String, List<Map<String, String>>>{};
  String? current;
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) {
      continue;
    }
    final sec = RegExp(r'^\[(.+)\]$').firstMatch(line);
    if (sec != null) {
      current = sec.group(1)!.trim().toLowerCase();
      sections.putIfAbsent(current, () => []).add({});
      continue;
    }
    final i = line.indexOf('=');
    if (current == null || i <= 0) continue;
    sections[current]!.last[line.substring(0, i).trim().toLowerCase()] = line
        .substring(i + 1)
        .trim();
  }
  final iface = sections['interface']?.firstOrNull;
  final peers = sections['peer'] ?? const [];
  if (iface == null || peers.isEmpty) return null;
  final secret = iface['privatekey'] ?? '';
  if (secret.isEmpty) return null;
  List<String> list(String? v) => (v ?? '')
      .split(',')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  final peerMaps = <Map<String, dynamic>>[];
  for (final p in peers) {
    final pub = p['publickey'] ?? '';
    final endpoint = p['endpoint'] ?? '';
    if (pub.isEmpty || endpoint.isEmpty) continue;
    peerMaps.add({
      'publicKey': pub,
      if ((p['presharedkey'] ?? '').isNotEmpty)
        'preSharedKey': p['presharedkey'],
      'endpoint': endpoint,
      'allowedIPs': list(p['allowedips']).isEmpty
          ? ['0.0.0.0/0', '::/0']
          : list(p['allowedips']),
      'keepAlive':
          int.tryParse(p['persistentkeepalive'] ?? '')?.clamp(0, 120) ?? 0,
    });
  }
  if (peerMaps.isEmpty) return null;
  final addresses = list(iface['address']);
  return _jsonEntry({
    'log': {'loglevel': 'warning'},
    'remarks': 'WireGuard ${peerMaps.first['endpoint']}',
    'outbounds': [
      {
        'protocol': 'wireguard',
        'settings': {
          'secretKey': secret,
          'address': addresses.isEmpty ? ['172.16.0.2/32'] : addresses,
          'peers': peerMaps,
          'mtu': int.tryParse(iface['mtu'] ?? '')?.clamp(576, 1500) ?? 1280,
        },
        'tag': 'proxy',
      },
      {'protocol': 'freedom', 'tag': 'direct'},
      {'protocol': 'blackhole', 'tag': 'blackhole'},
    ],
    'routing': {'domainStrategy': 'AsIs', 'rules': []},
  });
}

// ---------------------------------------------------------- Clash

String _unquote(String v) {
  v = v.trim();
  if (v.length >= 2 &&
      ((v.startsWith('"') && v.endsWith('"')) ||
          (v.startsWith("'") && v.endsWith("'")))) {
    return v.substring(1, v.length - 1);
  }
  return v;
}

/// Split a flow mapping body on top-level commas.
List<String> _flowParts(String body) {
  final out = <String>[];
  var depth = 0;
  String? quote;
  var start = 0;
  for (var i = 0; i < body.length; i++) {
    final c = body[i];
    if (quote != null) {
      if (c == quote) quote = null;
    } else if (c == '"' || c == "'") {
      quote = c;
    } else if (c == '{' || c == '[') {
      depth++;
    } else if (c == '}' || c == ']') {
      depth--;
    } else if (c == ',' && depth == 0) {
      out.add(body.substring(start, i));
      start = i + 1;
    }
  }
  out.add(body.substring(start));
  return out;
}

void _putFlow(Map<String, String> m, String body, String prefix) {
  for (final part in _flowParts(body)) {
    final i = part.indexOf(':');
    if (i <= 0) continue;
    final key = part.substring(0, i).trim();
    final value = part.substring(i + 1).trim();
    if (value.startsWith('{') && value.endsWith('}')) {
      _putFlow(m, value.substring(1, value.length - 1), '$prefix$key.');
    } else {
      m['$prefix$key'] = _unquote(value);
    }
  }
}

/// Minimal YAML reader for the `proxies:` list: block items,
/// nested option maps (flattened with dotted keys) and flow
/// mappings. Enough for real-world Clash files without a YAML
/// dependency in the import path.
List<Map<String, String>> _clashProxies(String text) {
  final lines = text.split('\n');
  var inProxies = false;
  final items = <Map<String, String>>[];
  Map<String, String>? item;
  var itemIndent = -1;
  var parentKey = '';
  var parentIndent = -1;
  for (final raw in lines) {
    if (raw.trim().isEmpty || raw.trim().startsWith('#')) continue;
    final indent = raw.length - raw.trimLeft().length;
    final line = raw.trim();
    if (!inProxies) {
      if (RegExp(r'^proxies\s*:\s*(\[\])?\s*$').hasMatch(line)) {
        inProxies = true;
      }
      continue;
    }
    if (indent == 0 && !line.startsWith('-')) break; // next section
    if (line.startsWith('- ') || line == '-') {
      final rest = line.substring(1).trim();
      // A deeper "- x" is a list value (alpn etc.), not a proxy.
      if (item != null && indent > itemIndent && parentKey.isNotEmpty) {
        final key = parentKey;
        item[key] = [
          item[key],
          _unquote(rest),
        ].where((e) => e != null && e.isNotEmpty).join(',');
        continue;
      }
      item = {};
      items.add(item);
      itemIndent = indent;
      parentKey = '';
      if (rest.isEmpty) continue;
      if (rest.startsWith('{') && rest.endsWith('}')) {
        _putFlow(item, rest.substring(1, rest.length - 1), '');
        continue;
      }
      _putKv(item, rest, '');
      continue;
    }
    if (item == null) continue;
    if (indent <= parentIndent) parentKey = '';
    final i = line.indexOf(':');
    if (i <= 0) continue;
    final key = line.substring(0, i).trim();
    final value = line.substring(i + 1).trim();
    if (value.isEmpty) {
      parentKey = parentKey.isEmpty ? key : '$parentKey.$key';
      parentIndent = indent;
      continue;
    }
    final prefix = parentKey.isEmpty ? '' : '$parentKey.';
    if (value.startsWith('{') && value.endsWith('}')) {
      _putFlow(item, value.substring(1, value.length - 1), '$prefix$key.');
    } else {
      item['$prefix$key'] = _unquote(
        value.startsWith('[') && value.endsWith(']')
            ? value
                  .substring(1, value.length - 1)
                  .split(',')
                  .map(_unquote)
                  .join(',')
            : value,
      );
    }
  }
  return items;
}

void _putKv(Map<String, String> m, String kv, String prefix) {
  final i = kv.indexOf(':');
  if (i <= 0) return;
  m['$prefix${kv.substring(0, i).trim()}'] = _unquote(
    kv.substring(i + 1).trim(),
  );
}

bool _truthy(String? v) => v == 'true' || v == '1';

List<String> _clash(String text) {
  final out = <String>[];
  for (final p in _clashProxies(text)) {
    final link = _clashLink(p);
    if (link != null) out.add(link);
  }
  return out;
}

String? _clashLink(Map<String, String> p) {
  final type = (p['type'] ?? '').toLowerCase();
  final server = p['server'] ?? '';
  final port = int.tryParse(p['port'] ?? '') ?? 0;
  final name = p['name'] ?? '';
  if (server.isEmpty || port <= 0) return null;
  final authority = '${_host(server)}:$port';
  String query(Map<String, String?> params) {
    final parts = [
      for (final e in params.entries)
        if (e.value != null && e.value!.isNotEmpty)
          '${e.key}=${Uri.encodeQueryComponent(e.value!)}',
    ];
    return parts.isEmpty ? '' : '?${parts.join('&')}';
  }

  final network = (p['network'] ?? 'tcp').toLowerCase();
  final wsPath = p['ws-opts.path'] ?? p['ws-path'] ?? '';
  final wsHost = p['ws-opts.headers.Host'] ?? p['ws-headers.Host'] ?? '';
  final grpcService = p['grpc-opts.grpc-service-name'] ?? '';
  Map<String, String?> transport() => {
    'type': network == 'tcp' ? null : network,
    'path': network == 'ws' ? wsPath : null,
    'host': network == 'ws' ? wsHost : null,
    'serviceName': network == 'grpc' ? grpcService : null,
  };

  switch (type) {
    case 'ss':
      final cipher = p['cipher'] ?? '';
      final password = p['password'] ?? '';
      if (cipher.isEmpty) return null;
      final user = base64Url
          .encode(utf8.encode('$cipher:$password'))
          .replaceAll('=', '');
      return 'ss://$user@$authority${_frag(name)}';
    case 'vmess':
      final uuid = p['uuid'] ?? '';
      if (uuid.isEmpty) return null;
      final tls = _truthy(p['tls']);
      final j = {
        'v': '2',
        'ps': name,
        'add': server,
        'port': '$port',
        'id': uuid,
        'aid': p['alterId'] ?? '0',
        'scy': p['cipher'] ?? 'auto',
        'net': network,
        'type': 'none',
        'host': wsHost,
        'path': network == 'grpc' ? grpcService : wsPath,
        'tls': tls ? 'tls' : '',
        'sni': p['servername'] ?? p['sni'] ?? '',
        'alpn': p['alpn'] ?? '',
        'fp': p['client-fingerprint'] ?? '',
      };
      return 'vmess://${base64.encode(utf8.encode(jsonEncode(j)))}';
    case 'vless':
      final uuid = p['uuid'] ?? '';
      if (uuid.isEmpty) return null;
      final reality = (p['reality-opts.public-key'] ?? '').isNotEmpty;
      final tls = _truthy(p['tls']) || reality;
      return 'vless://$uuid@$authority${query({'encryption': 'none', 'flow': p['flow'], 'security': reality ? 'reality' : (tls ? 'tls' : null), 'sni': p['servername'] ?? p['sni'], 'fp': p['client-fingerprint'], 'pbk': p['reality-opts.public-key'], 'sid': p['reality-opts.short-id'], 'alpn': p['alpn'], 'allowInsecure': _truthy(p['skip-cert-verify']) ? '1' : null, ...transport()})}${_frag(name)}';
    case 'trojan':
      final password = p['password'] ?? '';
      if (password.isEmpty) return null;
      return 'trojan://${Uri.encodeComponent(password)}@$authority${query({'security': 'tls', 'sni': p['sni'] ?? p['servername'], 'fp': p['client-fingerprint'], 'alpn': p['alpn'], 'allowInsecure': _truthy(p['skip-cert-verify']) ? '1' : null, ...transport()})}${_frag(name)}';
    case 'hysteria2':
    case 'hy2':
      final password = p['password'] ?? p['auth'] ?? '';
      if (password.isEmpty) return null;
      return 'hysteria2://${Uri.encodeComponent(password)}@$authority${query({'sni': p['sni'], 'insecure': _truthy(p['skip-cert-verify']) ? '1' : null, 'obfs': p['obfs'], 'obfs-password': p['obfs-password']})}${_frag(name)}';
    case 'socks5':
    case 'http':
      return _jsonEntry({
        'log': {'loglevel': 'warning'},
        'remarks': name.isEmpty ? '$type $authority' : name,
        'outbounds': [
          {
            'protocol': type == 'http' ? 'http' : 'socks',
            'settings': {
              'servers': [
                {
                  'address': server,
                  'port': port,
                  if ((p['username'] ?? '').isNotEmpty)
                    'users': [
                      {'user': p['username'], 'pass': p['password'] ?? ''},
                    ],
                },
              ],
            },
            'tag': 'proxy',
          },
          {'protocol': 'freedom', 'tag': 'direct'},
          {'protocol': 'blackhole', 'tag': 'blackhole'},
        ],
        'routing': {'domainStrategy': 'AsIs', 'rules': []},
      });
    default:
      return null;
  }
}
