/// What the stand-in iPhone logs: the Kettle demo app's checkout story (the
/// same one the Android demo app prints, from `eagly-shoot`) between ordinary
/// system chatter, so filtering has something to cut away.
///
/// Every line is invented. Keep it that way: no names, addresses, account
/// numbers or anything copied from a real device's log
/// (`test/trailer_fixtures_test.dart` scans this file).
library;

/// iOS syslog levels as `idevicesyslog` prints them.
enum TrailerLevel {
  debug('Debug'),
  info('Info'),
  notice('Notice'),
  warning('Warning'),
  error('Error');

  const TrailerLevel(this.label);
  final String label;
}

/// One line: [process] and [category] form the `Process(Category)` label the
/// parser splits into package and tag. `{o}` in [message] is the order id,
/// which counts up on every pass so a regex like `ORD-\d+` finds many values.
class TrailerLine {
  const TrailerLine(this.process, this.category, this.level, this.message);

  final String process;
  final String? category;
  final TrailerLevel level;
  final String message;
}

const _k = 'Kettle';

/// The demo app's checkout: it fails on insufficient funds, then recovers on
/// a card. Read on camera, so short lines and an arc.
const kettleStory = <TrailerLine>[
  TrailerLine(
    _k,
    'Kettle',
    TrailerLevel.info,
    'Cold start — build 4.2.1 (staging)',
  ),
  TrailerLine(_k, 'Net', TrailerLevel.debug, 'Resolving api.kettle.app'),
  TrailerLine(_k, 'Auth', TrailerLevel.info, 'Restoring session'),
  TrailerLine(_k, 'Auth', TrailerLevel.debug, 'Access token expires in 3419s'),
  TrailerLine(
    _k,
    'Catalog',
    TrailerLevel.info,
    'Fetching storefront — region=IN',
  ),
  TrailerLine(
    _k,
    'Catalog',
    TrailerLevel.debug,
    '14 categories, 212 products cached',
  ),
  TrailerLine(
    _k,
    'Cart',
    TrailerLevel.info,
    'Cart restored — 3 items, ₹2,480.00',
  ),
  TrailerLine(
    _k,
    'Cart',
    TrailerLevel.debug,
    'Line 1: Ethiopia Yirgacheffe 250g ×1 — ₹890.00',
  ),
  TrailerLine(
    _k,
    'Cart',
    TrailerLevel.debug,
    'Line 2: Ceramic dripper ×1 — ₹1,240.00',
  ),
  TrailerLine(_k, 'Checkout', TrailerLevel.info, 'Opening checkout for {o}'),
  TrailerLine(
    _k,
    'Checkout',
    TrailerLevel.info,
    'Discount applied — ₹350.00 off {o}',
  ),
  TrailerLine(
    _k,
    'Net',
    TrailerLevel.warning,
    'api.kettle.app responded in 2841ms (slow)',
  ),
  TrailerLine(
    _k,
    'Payments',
    TrailerLevel.info,
    'Initiating payment — {o}, ₹2,130.00',
  ),
  TrailerLine(
    _k,
    'Payments',
    TrailerLevel.warning,
    'Retry 1/3 — gateway timeout after 5000ms',
  ),
  TrailerLine(
    _k,
    'Payments',
    TrailerLevel.warning,
    'Retry 2/3 — gateway timeout after 5000ms',
  ),
  TrailerLine(
    _k,
    'Payments',
    TrailerLevel.error,
    'Transaction failed — {o}: INSUFFICIENT_FUNDS',
  ),
  TrailerLine(_k, 'Checkout', TrailerLevel.error, 'Checkout aborted for {o}'),
  TrailerLine(
    _k,
    'Analytics',
    TrailerLevel.info,
    'checkout_failed {order={o}, reason=funds}',
  ),
  TrailerLine(
    _k,
    'Payments',
    TrailerLevel.info,
    'Switching method → saved card',
  ),
  TrailerLine(
    _k,
    'Payments',
    TrailerLevel.info,
    'Payment authorized — {o}, ₹2,130.00',
  ),
  TrailerLine(_k, 'Checkout', TrailerLevel.info, 'Order confirmed — {o}'),
  TrailerLine(_k, 'Sync', TrailerLevel.debug, 'Pushing {o} to server'),
  TrailerLine(
    _k,
    'Analytics',
    TrailerLevel.info,
    'purchase {order={o}, value=2130.00}',
  ),
  TrailerLine(_k, 'Kettle', TrailerLevel.debug, 'Navigating → /orders/{o}'),
  TrailerLine(
    _k,
    'Sync',
    TrailerLevel.warning,
    'Image cache at 92% — evicting 18 entries',
  ),
  TrailerLine(_k, 'Kettle', TrailerLevel.info, 'Session idle — awaiting input'),
];

/// Background noise from system daemons, in their usual shapes.
const systemChatter = <TrailerLine>[
  TrailerLine(
    'SpringBoard',
    'FrontBoard',
    TrailerLevel.info,
    'Scene update for com.kettle.shop: foreground',
  ),
  TrailerLine(
    'runningboardd',
    'RunningBoard',
    TrailerLevel.info,
    'Acquiring assertion for app<com.kettle.shop>',
  ),
  TrailerLine(
    'locationd',
    'Location',
    TrailerLevel.debug,
    'Client authorization unchanged',
  ),
  TrailerLine(
    'kernel',
    null,
    TrailerLevel.notice,
    'AppleKeyStore: operation succeeded',
  ),
  TrailerLine(
    'mDNSResponder',
    'mDNSResponder',
    TrailerLevel.debug,
    'Query answered for api.kettle.app (AAAA)',
  ),
  TrailerLine(
    'symptomsd',
    'SymptomEvaluator',
    TrailerLevel.info,
    'Network path satisfied, interface en0',
  ),
  TrailerLine(
    'backboardd',
    'BackBoard',
    TrailerLevel.debug,
    'Display brightness unchanged',
  ),
  TrailerLine('CommCenter', 'ul', TrailerLevel.info, 'Data context active'),
  TrailerLine(
    'wifid',
    'WiFiManager',
    TrailerLevel.debug,
    'Link quality good, RSSI -52',
  ),
  TrailerLine(
    'dasd',
    'DAS',
    TrailerLevel.info,
    'Deferring background activity: device in use',
  ),
  TrailerLine(
    'thermalmonitord',
    null,
    TrailerLevel.info,
    'Thermal state nominal',
  ),
  TrailerLine(
    'nsurlsessiond',
    'NSURLSession',
    TrailerLevel.debug,
    'Task <3F1A> finished with status 200',
  ),
  TrailerLine(
    _k,
    'CFNetwork',
    TrailerLevel.debug,
    'Connection 12: received response, status 200',
  ),
  TrailerLine(
    'runningboardd',
    'RunningBoard',
    TrailerLevel.debug,
    'Process state for com.kettle.shop: running-active',
  ),
  TrailerLine('powerd', null, TrailerLevel.info, 'Idle sleep preventers: 0'),
  TrailerLine(
    'UserEventAgent',
    'BatteryMonitor',
    TrailerLevel.debug,
    'Battery level 84%',
  ),
];
