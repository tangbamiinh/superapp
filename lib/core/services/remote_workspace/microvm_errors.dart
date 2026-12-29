/// Error raised by the MicroVM control plane or workspace agent.
class RemoteWorkspaceException implements Exception {
  const RemoteWorkspaceException({
    required this.code,
    required this.message,
    this.statusCode,
    this.cause,
  });

  final String code;
  final String message;
  final int? statusCode;
  final Object? cause;

  bool get isAuthFailure => statusCode == 401 || statusCode == 403;
  bool get isNotFound => statusCode == 404 || code == 'not_found';
  bool get isConflict => statusCode == 409 || code == 'already_exists';

  @override
  String toString() {
    final status = statusCode == null ? '' : ' ($statusCode)';
    return 'RemoteWorkspaceException[$code]$status: $message';
  }
}
