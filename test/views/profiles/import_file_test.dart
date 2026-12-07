import 'package:ubique/views/profiles/import_file.dart';
import 'package:test/test.dart';

void main() {
  test('reads and de-duplicates multiple share links from clipboard text', () {
    final links = shareLinksFromClipboard('''
vless://first@example.com:443#one,

ss://second@example.com:8388#two
vless://first@example.com:443#one,
''');

    expect(links, [
      'vless://first@example.com:443#one',
      'ss://second@example.com:8388#two',
    ]);
  });

  test('returns an empty list when clipboard has no share link', () {
    expect(shareLinksFromClipboard('a Mihomo YAML profile'), isEmpty);
  });
}
