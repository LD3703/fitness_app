// Worker s databází pro webovou verzi (docs/web_app.md). Zkompiluje ho
// tool/web_assets.dart na web/drift_worker.js (není v gitu).
import 'package:drift/wasm.dart';

void main() => WasmDatabase.workerMainForOpen();
