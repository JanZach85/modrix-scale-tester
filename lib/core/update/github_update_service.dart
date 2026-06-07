import 'dart:convert';
import 'dart:io';

class GitHubUpdateInfo {
  const GitHubUpdateInfo({
    required this.currentVersion,
    required this.latestVersion,
    required this.updateAvailable,
    required this.url,
    this.name,
    this.notes,
  });

  final String currentVersion;
  final String latestVersion;
  final bool updateAvailable;
  final String url;
  final String? name;
  final String? notes;
}

class GitHubUpdateService {
  const GitHubUpdateService({
    required this.owner,
    required this.repo,
  });

  final String owner;
  final String repo;

  Future<GitHubUpdateInfo> check(String currentVersion) async {
    final latestRelease = await _getLatestRelease();
    if (latestRelease != null) {
      final latestVersion = _normalizeVersion(
        latestRelease['tag_name']?.toString() ?? currentVersion,
      );
      final url =
          latestRelease['html_url']?.toString() ?? _tagUrl(latestVersion);
      return GitHubUpdateInfo(
        currentVersion: currentVersion,
        latestVersion: latestVersion,
        updateAvailable: _isNewer(latestVersion, currentVersion),
        url: url,
        name: latestRelease['name']?.toString(),
        notes: latestRelease['body']?.toString(),
      );
    }

    final latestTag = await _getLatestTag();
    final latestVersion = _normalizeVersion(latestTag ?? currentVersion);
    return GitHubUpdateInfo(
      currentVersion: currentVersion,
      latestVersion: latestVersion,
      updateAvailable: _isNewer(latestVersion, currentVersion),
      url: _tagUrl(latestVersion),
      name: latestTag == null ? null : 'Tag $latestVersion',
    );
  }

  Future<Map<String, dynamic>?> _getLatestRelease() async {
    final response = await _getJson(
      Uri.https('api.github.com', '/repos/$owner/$repo/releases/latest'),
      allowNotFound: true,
    );
    return response is Map<String, dynamic> ? response : null;
  }

  Future<String?> _getLatestTag() async {
    final response = await _getJson(
      Uri.https('api.github.com', '/repos/$owner/$repo/tags'),
    );
    if (response is! List || response.isEmpty) return null;
    final first = response.first;
    if (first is Map<String, dynamic>) {
      return first['name']?.toString();
    }
    return null;
  }

  Future<dynamic> _getJson(Uri uri, {bool allowNotFound = false}) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      request.headers.set(HttpHeaders.userAgentHeader, 'MODRIX Tester');
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode == HttpStatus.notFound && allowNotFound) {
        return null;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception('GitHub API HTTP ${response.statusCode}: $body');
      }
      return jsonDecode(body);
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> openUpdateUrl(String url) async {
    final parsed = Uri.tryParse(url);
    if (parsed == null || !parsed.hasScheme) return false;

    if (Platform.isWindows) {
      await Process.start('rundll32', ['url.dll,FileProtocolHandler', url]);
      return true;
    }
    if (Platform.isMacOS) {
      await Process.start('open', [url]);
      return true;
    }
    if (Platform.isLinux) {
      await Process.start('xdg-open', [url]);
      return true;
    }
    return false;
  }

  String _tagUrl(String version) {
    return 'https://github.com/$owner/$repo/tree/$version';
  }

  static String _normalizeVersion(String version) {
    final value = version.trim();
    if (value.startsWith('v') || value.startsWith('V')) {
      return value.substring(1);
    }
    return value;
  }

  static bool _isNewer(String latest, String current) {
    final latestParts = _versionParts(latest);
    final currentParts = _versionParts(current);
    final length = latestParts.length > currentParts.length
        ? latestParts.length
        : currentParts.length;
    for (var i = 0; i < length; i++) {
      final left = i < latestParts.length ? latestParts[i] : 0;
      final right = i < currentParts.length ? currentParts[i] : 0;
      if (left > right) return true;
      if (left < right) return false;
    }
    return false;
  }

  static List<int> _versionParts(String version) {
    return version
        .split(RegExp(r'[^0-9]+'))
        .where((part) => part.isNotEmpty)
        .map((part) => int.tryParse(part) ?? 0)
        .toList(growable: false);
  }
}
