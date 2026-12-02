import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/config/app_config.dart';

void main() {
  test('la URL por defecto apunta al backend alojado por HTTPS', () {
    const override = String.fromEnvironment('API_BASE_URL');
    if (override.isNotEmpty) return;

    final uri = Uri.parse(AppConfig.apiBaseUrl);
    expect(AppConfig.apiBaseUrl, 'https://bovi-sense-ai.vercel.app');
    expect(uri.scheme, 'https');
    expect(uri.host, 'bovi-sense-ai.vercel.app');
  });
}
