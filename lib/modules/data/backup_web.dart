// Záloha a obnovení ve webové verzi (docs/web_app.md). Databáze aplikace
// běží ve workeru, odkud její soubor nejde přečíst. Data se proto
// překopírují přes druhou databázi v paměti stránky (stejný sqlite3.wasm).
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:sqlite3/wasm.dart';

import '../../data/database.dart';

const _path = '/backup.sqlite';

/// Adresa z `<base href>`; Uri.base je adresa stránky (/app bez lomítka).
@JS('document.baseURI')
external String get _baseUri;

Future<(WasmSqlite3, InMemoryFileSystem)> _sqlite() async {
  final sqlite = await WasmSqlite3.loadFromUrl(
    Uri.parse(_baseUri).resolve('sqlite3.wasm'),
  );
  final files = InMemoryFileSystem();
  sqlite.registerVirtualFileSystem(files, makeDefault: true);
  return (sqlite, files);
}

String _quoted(String name) => '"${name.replaceAll('"', '""')}"';

/// Obsah souboru .sqlite se všemi tabulkami aplikace.
Future<Uint8List> exportDatabase(AppDatabase db) async {
  final (sqlite, files) = await _sqlite();
  final out = sqlite.open(_path);
  try {
    // Transakce: všechny tabulky ze stejného okamžiku.
    await db.transaction(() async {
      final objects = await db
          .customSelect('SELECT type, name, sql FROM sqlite_master '
              "WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' "
              "ORDER BY type = 'table' DESC")
          .get();
      out.execute('BEGIN');
      for (final o in objects) {
        out.execute(o.read<String>('sql'));
      }
      for (final o in objects) {
        if (o.read<String>('type') != 'table') continue;
        final table = _quoted(o.read<String>('name'));
        final rows = await db.customSelect('SELECT * FROM $table').get();
        if (rows.isEmpty) continue;
        final columns = rows.first.data.keys.toList();
        final insert = out.prepare(
          'INSERT INTO $table (${columns.map(_quoted).join(', ')}) '
          'VALUES (${List.filled(columns.length, '?').join(', ')})',
        );
        try {
          for (final row in rows) {
            insert.execute([for (final c in columns) row.data[c]]);
          }
        } finally {
          insert.dispose();
        }
      }
      out.execute('COMMIT');
      out.userVersion = db.schemaVersion;
    });
  } finally {
    out.dispose();
  }
  return Uint8List.fromList(files.fileData[_path]!);
}

/// Zkopíruje obsah zálohy do připojené (prázdné) databáze [alias].
/// Sloupce jsou bez typu – hodnoty převede až vložení do tabulek aplikace.
Future<void> importDatabase(
  AppDatabase db,
  Uint8List bytes,
  String alias,
) async {
  final (sqlite, files) = await _sqlite();
  files.fileData[_path] = null;
  final file = files.xOpen(Sqlite3Filename(_path), SqlFlag.SQLITE_OPEN_READWRITE).file;
  file.xWrite(bytes, 0);
  file.xClose();
  final source = sqlite.open(_path, mode: OpenMode.readOnly);
  try {
    final tables = source.select(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%'",
    );
    for (final t in tables) {
      final table = _quoted(t['name'] as String);
      final rows = source.select('SELECT * FROM $table');
      final columns = rows.columnNames.map(_quoted).join(', ');
      await db.customStatement('CREATE TABLE $alias.$table ($columns)');
      if (rows.isEmpty) continue;
      final width = rows.columnNames.length;
      final placeholders = '(${List.filled(width, '?').join(', ')})';
      // Po dávkách, ať se u každého řádku nečeká na worker (SQLite dovolí
      // nejvýš 32 766 parametrů).
      const batch = 200;
      for (var i = 0; i < rows.length; i += batch) {
        final part = rows.rows.skip(i).take(batch).toList();
        await db.customStatement(
          'INSERT INTO $alias.$table '
          'VALUES ${List.filled(part.length, placeholders).join(', ')}',
          [for (final row in part) ...row],
        );
      }
    }
    await db.customStatement(
      'PRAGMA $alias.user_version = ${source.userVersion}',
    );
  } finally {
    source.dispose();
  }
}
