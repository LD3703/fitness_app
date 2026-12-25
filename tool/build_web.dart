// Sestaví webovou verzi aplikace pro gymbar.app/app (docs/web_app.md).
//
//   dart run tool/build_web.dart                  → docs/web/app
//   dart run tool/build_web.dart --out build/web  → jinam
//   dart run tool/build_web.dart --assets-only    → jen soubory databáze do
//                                                   web/ (před flutter run)
//
// 1. web/sqlite3.wasm (z balíčku drift, tedy verze podle pubspec.lock)
//    a web/drift_worker.js (zkompilovaný web/drift_worker.dart) – nejsou v gitu,
// 2. flutter build web,
// 3. do sw.js seznam souborů a otisk sestavení (kvůli provozu bez signálu).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

Future<void> main(List<String> args) async {
  final outArg = args.indexOf('--out');
  final out = outArg >= 0 ? args[outArg + 1] : 'docs/web/app';

  await _databaseAssets();
  if (args.contains('--assets-only')) return;

  await _run('flutter', [
    'build',
    'web',
    '--release',
    '--base-href',
    '/app/',
    // CanvasKit z vlastního webu, ne z gstatic.com – jinak by nešel offline.
    '--no-web-resources-cdn',
    '--no-wasm-dry-run',
    '-o',
    out,
  ]);
  _cleanUp(Directory(out));
  _stampServiceWorker(Directory(out));
  stdout.writeln('Hotovo: $out');
}

Future<void> _databaseAssets() async {
  final drift =
      await Isolate.resolvePackageUri(Uri.parse('package:drift/drift.dart'));
  if (drift == null) _fail('Balíček drift nenalezen – spusť flutter pub get.');
  final wasm =
      File.fromUri(drift.resolve('../extension/devtools/build/sqlite3.wasm'));
  if (!wasm.existsSync()) {
    _fail('V balíčku drift chybí ${wasm.path}. Stáhni sqlite3.wasm z '
        'https://github.com/simolus3/sqlite3.dart/releases do web/.');
  }
  wasm.copySync('web/sqlite3.wasm');
  await _run(Platform.resolvedExecutable, [
    'compile',
    'js',
    '-O4',
    '--no-source-maps',
    '-o',
    'web/drift_worker.js',
    'web/drift_worker.dart',
  ]);
  final deps = File('web/drift_worker.js.deps');
  if (deps.existsSync()) deps.deleteSync();
}

/// Co se na web nenahrává: ladicí symboly a zdroj workeru.
void _cleanUp(Directory out) {
  for (final f in out.listSync(recursive: true).whereType<File>()) {
    if (f.path.endsWith('.symbols') ||
        f.path.endsWith('.js.map') ||
        f.path.endsWith('drift_worker.dart') ||
        f.path.endsWith('.last_build_id') ||
        f.path.endsWith('flutter_service_worker.js')) {
      f.deleteSync();
    }
  }
}

/// Soubory potřebné ke startu; ostatní (obrázky cviků) si service worker
/// uloží, až se poprvé zobrazí.
bool _isCore(String path) =>
    const {
      'flutter_bootstrap.js',
      'main.dart.js',
      'sqlite3.wasm',
      'drift_worker.js',
      'manifest.json',
      'canvaskit/canvaskit.js',
      'canvaskit/canvaskit.wasm',
    }.contains(path) ||
    path.startsWith('assets/') && !path.startsWith('assets/assets/exercises/');

void _stampServiceWorker(Directory out) {
  final files = {
    for (final f in out.listSync(recursive: true).whereType<File>())
      f.path.substring(out.path.length + 1).replaceAll(r'\', '/'): f,
  };
  final paths = files.keys.toList()..sort();
  final digests = [
    for (final p in paths) '$p ${sha256.convert(files[p]!.readAsBytesSync())}',
  ];
  final id =
      sha256.convert(utf8.encode(digests.join('\n'))).toString().substring(0, 12);
  final core = [
    for (final p in paths)
      if (_isCore(p)) jsonEncode('/app/${Uri.encodeFull(p)}'),
  ];
  final sw = files['sw.js'] ?? _fail('V sestavení chybí sw.js.');
  final source = sw.readAsStringSync();
  if (!source.contains('__BUILD_ID__') || !source.contains('/*__CORE__*/')) {
    _fail('V sw.js chybí __BUILD_ID__ nebo __CORE__.');
  }
  sw.writeAsStringSync(source
      .replaceFirst('__BUILD_ID__', id)
      .replaceFirst('/*__CORE__*/', core.join(',\n  ')));
}

Future<void> _run(String executable, List<String> args) async {
  final process = await Process.start(
    executable,
    args,
    mode: ProcessStartMode.inheritStdio,
    // Na Windows je flutter dávkový soubor.
    runInShell: Platform.isWindows,
  );
  final code = await process.exitCode;
  if (code != 0) exit(code);
}

Never _fail(String message) {
  stderr.writeln(message);
  exit(1);
}
