import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1784：复制书目并重命名——递归拷贝（含子目录）、原书保留、重名/缺源拒绝
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('copyBook 递归拷贝整书目录，原书保留', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('copybook');
    final s = StorageService()..forTest(dir, book: '原书');
    s.createBook('原书');
    s.setBook('原书');
    s.writeFile('${s.bookPath}chapters.json', '{"a":1}');
    s.writeGlobal('book_list', '["原书"]');
    File('${dir.path}/books/原书/writings/草稿1.txt').writeAsStringSync('正文');

    expect(await s.copyBook('原书', '原书-副本'), isTrue);

    expect(File('${dir.path}/books/原书-副本/chapters.json').readAsStringSync(), '{"a":1}');
    expect(File('${dir.path}/books/原书-副本/writings/草稿1.txt').readAsStringSync(), '正文');
    // 原书保留
    expect(File('${dir.path}/books/原书/chapters.json').existsSync(), isTrue);
    expect(File('${dir.path}/books/原书/writings/草稿1.txt').existsSync(), isTrue);
    // 原书目录下没混入副本
    expect(s.listBooks().toSet(), {'原书', '原书-副本'});

    // 重名拒绝（不覆盖）
    expect(await s.copyBook('原书', '原书-副本'), isFalse);
    // 缺源拒绝
    expect(await s.copyBook('不存在', '新名'), isFalse);
    // 当前书未被改动
    expect(s.bookPath, 'books/原书/');
    dir.deleteSync(recursive: true);
  });
}
