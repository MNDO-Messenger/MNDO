class DatabaseKeyMissingException implements Exception {
  final String message;
  const DatabaseKeyMissingException(this.message);
  @override
  String toString() => 'DatabaseKeyMissingException: $message';
}

class DatabaseCorruptOrInvalidKeyException implements Exception {
  final String message;
  const DatabaseCorruptOrInvalidKeyException(this.message);
  @override
  String toString() => 'DatabaseCorruptOrInvalidKeyException: $message';
}

class DatabaseRecoveryFailedException implements Exception {
  final String message;
  const DatabaseRecoveryFailedException(this.message);
  @override
  String toString() => 'DatabaseRecoveryFailedException: $message';
}

class DatabaseQuarantinedException implements Exception {
  final String quarantinedPath;
  final String message;
  const DatabaseQuarantinedException(this.quarantinedPath, this.message);
  @override
  String toString() =>
      'DatabaseQuarantinedException: $message ($quarantinedPath)';
}
