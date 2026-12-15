import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/text_cleaner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('v1792 中文间半角标点归一全角', () {
    final r = TextCleaner.normalizeCjkPunctuation(
        '新店开张遇上门行骗,明知是局:花钱买的是彩头?对!v1670,URL http://a.b/c,d 1,000');
    expect(r, '新店开张遇上门行骗，明知是局：花钱买的是彩头？对!v1670,URL http://a.b/c,d 1,000');
  });
}
