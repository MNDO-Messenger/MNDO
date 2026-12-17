import 'package:drift/drift.dart';

export 'connection_exceptions.dart';

LazyDatabase openDatabaseConnection() {
  throw UnsupportedError(
    'No suitable database implementation was found on this platform.',
  );
}
