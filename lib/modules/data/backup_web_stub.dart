// Náhrada za backup_web.dart v aplikaci v telefonu (tam se zálohuje do
// souboru, BackupService.createBackup).
import 'dart:typed_data';

import '../../data/database.dart';

Future<Uint8List> exportDatabase(AppDatabase db) =>
    throw UnsupportedError('Jen webová verze.');

Future<void> importDatabase(AppDatabase db, Uint8List bytes, String alias) =>
    throw UnsupportedError('Jen webová verze.');
