import '../features/app_log/app_logger.dart';

/// A string every stand-in service logs when it is created. The release
/// workflow searches the built app for it and fails if it is there, which
/// would mean a fake from `lib/trailer/` reached the app users download.
const trailerMarker = 'EAGLY-TRAILER-STAND-IN-SERVICE';

final _logger = AppLogger(source: 'Trailer');

/// Records that [service] is a stand-in, so the marker is part of every fake.
void noteStandIn(String service) =>
    _logger.info('$trailerMarker: $service is a stand-in');
