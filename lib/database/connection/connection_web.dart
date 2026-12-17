import 'package:drift/drift.dart';
import 'package:drift/wasm.dart';

import '../../services/app_logger.dart';

export 'connection_exceptions.dart';

LazyDatabase openDatabaseConnection() {
  return LazyDatabase(() async {
    const instance = String.fromEnvironment('INSTANCE', defaultValue: '1');
    final result = await WasmDatabase.open(
      databaseName: 'aisat_connect_$instance',
      sqlite3Uri: Uri.parse('sqlite3.wasm'),
      driftWorkerUri: Uri.parse('drift_worker.js'),
    );
    if (result.missingFeatures.isNotEmpty) {
      AppLogger.debug(
        '[DATABASE] Using ${result.chosenImplementation} due to missing browser features: ${result.missingFeatures}',
      );
    }
    return result.resolvedExecutor;
  });
}
